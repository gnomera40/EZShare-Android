use std::{
    cell::{Cell, RefCell},
    ffi::c_void,
    io, mem,
    os::windows::ffi::{OsStrExt, OsStringExt},
    path::PathBuf,
    ptr::{null, null_mut},
    sync::{Arc, Mutex, OnceLock},
    time::{Duration, Instant},
};

use ezshare_release_check::{Platform, Update};
use windows_sys::Win32::{
    Foundation::{
        CloseHandle, ERROR_ALREADY_EXISTS, GetLastError, HANDLE, HWND, LPARAM, LRESULT, POINT,
        WPARAM,
    },
    Graphics::Gdi::{DEFAULT_GUI_FONT, GetStockObject, HDC, InvalidateRect},
    System::{
        Com::CoTaskMemFree,
        LibraryLoader::GetModuleHandleW,
        Ole::{OleInitialize, OleUninitialize},
        SystemServices::{SS_CENTERIMAGE, SS_ENDELLIPSIS, SS_OWNERDRAW},
        Threading::CreateMutexW,
    },
    UI::{
        Controls::{
            DRAWITEMSTRUCT,
            Dialogs::{
                CommDlgExtendedError, GetOpenFileNameW, OFN_ALLOWMULTISELECT, OFN_EXPLORER,
                OFN_FILEMUSTEXIST, OFN_NOCHANGEDIR, OFN_PATHMUSTEXIST, OPENFILENAMEW,
            },
            EM_SETLIMITTEXT, ODT_BUTTON, TASKDIALOG_BUTTON, TASKDIALOGCONFIG,
            TDF_ALLOW_DIALOG_CANCELLATION, TDF_CALLBACK_TIMER, TDM_CLICK_BUTTON, TDN_CREATED,
            TDN_TIMER, TaskDialogIndirect,
        },
        Input::KeyboardAndMouse::EnableWindow,
        Shell::{
            BFFM_INITIALIZED, BFFM_SETSELECTIONW, BIF_EDITBOX, BIF_NEWDIALOGSTYLE,
            BIF_RETURNONLYFSDIRS, BROWSEINFOW, NIF_ICON, NIF_INFO, NIF_MESSAGE, NIF_TIP, NIIF_INFO,
            NIM_ADD, NIM_DELETE, NIM_MODIFY, NIM_SETVERSION, NIN_BALLOONHIDE, NIN_BALLOONTIMEOUT,
            NIN_BALLOONUSERCLICK, NIN_SELECT, NOTIFYICON_VERSION, NOTIFYICONDATAW,
            SHBrowseForFolderW, SHGetPathFromIDListEx, Shell_NotifyIconW,
        },
        WindowsAndMessaging::*,
    },
};

use crate::{
    explorer,
    progress::ProgressDisplay,
    receiver::{NearbyPeer, Receipt, Receiver},
    send_to,
    sender::{Action, CancellationToken, Job},
    theme::Theme,
    tray_badge::TrayBadge,
};

const TRAY_EVENT: u32 = WM_APP + 1;
// shellapi.h defines this as NIN_SELECT | NINF_KEY.
const NIN_KEYSELECT: u32 = NIN_SELECT | 1;
const FILE_RECEIVED: u32 = WM_APP + 2;
const SHOW_WINDOW: u32 = WM_APP + 3;
const JOB_FINISHED: u32 = WM_APP + 4;
const INCOMING_STARTED: u32 = WM_APP + 5;
const UPDATE_CHECKED: u32 = WM_APP + 6;
const RECEIPT_TIMER: usize = 3;
const WINDOW_CLASS: &str = "EZShareRustTrayWindow";
const APP_ICON: *const u16 = std::ptr::without_provenance(1);
const OPEN_INBOX: u32 = 2;
const FORGET: u32 = 3;
const QUIT: u32 = 4;
const PICK_FOLDER: u32 = 5;
const SETTINGS: u32 = 6;
const HIDE: u32 = 7;
const FOLDER_PATH: u32 = 8;
const PAIR_STATUS: u32 = 9;
const PEERS: u32 = 10;
const PAIR_PEER: u32 = 12;
const SEND_FILES: u32 = 13;
const SEND_STATUS: u32 = 14;
const SCAN: u32 = 15;
const DISCOVERY_STATUS: u32 = 16;
const USERNAME: u32 = 17;
const SAVE_NAME: u32 = 18;
const SEND_LABEL: u32 = 19;
const SEND_PROGRESS: u32 = 20;
const RECEIVE_LABEL: u32 = 21;
const RECEIVE_PROGRESS: u32 = 22;
const SEND_FOLDER: u32 = 23;
const CHECK_UPDATES: u32 = 24;
const UNPAIR_DEVICE: u32 = 25;
const CANCEL_SEND: u32 = 26;
const DEVICE_ONLINE: usize = 1;
const DEVICE_PAIRED: usize = 2;
const SEND_TO_TIMER: usize = 4;
const RECEIVING_ICON_TIMER: usize = 6;
const VERSION: &str = env!("CARGO_PKG_VERSION");

pub struct Instance(HANDLE);

impl Instance {
    pub fn claim(show_existing: bool) -> io::Result<Option<Self>> {
        // Keep the named mutex alive for the entire tray process.
        unsafe {
            let handle = CreateMutexW(null(), 0, wide(r"Local\EZShareRustTray").as_ptr());
            if handle.is_null() {
                return Err(io::Error::last_os_error());
            }
            let exists = GetLastError() == ERROR_ALREADY_EXISTS;
            let instance = Self(handle);
            if exists && show_existing {
                let hwnd = FindWindowW(wide(WINDOW_CLASS).as_ptr(), null());
                if !hwnd.is_null() {
                    PostMessageW(hwnd, SHOW_WINDOW, 0, 0);
                }
            }
            Ok(if exists { None } else { Some(instance) })
        }
    }
}

impl Drop for Instance {
    fn drop(&mut self) {
        unsafe { CloseHandle(self.0) };
    }
}

struct Tray {
    receiver: Arc<Receiver>,
    received: Arc<Mutex<Vec<Receipt>>>,
    notifications: RefCell<ReceiptNotifications>,
    taskbar_created: u32,
    peers: RefCell<Vec<NearbyPeer>>,
    jobs: tokio::sync::mpsc::Sender<Job>,
    busy: Cell<bool>,
    sending: RefCell<Option<CancellationToken>>,
    hide_after_send: Cell<bool>,
    app_icon: HICON,
    receiving_icon: Option<TrayBadge>,
    receiving_badge_visible: Cell<bool>,
    scan_until: Cell<Option<Instant>>,
    outcome: Arc<Mutex<Option<Result<String, String>>>>,
    theme: Theme,
    progress: RefCell<[Option<ProgressDisplay>; 2]>,
    animation_start: Instant,
    send_to_devices: RefCell<Option<Vec<(String, String)>>>,
    updates: UpdateCheck,
}

#[derive(Default)]
struct UpdateCheck {
    checking: Cell<bool>,
    result: Arc<Mutex<Option<(bool, Result<Option<Update>, String>)>>>,
}

#[derive(Default)]
struct ReceiptNotifications {
    current: Vec<Receipt>,
    waiting: Vec<Receipt>,
    active: bool,
}

pub fn run(
    receiver: Arc<Receiver>,
    received: Arc<Mutex<Vec<Receipt>>>,
    jobs: tokio::sync::mpsc::Sender<Job>,
    ready: &OnceLock<usize>,
    request: Option<send_to::Request>,
) -> io::Result<()> {
    let _com = Sta::initialize()?;
    let theme = Theme::new()?;
    let class = wide(WINDOW_CLASS);
    // All window and tray API calls stay on the thread that owns the message loop.
    unsafe {
        let module = GetModuleHandleW(null());
        let app_icon = LoadIconW(module, APP_ICON);
        let window_class = WNDCLASSW {
            lpfnWndProc: Some(window_proc),
            hInstance: module,
            lpszClassName: class.as_ptr(),
            hIcon: app_icon,
            hCursor: LoadCursorW(null_mut(), IDC_ARROW),
            ..mem::zeroed()
        };
        if RegisterClassW(&window_class) == 0 {
            return Err(io::Error::last_os_error());
        }
        let hwnd = CreateWindowExW(
            0,
            class.as_ptr(),
            wide("EZShare").as_ptr(),
            WS_CAPTION | WS_SYSMENU | WS_MINIMIZEBOX,
            CW_USEDEFAULT,
            CW_USEDEFAULT,
            470,
            455,
            null_mut(),
            null_mut(),
            module,
            null::<c_void>(),
        );
        if hwnd.is_null() {
            return Err(io::Error::last_os_error());
        }
        let context = Box::new(Tray {
            receiver,
            received,
            notifications: RefCell::new(ReceiptNotifications::default()),
            taskbar_created: RegisterWindowMessageW(wide("TaskbarCreated").as_ptr()),
            peers: RefCell::new(Vec::new()),
            jobs,
            busy: Cell::new(false),
            sending: RefCell::new(None),
            hide_after_send: Cell::new(false),
            app_icon,
            receiving_icon: TrayBadge::new(app_icon),
            receiving_badge_visible: Cell::new(false),
            scan_until: Cell::new(None),
            outcome: Arc::new(Mutex::new(None)),
            theme,
            progress: RefCell::new([None, None]),
            animation_start: Instant::now(),
            send_to_devices: RefCell::new(None),
            updates: UpdateCheck::default(),
        });
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, (&*context as *const Tray) as isize);
        if let Err(err) = create_controls(hwnd, module) {
            DestroyWindow(hwnd);
            return Err(err);
        }
        Theme::window(hwnd);
        SetDlgItemTextW(
            hwnd,
            USERNAME as i32,
            wide(&context.receiver.name()).as_ptr(),
        );
        if !add_icon(hwnd, &context) {
            DestroyWindow(hwnd);
            return Err(io::Error::other(
                "Could not add EZShare to the Windows notification area",
            ));
        }
        let _ = ready.set(hwnd as usize);
        sync_send_to(hwnd, &context);
        SetTimer(hwnd, SEND_TO_TIMER, 3000, None);
        let window = hwnd as usize;
        context
            .receiver
            .transfers
            .lock()
            .unwrap()
            .on_receiving(move || {
                PostMessageW(window as HWND, INCOMING_STARTED, 0, 0);
            });
        if receiving_badge_active(&context) {
            SetTimer(hwnd, RECEIVING_ICON_TIMER, 150, None);
        }
        if let Some(request) = request {
            if let Err(error) = send_to::submission_result(submit_explorer(hwnd, &context, request))
            {
                DestroyWindow(hwnd);
                return Err(error);
            }
        }
        check_for_updates(hwnd, &context.updates, false);
        let mut message: MSG = mem::zeroed();
        loop {
            let result = GetMessageW(&mut message, null_mut(), 0, 0);
            if result <= 0 {
                if result < 0 {
                    let err = io::Error::last_os_error();
                    DestroyWindow(hwnd);
                    return Err(err);
                }
                return Ok(());
            }
            if IsDialogMessageW(hwnd, &message) == 0 {
                TranslateMessage(&message);
                DispatchMessageW(&message);
            }
        }
    }
}

pub fn notify(hwnd: usize) {
    unsafe { PostMessageW(hwnd as HWND, FILE_RECEIVED, 0, 0) };
}

pub fn error(message: &str) {
    dialog(null_mut(), message, MB_OK | MB_ICONERROR);
}

pub fn send_from_explorer(request: send_to::Request) -> io::Result<()> {
    let class = wide(WINDOW_CLASS);
    let deadline = Instant::now() + Duration::from_secs(2);
    loop {
        let hwnd = unsafe { FindWindowW(class.as_ptr(), null()) };
        if !hwnd.is_null() {
            return send_to::forward(hwnd, request);
        }
        if Instant::now() >= deadline {
            return Err(io::Error::other("Could not reach the running EZShare app."));
        }
        std::thread::sleep(Duration::from_millis(25));
    }
}

unsafe fn submit_explorer(hwnd: HWND, state: &Tray, request: send_to::Request) -> usize {
    let Some(peer) = state
        .receiver
        .nearby_peers()
        .into_iter()
        .find(|peer| peer.paired && peer.id == request.peer)
    else {
        return 2;
    };
    if state.busy.get() {
        return 3;
    }
    let action = Action::Send {
        peer,
        files: request.paths,
    };
    usize::from(unsafe { submit(hwnd, state, action, "Sending files") })
}

unsafe extern "system" fn window_proc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    unsafe {
        let state = GetWindowLongPtrW(hwnd, GWLP_USERDATA) as *const Tray;
        if let Some(state) = state.as_ref() {
            if msg == state.taskbar_created {
                add_icon(hwnd, state);
                return 0;
            }
            match msg {
                WM_COPYDATA => {
                    let Some(request) = send_to::read(lparam as *const _) else {
                        return 0;
                    };
                    return submit_explorer(hwnd, state, request) as isize;
                }
                WM_ERASEBKGND => {
                    state.theme.erase(hwnd, wparam as HDC);
                    return 1;
                }
                WM_CTLCOLORSTATIC | WM_CTLCOLOREDIT | WM_CTLCOLORLISTBOX => {
                    let panel = msg != WM_CTLCOLORSTATIC
                        || GetDlgCtrlID(lparam as HWND) == FOLDER_PATH as i32;
                    return state.theme.control(wparam as HDC, panel) as isize;
                }
                WM_DRAWITEM => {
                    if let Some(item) = (lparam as *const DRAWITEMSTRUCT).as_ref() {
                        if item.CtlID == PEERS {
                            state.theme.device_row(
                                item,
                                item.itemData & DEVICE_ONLINE != 0,
                                item.itemData & DEVICE_PAIRED != 0,
                            );
                            return 1;
                        }
                        if matches!(item.CtlID, SEND_PROGRESS | RECEIVE_PROGRESS) {
                            let index = usize::from(item.CtlID == RECEIVE_PROGRESS);
                            let progress = state.progress.borrow();
                            let percent = progress[index]
                                .as_ref()
                                .map_or(Some(0), |(_, percent)| *percent);
                            state.theme.progress(
                                item,
                                percent,
                                state.animation_start.elapsed().as_millis() / 12,
                            );
                            return 1;
                        }
                        if item.CtlType == ODT_BUTTON {
                            state.theme.button(
                                item,
                                matches!(item.CtlID, SEND_FILES | PAIR_PEER | SAVE_NAME),
                            );
                            return 1;
                        }
                    }
                }
                TRAY_EVENT if lparam as u32 == NIN_BALLOONUSERCLICK => {
                    let receipts = std::mem::take(&mut state.notifications.borrow_mut().current);
                    if !receipts.is_empty()
                        && !explorer::reveal(hwnd, receipts.iter().map(|receipt| &receipt.path))
                    {
                        dialog(
                            hwnd,
                            "Could not open the received files folder.",
                            MB_OK | MB_ICONERROR,
                        );
                    }
                    finish_receipt_notification(hwnd, state);
                    return 0;
                }
                TRAY_EVENT if matches!(lparam as u32, NIN_BALLOONHIDE | NIN_BALLOONTIMEOUT) => {
                    finish_receipt_notification(hwnd, state);
                    return 0;
                }
                TRAY_EVENT if lparam as u32 == WM_RBUTTONUP => {
                    menu(hwnd, state);
                    return 0;
                }
                SHOW_WINDOW | TRAY_EVENT
                    if msg == SHOW_WINDOW
                        || matches!(lparam as u32, WM_LBUTTONUP | NIN_KEYSELECT) =>
                {
                    state.hide_after_send.set(false);
                    show_window(hwnd, state);
                    return 0;
                }
                WM_COMMAND if lparam != 0 => {
                    let command = (wparam & 0xffff) as u32;
                    if command == PEERS {
                        update_buttons(hwnd, state);
                    } else if wparam >> 16 == 0 {
                        action(hwnd, state, command);
                    }
                    return 0;
                }
                WM_TIMER => {
                    if wparam == RECEIPT_TIMER {
                        finish_receipt_notification(hwnd, state);
                    } else if wparam == SEND_TO_TIMER {
                        sync_send_to(hwnd, state);
                        if let Some(name) = state.receiver.take_remote_unpairs().last() {
                            set_status(hwnd, &format!("{name} unpaired this device."));
                            refresh(hwnd, state);
                            refresh_nearby(hwnd, state);
                        }
                    } else if wparam == RECEIVING_ICON_TIMER {
                        if !refresh_receiving_icon(hwnd, state) {
                            KillTimer(hwnd, RECEIVING_ICON_TIMER);
                        }
                    } else if wparam == 2 {
                        refresh_progress(hwnd, state);
                    } else {
                        refresh_nearby(hwnd, state);
                    }
                    return 0;
                }
                INCOMING_STARTED => {
                    refresh_receiving_icon(hwnd, state);
                    SetTimer(hwnd, RECEIVING_ICON_TIMER, 150, None);
                    return 0;
                }
                UPDATE_CHECKED => {
                    show_update_result(hwnd, &state.updates);
                    return 0;
                }
                JOB_FINISHED => {
                    state.sending.borrow_mut().take();
                    let result = state.outcome.lock().unwrap().take();
                    if let Some(result) = result {
                        match result {
                            Ok(message) => {
                                set_status(hwnd, &message);
                            }
                            Err(message) => {
                                set_status(hwnd, &message);
                                if IsWindowVisible(hwnd) != 0 {
                                    dialog(hwnd, &message, MB_OK | MB_ICONERROR);
                                }
                            }
                        }
                    }
                    state.busy.set(false);
                    refresh(hwnd, state);
                    refresh_nearby(hwnd, state);
                    refresh_progress(hwnd, state);
                    if state.hide_after_send.replace(false) {
                        hide_window(hwnd);
                    }
                    return 0;
                }
                WM_CLOSE => {
                    hide_window(hwnd);
                    return 0;
                }
                FILE_RECEIVED => {
                    let files = std::mem::take(&mut *state.received.lock().unwrap());
                    state.notifications.borrow_mut().waiting.extend(files);
                    show_receipt_notification(hwnd, state);
                    return 0;
                }
                WM_DESTROY => {
                    Shell_NotifyIconW(NIM_DELETE, &icon_data(hwnd));
                    PostQuitMessage(0);
                    return 0;
                }
                _ => {}
            }
        }
        DefWindowProcW(hwnd, msg, wparam, lparam)
    }
}

fn show_receipt_notification(hwnd: HWND, state: &Tray) {
    let mut queue = state.notifications.borrow_mut();
    if queue.active || queue.waiting.is_empty() {
        return;
    }
    let title = if queue.waiting.len() == 1 {
        "File received".to_owned()
    } else {
        format!("{} files received", queue.waiting.len())
    };
    let body = if queue.waiting.len() == 1 {
        queue.waiting[0].label.clone()
    } else {
        format!(
            "{} and {} more",
            queue.waiting[0].label,
            queue.waiting.len() - 1
        )
    };
    let mut icon = icon_data(hwnd);
    icon.uFlags = NIF_INFO;
    icon.dwInfoFlags = NIIF_INFO;
    copy_text(&mut icon.szInfoTitle, &title);
    copy_text(&mut icon.szInfo, &body);
    queue.current = std::mem::take(&mut queue.waiting);
    queue.active = true;
    drop(queue);
    unsafe {
        if Shell_NotifyIconW(NIM_MODIFY, &icon) != 0 {
            // Allow the next receipt through if Windows omits the dismissal callback.
            SetTimer(hwnd, RECEIPT_TIMER, 45_000, None);
        } else {
            state.notifications.borrow_mut().active = false;
        }
    }
}

fn finish_receipt_notification(hwnd: HWND, state: &Tray) {
    unsafe {
        KillTimer(hwnd, RECEIPT_TIMER);
    }
    state.notifications.borrow_mut().active = false;
    show_receipt_notification(hwnd, state);
}

unsafe fn menu(hwnd: HWND, state: &Tray) {
    unsafe {
        let popup = CreatePopupMenu();
        if popup.is_null() {
            return;
        }
        let paired = state.receiver.paired_count();
        let status = format!("Waiting for files · {paired} paired");
        AppendMenuW(popup, MF_STRING | MF_GRAYED, 0, wide(&status).as_ptr());
        AppendMenuW(popup, MF_SEPARATOR, 0, null());
        AppendMenuW(
            popup,
            MF_STRING,
            SETTINGS as usize,
            wide("Open EZShare").as_ptr(),
        );
        AppendMenuW(
            popup,
            MF_STRING,
            PICK_FOLDER as usize,
            wide("Choose receive folder…").as_ptr(),
        );
        AppendMenuW(
            popup,
            MF_STRING,
            OPEN_INBOX as usize,
            wide("Open received files").as_ptr(),
        );
        let forget_flags = if paired == 0 {
            MF_STRING | MF_GRAYED
        } else {
            MF_STRING
        };
        AppendMenuW(
            popup,
            forget_flags,
            FORGET as usize,
            wide("Unpair all devices").as_ptr(),
        );
        let (label, flags) = if state.updates.checking.get() {
            ("Checking for updates", MF_STRING | MF_GRAYED)
        } else {
            ("Check for updates", MF_STRING)
        };
        AppendMenuW(popup, flags, CHECK_UPDATES as usize, wide(label).as_ptr());
        AppendMenuW(popup, MF_SEPARATOR, 0, null());
        AppendMenuW(
            popup,
            MF_STRING,
            QUIT as usize,
            wide("Quit EZShare").as_ptr(),
        );
        let mut point: POINT = mem::zeroed();
        GetCursorPos(&mut point);
        SetForegroundWindow(hwnd);
        let selection = TrackPopupMenu(
            popup,
            TPM_RETURNCMD | TPM_RIGHTBUTTON,
            point.x,
            point.y,
            0,
            hwnd,
            null(),
        ) as u32;
        DestroyMenu(popup);
        PostMessageW(hwnd, WM_NULL, 0, 0);
        action(hwnd, state, selection);
    }
}

unsafe fn action(hwnd: HWND, state: &Tray, selection: u32) {
    unsafe {
        match selection {
            CHECK_UPDATES => check_for_updates(hwnd, &state.updates, true),
            SETTINGS => {
                state.hide_after_send.set(false);
                show_window(hwnd, state);
            }
            SAVE_NAME => {
                let mut name = [0u16; 97];
                let count =
                    GetDlgItemTextW(hwnd, USERNAME as i32, name.as_mut_ptr(), name.len() as i32);
                match state
                    .receiver
                    .set_name(&String::from_utf16_lossy(&name[..count as usize]))
                {
                    Ok(()) => {
                        SetDlgItemTextW(
                            hwnd,
                            USERNAME as i32,
                            wide(&state.receiver.name()).as_ptr(),
                        );
                        set_status(hwnd, "Device name saved.");
                    }
                    Err(err) => {
                        dialog(hwnd, &err.to_string(), MB_OK | MB_ICONERROR);
                    }
                }
            }
            SCAN => start_scan(hwnd, state),
            PAIR_PEER => {
                if let Some(peer) = selected_peer(hwnd, state).filter(|peer| peer.online) {
                    let status = format!("Waiting for {} to accept", peer.name);
                    submit(hwnd, state, Action::Pair { peer }, &status);
                }
            }
            SEND_FILES => {
                if let Some(peer) = selected_peer(hwnd, state).filter(|peer| peer.paired) {
                    match choose_files(hwnd) {
                        Ok(files) if !files.is_empty() => {
                            submit(hwnd, state, Action::Send { peer, files }, "Sending files…");
                        }
                        Ok(_) => {}
                        Err(err) => {
                            dialog(hwnd, &err, MB_OK | MB_ICONERROR);
                        }
                    }
                }
            }
            SEND_FOLDER => {
                if let Some(peer) = selected_peer(hwnd, state).filter(|peer| peer.paired)
                    && let Some(folder) = choose_folder(hwnd, &state.receiver.receive_folder())
                {
                    submit(
                        hwnd,
                        state,
                        Action::Send {
                            peer,
                            files: vec![folder],
                        },
                        "Sending folder…",
                    );
                }
            }
            CANCEL_SEND => {
                if let Some(cancel) = state.sending.borrow_mut().take() {
                    cancel.cancel();
                }
                set_status(hwnd, "Cancelling send…");
                update_buttons(hwnd, state);
            }
            HIDE => {
                hide_window(hwnd);
            }
            PICK_FOLDER => {
                if let Some(folder) = choose_folder(hwnd, &state.receiver.receive_folder()) {
                    if let Err(err) = state.receiver.set_receive_folder(folder) {
                        dialog(
                            hwnd,
                            &format!("Could not save files to that folder.\n\n{err}"),
                            MB_OK | MB_ICONERROR,
                        );
                    }
                    refresh(hwnd, state);
                }
            }
            OPEN_INBOX => {
                if !explorer::open_folder(hwnd, &state.receiver.receive_folder()) {
                    dialog(
                        hwnd,
                        "Could not open the received files folder.",
                        MB_OK | MB_ICONERROR,
                    );
                }
            }
            UNPAIR_DEVICE => {
                if let Some(peer) = selected_peer(hwnd, state).filter(|peer| peer.paired) {
                    match state.receiver.unpair(&peer.id) {
                        Ok(()) => {
                            set_status(hwnd, &format!("Unpaired from {}.", peer.name));
                            refresh(hwnd, state);
                            refresh_nearby(hwnd, state);
                            sync_send_to(hwnd, state);
                        }
                        Err(error) => {
                            dialog(hwnd, &error.to_string(), MB_OK | MB_ICONERROR);
                        }
                    }
                }
            }
            FORGET => {
                if dialog(
                    hwnd,
                    "Unpair all devices? Pair them again before sending more files.",
                    MB_YESNO | MB_ICONQUESTION | MB_DEFBUTTON2,
                ) == IDYES
                    && let Err(err) = state.receiver.forget_all()
                {
                    dialog(
                        hwnd,
                        &format!("Could not forget devices: {err}"),
                        MB_OK | MB_ICONERROR,
                    );
                }
                refresh(hwnd, state);
                refresh_nearby(hwnd, state);
                sync_send_to(hwnd, state);
            }
            QUIT => {
                DestroyWindow(hwnd);
            }
            _ => {}
        }
    }
}

pub fn approve_pairing(name: &str) -> bool {
    use crate::receiver::PAIRING_LIFETIME;

    unsafe extern "system" fn callback(
        hwnd: HWND,
        event: u32,
        elapsed: WPARAM,
        _: LPARAM,
        _: isize,
    ) -> i32 {
        unsafe {
            if event == TDN_CREATED as u32 {
                SetForegroundWindow(hwnd);
            } else if event == TDN_TIMER as u32 && elapsed >= PAIRING_LIFETIME.as_millis() as usize
            {
                SendMessageW(hwnd, TDM_CLICK_BUTTON as u32, IDCANCEL as usize, 0);
            }
        }
        0
    }

    let title = wide("EZShare");
    let heading = wide("Incoming pairing request");
    let message = wide(&format!("Allow {name} to pair with this PC?"));
    let accept = wide("Accept");
    let decline = wide("Decline");
    let buttons = [
        TASKDIALOG_BUTTON {
            nButtonID: IDYES,
            pszButtonText: accept.as_ptr(),
        },
        TASKDIALOG_BUTTON {
            nButtonID: IDCANCEL,
            pszButtonText: decline.as_ptr(),
        },
    ];
    let config = TASKDIALOGCONFIG {
        cbSize: mem::size_of::<TASKDIALOGCONFIG>() as u32,
        dwFlags: TDF_ALLOW_DIALOG_CANCELLATION | TDF_CALLBACK_TIMER,
        pszWindowTitle: title.as_ptr(),
        pszMainInstruction: heading.as_ptr(),
        pszContent: message.as_ptr(),
        cButtons: buttons.len() as u32,
        pButtons: buttons.as_ptr(),
        nDefaultButton: IDCANCEL,
        pfCallback: Some(callback),
        ..Default::default()
    };
    let mut selected = IDCANCEL;
    let result = unsafe { TaskDialogIndirect(&config, &mut selected, null_mut(), null_mut()) };
    result >= 0 && selected == IDYES
}

fn check_for_updates(hwnd: HWND, updates: &UpdateCheck, manual: bool) {
    if updates.checking.replace(true) {
        return;
    }
    let window = hwnd as usize;
    let result = updates.result.clone();
    std::thread::spawn(move || {
        let outcome = ezshare_release_check::check(Platform::Windows, VERSION)
            .map_err(|error| error.to_string());
        *result.lock().unwrap() = Some((manual, outcome));
        unsafe { PostMessageW(window as HWND, UPDATE_CHECKED, 0, 0) };
    });
}

fn show_update_result(hwnd: HWND, updates: &UpdateCheck) {
    updates.checking.set(false);
    let Some((manual, result)) = updates.result.lock().unwrap().take() else {
        return;
    };
    match result {
        Ok(Some(update)) => {
            let message = format!(
                "EZShare {} is available. You have {}.\n\nOpen the GitHub release page?",
                update.version, VERSION
            );
            if dialog(
                hwnd,
                &message,
                MB_YESNO | MB_ICONINFORMATION | MB_DEFBUTTON2,
            ) == IDYES
                && !explorer::open_url(hwnd, &update.url)
            {
                dialog(
                    hwnd,
                    "Could not open the GitHub release.",
                    MB_OK | MB_ICONERROR,
                );
            }
        }
        Ok(None) if manual => {
            dialog(
                hwnd,
                &format!("EZShare {VERSION}\n\nNo newer Windows release found."),
                MB_OK | MB_ICONINFORMATION,
            );
        }
        Err(_) if manual => {
            dialog(
                hwnd,
                &format!("EZShare {VERSION}\n\nCould not check GitHub. Try again later."),
                MB_OK | MB_ICONERROR,
            );
        }
        _ => {}
    }
}

fn dialog(hwnd: HWND, text: &str, flags: u32) -> i32 {
    unsafe {
        MessageBoxW(
            hwnd,
            wide(text).as_ptr(),
            wide("EZShare").as_ptr(),
            flags | MB_SETFOREGROUND,
        )
    }
}

unsafe fn create_controls(hwnd: HWND, module: HANDLE) -> io::Result<()> {
    let edit = WS_TABSTOP | ES_AUTOHSCROLL as u32;
    let button = WS_TABSTOP | BS_OWNERDRAW as u32;
    let label = SS_ENDELLIPSIS | SS_CENTERIMAGE;
    let bar = SS_OWNERDRAW;
    let controls = [
        ("STATIC", "Device name", 0, label, 14, 10, 76, 26),
        ("EDIT", "", USERNAME, edit, 98, 11, 255, 24),
        ("BUTTON", "Save name", SAVE_NAME, button, 361, 10, 83, 26),
        ("STATIC", "Save files to", 0, label, 14, 39, 430, 18),
        (
            "EDIT",
            "",
            FOLDER_PATH,
            edit | ES_READONLY as u32,
            14,
            60,
            263,
            24,
        ),
        (
            "BUTTON",
            "Choose folder",
            PICK_FOLDER,
            button,
            285,
            59,
            89,
            26,
        ),
        ("BUTTON", "Open", OPEN_INBOX, button, 381, 59, 63, 26),
        ("STATIC", "Nearby devices", 0, label, 14, 89, 327, 25),
        ("BUTTON", "Refresh", SCAN, button, 361, 89, 83, 25),
        (
            "LISTBOX",
            "",
            PEERS,
            WS_TABSTOP
                | WS_VSCROLL
                | LBS_NOTIFY as u32
                | LBS_NOINTEGRALHEIGHT as u32
                | LBS_OWNERDRAWFIXED as u32
                | LBS_HASSTRINGS as u32,
            14,
            118,
            430,
            82,
        ),
        ("STATIC", "", DISCOVERY_STATUS, label, 14, 204, 430, 19),
        ("BUTTON", "Send files", SEND_FILES, button, 14, 228, 93, 29),
        ("BUTTON", "Unpair", UNPAIR_DEVICE, button, 116, 228, 93, 29),
        (
            "BUTTON",
            "Cancel send",
            CANCEL_SEND,
            button,
            218,
            228,
            118,
            29,
        ),
        ("BUTTON", "Pair device", PAIR_PEER, button, 345, 228, 99, 29),
        (
            "STATIC",
            "Sending: Ready",
            SEND_LABEL,
            label,
            14,
            268,
            430,
            18,
        ),
        ("STATIC", "", SEND_PROGRESS, bar, 14, 287, 430, 5),
        (
            "STATIC",
            "Receiving: Ready",
            RECEIVE_LABEL,
            label,
            14,
            300,
            430,
            18,
        ),
        ("STATIC", "", RECEIVE_PROGRESS, bar, 14, 319, 430, 5),
        (
            "STATIC",
            "Select a nearby device to pair or send files.",
            SEND_STATUS,
            label,
            14,
            336,
            430,
            20,
        ),
        ("STATIC", "", PAIR_STATUS, label, 14, 368, 185, 28),
        (
            "BUTTON",
            "Send folder",
            SEND_FOLDER,
            button,
            204,
            368,
            117,
            28,
        ),
        ("BUTTON", "Hide to tray", HIDE, button, 329, 368, 115, 28),
    ];
    unsafe {
        let font = GetStockObject(DEFAULT_GUI_FONT);
        for (class, text, id, style, x, y, width, height) in controls {
            let control = CreateWindowExW(
                0,
                wide(class).as_ptr(),
                wide(text).as_ptr(),
                WS_CHILD | WS_VISIBLE | style,
                x,
                y,
                width,
                height,
                hwnd,
                id as usize as HMENU,
                module,
                null(),
            );
            if control.is_null() {
                return Err(io::Error::last_os_error());
            }
            SendMessageW(control, WM_SETFONT, font as usize, 1);
            if id == PEERS {
                let row_height = (GetDialogBaseUnits() >> 16) + 2;
                SendMessageW(control, LB_SETITEMHEIGHT, 0, row_height as isize);
            }
            if id == USERNAME {
                SendMessageW(control, EM_SETLIMITTEXT, 96, 0);
            }
        }
    }
    Ok(())
}

unsafe fn refresh(hwnd: HWND, state: &Tray) {
    unsafe {
        let path: Vec<u16> = state
            .receiver
            .receive_folder()
            .as_os_str()
            .encode_wide()
            .chain([0])
            .collect();
        SetDlgItemTextW(hwnd, FOLDER_PATH as i32, path.as_ptr());
        let paired = state.receiver.paired_count();
        let label = if paired == 1 {
            "1 paired device".to_owned()
        } else {
            format!("{paired} paired devices")
        };
        SetDlgItemTextW(hwnd, PAIR_STATUS as i32, wide(&label).as_ptr());
    }
}

unsafe fn sync_send_to(hwnd: HWND, state: &Tray) {
    let mut devices: Vec<_> = state
        .receiver
        .nearby_peers()
        .into_iter()
        .filter(|peer| peer.paired)
        .map(|peer| (peer.id, peer.name))
        .collect();
    devices.sort_unstable();
    let mut previous = state.send_to_devices.borrow_mut();
    if previous.as_ref() != Some(&devices) {
        match explorer::sync_send_to(&devices) {
            Ok(()) => *previous = Some(devices),
            Err(err) => {
                if unsafe { IsWindowVisible(hwnd) } != 0 {
                    unsafe {
                        set_status(hwnd, &format!("Could not update Explorer Send to: {err}"))
                    };
                }
            }
        }
    }
}

unsafe fn selected_peer(hwnd: HWND, state: &Tray) -> Option<NearbyPeer> {
    let index = unsafe { SendDlgItemMessageW(hwnd, PEERS as i32, LB_GETCURSEL, 0, 0) };
    state.peers.borrow().get(index as usize).cloned()
}

unsafe fn set_status(hwnd: HWND, text: &str) {
    unsafe {
        SetDlgItemTextW(hwnd, SEND_STATUS as i32, wide(text).as_ptr());
    }
}

unsafe fn update_buttons(hwnd: HWND, state: &Tray) {
    unsafe {
        let peer = selected_peer(hwnd, state);
        let available = !state.busy.get();
        let cancel = GetDlgItem(hwnd, CANCEL_SEND as i32);
        let can_cancel = state.sending.borrow().is_some();
        EnableWindow(cancel, can_cancel as i32);
        ShowWindow(cancel, if can_cancel { SW_SHOW } else { SW_HIDE });
        for button in [SEND_FILES, SEND_FOLDER, UNPAIR_DEVICE] {
            EnableWindow(
                GetDlgItem(hwnd, button as i32),
                (available && peer.as_ref().is_some_and(|p| p.paired)) as i32,
            );
        }
        EnableWindow(
            GetDlgItem(hwnd, PAIR_PEER as i32),
            (available && peer.is_some_and(|p| p.online)) as i32,
        );
    }
}

unsafe fn refresh_nearby(hwnd: HWND, state: &Tray) {
    unsafe {
        let list = GetDlgItem(hwnd, PEERS as i32);
        let peers = state.receiver.nearby_peers();
        let count = peers.iter().filter(|peer| peer.online).count();
        let total = peers.len();
        if peers != *state.peers.borrow() {
            let selected = selected_peer(hwnd, state);
            let index = selected
                .as_ref()
                .and_then(|peer| peers.iter().position(|p| p.id == peer.id))
                .or_else(|| (peers.len() == 1).then_some(0));
            SendMessageW(list, LB_RESETCONTENT, 0, 0);
            for peer in &peers {
                let name = format!(
                    "{}  ·  {}  ·  {}  ·  {}",
                    peer.name,
                    peer.platform_label(),
                    if peer.paired { "Paired" } else { "Unpaired" },
                    if peer.online { "Online" } else { "Offline" },
                );
                let row = SendMessageW(list, LB_ADDSTRING, 0, wide(&name).as_ptr() as isize);
                if row >= 0 {
                    let presence = usize::from(peer.online) * DEVICE_ONLINE
                        | usize::from(peer.paired) * DEVICE_PAIRED;
                    SendMessageW(list, LB_SETITEMDATA, row as usize, presence as isize);
                }
            }
            *state.peers.borrow_mut() = peers;
            if let Some(index) = index {
                SendMessageW(list, LB_SETCURSEL, index, 0);
            }
        }
        let status = if state
            .scan_until
            .get()
            .is_some_and(|until| until > Instant::now())
        {
            "Scanning the local network…".to_owned()
        } else if total == 0 {
            "No devices found. Keep EZShare open on the other device.".to_owned()
        } else {
            format!("{count} online · {} offline", total - count)
        };
        SetDlgItemTextW(hwnd, DISCOVERY_STATUS as i32, wide(&status).as_ptr());
        update_buttons(hwnd, state);
    }
}

unsafe fn start_scan(hwnd: HWND, state: &Tray) {
    state.receiver.scan_now();
    state
        .scan_until
        .set(Some(Instant::now() + Duration::from_secs(3)));
    unsafe { refresh_nearby(hwnd, state) };
}

unsafe fn refresh_progress(hwnd: HWND, state: &Tray) {
    let (sending, receiving) = state.receiver.transfers.lock().unwrap().snapshot();
    let directions = [
        ("Sending", "Sent", SEND_LABEL, SEND_PROGRESS, sending),
        (
            "Receiving",
            "Received",
            RECEIVE_LABEL,
            RECEIVE_PROGRESS,
            receiving,
        ),
    ];
    for (index, (direction, completed, label, bar, gauge)) in directions.into_iter().enumerate() {
        let display = gauge.map(|gauge| gauge.display());
        let changed = state.progress.borrow()[index] != display;
        if changed {
            let text = match &display {
                Some((file, Some(100))) => format!("{completed} · {file}"),
                Some((file, Some(percent))) => format!("{direction} {percent}% · {file}"),
                Some((file, None)) => format!("{direction} · {file}"),
                None => format!("{direction}: Ready"),
            };
            unsafe {
                SetDlgItemTextW(hwnd, label as i32, wide(&text).as_ptr());
            }
        }
        let animating = matches!(display, Some((_, None)));
        state.progress.borrow_mut()[index] = display;
        if changed || animating {
            unsafe {
                InvalidateRect(GetDlgItem(hwnd, bar as i32), null(), 0);
            }
        }
    }
}

unsafe fn submit(hwnd: HWND, state: &Tray, action: Action, status: &str) -> bool {
    if state.busy.get() {
        return false;
    }
    let is_send = matches!(&action, Action::Send { .. });
    let cancel = CancellationToken::new();
    let window = hwnd as usize;
    let outcome = state.outcome.clone();
    let job = Job {
        action,
        cancel: cancel.clone(),
        complete: Box::new(move |result| {
            *outcome.lock().unwrap() = Some(result);
            unsafe {
                PostMessageW(window as HWND, JOB_FINISHED, 0, 0);
            }
        }),
    };
    unsafe {
        if state.jobs.try_send(job).is_ok() {
            state.busy.set(true);
            *state.sending.borrow_mut() = is_send.then_some(cancel);
            if is_send && (IsWindowVisible(hwnd) == 0 || IsIconic(hwnd) != 0) {
                state.hide_after_send.set(true);
                show_window(hwnd, state);
            }
            set_status(hwnd, status);
            update_buttons(hwnd, state);
            true
        } else {
            set_status(hwnd, "The Nearby service is unavailable.");
            false
        }
    }
}

unsafe fn choose_files(hwnd: HWND) -> Result<Vec<PathBuf>, String> {
    let mut buffer = vec![0u16; 32768];
    let filter = wide("All files\0*.*\0");
    let title = wide("Choose files to send");
    let mut options = OPENFILENAMEW {
        lStructSize: mem::size_of::<OPENFILENAMEW>() as u32,
        hwndOwner: hwnd,
        lpstrFilter: filter.as_ptr(),
        lpstrFile: buffer.as_mut_ptr(),
        nMaxFile: buffer.len() as u32,
        lpstrTitle: title.as_ptr(),
        Flags: OFN_ALLOWMULTISELECT
            | OFN_EXPLORER
            | OFN_FILEMUSTEXIST
            | OFN_NOCHANGEDIR
            | OFN_PATHMUSTEXIST,
        ..unsafe { mem::zeroed() }
    };
    if unsafe { GetOpenFileNameW(&mut options) } == 0 {
        let error = unsafe { CommDlgExtendedError() };
        return if error == 0 {
            Ok(Vec::new())
        } else {
            Err(format!("Could not open the file picker (0x{error:04x})."))
        };
    }
    let mut parts = buffer
        .split(|unit| *unit == 0)
        .take_while(|part| !part.is_empty())
        .map(|part| PathBuf::from(std::ffi::OsString::from_wide(part)));
    let Some(first) = parts.next() else {
        return Ok(Vec::new());
    };
    let files: Vec<PathBuf> = parts.map(|name| first.join(name)).collect();
    if files.is_empty() {
        Ok(vec![first])
    } else {
        Ok(files)
    }
}

unsafe fn show_window(hwnd: HWND, state: &Tray) {
    unsafe {
        refresh(hwnd, state);
        start_scan(hwnd, state);
        refresh_progress(hwnd, state);
        ShowWindow(hwnd, SW_RESTORE);
        SetTimer(hwnd, 1, 1000, None);
        SetTimer(hwnd, 2, 200, None);
        SetForegroundWindow(hwnd);
    }
}

unsafe fn hide_window(hwnd: HWND) {
    unsafe {
        KillTimer(hwnd, 1);
        KillTimer(hwnd, 2);
        ShowWindow(hwnd, SW_HIDE);
    }
}

struct Sta;

impl Sta {
    fn initialize() -> io::Result<Self> {
        let result = unsafe { OleInitialize(null()) };
        if result < 0 {
            return Err(io::Error::other(format!(
                "Could not initialize the folder picker (0x{result:08x})"
            )));
        }
        Ok(Self)
    }
}

impl Drop for Sta {
    fn drop(&mut self) {
        unsafe { OleUninitialize() };
    }
}

unsafe fn choose_folder(hwnd: HWND, current: &std::path::Path) -> Option<PathBuf> {
    let current: Vec<u16> = current.as_os_str().encode_wide().chain([0]).collect();
    let title = wide("Choose where EZShare saves received files");
    let mut display = [0u16; 260];
    let options = BROWSEINFOW {
        hwndOwner: hwnd,
        pszDisplayName: display.as_mut_ptr(),
        lpszTitle: title.as_ptr(),
        ulFlags: BIF_RETURNONLYFSDIRS | BIF_NEWDIALOGSTYLE | BIF_EDITBOX,
        lpfn: Some(preselect_folder),
        lParam: current.as_ptr() as isize,
        ..unsafe { mem::zeroed() }
    };
    unsafe {
        let item = SHBrowseForFolderW(&options);
        if item.is_null() {
            return None;
        }
        let mut path = vec![0; 32768];
        let resolved = SHGetPathFromIDListEx(item, path.as_mut_ptr(), path.len() as u32, 0);
        CoTaskMemFree(item.cast());
        (resolved != 0).then(|| {
            let length = path.iter().position(|c| *c == 0).unwrap_or(path.len());
            PathBuf::from(std::ffi::OsString::from_wide(&path[..length]))
        })
    }
}

unsafe extern "system" fn preselect_folder(
    hwnd: HWND,
    msg: u32,
    _: LPARAM,
    current: LPARAM,
) -> i32 {
    if msg == BFFM_INITIALIZED {
        unsafe { SendMessageW(hwnd, BFFM_SETSELECTIONW, 1, current) };
    }
    0
}

fn receiving_badge_active(state: &Tray) -> bool {
    state.receiving_icon.is_some()
        && state
            .receiver
            .transfers
            .lock()
            .unwrap()
            .receiving_indicator()
}

fn set_tray_appearance(icon: &mut NOTIFYICONDATAW, state: &Tray, receiving: bool) {
    icon.hIcon = state
        .receiving_icon
        .as_ref()
        .filter(|_| receiving)
        .map_or(state.app_icon, TrayBadge::handle);
    copy_text(
        &mut icon.szTip,
        if receiving {
            "EZShare · Receiving files"
        } else {
            "EZShare · Waiting for files"
        },
    );
}

fn refresh_receiving_icon(hwnd: HWND, state: &Tray) -> bool {
    let receiving = receiving_badge_active(state);
    if receiving != state.receiving_badge_visible.get() {
        let mut icon = icon_data(hwnd);
        icon.uFlags = NIF_ICON | NIF_TIP;
        set_tray_appearance(&mut icon, state, receiving);
        if unsafe { Shell_NotifyIconW(NIM_MODIFY, &icon) } != 0 {
            state.receiving_badge_visible.set(receiving);
        }
    }
    receiving || state.receiving_badge_visible.get()
}

unsafe fn add_icon(hwnd: HWND, state: &Tray) -> bool {
    unsafe {
        let mut icon = icon_data(hwnd);
        icon.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
        icon.uCallbackMessage = TRAY_EVENT;
        let receiving = receiving_badge_active(state);
        set_tray_appearance(&mut icon, state, receiving);
        if Shell_NotifyIconW(NIM_ADD, &icon) == 0 {
            return false;
        }
        icon.Anonymous.uVersion = NOTIFYICON_VERSION;
        Shell_NotifyIconW(NIM_SETVERSION, &icon);
        state.receiving_badge_visible.set(receiving);
        true
    }
}

fn icon_data(hwnd: HWND) -> NOTIFYICONDATAW {
    NOTIFYICONDATAW {
        cbSize: mem::size_of::<NOTIFYICONDATAW>() as u32,
        hWnd: hwnd,
        uID: 1,
        ..unsafe { mem::zeroed() }
    }
}

fn wide(value: &str) -> Vec<u16> {
    value.encode_utf16().chain([0]).collect()
}

fn copy_text(buffer: &mut [u16], value: &str) {
    let mut index = 0;
    for char in value.chars() {
        let end = index + char.len_utf16();
        if end >= buffer.len() {
            break;
        }
        char.encode_utf16(&mut buffer[index..end]);
        index = end;
    }
}
