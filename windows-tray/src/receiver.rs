use std::{
    collections::{HashMap, HashSet},
    fs::{self, File},
    io::{self, BufWriter, Write},
    net::{Ipv4Addr, SocketAddr, TcpListener, UdpSocket},
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

use axum::{
    Router,
    extract::{DefaultBodyLimit, FromRequest, Multipart, Request, State},
    http::{HeaderMap, StatusCode},
    routing::post,
};
use base64::{Engine, engine::general_purpose::URL_SAFE};
use hmac::{Hmac, Mac};
use rand::{Rng, RngCore};
use serde::{Deserialize, Serialize};
use sha2::Sha256;
use tempfile::NamedTempFile;
use tokio::{
    io::AsyncWriteExt,
    sync::{mpsc, oneshot},
    time,
};

use crate::progress::Transfers;
use crate::sender;

const DISCOVERY_PORT: u16 = 45723;
const PROTOCOL: &str = "ezshare-lan-1";
const PROBE: &str = "discover";
const CHALLENGE_LIFETIME: Duration = Duration::from_secs(45);
const PAIRING_LIFETIME: Duration = Duration::from_secs(120);
const TRANSFER_IDLE: Duration = Duration::from_secs(30);
type Reply = (StatusCode, String);

#[derive(Clone, Serialize, Deserialize)]
struct Peer {
    name: String,
    key: String,
}

#[derive(Serialize, Deserialize)]
struct Settings {
    id: String,
    peers: HashMap<String, Peer>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    receive_folder: Option<PathBuf>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    username: Option<String>,
}

struct Pairing {
    code: String,
    expires: Instant,
    attempts: u8,
}

struct Challenge {
    value: String,
    expires: Instant,
}

struct Sessions {
    settings: Settings,
    pairing: Option<Pairing>,
    outgoing_pairing: HashSet<String>,
    // A used challenge stays in the map until expiration to reject replays.
    challenges: HashMap<(String, String), (Challenge, bool)>,
}

#[derive(Clone, PartialEq, Eq)]
pub struct NearbyPeer {
    pub id: String,
    pub name: String,
    pub address: SocketAddr,
    pub paired: bool,
}

pub struct Receipt {
    pub path: PathBuf,
    pub label: String,
}

pub struct Receiver {
    sessions: Mutex<Sessions>,
    nearby: Mutex<HashMap<String, (NearbyPeer, Instant)>>,
    scan_requested: tokio::sync::Notify,
    settings_path: PathBuf,
    default_inbox: PathBuf,
    default_name: String,
    pub transfers: Mutex<Transfers>,
    pub(crate) id: String,
    received: Box<dyn Fn(Receipt) + Send + Sync>,
}

impl Receiver {
    pub fn open(
        settings_path: PathBuf,
        inbox: PathBuf,
        name: String,
        received: impl Fn(Receipt) + Send + Sync + 'static,
    ) -> io::Result<Self> {
        fs::create_dir_all(settings_path.parent().unwrap())?;
        let settings = match File::open(&settings_path) {
            Ok(file) => serde_json::from_reader(io::BufReader::new(file))?,
            Err(err) if err.kind() == io::ErrorKind::NotFound => {
                let settings = Settings {
                    id: token(),
                    peers: HashMap::new(),
                    receive_folder: None,
                    username: None,
                };
                save(&settings_path, &settings)?;
                settings
            }
            Err(err) => return Err(err),
        };
        if !is_token(&settings.id)
            || settings
                .peers
                .iter()
                .any(|(id, peer)| !is_token(id) || !is_token(&peer.key))
        {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Invalid EZShare pairing settings",
            ));
        }
        if settings.receive_folder.is_none() {
            fs::create_dir_all(&inbox)?;
        }
        Ok(Self {
            id: settings.id.clone(),
            sessions: Mutex::new(Sessions {
                settings,
                pairing: None,
                outgoing_pairing: HashSet::new(),
                challenges: HashMap::new(),
            }),
            nearby: Mutex::new(HashMap::new()),
            scan_requested: tokio::sync::Notify::new(),
            settings_path,
            default_inbox: inbox,
            default_name: name,
            transfers: Mutex::new(Transfers::default()),
            received: Box::new(received),
        })
    }

    pub fn pairing_code(&self) -> String {
        let code = format!("{:06}", rand::rng().random_range(0..1_000_000));
        self.sessions.lock().unwrap().pairing = Some(Pairing {
            code: code.clone(),
            expires: Instant::now() + PAIRING_LIFETIME,
            attempts: 5,
        });
        code
    }

    pub fn name(&self) -> String {
        self.sessions
            .lock()
            .unwrap()
            .settings
            .username
            .as_ref()
            .unwrap_or(&self.default_name)
            .clone()
    }

    pub fn set_name(&self, value: &str) -> io::Result<()> {
        let value = value.trim();
        if !valid_name(value) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Enter a name of 1 to 48 characters without line breaks.",
            ));
        }
        let mut sessions = self.sessions.lock().unwrap();
        let previous = sessions.settings.username.replace(value.to_owned());
        if let Err(err) = save(&self.settings_path, &sessions.settings) {
            sessions.settings.username = previous;
            return Err(err);
        }
        drop(sessions);
        self.scan_now();
        Ok(())
    }

    pub fn paired_count(&self) -> usize {
        self.sessions.lock().unwrap().settings.peers.len()
    }

    pub fn nearby_peers(&self) -> Vec<NearbyPeer> {
        let mut nearby = self.nearby.lock().unwrap();
        nearby.retain(|_, (_, seen)| seen.elapsed() < Duration::from_secs(10));
        let sessions = self.sessions.lock().unwrap();
        let mut peers: Vec<_> = nearby
            .values()
            .map(|(peer, _)| {
                let mut peer = peer.clone();
                peer.paired = sessions.settings.peers.contains_key(&peer.id);
                peer
            })
            .collect();
        peers.sort_by(|a, b| {
            a.name
                .cmp(&b.name)
                .then(a.address.cmp(&b.address))
                .then(a.id.cmp(&b.id))
        });
        peers
    }

    pub fn scan_now(&self) {
        self.scan_requested.notify_one();
    }

    fn observe(&self, packet: &[u8], mut address: SocketAddr) {
        let Ok((protocol, id, name, port)) =
            serde_json::from_slice::<(String, String, String, u16)>(packet)
        else {
            return;
        };
        if protocol != PROTOCOL
            || id == self.id
            || !is_token(&id)
            || port == 0
            || name.is_empty()
            || name.chars().count() > 48
        {
            return;
        }
        let name: String = name
            .chars()
            .map(|c| if c.is_control() { ' ' } else { c })
            .collect();
        address.set_port(port);
        let mut nearby = self.nearby.lock().unwrap();
        if nearby.len() >= 256 && !nearby.contains_key(&id) {
            nearby.retain(|_, (_, seen)| seen.elapsed() < Duration::from_secs(10));
            if nearby.len() >= 256 {
                return;
            }
        }
        nearby.insert(
            id.clone(),
            (
                NearbyPeer {
                    id,
                    name,
                    address,
                    paired: false,
                },
                Instant::now(),
            ),
        );
    }

    fn is_discovery_probe(&self, packet: &[u8]) -> bool {
        serde_json::from_slice::<(&str, &str, &str)>(packet).is_ok_and(|(protocol, command, id)| {
            protocol == PROTOCOL && command == PROBE && id != self.id && is_token(id)
        })
    }

    pub(crate) fn peer_key(&self, id: &str) -> Option<String> {
        self.sessions
            .lock()
            .unwrap()
            .settings
            .peers
            .get(id)
            .map(|peer| peer.key.clone())
    }

    pub(crate) fn begin_pairing(&self, id: &str) -> bool {
        self.sessions
            .lock()
            .unwrap()
            .outgoing_pairing
            .insert(id.to_owned())
    }

    pub(crate) fn finish_pairing(&self, peer: &NearbyPeer, key: Option<String>) -> io::Result<()> {
        let mut sessions = self.sessions.lock().unwrap();
        sessions.outgoing_pairing.remove(&peer.id);
        if let Some(key) = key {
            self.save_peer(
                &mut sessions,
                &peer.id,
                Peer {
                    name: peer.name.clone(),
                    key,
                },
            )?;
        }
        Ok(())
    }

    pub fn receive_folder(&self) -> PathBuf {
        self.sessions
            .lock()
            .unwrap()
            .settings
            .receive_folder
            .as_ref()
            .unwrap_or(&self.default_inbox)
            .clone()
    }

    pub fn set_receive_folder(&self, folder: PathBuf) -> io::Result<()> {
        NamedTempFile::new_in(&folder)?.close()?;
        let mut sessions = self.sessions.lock().unwrap();
        let previous = sessions.settings.receive_folder.replace(folder);
        if let Err(err) = save(&self.settings_path, &sessions.settings) {
            sessions.settings.receive_folder = previous;
            return Err(err);
        }
        Ok(())
    }

    pub fn forget_all(&self) -> io::Result<()> {
        let mut sessions = self.sessions.lock().unwrap();
        if !sessions.outgoing_pairing.is_empty() {
            return Err(io::Error::other("Wait for pairing to finish"));
        }
        let peers = std::mem::take(&mut sessions.settings.peers);
        if let Err(err) = save(&self.settings_path, &sessions.settings) {
            sessions.settings.peers = peers;
            return Err(err);
        }
        sessions.challenges.clear();
        sessions.pairing = None;
        Ok(())
    }

    fn pair(&self, sender: &str, headers: &HeaderMap) -> Reply {
        let mut sessions = self.sessions.lock().unwrap();
        if sessions.outgoing_pairing.contains(sender) {
            return reply(StatusCode::CONFLICT, "Pairing already in progress");
        }
        let Some(pairing) = sessions
            .pairing
            .as_mut()
            .filter(|p| p.expires > Instant::now())
        else {
            return reply(
                StatusCode::FORBIDDEN,
                "Show a pairing code on the Windows PC",
            );
        };
        if header(headers, "x-ezshare-pairing-code") != Some(&pairing.code) {
            pairing.attempts -= 1;
            if pairing.attempts == 0 {
                sessions.pairing = None;
            }
            return reply(StatusCode::FORBIDDEN, "Incorrect pairing code");
        }

        let name = header(headers, "x-ezshare-name")
            .filter(|name| name.len() <= 256)
            .and_then(|name| URL_SAFE.decode(name).ok())
            .and_then(|name| String::from_utf8(name).ok())
            .filter(|name| valid_name(name));
        let Some(name) = name else {
            return reply(StatusCode::BAD_REQUEST, "Invalid device name");
        };
        let key = token();
        if self
            .save_peer(
                &mut sessions,
                sender,
                Peer {
                    name,
                    key: key.clone(),
                },
            )
            .is_err()
        {
            return reply(StatusCode::INTERNAL_SERVER_ERROR, "Could not save pairing");
        }
        sessions.pairing = None;
        (StatusCode::OK, key)
    }

    fn save_peer(&self, sessions: &mut Sessions, id: &str, peer: Peer) -> io::Result<()> {
        let previous = sessions.settings.peers.insert(id.to_owned(), peer);
        if let Err(err) = save(&self.settings_path, &sessions.settings) {
            if let Some(previous) = previous {
                sessions.settings.peers.insert(id.to_owned(), previous);
            } else {
                sessions.settings.peers.remove(id);
            }
            return Err(err);
        }
        sessions.challenges.retain(|(sender, _), _| sender != id);
        Ok(())
    }

    fn authorize(&self, headers: &HeaderMap, upload: bool) -> Result<String, Reply> {
        if header(headers, "x-ezshare-target") != Some(&self.id) {
            return Err(reply(StatusCode::NOT_FOUND, "Receiver unavailable"));
        }
        let sender = header(headers, "x-ezshare-device")
            .filter(|sender| *sender != self.id && is_token(sender))
            .ok_or_else(|| reply(StatusCode::BAD_REQUEST, "Invalid device ID"))?;
        let nonce = header(headers, "x-ezshare-nonce")
            .filter(|nonce| is_token(nonce))
            .ok_or_else(|| reply(StatusCode::BAD_REQUEST, "Invalid nonce"))?;
        let signature = header(headers, "x-ezshare-proof").unwrap_or_default();
        let mut sessions = self.sessions.lock().unwrap();
        let peer = sessions
            .settings
            .peers
            .get(sender)
            .ok_or_else(|| reply(StatusCode::FORBIDDEN, "Pair with the Windows PC first"))?
            .clone();
        let id = (sender.to_owned(), nonce.to_owned());
        let now = Instant::now();
        sessions
            .challenges
            .retain(|_, (challenge, _)| challenge.expires > now);
        if upload {
            let (challenge, used) = sessions
                .challenges
                .get_mut(&id)
                .ok_or_else(|| reply(StatusCode::FORBIDDEN, "Transfer authorization expired"))?;
            let exchange = format!("{nonce}/{}", challenge.value);
            if *used || !valid_proof(&peer.key, "upload", sender, &self.id, &exchange, signature) {
                return Err(reply(
                    StatusCode::FORBIDDEN,
                    "Transfer authorization failed",
                ));
            }
            let name = header(headers, "x-ezshare-sender-name")
                .filter(|name| name.len() <= 256)
                .filter(|name| {
                    valid_proof(
                        &peer.key,
                        "sender-name",
                        sender,
                        &self.id,
                        &format!("{exchange}/{name}"),
                        header(headers, "x-ezshare-sender-name-proof").unwrap_or_default(),
                    )
                })
                .and_then(|name| URL_SAFE.decode(name).ok())
                .and_then(|name| String::from_utf8(name).ok())
                .filter(|name| valid_name(name))
                .unwrap_or(peer.name);
            *used = true;
            return Ok(name);
        }
        if !valid_proof(&peer.key, "verify", sender, &self.id, nonce, signature) {
            return Err(reply(
                StatusCode::FORBIDDEN,
                "Pair with the Windows PC again",
            ));
        }
        if sessions.challenges.contains_key(&id) || sessions.challenges.len() >= 1024 {
            return Err(reply(StatusCode::TOO_MANY_REQUESTS, "Try sending again"));
        }
        let value = token();
        let signature = proof(
            &peer.key,
            "receiver",
            sender,
            &self.id,
            &format!("{nonce}/{value}"),
        );
        let response = format!("{value}.{signature}");
        sessions.challenges.insert(
            id,
            (
                Challenge {
                    value,
                    expires: now + CHALLENGE_LIFETIME,
                },
                false,
            ),
        );
        Ok(response)
    }

    pub fn run(
        self: Arc<Self>,
        tcp: TcpListener,
        udp: UdpSocket,
        jobs: mpsc::Receiver<sender::Job>,
        shutdown: oneshot::Receiver<()>,
    ) -> io::Result<()> {
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()?;
        runtime.block_on(async move {
            let port = tcp.local_addr()?.port();
            let tcp = tokio::net::TcpListener::from_std(tcp)?;
            let udp = tokio::net::UdpSocket::from_std(udp)?;
            let routes = self.clone().routes();
            tokio::select! {
                result = axum::serve(tcp, routes) => result,
                () = discover(udp, port, &self) => Ok(()),
                () = sender::work(&self, jobs) => Ok(()),
                _ = shutdown => Ok(()),
            }
        })
    }

    fn routes(self: Arc<Self>) -> Router {
        Router::new()
            .route("/lan/pair", post(pair))
            .route("/lan/verify", post(verify))
            .route("/lan/upload", post(upload))
            .layer(DefaultBodyLimit::disable())
            .with_state(self)
    }
}

pub fn bind() -> io::Result<(TcpListener, UdpSocket)> {
    let udp = UdpSocket::bind((Ipv4Addr::UNSPECIFIED, DISCOVERY_PORT)).map_err(|err| {
        io::Error::new(
            err.kind(),
            format!("Could not start Nearby discovery on UDP port {DISCOVERY_PORT}: {err}"),
        )
    })?;
    udp.set_broadcast(true)?;
    udp.set_nonblocking(true)?;
    let tcp = TcpListener::bind((Ipv4Addr::UNSPECIFIED, 0))?;
    tcp.set_nonblocking(true)?;
    Ok((tcp, udp))
}

async fn discover(udp: tokio::net::UdpSocket, port: u16, receiver: &Receiver) {
    let mut interval = time::interval(Duration::from_secs(3));
    let mut refresh = time::interval(Duration::from_secs(15));
    let mut broadcasts = vec![Ipv4Addr::BROADCAST];
    let mut buffer = [0; 513];
    let probe = serde_json::to_vec(&(PROTOCOL, PROBE, &receiver.id))
        .expect("discovery probe contains only strings");
    let mut replies = 0;
    let announcement = || {
        serde_json::to_vec(&(PROTOCOL, &receiver.id, receiver.name(), port))
            .expect("discovery announcement contains only strings and a port")
    };
    loop {
        tokio::select! {
            result = udp.recv_from(&mut buffer) => {
                if let Ok((size, address)) = result && size <= 512 {
                    let received = &buffer[..size];
                    if receiver.is_discovery_probe(received) {
                        if replies < 32 {
                            replies += 1;
                            let _ = udp.send_to(&announcement(), address).await;
                        }
                    } else {
                        receiver.observe(received, address);
                    }
                }
            }
            _ = refresh.tick() => {
                update_broadcasts(&mut broadcasts);
            }
            _ = interval.tick() => {
                replies = 0;
                send_discovery(&udp, &broadcasts, &announcement(), &probe).await;
            }
            _ = receiver.scan_requested.notified() => {
                update_broadcasts(&mut broadcasts);
                send_discovery(&udp, &broadcasts, &announcement(), &probe).await;
            }
        }
    }
}

fn update_broadcasts(broadcasts: &mut Vec<Ipv4Addr>) {
    if let Ok(interfaces) = if_addrs::get_if_addrs() {
        broadcasts.truncate(1);
        for interface in interfaces {
            if let if_addrs::IfAddr::V4(address) = interface.addr
                && let Some(broadcast) = address.broadcast
                && !address.ip.is_loopback()
                && !broadcasts.contains(&broadcast)
            {
                broadcasts.push(broadcast);
            }
        }
    }
}

async fn send_discovery(
    udp: &tokio::net::UdpSocket,
    broadcasts: &[Ipv4Addr],
    packet: &[u8],
    probe: &[u8],
) {
    for address in broadcasts {
        let destination = SocketAddr::from((*address, DISCOVERY_PORT));
        let _ = udp.send_to(packet, destination).await;
        let _ = udp.send_to(probe, destination).await;
    }
}

async fn pair(State(receiver): State<Arc<Receiver>>, headers: HeaderMap) -> Reply {
    if header(&headers, "x-ezshare-target") != Some(&receiver.id) {
        return reply(StatusCode::NOT_FOUND, "Receiver unavailable");
    }
    match header(&headers, "x-ezshare-device") {
        Some(sender) if sender != receiver.id && is_token(sender) => {
            receiver.pair(sender, &headers)
        }
        _ => reply(StatusCode::BAD_REQUEST, "Invalid device ID"),
    }
}

async fn verify(State(receiver): State<Arc<Receiver>>, headers: HeaderMap) -> Reply {
    receiver
        .authorize(&headers, false)
        .map_or_else(|err| err, |body| (StatusCode::OK, body))
}

async fn upload(State(receiver): State<Arc<Receiver>>, request: Request) -> Reply {
    let sender = match receiver.authorize(request.headers(), true) {
        Ok(sender) => sender,
        Err(err) => return err,
    };
    let length = header(request.headers(), "content-length").and_then(|value| value.parse().ok());
    let Ok(mut parts) = Multipart::from_request(request, &()).await else {
        return reply(StatusCode::BAD_REQUEST, "Expected multipart form data");
    };
    let inbox = receiver.receive_folder();
    match save_upload(&inbox, &mut parts, &receiver, &sender, length).await {
        Ok(name) => {
            let receipt = format!("From {sender} · {name}");
            receiver
                .transfers
                .lock()
                .unwrap()
                .finish_receive(receipt.clone());
            (receiver.received)(Receipt {
                path: inbox.join(name),
                label: receipt,
            });
            reply(StatusCode::OK, "Saved 1 file(s)")
        }
        Err(err) => err,
    }
}

async fn save_upload(
    inbox: &Path,
    parts: &mut Multipart,
    receiver: &Receiver,
    sender: &str,
    length: Option<u64>,
) -> Result<String, Reply> {
    let Some(mut file) = time::timeout(TRANSFER_IDLE, parts.next_field())
        .await
        .map_err(|_| stalled())?
        .map_err(|_| bad_upload())?
    else {
        return Err(bad_upload());
    };
    let name = file
        .file_name()
        .filter(|name| safe_filename(name))
        .ok_or_else(|| reply(StatusCode::BAD_REQUEST, "Invalid filename"))?
        .to_owned();
    let temp = NamedTempFile::new_in(inbox).map_err(|_| cannot_save())?;
    let mut output = tokio::fs::File::from_std(temp.reopen().map_err(|_| cannot_save())?);
    let total = header(file.headers(), "content-length")
        .and_then(|value| value.parse().ok())
        .or(length);
    let gauge = receiver
        .transfers
        .lock()
        .unwrap()
        .receive(format!("From {sender} · {name}"), total);
    let mut received = 0u64;
    while let Some(chunk) = time::timeout(TRANSFER_IDLE, file.chunk())
        .await
        .map_err(|_| stalled())?
        .map_err(|_| bad_upload())?
    {
        output.write_all(&chunk).await.map_err(|_| cannot_save())?;
        received += chunk.len() as u64;
        gauge.update(received, total);
    }
    drop(file);
    if time::timeout(TRANSFER_IDLE, parts.next_field())
        .await
        .map_err(|_| stalled())?
        .map_err(|_| bad_upload())?
        .is_some()
    {
        return Err(reply(StatusCode::BAD_REQUEST, "Send one file per request"));
    }
    output.flush().await.map_err(|_| cannot_save())?;
    drop(output);
    save_copy(temp, inbox, &name).map_err(|_| cannot_save())
}

fn save_copy(mut temp: NamedTempFile, inbox: &Path, name: &str) -> io::Result<String> {
    let mut candidate = name.to_owned();
    for copy in 1usize.. {
        let destination = inbox.join(&candidate);
        match temp.persist_noclobber(&destination) {
            Ok(_) => return Ok(candidate),
            Err(err)
                if err.error.kind() == io::ErrorKind::AlreadyExists
                    || fs::symlink_metadata(&destination).is_ok() =>
            {
                temp = err.file;
                candidate = copy_name(name, copy);
            }
            Err(err) => return Err(err.error),
        }
    }
    unreachable!()
}

fn copy_name(name: &str, copy: usize) -> String {
    let path = Path::new(name);
    let stem = path
        .file_stem()
        .and_then(|stem| stem.to_str())
        .unwrap_or(name);
    let suffix = if copy == 1 {
        " - Copy".to_owned()
    } else {
        format!(" - Copy ({copy})")
    };
    let budget = 255 - suffix.len();
    let extension = path
        .extension()
        .and_then(|ext| ext.to_str())
        .unwrap_or_default();
    let extension = prefix_utf16(extension, budget - 2);
    let extension_size = extension.encode_utf16().count();
    let stem = prefix_utf16(
        stem,
        budget - extension_size - usize::from(!extension.is_empty()),
    );
    let stem = if stem.is_empty() { "_" } else { stem };
    if extension.is_empty() {
        format!("{stem}{suffix}")
    } else {
        format!("{stem}{suffix}.{extension}")
    }
}

fn prefix_utf16(text: &str, mut units: usize) -> &str {
    for (index, character) in text.char_indices() {
        if character.len_utf16() > units {
            return &text[..index];
        }
        units -= character.len_utf16();
    }
    text
}

fn safe_filename(name: &str) -> bool {
    if name.is_empty()
        || name.ends_with(['.', ' '])
        || name
            .chars()
            .any(|c| c.is_control() || "<>:\"/\\|?*".contains(c))
    {
        return false;
    }
    let stem = name
        .split('.')
        .next()
        .unwrap()
        .trim_end()
        .to_ascii_uppercase();
    !matches!(
        stem.as_str(),
        "CON" | "PRN" | "AUX" | "NUL" | "CONIN$" | "CONOUT$"
    ) && !stem
        .strip_prefix("COM")
        .or_else(|| stem.strip_prefix("LPT"))
        .is_some_and(|suffix| {
            ["1", "2", "3", "4", "5", "6", "7", "8", "9", "¹", "²", "³"].contains(&suffix)
        })
}

fn valid_name(name: &str) -> bool {
    !name.trim().is_empty() && name.chars().count() <= 48 && !name.chars().any(char::is_control)
}

fn save(path: &Path, settings: &Settings) -> io::Result<()> {
    let mut file = NamedTempFile::new_in(path.parent().unwrap())?;
    {
        let mut writer = BufWriter::new(file.as_file_mut());
        serde_json::to_writer(&mut writer, settings)?;
        writer.flush()?;
    }
    file.persist(path)?;
    Ok(())
}

pub(crate) fn token() -> String {
    let mut bytes = [0u8; 24];
    rand::rng().fill_bytes(&mut bytes);
    URL_SAFE.encode(bytes)
}

pub(crate) fn is_token(value: &str) -> bool {
    value.len() == 32
        && value
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || b"-_".contains(&c))
}

fn make_mac(key: &str, role: &str, sender: &str, receiver: &str, nonce: &str) -> Hmac<Sha256> {
    let mut mac = Hmac::<Sha256>::new_from_slice(&URL_SAFE.decode(key).expect("valid pairing key"))
        .expect("HMAC accepts fixed-length keys");
    mac.update(format!("{PROTOCOL}/{role}/{sender}/{receiver}/{nonce}").as_bytes());
    mac
}

pub(crate) fn proof(key: &str, role: &str, sender: &str, receiver: &str, nonce: &str) -> String {
    format!(
        "{:x}",
        make_mac(key, role, sender, receiver, nonce)
            .finalize()
            .into_bytes()
    )
}

pub(crate) fn valid_proof(
    key: &str,
    role: &str,
    sender: &str,
    receiver: &str,
    nonce: &str,
    signature: &str,
) -> bool {
    if signature.len() != 64 || !signature.bytes().all(|c| c.is_ascii_hexdigit()) {
        return false;
    }
    let mut bytes = [0u8; 32];
    for (i, byte) in bytes.iter_mut().enumerate() {
        *byte = u8::from_str_radix(&signature[i * 2..i * 2 + 2], 16).unwrap();
    }
    make_mac(key, role, sender, receiver, nonce)
        .verify_slice(&bytes)
        .is_ok()
}

fn header<'a>(headers: &'a HeaderMap, name: &str) -> Option<&'a str> {
    headers.get(name)?.to_str().ok()
}

fn reply(status: StatusCode, body: &str) -> Reply {
    (status, body.to_owned())
}
fn stalled() -> Reply {
    reply(StatusCode::REQUEST_TIMEOUT, "Transfer stalled")
}
fn bad_upload() -> Reply {
    reply(StatusCode::BAD_REQUEST, "Invalid or incomplete upload")
}
fn cannot_save() -> Reply {
    reply(StatusCode::INTERNAL_SERVER_ERROR, "Could not save file")
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::http::HeaderValue;

    #[tokio::test]
    async fn two_windows_instances_pair_and_transfer_files() {
        use crate::sender::{Action, Job};

        let root = tempfile::tempdir().unwrap();
        let open = |name: &str| {
            let path = root.path().join(name);
            Arc::new(
                Receiver::open(
                    path.join("settings.json"),
                    path.join("received"),
                    name.into(),
                    |_| {},
                )
                .unwrap(),
            )
        };
        let first = open("First");
        let second = open("Second");
        let listener = tokio::net::TcpListener::bind((Ipv4Addr::LOCALHOST, 0))
            .await
            .unwrap();
        let address = listener.local_addr().unwrap();
        let routes = second.clone().routes();
        let server = tokio::spawn(async { axum::serve(listener, routes).await });
        let packet =
            serde_json::to_vec(&(PROTOCOL, &second.id, second.name(), address.port())).unwrap();
        first.observe(&packet, (Ipv4Addr::LOCALHOST, DISCOVERY_PORT).into());

        let (queue, jobs) = mpsc::channel(1);
        let active = first.clone();
        let sender = tokio::spawn(async move { sender::work(&active, jobs).await });
        let (done, outcome) = oneshot::channel();
        queue
            .send(Job {
                action: Action::Pair {
                    peer: first.nearby_peers().remove(0),
                    code: second.pairing_code(),
                },
                complete: Box::new(move |result| {
                    let _ = done.send(result);
                }),
            })
            .await
            .unwrap();
        outcome.await.unwrap().unwrap();
        assert_eq!(second.paired_count(), 1);
        let peer = first.nearby_peers().remove(0);
        assert!(peer.paired);
        first.set_name("First renamed").unwrap();
        assert_eq!(open("First").name(), "First renamed");

        let files = [
            root.path().join("notes.txt"),
            root.path().join("照片 #1.bin"),
        ];
        let data = [vec![42; 123], vec![71; 3 * 1024 * 1024]];
        for (path, payload) in files.iter().zip(&data) {
            fs::write(path, payload).unwrap();
        }
        let (done, outcome) = oneshot::channel();
        queue
            .send(Job {
                action: Action::Send {
                    peer,
                    files: files.to_vec(),
                },
                complete: Box::new(move |result| {
                    let _ = done.send(result);
                }),
            })
            .await
            .unwrap();
        outcome.await.unwrap().unwrap();
        let (sent, _) = first.transfers.lock().unwrap().snapshot();
        let (_, received) = second.transfers.lock().unwrap().snapshot();
        assert_eq!(
            sent.unwrap().display(),
            ("照片 #1.bin to Second".into(), Some(100))
        );
        assert_eq!(
            received.unwrap().display(),
            ("From First renamed · 照片 #1.bin".into(), Some(100))
        );
        for (path, payload) in files.iter().zip(&data) {
            assert_eq!(
                fs::read(second.receive_folder().join(path.file_name().unwrap())).unwrap(),
                *payload
            );
        }
        drop(queue);
        sender.await.unwrap();
        server.abort();
        let _ = server.await;
    }

    #[test]
    fn windows_filename_rules_block_paths_devices_and_streams() {
        for name in [
            "..",
            "../test",
            "folder\\test",
            "NUL.txt",
            "COM¹.zip",
            "AUX .txt",
            "a.txt:stream",
            "trailing.",
            "trailing ",
        ] {
            assert!(!safe_filename(name), "{name}");
        }
        assert!(safe_filename("照片 2026.jpg"));
        assert!(safe_filename("COM10.txt"));
    }

    #[test]
    fn duplicate_uploads_keep_existing_files_and_preserve_extensions() {
        let inbox = tempfile::tempdir().unwrap();
        fs::write(inbox.path().join("report.pdf"), b"original").unwrap();
        for (expected, content) in [
            ("report - Copy.pdf", b"first".as_slice()),
            ("report - Copy (2).pdf", b"second".as_slice()),
        ] {
            let mut temp = NamedTempFile::new_in(inbox.path()).unwrap();
            temp.write_all(content).unwrap();
            assert_eq!(
                save_copy(temp, inbox.path(), "report.pdf").unwrap(),
                expected
            );
            assert_eq!(fs::read(inbox.path().join(expected)).unwrap(), content);
        }
        assert_eq!(
            fs::read(inbox.path().join("report.pdf")).unwrap(),
            b"original"
        );
        assert_eq!(copy_name(".env", 1), ".env - Copy");
        let long_name = format!("{}.pdf", "𠮷".repeat(125));
        let copy = copy_name(&long_name, 2);
        assert!(copy.encode_utf16().count() <= 255);
        assert!(copy.ends_with(" - Copy (2).pdf"));
    }

    #[test]
    fn selected_folder_persists_without_requiring_it_at_startup() {
        let directory = tempfile::tempdir().unwrap();
        let settings = directory.path().join("settings.json");
        let default = directory.path().join("received");
        let selected = directory.path().join("another folder");
        let open =
            || Receiver::open(settings.clone(), default.clone(), "Windows".into(), |_| {}).unwrap();
        let receiver = open();
        assert_eq!(receiver.receive_folder(), default);
        assert!(receiver.set_receive_folder(selected.clone()).is_err());
        assert_eq!(receiver.receive_folder(), default);
        fs::create_dir(&selected).unwrap();
        receiver.set_receive_folder(selected.clone()).unwrap();
        fs::remove_dir(&selected).unwrap();
        assert_eq!(open().receive_folder(), selected);
    }

    #[test]
    fn pairing_survives_restart_and_upload_proof_is_single_use() {
        let directory = tempfile::tempdir().unwrap();
        let settings = directory.path().join("settings.json");
        let inbox = directory.path().join("received");
        let open =
            || Receiver::open(settings.clone(), inbox.clone(), "Windows".into(), |_| {}).unwrap();
        let receiver = open();
        let sender = token();
        let nonce = token();
        let mut headers = HeaderMap::new();
        headers.insert("x-ezshare-device", sender.parse().unwrap());
        headers.insert("x-ezshare-target", receiver.id.parse().unwrap());
        headers.insert("x-ezshare-nonce", nonce.parse().unwrap());
        assert_eq!(
            receiver.authorize(&headers, true).unwrap_err().0,
            StatusCode::FORBIDDEN
        );
        headers.insert("x-ezshare-name", HeaderValue::from_static("UGhvbmU="));
        headers.insert(
            "x-ezshare-pairing-code",
            receiver.pairing_code().parse().unwrap(),
        );
        let (status, key) = receiver.pair(&sender, &headers);
        assert_eq!(status, StatusCode::OK);
        let id = receiver.id;
        let receiver = open();
        assert_eq!(receiver.id, id);
        headers.insert(
            "x-ezshare-proof",
            proof(&key, "verify", &sender, &id, &nonce).parse().unwrap(),
        );
        let challenge = receiver.authorize(&headers, false).unwrap();
        let (value, signature) = challenge.split_once('.').unwrap();
        let exchange = format!("{nonce}/{value}");
        assert_eq!(signature, proof(&key, "receiver", &sender, &id, &exchange));
        headers.insert(
            "x-ezshare-proof",
            proof(&key, "upload", &sender, &id, &exchange)
                .parse()
                .unwrap(),
        );
        assert!(receiver.authorize(&headers, true).is_ok());
        assert_eq!(
            receiver.authorize(&headers, true).unwrap_err().0,
            StatusCode::FORBIDDEN
        );
        receiver.forget_all().unwrap();
        assert_eq!(open().paired_count(), 0);
    }
}
