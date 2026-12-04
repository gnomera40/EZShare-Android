use std::{
    cell::RefCell,
    fs, io,
    path::PathBuf,
    rc::Rc,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicI32, Ordering},
        mpsc,
    },
    thread,
    time::{Duration, Instant},
};

use ezshare_nearby::{
    receiver::{self, DevicePlatform, NearbyPeer, PAIRING_LIFETIME, Receiver},
    sender::{Action, CancellationToken, Job},
};
use ezshare_release_check::{Platform, Update};
use jni::{
    JNIEnv, JavaVM,
    objects::{JClass, JObject, JObjectArray, JString, JValue},
    sys::jboolean,
};
use slint::{ModelRc, Timer, TimerMode, VecModel, android::android_activity::AndroidApp};
use tokio::sync::{mpsc as jobs, oneshot};

slint::include_modules!();

static FOREGROUND: AtomicBool = AtomicBool::new(false);
static TOP_INSET: AtomicI32 = AtomicI32::new(0);
static BOTTOM_INSET: AtomicI32 = AtomicI32::new(0);
static EVENTS: Mutex<Option<mpsc::Sender<Event>>> = Mutex::new(None);
const VERSION: &str = env!("CARGO_PKG_VERSION");

enum Event {
    Pairing(Approval),
    Picked {
        result: Result<StagedFiles, String>,
        shared: bool,
        qr: bool,
    },
    PlatformError(String),
    SharedStorageChanged,
    StorageRestoreError(String),
    Received(String),
    Finished(Result<String, String>),
    NetworkError(String),
    UpdateChecked {
        manual: bool,
        result: Result<Option<Update>, String>,
    },
}

struct Approval {
    name: String,
    decision: mpsc::SyncSender<bool>,
    expires: Instant,
}

struct StagedFiles(Vec<PathBuf>);

impl Drop for StagedFiles {
    fn drop(&mut self) {
        if let Some(batch) = self.0.first().and_then(|p| p.parent()?.parent()) {
            let _ = fs::remove_dir_all(batch);
        }
    }
}

#[derive(Default)]
struct Screen {
    peers: Vec<NearbyPeer>,
    approval: Option<Approval>,
    picking_for: Option<(NearbyPeer, bool)>,
    shared: Option<StagedFiles>,
    sending: Option<CancellationToken>,
}

#[unsafe(no_mangle)]
fn android_main(app: AndroidApp) {
    let data = app.internal_data_path();
    slint::android::init(app.clone()).expect("initialize Android window");
    let ui = MainWindow::new().expect("create EZShare window");
    let Some(data) = data else {
        ui.set_status("Android storage unavailable".into());
        let _ = ui.run();
        return;
    };
    if let Err(error) = run(&ui, app, data) {
        ui.set_status(error.to_string().into());
        let _ = ui.run();
    }
}

fn run(ui: &MainWindow, app: AndroidApp, data: PathBuf) -> Result<(), Box<dyn std::error::Error>> {
    let (events, updates) = mpsc::channel();
    let pairing_events = events.clone();
    let received_events = events.clone();
    let (tcp, udp) = match receiver::bind() {
        Err(error) if error.kind() == io::ErrorKind::AddrInUse => {
            receiver::bind_discovery_client()?
        }
        result => result?,
    };
    let private_receipts = data.join("received");
    let receiver = Arc::new(Receiver::open(
        data.join("pairings.json"),
        private_receipts.clone(),
        "EZShare Android".into(),
        DevicePlatform::Android,
        move |name| confirm(name, &pairing_events),
        move |receipt| {
            let _ = received_events.send(Event::Received(receipt.label));
        },
    )?);
    configure_storage(ui, &app, &receiver);
    let (queue, pending) = jobs::channel(1);
    let (stop, shutdown) = oneshot::channel();
    let network = receiver.clone();
    let network_events = events.clone();
    let worker = thread::Builder::new()
        .name("ezshare-nearby".into())
        .spawn(move || {
            if let Err(error) = network.run(tcp, udp, pending, shutdown) {
                let _ = network_events.send(Event::NetworkError(error.to_string()));
            }
        })?;
    *EVENTS.lock().unwrap() = Some(events.clone());
    let screen = Rc::new(RefCell::new(Screen::default()));
    let storage_migration_marker = data.join("shared-storage-migration-complete");
    let mut storage_migration_started = false;

    ui.set_device_name(receiver.name().into());
    ui.set_app_version(VERSION.into());
    let _ = android_call(&app, "acceptShares");

    let available_update = Rc::new(RefCell::new(None::<Update>));
    let weak = ui.as_weak();
    let update_events = events.clone();
    ui.on_check_for_updates(move || {
        if let Some(ui) = weak.upgrade() {
            check_for_updates(&ui, &update_events, true);
        }
    });

    let weak = ui.as_weak();
    let activity = app.clone();
    let update = available_update.clone();
    ui.on_open_update(move || {
        let Some(ui) = weak.upgrade() else { return };
        let update = update.borrow();
        if let Some(update) = update.as_ref() {
            let opened = with_activity(&activity, |env, activity| {
                let url = env.new_string(&update.url)?;
                env.call_method(
                    activity,
                    "openRelease",
                    "(Ljava/lang/String;)V",
                    &[JValue::Object(&url)],
                )?;
                Ok(())
            });
            if opened.is_err() {
                ui.set_status("Could not open the GitHub release".into());
            }
        }
    });
    check_for_updates(ui, &events, false);

    let weak = ui.as_weak();
    let activity = app.clone();
    ui.on_enable_storage(move || {
        if android_call(&activity, "requestSharedStorage").is_err()
            && let Some(ui) = weak.upgrade()
        {
            ui.set_status("Could not open Android storage settings".into());
        }
    });

    let weak = ui.as_weak();
    let activity = app.clone();
    ui.on_open_received_folder(move || {
        if android_call(&activity, "openReceivedFolder").is_err()
            && let Some(ui) = weak.upgrade()
        {
            ui.set_status("Could not open the received folder".into());
        }
    });

    let service = receiver.clone();
    ui.on_scan(move || service.scan_now());

    let weak = ui.as_weak();
    let service = receiver.clone();
    ui.on_rename(move |name| {
        if let Some(ui) = weak.upgrade() {
            let result = service.set_name(name.as_str().trim());
            ui.set_device_name(service.name().into());
            ui.set_status(match result {
                Ok(()) => "Device name saved".into(),
                Err(error) => error.to_string().into(),
            });
            service.scan_now();
        }
    });

    let weak = ui.as_weak();
    let service = receiver.clone();
    let state = screen.clone();
    ui.on_unpair(move |id| {
        let Some(ui) = weak.upgrade() else { return };
        let state = state.borrow();
        let Some(peer) = state
            .peers
            .iter()
            .find(|peer| peer.id == id.as_str() && peer.paired)
        else {
            return;
        };
        ui.set_status(match service.unpair(&peer.id) {
            Ok(()) => format!("Unpaired from {}", peer.name).into(),
            Err(error) => error.to_string().into(),
        });
    });

    let weak = ui.as_weak();
    let service = receiver.clone();
    ui.on_forget(move || {
        if let Some(ui) = weak.upgrade() {
            ui.set_status(match service.forget_all() {
                Ok(()) => "All devices unpaired".into(),
                Err(error) => error.to_string().into(),
            });
        }
    });

    let weak = ui.as_weak();
    let state = screen.clone();
    let pair_queue = queue.clone();
    let pair_events = events.clone();
    ui.on_pair(move |id| {
        let Some(ui) = weak.upgrade() else { return };
        let Some(peer) = state
            .borrow()
            .peers
            .iter()
            .find(|peer| peer.id == id.as_str())
            .cloned()
        else {
            return;
        };
        let status = format!("Waiting for {} to accept", peer.name);
        submit(
            &ui,
            &pair_queue,
            &pair_events,
            Action::Pair { peer },
            &status,
            None,
        );
    });

    let weak = ui.as_weak();
    let state = screen.clone();
    let activity = app.clone();
    let send_queue = queue.clone();
    let send_events = events.clone();
    ui.on_send(move |id, folder| {
        let Some(ui) = weak.upgrade() else { return };
        let mut state = state.borrow_mut();
        let Some(peer) = state
            .peers
            .iter()
            .find(|peer| peer.id == id.as_str() && peer.paired)
            .cloned()
        else {
            return;
        };
        if let Some(files) = state.shared.take() {
            let _ = android_call(&activity, "stopBrowserShare");
            ui.set_shared_files(0);
            state.sending = send_selection(&ui, &send_queue, &send_events, peer, files, false);
            return;
        }
        state.picking_for = Some((peer, folder));
        let picker = if folder {
            "chooseFolder"
        } else {
            "chooseFiles"
        };
        if android_call(&activity, picker).is_err() {
            state.picking_for = None;
            ui.set_status("Could not open the Android picker".into());
        } else {
            ui.set_busy(true);
            ui.set_status(
                if folder {
                    "Choose a folder to send"
                } else {
                    "Choose files to send"
                }
                .into(),
            );
        }
    });

    let weak = ui.as_weak();
    let state = screen.clone();
    ui.on_cancel_send(move || {
        if let Some(ui) = weak.upgrade()
            && let Some(cancel) = state.borrow_mut().sending.take()
        {
            cancel.cancel();
            ui.set_can_cancel_send(false);
            ui.set_status("Cancelling send…".into());
        }
    });

    let weak = ui.as_weak();
    let state = screen.clone();
    let activity = app.clone();
    ui.on_clear_share(move || {
        let _ = android_call(&activity, "stopBrowserShare");
        state.borrow_mut().shared = None;
        if let Some(ui) = weak.upgrade() {
            ui.set_shared_files(0);
        }
    });

    let weak = ui.as_weak();
    let state = screen.clone();
    let activity = app.clone();
    ui.on_show_qr_code(move || {
        if let Some(ui) = weak.upgrade()
            && let Some(files) = state.borrow().shared.as_ref()
        {
            show_browser_share(&ui, &activity, files);
        }
    });

    let weak = ui.as_weak();
    let state = screen.clone();
    ui.on_answer(move |accept| {
        if let (Some(ui), Some(approval)) = (weak.upgrade(), state.borrow_mut().approval.take()) {
            ui.set_request("".into());
            let _ = approval.decision.try_send(
                accept && Instant::now() < approval.expires && FOREGROUND.load(Ordering::Relaxed),
            );
        }
    });

    let refresh = Timer::default();
    let weak = ui.as_weak();
    refresh.start(TimerMode::Repeated, Duration::from_millis(300), move || {
        let Some(ui) = weak.upgrade() else { return };
        let scale = ui.window().scale_factor().max(1.0);
        ui.set_safe_top(TOP_INSET.load(Ordering::Relaxed) as f32 / scale);
        ui.set_safe_bottom(BOTTOM_INSET.load(Ordering::Relaxed) as f32 / scale);
        let mut state = screen.borrow_mut();
        while let Ok(event) = updates.try_recv() {
            match event {
                Event::Pairing(approval) => {
                    ui.set_request(approval.name.as_str().into());
                    state.approval = Some(approval);
                }
                Event::Picked {
                    result,
                    shared: true,
                    qr,
                } => match result {
                    Ok(files) if !files.0.is_empty() => {
                        let _ = android_call(&app, "stopBrowserShare");
                        ui.set_shared_files(files.0.len().try_into().unwrap_or(i32::MAX));
                        ui.set_page(0);
                        ui.set_status("Choose QR Code or a paired device".into());
                        if qr {
                            show_browser_share(&ui, &app, &files);
                        }
                        state.shared = Some(files);
                    }
                    Ok(_) => ui.set_status("No files were attached to the share".into()),
                    Err(error) => ui.set_status(error.into()),
                },
                Event::Picked {
                    result,
                    shared: false,
                    ..
                } => {
                    let peer = state.picking_for.take();
                    ui.set_busy(false);
                    match (peer, result) {
                        (_, Err(error)) => ui.set_status(error.into()),
                        (Some((peer, folder)), Ok(files)) if !files.0.is_empty() => {
                            state.sending =
                                send_selection(&ui, &queue, &events, peer, files, folder);
                        }
                        _ => ui.set_status("Selection cancelled".into()),
                    }
                }
                Event::PlatformError(message) => ui.set_status(message.into()),
                Event::SharedStorageChanged => configure_storage(&ui, &app, &receiver),
                Event::StorageRestoreError(error) => {
                    ui.set_status(format!("Could not restore previous files: {error}").into());
                }
                Event::Received(name) => {
                    ui.set_status(format!("Received {name}").into());
                }
                Event::Finished(result) => {
                    state.sending = None;
                    ui.set_can_cancel_send(false);
                    ui.set_busy(false);
                    ui.set_status(result.unwrap_or_else(|error| error).into());
                }
                Event::NetworkError(error) => ui.set_status(error.into()),
                Event::UpdateChecked { manual, result } => {
                    ui.set_checking_updates(false);
                    let status = match result {
                        Ok(Some(update)) => {
                            ui.set_update_version(update.version.to_string().into());
                            *available_update.borrow_mut() = Some(update);
                            ""
                        }
                        Ok(None) => {
                            ui.set_update_version("".into());
                            *available_update.borrow_mut() = None;
                            "No newer Android release found."
                        }
                        Err(_) => "Could not check GitHub. Try again later.",
                    };
                    if manual {
                        ui.set_update_status(status.into());
                    }
                }
            }
        }
        if ui.get_storage_ready() && !storage_migration_started {
            storage_migration_started = true;
            let source = private_receipts.clone();
            let destination = receiver.receive_folder();
            let marker = storage_migration_marker.clone();
            let progress = events.clone();
            thread::spawn(move || {
                if let Err(error) = crate::storage::restore(&source, &destination, &marker) {
                    let _ = progress.send(Event::StorageRestoreError(error.to_string()));
                }
            });
        }
        if state.approval.as_ref().is_some_and(|approval| {
            !FOREGROUND.load(Ordering::Relaxed) || approval.expires <= Instant::now()
        }) {
            if let Some(approval) = state.approval.take() {
                let _ = approval.decision.try_send(false);
            }
            ui.set_request("".into());
        }
        if let Some(name) = receiver.take_remote_unpairs().last() {
            ui.set_status(format!("{name} unpaired this device").into());
        }
        let peers = receiver.nearby_peers();
        if peers != state.peers {
            ui.set_devices(ModelRc::new(VecModel::from(
                peers.iter().map(device_row).collect::<Vec<_>>(),
            )));
            state.peers = peers;
        }
        let (sending, receiving) = receiver.transfers.lock().unwrap().snapshot();
        if let Some(gauge) = sending.filter(|_| ui.get_busy()).or(receiving) {
            let (label, percent) = gauge.display();
            ui.set_transfer(label.into());
            ui.set_progress(percent.map_or(-1.0, |value| f32::from(value) / 100.0));
        } else {
            ui.set_transfer("".into());
            ui.set_progress(-1.0);
        }
    });

    let result = ui.run();
    refresh.stop();
    *EVENTS.lock().unwrap() = None;
    let _ = stop.send(());
    let _ = worker.join();
    result?;
    Ok(())
}

fn device_row(peer: &NearbyPeer) -> DeviceRow {
    let detail = match (peer.online, peer.paired) {
        (true, true) => "Paired",
        (true, false) => "Available",
        (false, _) => "Offline",
    };
    DeviceRow {
        id: peer.id.as_str().into(),
        name: peer.name.as_str().into(),
        detail: format!("{} / {detail}", peer.platform_label()).into(),
        online: peer.online,
        paired: peer.paired,
    }
}

fn check_for_updates(ui: &MainWindow, events: &mpsc::Sender<Event>, manual: bool) {
    if ui.get_checking_updates() {
        return;
    }
    ui.set_checking_updates(true);
    ui.set_update_status("".into());
    let events = events.clone();
    thread::spawn(move || {
        let result = ezshare_release_check::check(Platform::Android, VERSION)
            .map_err(|error| error.to_string());
        let _ = events.send(Event::UpdateChecked { manual, result });
    });
}

fn configure_storage(ui: &MainWindow, app: &AndroidApp, receiver: &Receiver) {
    let storage = (|| -> Result<bool, Box<dyn std::error::Error>> {
        let folder = with_activity(app, |env, activity| {
            let path = env
                .call_method(activity, "sharedStoragePath", "()Ljava/lang/String;", &[])?
                .l()?;
            if path.is_null() {
                return Ok(None);
            }
            Ok(Some(PathBuf::from(java_string(env, &JString::from(path))?)))
        })?;
        let Some(folder) = folder else {
            return Ok(false);
        };
        fs::create_dir_all(&folder)?;
        if !ui.get_storage_ready() || receiver.receive_folder() != folder {
            receiver.set_receive_folder(folder)?;
        }
        Ok(true)
    })();
    let enabled = match storage {
        Ok(enabled) => enabled,
        Err(error) => {
            ui.set_status(format!("Shared storage unavailable: {error}").into());
            false
        }
    };
    receiver.set_receiving_enabled(enabled);
    ui.set_storage_ready(enabled);
}

fn submit(
    ui: &MainWindow,
    queue: &jobs::Sender<Job>,
    events: &mpsc::Sender<Event>,
    action: Action,
    status: &str,
    files: Option<StagedFiles>,
) -> Option<CancellationToken> {
    let events = events.clone();
    let cancel = CancellationToken::new();
    let job = Job {
        action,
        cancel: cancel.clone(),
        complete: Box::new(move |result| {
            drop(files);
            let _ = events.send(Event::Finished(result));
        }),
    };
    if queue.try_send(job).is_ok() {
        ui.set_busy(true);
        ui.set_status(status.into());
        Some(cancel)
    } else {
        ui.set_status("Nearby is busy or unavailable".into());
        None
    }
}

fn send_selection(
    ui: &MainWindow,
    queue: &jobs::Sender<Job>,
    events: &mpsc::Sender<Event>,
    peer: NearbyPeer,
    files: StagedFiles,
    folder: bool,
) -> Option<CancellationToken> {
    let action = Action::Send {
        peer,
        files: files.0.clone(),
    };
    let status = if folder {
        "Sending folder"
    } else {
        "Sending files"
    };
    let cancel = submit(ui, queue, events, action, status, Some(files));
    ui.set_can_cancel_send(cancel.is_some());
    cancel
}

fn confirm(name: &str, events: &mpsc::Sender<Event>) -> bool {
    if !FOREGROUND.load(Ordering::Relaxed) {
        return false;
    }
    let (decision, result) = mpsc::sync_channel(1);
    let expires = Instant::now() + PAIRING_LIFETIME;
    events
        .send(Event::Pairing(Approval {
            name: name.to_owned(),
            decision,
            expires,
        }))
        .is_ok()
        && result
            .recv_timeout(expires.saturating_duration_since(Instant::now()))
            .unwrap_or(false)
}

fn show_browser_share(ui: &MainWindow, app: &AndroidApp, files: &StagedFiles) {
    let opened = with_activity(app, |env, activity| {
        let paths =
            env.new_object_array(files.0.len() as i32, "java/lang/String", JObject::null())?;
        for (index, path) in files.0.iter().enumerate() {
            let entry = env.new_string(path.to_string_lossy())?;
            env.set_object_array_element(&paths, index as i32, &entry)?;
            env.delete_local_ref(entry)?;
        }
        env.call_method(
            activity,
            "showBrowserShare",
            "([Ljava/lang/String;)V",
            &[JValue::Object(&paths)],
        )?;
        Ok(())
    });
    if opened.is_err() {
        ui.set_status("Could not open QR sharing".into());
    }
}

fn android_call(app: &AndroidApp, method: &str) -> jni::errors::Result<()> {
    with_activity(app, |env, activity| {
        env.call_method(activity, method, "()V", &[])?;
        Ok(())
    })
}

fn with_activity<T>(
    app: &AndroidApp,
    action: impl FnOnce(&mut JNIEnv<'_>, &JObject<'_>) -> jni::errors::Result<T>,
) -> jni::errors::Result<T> {
    // NativeActivity owns both pointers for the lifetime of AndroidApp.
    let vm = unsafe { JavaVM::from_raw(app.vm_as_ptr().cast()) }?;
    let mut env = vm.attach_current_thread()?;
    let activity = unsafe { JObject::from_raw(app.activity_as_ptr().cast()) };
    let result = env.with_local_frame(8, |env| action(env, &activity));
    if env.exception_check()? {
        env.exception_clear()?
    }
    result
}

fn dispatch(event: Event) {
    if let Some(events) = EVENTS.lock().unwrap().as_ref() {
        let _ = events.send(event);
    }
}

#[unsafe(no_mangle)]
extern "system" fn Java_com_gnomera_ezshare_nativeapp_MainActivity_nativeForeground(
    _: JNIEnv,
    _: JClass,
    foreground: jboolean,
) {
    FOREGROUND.store(foreground != 0, Ordering::Relaxed);
}

#[unsafe(no_mangle)]
extern "system" fn Java_com_gnomera_ezshare_nativeapp_MainActivity_nativeSharedStorageChanged(
    _: JNIEnv,
    _: JClass,
) {
    dispatch(Event::SharedStorageChanged);
}

#[unsafe(no_mangle)]
extern "system" fn Java_com_gnomera_ezshare_nativeapp_MainActivity_nativeInsets(
    _: JNIEnv,
    _: JClass,
    top: i32,
    bottom: i32,
) {
    TOP_INSET.store(top, Ordering::Relaxed);
    BOTTOM_INSET.store(bottom, Ordering::Relaxed);
}

#[unsafe(no_mangle)]
extern "system" fn Java_com_gnomera_ezshare_nativeapp_MainActivity_nativePicked<'a>(
    mut env: JNIEnv<'a>,
    _: JClass<'a>,
    paths: JObjectArray<'a>,
    error: JString<'a>,
    shared: jboolean,
    qr: jboolean,
) {
    if !error.is_null() {
        let message =
            java_string(&mut env, &error).unwrap_or_else(|_| "Could not import files".into());
        dispatch(Event::Picked {
            result: Err(message),
            shared: shared != 0,
            qr: qr != 0,
        });
        return;
    }
    let result = (|| {
        let mut result = StagedFiles(Vec::new());
        for index in 0..env.get_array_length(&paths)? {
            let entry = JString::from(env.get_object_array_element(&paths, index)?);
            let path = java_string(&mut env, &entry)?;
            env.delete_local_ref(entry)?;
            result.0.push(path.into());
        }
        Ok(result)
    })();
    dispatch(Event::Picked {
        result: result.map_err(|_: jni::errors::Error| "Could not import files".into()),
        shared: shared != 0,
        qr: qr != 0,
    });
}

#[unsafe(no_mangle)]
extern "system" fn Java_com_gnomera_ezshare_nativeapp_MainActivity_nativePlatformError<'a>(
    mut env: JNIEnv<'a>,
    _: JClass<'a>,
    message: JString<'a>,
) {
    if let Ok(message) = java_string(&mut env, &message) {
        dispatch(Event::PlatformError(message));
    }
}

fn java_string(env: &mut JNIEnv, value: &JString) -> jni::errors::Result<String> {
    Ok(env.get_string(value)?.into())
}
