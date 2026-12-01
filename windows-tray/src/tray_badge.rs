use std::{ffi::c_void, mem::size_of, ptr::null_mut};

use windows_sys::Win32::Graphics::Gdi::{
    BI_RGB, BITMAPINFO, BITMAPINFOHEADER, CreateBitmap, CreateCompatibleDC, CreateDIBSection,
    DIB_RGB_COLORS, DeleteDC, DeleteObject, SelectObject,
};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    CreateIconIndirect, DI_NORMAL, DestroyIcon, DrawIconEx, HICON, ICONINFO,
};

pub struct TrayBadge(HICON);

impl TrayBadge {
    pub fn new(base: HICON) -> Option<Self> {
        const SIZE: i32 = 32;
        let info = BITMAPINFO {
            bmiHeader: BITMAPINFOHEADER {
                biSize: size_of::<BITMAPINFOHEADER>() as u32,
                biWidth: SIZE,
                biHeight: -SIZE,
                biPlanes: 1,
                biBitCount: 32,
                biCompression: BI_RGB,
                ..Default::default()
            },
            ..Default::default()
        };
        unsafe {
            let dc = CreateCompatibleDC(null_mut());
            if dc.is_null() {
                return None;
            }
            let mut pixels: *mut c_void = null_mut();
            let color = CreateDIBSection(dc, &info, DIB_RGB_COLORS, &mut pixels, null_mut(), 0);
            let mask = CreateBitmap(SIZE, SIZE, 1, 1, [0u8; 128].as_ptr().cast());
            let mut icon = null_mut();
            if !color.is_null() && !mask.is_null() {
                let previous = SelectObject(dc, color);
                pixels.cast::<u32>().write_bytes(0, (SIZE * SIZE) as usize);
                if DrawIconEx(dc, 0, 0, base, SIZE, SIZE, 0, null_mut(), DI_NORMAL) != 0 {
                    windows_sys::Win32::Graphics::Gdi::GdiFlush();
                    let pixels = std::slice::from_raw_parts_mut(
                        pixels.cast::<u32>(),
                        (SIZE * SIZE) as usize,
                    );
                    for y in 18..SIZE {
                        for x in 18..SIZE {
                            let radius = (x - 25).pow(2) + (y - 25).pow(2);
                            let pixel = &mut pixels[(y * SIZE + x) as usize];
                            if radius <= 25 {
                                *pixel = 0xff23d366;
                            } else if radius <= 42 {
                                *pixel = 0xff12251a;
                            }
                        }
                    }
                    SelectObject(dc, previous);
                    icon = CreateIconIndirect(&ICONINFO {
                        fIcon: 1,
                        hbmMask: mask,
                        hbmColor: color,
                        ..Default::default()
                    });
                } else {
                    SelectObject(dc, previous);
                }
            }
            DeleteDC(dc);
            if !color.is_null() {
                DeleteObject(color);
            }
            if !mask.is_null() {
                DeleteObject(mask);
            }
            (!icon.is_null()).then_some(Self(icon))
        }
    }

    pub fn handle(&self) -> HICON {
        self.0
    }
}

impl Drop for TrayBadge {
    fn drop(&mut self) {
        unsafe { DestroyIcon(self.0) };
    }
}
