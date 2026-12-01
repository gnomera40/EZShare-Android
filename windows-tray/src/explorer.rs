use std::{
    collections::BTreeMap,
    os::windows::ffi::OsStrExt,
    path::Path,
    ptr::{null, null_mut},
};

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
    let path: Vec<u16> = folder.as_os_str().encode_wide().chain([0]).collect();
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
        .filter(|path| path.is_file())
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
