use std::{
    io,
    mem::size_of,
    os::windows::ffi::{OsStrExt, OsStringExt},
    path::PathBuf,
};

use windows_sys::Win32::{
    Foundation::HWND,
    System::DataExchange::COPYDATASTRUCT,
    UI::WindowsAndMessaging::{
        AllowSetForegroundWindow, GetWindowThreadProcessId, SMTO_ABORTIFHUNG, SMTO_BLOCK,
        SendMessageTimeoutW, WM_COPYDATA,
    },
};

const FILES_MESSAGE: usize = 0x455A_5346;
const MAX_BYTES: usize = 64 * 1024;

pub fn forward(hwnd: HWND, peer: &str, paths: Vec<PathBuf>) -> io::Result<()> {
    let payload = encode(peer, &paths)?;
    let message = COPYDATASTRUCT {
        dwData: FILES_MESSAGE,
        cbData: (payload.len() * size_of::<u16>()) as u32,
        lpData: payload.as_ptr().cast_mut().cast(),
    };
    let mut result = 0;
    let delivered = unsafe {
        let mut pid = 0;
        GetWindowThreadProcessId(hwnd, &mut pid);
        if pid != 0 {
            AllowSetForegroundWindow(pid);
        }
        SendMessageTimeoutW(
            hwnd,
            WM_COPYDATA,
            0,
            (&message as *const COPYDATASTRUCT) as isize,
            SMTO_ABORTIFHUNG | SMTO_BLOCK,
            2_000,
            &mut result,
        )
    };
    match (delivered, result) {
        (0, _) => Err(io::Error::other("Could not reach the running EZShare app.")),
        (_, 1) => Ok(()),
        (_, 2) => Err(io::Error::other("This device is no longer paired.")),
        (_, 3) => Err(io::Error::other(
            "EZShare is busy. Try again after the current operation finishes.",
        )),
        _ => Err(io::Error::other("Could not hand the files to EZShare.")),
    }
}

fn encode(peer: &str, paths: &[PathBuf]) -> io::Result<Vec<u16>> {
    if paths.is_empty()
        || paths
            .iter()
            .any(|path| !path.is_absolute() || (!path.is_file() && !path.is_dir()))
    {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "Select files or folders in Explorer.",
        ));
    }
    let payload: Vec<u16> = peer
        .encode_utf16()
        .chain([0])
        .chain(
            paths
                .iter()
                .flat_map(|path| path.as_os_str().encode_wide().chain([0])),
        )
        .collect();
    if payload.len() > MAX_BYTES / size_of::<u16>() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "Select fewer files at a time.",
        ));
    }
    Ok(payload)
}

/// The window manager keeps the message buffer valid during WM_COPYDATA only.
pub unsafe fn read(message: *const COPYDATASTRUCT) -> Option<(String, Vec<PathBuf>)> {
    let message = unsafe { message.as_ref()? };
    let size = message.cbData as usize;
    if message.dwData != FILES_MESSAGE
        || size == 0
        || size > MAX_BYTES
        || !size.is_multiple_of(size_of::<u16>())
        || message.lpData.is_null()
    {
        return None;
    }
    let bytes = unsafe { std::slice::from_raw_parts(message.lpData.cast::<u8>(), size) };
    let units: Vec<_> = bytes
        .as_chunks::<2>()
        .0
        .iter()
        .map(|&pair| u16::from_le_bytes(pair))
        .collect();
    decode(&units)
}

fn decode(units: &[u16]) -> Option<(String, Vec<PathBuf>)> {
    let mut parts = units.strip_suffix(&[0])?.split(|unit| *unit == 0);
    let peer = String::from_utf16(parts.next()?).ok()?;
    if !crate::receiver::is_token(&peer) {
        return None;
    }
    let paths = parts.try_fold(Vec::new(), |mut paths, part| {
        let path = PathBuf::from(std::ffi::OsString::from_wide(part));
        if !path.is_absolute() {
            return None;
        }
        paths.push(path);
        Some(paths)
    })?;
    (!paths.is_empty()).then_some((peer, paths))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn accepts_multiple_absolute_paths_and_preserves_utf16() {
        let expected = [
            PathBuf::from(r"C:\My Files\照片.jpg"),
            PathBuf::from(r"C:\Temp\test.txt"),
        ];
        let peer = "0123456789abcdef0123456789abcdef";
        let units: Vec<_> = peer
            .encode_utf16()
            .chain([0])
            .chain(
                expected
                    .iter()
                    .flat_map(|path| path.as_os_str().encode_wide().chain([0])),
            )
            .collect();
        assert_eq!(decode(&units), Some((peer.to_owned(), expected.to_vec())));
        assert_eq!(decode(&units[..units.len() - 1]), None);
        assert_eq!(
            decode(&"relative.txt\0".encode_utf16().collect::<Vec<_>>()),
            None
        );
    }
}
