use crate::placement;
use tao::{dpi::LogicalSize, platform::windows::WindowExtWindows, window::Window};
use windows_sys::Win32::{
    Foundation::{POINT, RECT},
    Graphics::{
        Dwm::{DwmSetWindowAttribute, DWMWA_BORDER_COLOR},
        Gdi::{ClientToScreen, CreateRoundRectRgn, DeleteObject, SetWindowRgn},
    },
    UI::WindowsAndMessaging::GetWindowRect,
};

#[derive(Clone, Copy)]
pub enum Command {
    ReadState,
    TogglePin,
    Minimize,
    Maximize,
    Close,
}

#[derive(Clone, Copy)]
pub struct Corners {
    inset: [u32; 4],
    radius: u32,
    viewport: LogicalSize<u32>,
}

impl Corners {
    pub fn parse(value: &str) -> Option<Self> {
        let mut numbers = value.split(',').map(str::parse::<u32>);
        let mut next = || numbers.next()?.ok();
        let inset = [next()?, next()?, next()?, next()?];
        let radius = next()?;
        let viewport = LogicalSize::new(next()?, next()?);
        if numbers.next().is_some()
            || inset.iter().any(|x| *x > 48)
            || !(2..=160).contains(&radius)
            || !(64..=8192).contains(&viewport.width)
            || !(64..=8192).contains(&viewport.height)
        {
            return None;
        }
        Some(Self {
            inset,
            radius,
            viewport,
        })
    }

    fn window_region(&self, window: &Window) -> Option<[i32; 5]> {
        let scale = window.scale_factor();
        let size = window.inner_size();
        let css = size.to_logical::<u32>(scale);
        if css.width.abs_diff(self.viewport.width) > 1
            || css.height.abs_diff(self.viewport.height) > 1
        {
            return None;
        }
        let hwnd = window.hwnd() as _;
        let mut rect = RECT::default();
        let mut origin = POINT::default();
        if unsafe { GetWindowRect(hwnd, &mut rect) == 0 || ClientToScreen(hwnd, &mut origin) == 0 }
        {
            return None;
        }
        let x = origin.x - rect.left;
        let y = origin.y - rect.top;
        let pixels = |n: u32| (f64::from(n) * scale).round() as i32;
        let [left, top, right, bottom] = self.inset.map(pixels);
        let w = size.width as i32 - left - right;
        let h = size.height as i32 - top - bottom;
        let radius = pixels(self.radius);
        if w < 2 * radius || h < 2 * radius {
            return None;
        }
        Some([x + left, y + top, x + left + w, y + top + h, radius])
    }
}

#[derive(Default)]
pub struct Frame {
    pub corners: Option<Corners>,
    applied: Option<[i32; 5]>,
}

impl Frame {
    pub fn border(window: &Window, borderless: bool) {
        // Windows 11 supplies this optional DWM outline; Windows 10 ignores the attribute.
        let color = if borderless {
            0xffff_fffe_u32
        } else {
            0xffff_ffff
        };
        unsafe {
            DwmSetWindowAttribute(
                window.hwnd() as _,
                DWMWA_BORDER_COLOR as u32,
                (&color as *const u32).cast(),
                std::mem::size_of_val(&color) as u32,
            );
        }
    }

    pub fn update(&mut self, window: &Window, borderless: bool) {
        let requested = if borderless
            && !window.is_minimized()
            && window.fullscreen().is_none()
            && !placement::is_maximized(window)
        {
            self.corners.and_then(|c| c.window_region(window))
        } else {
            None
        };
        if requested == self.applied {
            return;
        }
        let hwnd = window.hwnd() as _;
        unsafe {
            let region = match requested {
                Some([l, t, r, b, radius]) => {
                    let hrgn = CreateRoundRectRgn(l, t, r + 1, b + 1, 2 * radius, 2 * radius);
                    if hrgn.is_null() {
                        return;
                    }
                    hrgn
                }
                None => std::ptr::null_mut(),
            };
            // User32 owns the region after a successful call.
            if SetWindowRgn(hwnd, region, 1) != 0 {
                self.applied = requested;
            } else if !region.is_null() {
                DeleteObject(region);
            }
        }
    }
}
