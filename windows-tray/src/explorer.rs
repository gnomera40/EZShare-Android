use std::{
    collections::BTreeMap,
    fs, io,
    os::windows::ffi::{OsStrExt, OsStringExt},
    path::{Path, PathBuf},
    ptr::{null, null_mut},
};

use windows::{
    Win32::{
        System::Com::{CLSCTX_INPROC_SERVER, CoCreateInstance, IPersistFile, STGM_READ},
        UI::Shell::{
            FOLDERID_SendTo, IShellLinkW, KF_FLAG_DEFAULT, SHGetKnownFolderPath, ShellLink,
        },
    },
    core::{Interface, PCWSTR},
};

const DEVICE_LINK: &str = "EZShare paired device";
const LEGACY_LINK: &str = "Send the selected files with the running EZShare app";

pub fn sync_send_to(devices: &[(String, String)]) -> io::Result<()> {
    let executable = std::env::current_exe()?;
    let folder = unsafe {
        let raw = SHGetKnownFolderPath(&FOLDERID_SendTo, KF_FLAG_DEFAULT, None)?;
        let folder = PathBuf::from(std::ffi::OsString::from_wide(raw.as_wide()));
        CoTaskMemFree(raw.0.cast());
        folder
    };

    for entry in fs::read_dir(&folder)? {
        let path = entry?.path();
        if path
            .extension()
            .is_some_and(|ext| ext.eq_ignore_ascii_case("lnk"))
            && is_ezshare_link(&path)
        {
            fs::remove_file(path)?;
        }
    }

    for (id, name) in devices {
        let name: String = name
            .chars()
            .map(|c| {
                if c.is_control() || r#"<>:"/\|?*"#.contains(c) {
                    '_'
                } else {
                    c
                }
            })
            .collect();
        let name = name.trim_matches([' ', '.']);
        let name = if name.is_empty() {
            "Paired device"
        } else {
            name
        };
        let name = if crate::receiver::safe_filename(name) {
            name.to_owned()
        } else {
            format!("Device {name}")
        };
        let mut number = 1;
        loop {
            let file = if number == 1 {
                format!("{name}.lnk")
            } else {
                format!("{name} ({number}).lnk")
            };
            let path = folder.join(file);
            if !path.try_exists()? {
                save_device_link(&path, &executable, id)?;
                break;
            }
            number += 1;
        }
    }
    Ok(())
}

fn is_ezshare_link(path: &Path) -> bool {
    let result = || -> windows::core::Result<bool> {
        let path_wide = path_wide(path);
        let mut description = [0u16; 128];
        let mut arguments = [0u16; 128];
        unsafe {
            let link: IShellLinkW = CoCreateInstance(&ShellLink, None, CLSCTX_INPROC_SERVER)?;
            link.cast::<IPersistFile>()?
                .Load(PCWSTR(path_wide.as_ptr()), STGM_READ)?;
            link.GetDescription(&mut description)?;
            link.GetArguments(&mut arguments)?;
        }
        let description = String::from_utf16_lossy(
            description
                .split(|&unit| unit == 0)
                .next()
                .unwrap_or_default(),
        );
        let arguments = String::from_utf16_lossy(
            arguments
                .split(|&unit| unit == 0)
                .next()
                .unwrap_or_default(),
        );
        Ok((description == DEVICE_LINK
            && arguments
                .strip_prefix("--send-to ")
                .is_some_and(crate::receiver::is_token))
            || (description == LEGACY_LINK
                && arguments == "--send-to"
                && path
                    .file_name()
                    .is_some_and(|name| name.eq_ignore_ascii_case("EZShare.lnk"))))
    };
    result().unwrap_or(false)
}

fn save_device_link(path: &Path, executable: &Path, id: &str) -> io::Result<()> {
    let executable = path_wide(executable);
    let path = path_wide(path);
    let args: Vec<_> = format!("--send-to {id}")
        .encode_utf16()
        .chain([0])
        .collect();
    let description: Vec<_> = DEVICE_LINK.encode_utf16().chain([0]).collect();
    unsafe {
        let link: IShellLinkW = CoCreateInstance(&ShellLink, None, CLSCTX_INPROC_SERVER)?;
        link.SetPath(PCWSTR(executable.as_ptr()))?;
        link.SetArguments(PCWSTR(args.as_ptr()))?;
        link.SetDescription(PCWSTR(description.as_ptr()))?;
        link.cast::<IPersistFile>()?
            .Save(PCWSTR(path.as_ptr()), false)?;
    }
    Ok(())
}

fn path_wide(path: &Path) -> Vec<u16> {
    path.as_os_str().encode_wide().chain([0]).collect()
}

use windows_sys::Win32::{
    Foundation::HWND,
    System::Com::CoTaskMemFree,
    UI::{
        Shell::{
            Common::ITEMIDLIST, ILFindLastID, SHOpenFolderAndSelectItems, SHParseDisplayName,
            ShellExecuteW,
        },
        WindowsAndMessaging::SW_SHOWNORMAL,
    },
};

pub fn open_folder(hwnd: HWND, folder: &Path) -> bool {
    shell_open(hwnd, folder.as_os_str())
}

pub fn open_url(hwnd: HWND, url: &str) -> bool {
    shell_open(hwnd, url.as_ref())
}

fn shell_open(hwnd: HWND, target: &std::ffi::OsStr) -> bool {
    let path: Vec<u16> = target.encode_wide().chain([0]).collect();
    (unsafe {
        ShellExecuteW(
            hwnd,
            windows_sys::w!("open"),
            path.as_ptr(),
            null(),
            null(),
            SW_SHOWNORMAL,
        )
    }) as isize
        > 32
}

pub fn reveal(hwnd: HWND, paths: impl IntoIterator<Item = impl AsRef<Path>>) -> bool {
    let paths: Vec<_> = paths.into_iter().collect();
    let mut folders = BTreeMap::new();
    for path in &paths {
        let path = path.as_ref();
        if let Some(folder) = path.parent() {
            folders.entry(folder).or_insert_with(Vec::new).push(path);
        }
    }
    let mut opened = false;
    for (folder, files) in folders {
        opened |= select(folder, &files) || open_folder(hwnd, folder);
    }
    opened
}

fn select(folder: &Path, files: &[&Path]) -> bool {
    let Some(folder) = ItemId::parse(folder) else {
        return false;
    };
    let items: Vec<_> = files
        .iter()
        .filter(|path| path.exists())
        .filter_map(|path| ItemId::parse(path))
        .collect();
    let children: Vec<_> = items
        .iter()
        .map(|item| {
            // Keep the absolute PIDL alive until Explorer copies the child ID.
            unsafe { ILFindLastID(item.0).cast_const() }
        })
        .collect();
    !children.is_empty()
        && unsafe {
            SHOpenFolderAndSelectItems(folder.0, children.len() as u32, children.as_ptr(), 0) >= 0
        }
}

struct ItemId(*mut ITEMIDLIST);

impl ItemId {
    fn parse(path: &Path) -> Option<Self> {
        let path: Vec<u16> = path.as_os_str().encode_wide().chain([0]).collect();
        let mut item = null_mut();
        let status =
            unsafe { SHParseDisplayName(path.as_ptr(), null_mut(), &mut item, 0, null_mut()) };
        (status >= 0 && !item.is_null()).then_some(Self(item))
    }
}

impl Drop for ItemId {
    fn drop(&mut self) {
        unsafe { CoTaskMemFree(self.0.cast()) };
    }
}
