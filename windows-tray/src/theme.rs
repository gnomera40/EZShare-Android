use std::io;

use windows_sys::Win32::{
    Foundation::{COLORREF, HWND, RECT},
    Graphics::{
        Dwm::{DWMWA_CAPTION_COLOR, DWMWA_USE_IMMERSIVE_DARK_MODE, DwmSetWindowAttribute},
        Gdi::{
            CreateSolidBrush, DT_CENTER, DT_END_ELLIPSIS, DT_NOPREFIX, DT_SINGLELINE, DT_VCENTER,
            DeleteObject, DrawFocusRect, DrawTextW, FillRect, HBRUSH, HDC, SetBkColor, SetBkMode,
            SetTextColor, TRANSPARENT,
        },
    },
    UI::{
        Controls::{DRAWITEMSTRUCT, ODS_DISABLED, ODS_FOCUS, ODS_NOFOCUSRECT, ODS_SELECTED},
        WindowsAndMessaging::{
            GetClientRect, GetWindowTextW, LB_GETTEXT, LB_GETTEXTLEN, SendMessageW,
        },
    },
};

const BACKGROUND: COLORREF = rgb(0, 0, 0);
const SURFACE: COLORREF = rgb(35, 35, 35);
const TEXT: COLORREF = rgb(245, 245, 245);
const MUTED: COLORREF = rgb(170, 170, 170);
const ACCENT: COLORREF = rgb(237, 134, 39);
const PRESSED: COLORREF = rgb(199, 105, 25);
const HIGHLIGHT: COLORREF = rgb(56, 56, 56);

pub struct Theme {
    background: HBRUSH,
    surface: HBRUSH,
    accent: HBRUSH,
    pressed: HBRUSH,
    highlight: HBRUSH,
}

impl Theme {
    pub fn new() -> io::Result<Self> {
        let brushes = [BACKGROUND, SURFACE, ACCENT, PRESSED, HIGHLIGHT]
            .map(|color| unsafe { CreateSolidBrush(color) });
        if brushes.iter().any(|brush| brush.is_null()) {
            for brush in brushes.into_iter().filter(|brush| !brush.is_null()) {
                unsafe { DeleteObject(brush) };
            }
            return Err(io::Error::other("Could not load the EZShare theme"));
        }
        let [background, surface, accent, pressed, highlight] = brushes;
        Ok(Self {
            background,
            surface,
            accent,
            pressed,
            highlight,
        })
    }

    pub fn window(hwnd: HWND) {
        unsafe {
            for (attribute, value) in [
                (DWMWA_USE_IMMERSIVE_DARK_MODE, 1),
                (DWMWA_CAPTION_COLOR, rgb(137, 80, 32)),
            ] {
                DwmSetWindowAttribute(hwnd, attribute as u32, (&value as *const u32).cast(), 4);
            }
        }
    }

    pub fn erase(&self, hwnd: HWND, dc: HDC) {
        let mut rect = RECT::default();
        unsafe {
            GetClientRect(hwnd, &mut rect);
            FillRect(dc, &rect, self.background);
        }
    }

    pub fn control(&self, dc: HDC, panel: bool) -> HBRUSH {
        unsafe {
            SetTextColor(dc, TEXT);
            SetBkColor(dc, if panel { SURFACE } else { BACKGROUND });
        }
        if panel { self.surface } else { self.background }
    }

    pub fn button(&self, item: &DRAWITEMSTRUCT, primary: bool) {
        let disabled = item.itemState & ODS_DISABLED != 0;
        let pressed = item.itemState & ODS_SELECTED != 0;
        let (brush, color) = match (disabled, primary, pressed) {
            (true, _, _) => (self.surface, MUTED),
            (_, true, true) => (self.pressed, BACKGROUND),
            (_, true, _) => (self.accent, BACKGROUND),
            (_, _, true) => (self.highlight, TEXT),
            _ => (self.surface, TEXT),
        };
        let mut text = [0u16; 128];
        let mut rect = item.rcItem;
        unsafe {
            FillRect(item.hDC, &rect, brush);
            let length = GetWindowTextW(item.hwndItem, text.as_mut_ptr(), text.len() as i32);
            SetBkMode(item.hDC, TRANSPARENT as i32);
            SetTextColor(item.hDC, color);
            DrawTextW(
                item.hDC,
                text.as_ptr(),
                length,
                &mut rect,
                DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
            );
            if !disabled && item.itemState & ODS_FOCUS != 0 {
                let mut focus = rect;
                focus.left += 3;
                focus.right -= 3;
                focus.top += 3;
                focus.bottom -= 3;
                DrawFocusRect(item.hDC, &focus);
            }
        }
    }

    pub fn progress(&self, item: &DRAWITEMSTRUCT, percent: Option<u8>, phase: u128) {
        let mut track = item.rcItem;
        let width = track.right - track.left;
        unsafe { FillRect(item.hDC, &track, self.surface) };
        if let Some(percent) = percent {
            track.right = track.left + width * i32::from(percent) / 100;
        } else if width > 0 {
            let span = (width / 5).max(1);
            let travel = width - span;
            let position = (phase % 200) as i32;
            track.left += travel * (100 - (position - 100).abs()) / 100;
            track.right = track.left + span;
        }
        unsafe { FillRect(item.hDC, &track, self.accent) };
    }

    pub fn device_row(&self, item: &DRAWITEMSTRUCT, online: bool, paired: bool) {
        let brush = if item.itemState & ODS_SELECTED != 0 {
            self.highlight
        } else {
            self.surface
        };
        let color = match (online, paired) {
            (false, _) => MUTED,
            (true, true) => ACCENT,
            (true, false) => TEXT,
        };
        unsafe {
            FillRect(item.hDC, &item.rcItem, brush);
            if item.itemID != u32::MAX {
                let row = item.itemID as usize;
                let length = SendMessageW(item.hwndItem, LB_GETTEXTLEN, row, 0);
                if length > 0 {
                    let mut text = vec![0u16; length as usize + 1];
                    let length =
                        SendMessageW(item.hwndItem, LB_GETTEXT, row, text.as_mut_ptr() as isize);
                    if length > 0 {
                        let mut rect = item.rcItem;
                        rect.left += 4;
                        rect.right -= 4;
                        SetBkMode(item.hDC, TRANSPARENT as i32);
                        SetTextColor(item.hDC, color);
                        DrawTextW(
                            item.hDC,
                            text.as_ptr(),
                            length as i32,
                            &mut rect,
                            DT_END_ELLIPSIS | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
                        );
                    }
                }
            }
            if item.itemState & (ODS_FOCUS | ODS_NOFOCUSRECT) == ODS_FOCUS {
                DrawFocusRect(item.hDC, &item.rcItem);
            }
        }
    }
}

impl Drop for Theme {
    fn drop(&mut self) {
        for brush in [
            self.background,
            self.surface,
            self.accent,
            self.pressed,
            self.highlight,
        ] {
            unsafe { DeleteObject(brush) };
        }
    }
}

const fn rgb(red: u8, green: u8, blue: u8) -> COLORREF {
    red as u32 | ((green as u32) << 8) | ((blue as u32) << 16)
}
