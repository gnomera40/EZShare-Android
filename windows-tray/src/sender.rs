use std::{io, path::PathBuf, sync::Arc, time::Duration};

use base64::{Engine, engine::general_purpose::URL_SAFE};
use futures_util::{StreamExt, stream};
use http_body_util::{BodyExt, Full, StreamBody, combinators::UnsyncBoxBody};
use hyper::{
    Request, Response,
    body::{Bytes, Frame, Incoming},
    http::{header, request::Builder},
};
use hyper_util::{
    client::legacy::{Client, connect::HttpConnector},
    rt::TokioExecutor,
};
use tokio::{io::AsyncReadExt, sync::mpsc, time};
use tokio_util::io::ReaderStream;

use crate::progress::Gauge;
use crate::receiver::{NearbyPeer, Receiver, is_token, proof, token, valid_proof};

const CONTROL_TIMEOUT: Duration = Duration::from_secs(6);
const TRANSFER_IDLE: Duration = Duration::from_secs(45);
type Outcome = Result<String, String>;
type Body = UnsyncBoxBody<Bytes, io::Error>;
type LanClient = Client<HttpConnector, Body>;

pub enum Action {
    Pair {
        peer: NearbyPeer,
        code: String,
    },
    Send {
        peer: NearbyPeer,
        files: Vec<PathBuf>,
    },
}

pub struct Job {
    pub action: Action,
    pub complete: Box<dyn FnOnce(Outcome) + Send>,
}

pub async fn work(receiver: &Receiver, mut jobs: mpsc::Receiver<Job>) {
    let mut connector = HttpConnector::new();
    connector.set_connect_timeout(Some(Duration::from_secs(4)));
    let client = Client::builder(TokioExecutor::new()).build(connector);
    while let Some(job) = jobs.recv().await {
        let outcome = match job.action {
            Action::Pair { peer, code } => pair(&client, receiver, &peer, &code).await,
            Action::Send { peer, files } => send(&client, receiver, &peer, files).await,
        };
        (job.complete)(outcome);
    }
}

fn post(receiver: &Receiver, peer: &NearbyPeer, path: &str) -> Builder {
    Request::post(format!("http://{}/lan/{path}", peer.address))
        .header("x-ezshare-device", &receiver.id)
        .header("x-ezshare-target", &peer.id)
}

async fn pair(client: &LanClient, receiver: &Receiver, peer: &NearbyPeer, code: &str) -> Outcome {
    if !receiver.begin_pairing(&peer.id) {
        return Err("Pairing already in progress.".into());
    }
    let response = control(
        client,
        post(receiver, peer, "pair")
            .header("x-ezshare-pairing-code", code)
            .header("x-ezshare-name", URL_SAFE.encode(receiver.name())),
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
) -> Outcome {
    let count = files.len();
    receiver.transfers.lock().unwrap().reset_send();
    for (sent, path) in files.into_iter().enumerate() {
        if let Err(err) = send_file(client, receiver, peer, path).await {
            receiver.transfers.lock().unwrap().reset_send();
            return Err(format!("Sent {sent} of {count} files. {err}"));
        }
    }
    Ok(format!(
        "Sent {count} {} to {}.",
        if count == 1 { "file" } else { "files" },
        peer.name
    ))
}

async fn send_file(
    client: &LanClient,
    receiver: &Receiver,
    peer: &NearbyPeer,
    path: PathBuf,
) -> Result<(), String> {
    let key = receiver
        .peer_key(&peer.id)
        .ok_or("Pair with the device first.")?;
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
    let file = tokio::fs::File::open(path)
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
        .send(format!("{filename} to {}", peer.name));

    let nonce = token();
    let challenge = control(
        client,
        post(receiver, peer, "verify")
            .header("x-ezshare-nonce", &nonce)
            .header(
                "x-ezshare-proof",
                proof(&key, "verify", &receiver.id, &peer.id, &nonce),
            ),
    )
    .await?;
    let (value, signature) = challenge
        .split_once('.')
        .filter(|(value, _)| is_token(value))
        .ok_or("Invalid receiver response.")?;
    let exchange = format!("{nonce}/{value}");
    if !valid_proof(
        &key,
        "receiver",
        &receiver.id,
        &peer.id,
        &exchange,
        signature,
    ) {
        return Err("Could not verify the receiver. Pair with the device again.".into());
    }
    let sender_name = URL_SAFE.encode(receiver.name());
    let name_proof = proof(
        &key,
        "sender-name",
        &receiver.id,
        &peer.id,
        &format!("{exchange}/{sender_name}"),
    );
    let request = post(receiver, peer, "upload")
        .header("x-ezshare-nonce", &nonce)
        .header("x-ezshare-sender-name", sender_name)
        .header("x-ezshare-sender-name-proof", name_proof)
        .header(
            "x-ezshare-proof",
            proof(&key, "upload", &receiver.id, &peer.id, &exchange),
        );
    upload(client, request, file, info.len(), &filename, gauge.clone()).await?;
    gauge.finish();
    Ok(())
}

async fn upload(
    client: &LanClient,
    request: Builder,
    file: tokio::fs::File,
    size: u64,
    filename: &str,
    gauge: Arc<Gauge>,
) -> Outcome {
    let boundary = token();
    let first = Bytes::from(format!(
        "--{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"{filename}\"\r\nContent-Type: application/octet-stream\r\nContent-Length: {size}\r\n\r\n",
    ));
    let last = Bytes::from(format!("\r\n--{boundary}--\r\n"));
    let length = (first.len() + last.len()) as u64 + size;
    let prefix = first.len() as u64;
    let mut transmitted = 0u64;
    let (progress, mut changes) = tokio::sync::watch::channel(());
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
    let upload = reply(client, request, body);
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
    let empty = Full::new(Bytes::new())
        .map_err(|never| match never {})
        .boxed_unsync();
    time::timeout(CONTROL_TIMEOUT, reply(client, request, empty))
        .await
        .map_err(|_| "Device did not respond.".to_owned())?
}

async fn reply(client: &LanClient, request: Builder, body: Body) -> Outcome {
    let request = request.body(body).map_err(|_| "Could not build request.")?;
    let mut response = client
        .request(request)
        .await
        .map_err(|_| "Could not reach the device.".to_owned())?;
    let status = response.status();
    let body = response_text(&mut response).await?;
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
