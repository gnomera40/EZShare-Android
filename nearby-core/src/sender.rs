use std::{
    fs, io,
    net::SocketAddr,
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};

use base64::{Engine, engine::general_purpose::URL_SAFE};
use futures_util::{StreamExt, TryStreamExt, stream};
use http_body_util::{BodyExt, Full, StreamBody, combinators::UnsyncBoxBody};
use hyper::{
    Request, Response, StatusCode,
    body::{Bytes, Frame, Incoming},
    http::{header, request::Builder},
};
use hyper_util::{
    client::legacy::{Client, connect::HttpConnector},
    rt::{TokioExecutor, TokioIo},
};
use tokio::{io::AsyncReadExt, sync::mpsc, time};
use tokio_util::io::ReaderStream;
pub use tokio_util::sync::CancellationToken;

use crate::progress::Gauge;
use crate::receiver::{
    NearbyPeer, PAIRING_LIFETIME, Receiver, copy_name, is_token, proof, token, valid_proof,
};

const CONTROL_TIMEOUT: Duration = Duration::from_secs(6);
const TRANSFER_IDLE: Duration = Duration::from_secs(45);
type Outcome = Result<String, String>;
type Body = UnsyncBoxBody<Bytes, io::Error>;
type LanClient = Client<HttpConnector, Body>;

pub enum Action {
    Pair {
        peer: NearbyPeer,
    },
    Send {
        peer: NearbyPeer,
        files: Vec<PathBuf>,
    },
}

pub struct Job {
    pub action: Action,
    pub cancel: CancellationToken,
    pub complete: Box<dyn FnOnce(Outcome) + Send>,
}

pub async fn work(receiver: &Receiver, mut jobs: mpsc::Receiver<Job>) {
    let client = client();
    while let Some(job) = jobs.recv().await {
        let outcome = match job.action {
            Action::Pair { peer } => pair(&client, receiver, &peer).await,
            Action::Send { peer, files } => {
                send(&client, receiver, &peer, files, &job.cancel).await
            }
        };
        (job.complete)(outcome);
    }
}

fn client() -> LanClient {
    let mut connector = HttpConnector::new();
    connector.set_connect_timeout(Some(Duration::from_secs(4)));
    Client::builder(TokioExecutor::new()).build(connector)
}

pub(crate) async fn sync_unpairs(receiver: &Receiver) {
    let client = client();
    let mut retry = time::interval(Duration::from_secs(5));
    retry.set_missed_tick_behavior(time::MissedTickBehavior::Delay);
    loop {
        tokio::select! {
            _ = retry.tick() => {}
            _ = receiver.unpair_requested.notified() => {}
        }
        stream::iter(receiver.pending_unpairs())
            .for_each_concurrent(4, |(id, key, address)| {
                let client = &client;
                async move {
                    let nonce = token();
                    let request = Request::post(format!("http://{address}/lan/unpair"))
                        .header("x-ezshare-device", &receiver.id)
                        .header("x-ezshare-target", &id)
                        .header("x-ezshare-nonce", &nonce)
                        .header(
                            "x-ezshare-proof",
                            proof(&key, "unpair", &receiver.id, &id, &nonce),
                        );
                    if let Ok(ack) = control(client, request).await
                        && valid_proof(&key, "unpair-ack", &id, &receiver.id, &nonce, &ack)
                    {
                        receiver.acknowledge_unpair(&id, &key);
                    }
                }
            })
            .await;
    }
}

fn post(receiver: &Receiver, peer: &NearbyPeer, address: SocketAddr, path: &str) -> Builder {
    Request::post(format!("http://{address}/lan/{path}"))
        .header("x-ezshare-device", &receiver.id)
        .header("x-ezshare-target", &peer.id)
}

async fn pair(client: &LanClient, receiver: &Receiver, peer: &NearbyPeer) -> Outcome {
    let address = peer.address.ok_or("Device is offline.")?;
    if !receiver.begin_pairing(&peer.id) {
        return Err("Pairing already in progress.".into());
    }
    let response = control_with_timeout(
        client,
        post(receiver, peer, address, "pair-request")
            .header("x-ezshare-platform", receiver.platform.protocol_name())
            .header("x-ezshare-name", URL_SAFE.encode(receiver.name())),
        PAIRING_LIFETIME + CONTROL_TIMEOUT,
    )
    .await
    .and_then(|key| {
        if is_token(&key) {
            Ok(key)
        } else {
            Err("Invalid pairing response.".into())
        }
    });
    receiver
        .finish_pairing(peer, response.as_ref().ok().cloned())
        .map_err(|err| format!("Could not save pairing: {err}"))?;
    response.map(|_| format!("Paired with {}.", peer.name))
}

async fn send(
    client: &LanClient,
    receiver: &Receiver,
    peer: &NearbyPeer,
    files: Vec<PathBuf>,
    cancel: &CancellationToken,
) -> Outcome {
    let count = files.len();
    receiver.transfers.lock().unwrap().reset_send();
    for (sent, path) in files.into_iter().enumerate() {
        let result = tokio::select! {
            biased;
            _ = cancel.cancelled() => {
                receiver.transfers.lock().unwrap().reset_send();
                return Ok(format!("Send cancelled. {sent} of {count} items sent."));
            }
            result = async {
                if path.is_dir() {
                    send_folder(client, receiver, peer, &path, cancel).await
                } else {
                    send_file(client, receiver, peer, path).await
                }
            } => result,
        };
        if cancel.is_cancelled() && result.is_err() {
            receiver.transfers.lock().unwrap().reset_send();
            return Ok(format!("Send cancelled. {sent} of {count} items sent."));
        }
        if let Err(err) = result {
            receiver.transfers.lock().unwrap().reset_send();
            return Err(format!("Sent {sent} of {count} items. {err}"));
        }
    }
    Ok(format!(
        "Sent {count} {} to {}.",
        if count == 1 { "item" } else { "items" },
        peer.name
    ))
}

async fn authorized_upload(
    client: &LanClient,
    receiver: &Receiver,
    peer: &NearbyPeer,
    endpoint: &str,
) -> Result<Builder, String> {
    let key = receiver
        .peer_key(&peer.id)
        .ok_or("Pair with the device first.")?;
    let sender_name = URL_SAFE.encode(receiver.name());
    let (address, nonce, exchange) = wait_for_receiver(client, receiver, peer, &key).await?;
    Ok(post(receiver, peer, address, endpoint)
        .header("x-ezshare-nonce", &nonce)
        .header("x-ezshare-sender-name", &sender_name)
        .header(
            "x-ezshare-sender-name-proof",
            proof(
                &key,
                "sender-name",
                &receiver.id,
                &peer.id,
                &format!("{exchange}/{sender_name}"),
            ),
        )
        .header(
            "x-ezshare-proof",
            proof(&key, "upload", &receiver.id, &peer.id, &exchange),
        ))
}

async fn send_folder(
    client: &LanClient,
    receiver: &Receiver,
    peer: &NearbyPeer,
    root: &Path,
    cancel: &CancellationToken,
) -> Result<(), String> {
    let name = root
        .file_name()
        .and_then(|name| name.to_str())
        .ok_or("Select a named folder.")?;
    if !crate::receiver::safe_filename(name)
        || crate::is_link(&fs::symlink_metadata(root).map_err(|e| e.to_string())?)
    {
        return Err("Choose a regular folder with a supported name.".into());
    }
    let boundary = token();
    let mut entries = Vec::new();
    let mut directories = vec![root.to_path_buf()];
    while let Some(directory) = directories.pop() {
        for entry in fs::read_dir(directory).map_err(|e| e.to_string())? {
            if cancel.is_cancelled() {
                return Err("Send cancelled.".into());
            }
            let path = entry.map_err(|e| e.to_string())?.path();
            let meta = fs::symlink_metadata(&path).map_err(|e| e.to_string())?;
            if crate::is_link(&meta) || !(meta.is_dir() || meta.is_file()) {
                return Err(format!(
                    "Cannot send linked or special item {}.",
                    path.display()
                ));
            }
            let parts = path
                .strip_prefix(root)
                .unwrap()
                .iter()
                .map(|part| {
                    part.to_str()
                        .filter(|name| crate::receiver::safe_filename(name))
                })
                .collect::<Option<Vec<_>>>()
                .ok_or("Folder contains an unsupported name.")?;
            let encoded = URL_SAFE.encode(parts.join("/"));
            if encoded.len() > 8192 || parts.len() > 128 {
                return Err("Folder nesting is too deep.".into());
            }
            let field = if meta.is_dir() { "directory" } else { "file" };
            let prefix = Bytes::from(format!(
                "--{boundary}\r\nContent-Disposition: form-data; name=\"{field}\"; filename=\"{encoded}\"\r\n\r\n"
            ));
            let file = if meta.is_dir() {
                directories.push(path);
                None
            } else {
                Some((path, meta.len()))
            };
            entries.push((prefix, file));
        }
    }
    // An explicit root marker also gives empty folders a valid multipart body.
    let root_marker = Bytes::from(format!(
        "--{boundary}\r\nContent-Disposition: form-data; name=\"root\"\r\n\r\n\r\n"
    ));
    let end = Bytes::from(format!("--{boundary}--\r\n"));
    let length = entries.iter().fold(
        (root_marker.len() + end.len()) as u64,
        |total, (prefix, file)| {
            total + prefix.len() as u64 + 2 + file.as_ref().map_or(0, |(_, size)| *size)
        },
    );
    let chunks = stream::iter(entries)
        .then(|(prefix, file)| async move {
            let reader = match file {
                Some((path, size)) => {
                    let file = tokio::fs::File::open(path).await?;
                    if file.metadata().await?.len() != size {
                        return Err(io::Error::other("File changed during transfer"));
                    }
                    Some(ReaderStream::new(file.take(size)))
                }
                None => None,
            };
            let data = stream::iter(reader).flatten();
            Ok(stream::once(async { Ok(prefix) })
                .chain(data)
                .chain(stream::once(async { Ok(Bytes::from_static(b"\r\n")) })))
        })
        .try_flatten();
    let gauge = receiver
        .transfers
        .lock()
        .unwrap()
        .send(format!("{name} to {}", peer.name));
    let request = authorized_upload(client, receiver, peer, "folder")
        .await?
        .header("x-ezshare-folder", URL_SAFE.encode(name))
        .header(
            header::CONTENT_TYPE,
            format!("multipart/form-data; boundary={boundary}"),
        )
        .header(header::CONTENT_LENGTH, length);
    let (progress, changes) = tokio::sync::watch::channel(());
    let mut sent = 0;
    let meter = gauge.clone();
    let chunks = stream::once(async { Ok(root_marker) })
        .chain(chunks)
        .chain(stream::once(async { Ok(end) }))
        .map(move |chunk| {
            if let Ok(data) = &chunk {
                sent += data.len() as u64;
                meter.update(sent, Some(length));
                let _ = progress.send(());
            }
            chunk.map(Frame::data)
        });
    let (status, body) =
        transfer_response(request, StreamBody::new(chunks).boxed_unsync(), changes).await?;
    if status == StatusCode::NOT_FOUND {
        return Err("Update EZShare on the receiving device to transfer folders.".into());
    }
    check_status(status, body)?;
    gauge.finish();
    Ok(())
}

async fn send_file(
    client: &LanClient,
    receiver: &Receiver,
    peer: &NearbyPeer,
    path: PathBuf,
) -> Result<(), String> {
    let filename = path
        .file_name()
        .and_then(|name| name.to_str())
        .ok_or("Invalid filename.")?
        .to_owned();
    if filename
        .chars()
        .any(|c| c.is_control() || matches!(c, '"' | '\\'))
    {
        return Err("Filename contains unsupported characters.".into());
    }
    for copy in 1..=1000 {
        let candidate = if copy == 1 {
            filename.clone()
        } else {
            copy_name(&filename, copy)
        };
        let file = tokio::fs::File::open(&path)
            .await
            .map_err(|err| format!("Could not open {filename}: {err}"))?;
        let info = file
            .metadata()
            .await
            .map_err(|err| format!("Could not read {filename}: {err}"))?;
        if !info.is_file() {
            return Err(format!("{filename} is not a file."));
        }
        let gauge = receiver
            .transfers
            .lock()
            .unwrap()
            .send(format!("{candidate} to {}", peer.name));

        let request = authorized_upload(client, receiver, peer, "upload").await?;
        match upload(request, file, info.len(), &candidate, gauge.clone()).await? {
            UploadResult::Saved => {
                gauge.finish();
                return Ok(());
            }
            UploadResult::Duplicate => {}
        }
    }
    Err(format!("Could not find an available name for {filename}."))
}

async fn wait_for_receiver(
    client: &LanClient,
    receiver: &Receiver,
    peer: &NearbyPeer,
    key: &str,
) -> Result<(SocketAddr, String, String), String> {
    let deadline = time::Instant::now() + CONTROL_TIMEOUT;
    receiver.scan_now();
    while time::Instant::now() < deadline {
        let address = receiver
            .nearby_peers()
            .into_iter()
            .find(|candidate| candidate.id == peer.id)
            .and_then(|candidate| candidate.address)
            .or(peer.address);
        if let Some(address) = address {
            let nonce = token();
            let request = post(receiver, peer, address, "verify")
                .header("x-ezshare-nonce", &nonce)
                .header(
                    "x-ezshare-proof",
                    proof(key, "verify", &receiver.id, &peer.id, &nonce),
                );
            let attempt = Duration::from_millis(1100)
                .min(deadline.saturating_duration_since(time::Instant::now()));
            if let Ok(Ok(challenge)) = time::timeout(attempt, control(client, request)).await
                && let Some((value, signature)) = challenge
                    .split_once('.')
                    .filter(|(value, _)| is_token(value))
            {
                let exchange = format!("{nonce}/{value}");
                if valid_proof(
                    key,
                    "receiver",
                    &receiver.id,
                    &peer.id,
                    &exchange,
                    signature,
                ) {
                    return Ok((address, nonce, exchange));
                }
            }
        }
        time::sleep(
            Duration::from_millis(250)
                .min(deadline.saturating_duration_since(time::Instant::now())),
        )
        .await;
    }
    Err(format!(
        "Could not reach {}. Check that EZShare is online.",
        peer.name
    ))
}

enum UploadResult {
    Saved,
    Duplicate,
}

async fn upload(
    request: Builder,
    file: tokio::fs::File,
    size: u64,
    filename: &str,
    gauge: Arc<Gauge>,
) -> Result<UploadResult, String> {
    let boundary = token();
    let first = Bytes::from(format!(
        "--{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"{filename}\"\r\nContent-Type: application/octet-stream\r\nContent-Length: {size}\r\n\r\n",
    ));
    let last = Bytes::from(format!("\r\n--{boundary}--\r\n"));
    let length = (first.len() + last.len()) as u64 + size;
    let prefix = first.len() as u64;
    let mut transmitted = 0u64;
    let (progress, changes) = tokio::sync::watch::channel(());
    let file = ReaderStream::with_capacity(file.take(size), 64 * 1024);
    let contents = stream::try_unfold(
        (file, size, Some(last)),
        |(mut file, remaining, last)| async move {
            if let Some(chunk) = file.next().await {
                let chunk = chunk?;
                let remaining = remaining - chunk.len() as u64;
                Ok(Some((chunk, (file, remaining, last))))
            } else if remaining != 0 {
                Err(io::Error::new(
                    io::ErrorKind::UnexpectedEof,
                    "File changed during transfer",
                ))
            } else {
                Ok(last.map(|last| (last, (file, 0, None))))
            }
        },
    );
    let chunks = stream::once(async { Ok(first) })
        .chain(contents)
        .map(move |chunk| {
            let _ = progress.send(());
            if let Ok(data) = &chunk {
                transmitted += data.len() as u64;
                gauge.update(transmitted.saturating_sub(prefix).min(size), Some(size));
            }
            chunk.map(Frame::data)
        });
    let request = request
        .header(
            header::CONTENT_TYPE,
            format!("multipart/form-data; boundary={boundary}"),
        )
        .header(header::CONTENT_LENGTH, length);
    let body = StreamBody::new(chunks).boxed_unsync();
    let (status, body) = transfer_response(request, body, changes).await?;
    if status == StatusCode::CONFLICT
        && matches!(
            body.as_str(),
            "A file with that name already exists" | "A file with that name is being uploaded"
        )
    {
        return Ok(UploadResult::Duplicate);
    }
    check_status(status, body).map(|_| UploadResult::Saved)
}

async fn transfer_response(
    request: Builder,
    body: Body,
    changes: tokio::sync::watch::Receiver<()>,
) -> Result<(StatusCode, String), String> {
    let mut request = request.body(body).map_err(|_| "Could not build request.")?;
    let address: SocketAddr = request
        .uri()
        .authority()
        .and_then(|authority| authority.as_str().parse().ok())
        .ok_or("Invalid receiver address.")?;
    let path = request
        .uri()
        .path()
        .parse()
        .map_err(|_| "Invalid upload path.")?;
    *request.uri_mut() = path;
    request
        .headers_mut()
        .insert(header::HOST, address.to_string().parse().unwrap());
    let socket = time::timeout(CONTROL_TIMEOUT, tokio::net::TcpStream::connect(address))
        .await
        .map_err(|_| "Device did not respond.")?
        .map_err(|_| "Could not reach the device.")?;
    let (mut sender, connection) = hyper::client::conn::http1::handshake(TokioIo::new(socket))
        .await
        .map_err(|_| "Could not start the transfer.")?;
    let upload = async {
        let mut response = sender
            .send_request(request)
            .await
            .map_err(|_| "Connection closed during transfer.".to_owned())?;
        Ok((response.status(), response_text(&mut response).await?))
    };
    let result = wait_for_upload(upload, changes);
    tokio::pin!(result);
    // Owning the connection here closes the upload socket when the send is cancelled.
    tokio::select! {
        result = &mut result => result,
        _ = connection => result.await,
    }
}

async fn wait_for_upload(
    upload: impl Future<Output = Result<(StatusCode, String), String>>,
    mut changes: tokio::sync::watch::Receiver<()>,
) -> Result<(StatusCode, String), String> {
    tokio::pin!(upload);
    loop {
        tokio::select! {
            result = &mut upload => return result,
            changed = time::timeout(TRANSFER_IDLE, changes.changed()) => match changed {
                Ok(Ok(())) => {}
                Ok(Err(_)) => return time::timeout(TRANSFER_IDLE, upload).await
                    .map_err(|_| "Receiver did not confirm the transfer.".to_owned())?,
                Err(_) => return Err("Transfer stalled.".into()),
            },
        }
    }
}

async fn control(client: &LanClient, request: Builder) -> Outcome {
    control_with_timeout(client, request, CONTROL_TIMEOUT).await
}

async fn control_with_timeout(client: &LanClient, request: Builder, timeout: Duration) -> Outcome {
    let empty = Full::new(Bytes::new())
        .map_err(|never| match never {})
        .boxed_unsync();
    let (status, body) = time::timeout(timeout, response(client, request, empty))
        .await
        .map_err(|_| "Device did not respond.".to_owned())??;
    check_status(status, body)
}

async fn response(
    client: &LanClient,
    request: Builder,
    body: Body,
) -> Result<(StatusCode, String), String> {
    let request = request.body(body).map_err(|_| "Could not build request.")?;
    let mut response = client
        .request(request)
        .await
        .map_err(|_| "Could not reach the device.".to_owned())?;
    let status = response.status();
    Ok((status, response_text(&mut response).await?))
}

fn check_status(status: StatusCode, body: String) -> Outcome {
    if status.is_success() {
        Ok(body)
    } else if body.is_empty() {
        Err(format!("Receiver returned HTTP {}.", status.as_u16()))
    } else {
        Err(body)
    }
}

async fn response_text(response: &mut Response<Incoming>) -> Outcome {
    let mut body = Vec::new();
    while let Some(frame) = response.body_mut().frame().await {
        let Ok(chunk) = frame
            .map_err(|_| "Receiver stopped responding.")?
            .into_data()
        else {
            continue;
        };
        if chunk.len() > 1024 - body.len() {
            return Err("Invalid receiver response.".into());
        }
        body.extend_from_slice(&chunk);
    }
    String::from_utf8(body).map_err(|_| "Invalid receiver response.".into())
}
