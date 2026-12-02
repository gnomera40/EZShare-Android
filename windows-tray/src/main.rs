#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod explorer;
mod send_to;
mod theme;
mod tray;
mod tray_badge;

use ezshare_nearby::{progress, receiver, sender};

use std::{
    io,
    sync::{Arc, Mutex, OnceLock},
    thread,
};

fn main() {
    if let Err(err) = run() {
        tray::error(&err.to_string());
    }
}

fn run() -> io::Result<()> {
    let mut arguments = std::env::args_os().skip(1);
    let request = if arguments.next().as_deref() == Some(std::ffi::OsStr::new("--send-to")) {
        let peer = arguments.next().and_then(|id| id.into_string().ok());
        Some(send_to::Request::new(
            peer,
            arguments.map(std::path::PathBuf::from).collect(),
        )?)
    } else {
        None
    };
    let Some(_instance) = tray::Instance::claim(request.is_none())? else {
        return request.map_or(Ok(()), tray::send_from_explorer);
    };
    let settings = dirs::data_local_dir()
        .ok_or_else(|| io::Error::other("Could not find Local AppData"))?
        .join("EZShare");
    let inbox = dirs::download_dir()
        .ok_or_else(|| io::Error::other("Could not find Downloads"))?
        .join("EZShareReceived");
    let host = std::env::var("COMPUTERNAME").unwrap_or_else(|_| "Windows".into());
    let name = format!("EZShare ({host})").chars().take(48).collect();
    let received = Arc::new(Mutex::new(Vec::new()));
    let inbox_notification = received.clone();
    let window = Arc::new(OnceLock::new());
    let notification_window = window.clone();
    let receiver = Arc::new(receiver::Receiver::open(
        settings.join("tray-settings.json"),
        inbox,
        name,
        receiver::DevicePlatform::Windows,
        tray::approve_pairing,
        move |receipt| {
            inbox_notification.lock().unwrap().push(receipt);
            if let Some(hwnd) = notification_window.get() {
                tray::notify(*hwnd);
            }
        },
    )?);
    let (tcp, udp) = receiver::bind()?;
    let (stop, shutdown) = tokio::sync::oneshot::channel();
    let (jobs, queue) = tokio::sync::mpsc::channel(1);
    let worker = receiver.clone();
    let network = thread::Builder::new()
        .name("ezshare-lan".into())
        .spawn(move || {
            if let Err(err) = worker.run(tcp, udp, queue, shutdown) {
                tray::error(&format!("Nearby receiver stopped: {err}"));
            }
        })?;
    let result = tray::run(receiver, received, jobs, &window, request);
    let _ = stop.send(());
    let _ = network.join();
    result
}
