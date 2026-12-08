use crate::profiles::Placement;
use tao::{
    monitor::MonitorHandle,
    platform::windows::{MonitorHandleExtWindows, WindowExtWindows},
    window::Window,
};
use windows_sys::Win32::Graphics::Gdi::{GetMonitorInfoW, MONITORINFO};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    GetWindowPlacement, IsZoomed, SetWindowPlacement, SW_SHOWMAXIMIZED, SW_SHOWNOACTIVATE,
    WINDOWPLACEMENT, WPF_RESTORETOMAXIMIZED,
};

/// The shell can maximize or restore an HWND without first updating Tao's cached flags.
pub fn is_maximized(window: &Window) -> bool {
    unsafe { IsZoomed(window.hwnd() as _) != 0 }
}

fn current(window: &Window) -> Option<WINDOWPLACEMENT> {
    let mut placement = WINDOWPLACEMENT {
        length: std::mem::size_of::<WINDOWPLACEMENT>() as u32,
        ..Default::default()
    };
    (unsafe { GetWindowPlacement(window.hwnd() as _, &mut placement) } != 0).then_some(placement)
}

pub fn capture(window: &Window, last_maximized: bool) -> Option<Placement> {
    let placement = current(window)?;
    let rect = placement.rcNormalPosition;
    let width = u32::try_from(rect.right.checked_sub(rect.left)?).ok()?;
    let height = u32::try_from(rect.bottom.checked_sub(rect.top)?).ok()?;
    if width == 0 || height == 0 {
        return None;
    }
    let maximized = is_maximized(window)
        || placement.showCmd == SW_SHOWMAXIMIZED as u32
        || (window.is_minimized()
            && (last_maximized || placement.flags & WPF_RESTORETOMAXIMIZED != 0));
    Some(Placement {
        x: rect.left,
        y: rect.top,
        width,
        height,
        maximized,
        workspace_bounds: true,
    })
}

fn grip_reachable(saved: &Placement, monitor: &MonitorHandle) -> bool {
    let mut info = MONITORINFO {
        cbSize: std::mem::size_of::<MONITORINFO>() as u32,
        ..Default::default()
    };
    if unsafe { GetMonitorInfoW(monitor.hmonitor() as _, &mut info) } == 0 {
        return false;
    }
    // Account for a taskbar docked at the top or left of this monitor. Only use screen
    // coordinates for this hit test; SetWindowPlacement takes the original workspace RECT.
    let grip_x = i64::from(saved.x) + i64::from(saved.width) / 2 + i64::from(info.rcWork.left)
        - i64::from(info.rcMonitor.left);
    let grip_y = i64::from(saved.y)
        + (10.0 * monitor.scale_factor()).round() as i64
        + i64::from(info.rcWork.top)
        - i64::from(info.rcMonitor.top);
    (i64::from(info.rcWork.left)..i64::from(info.rcWork.right)).contains(&grip_x)
        && (i64::from(info.rcWork.top)..i64::from(info.rcWork.bottom)).contains(&grip_y)
}

pub fn restore(window: &Window, saved: &Placement) {
    let Some(mut placement) = current(window) else {
        return;
    };
    let (Ok(width), Ok(height)) = (i32::try_from(saved.width), i32::try_from(saved.height)) else {
        return;
    };
    let (Some(right), Some(bottom)) = (saved.x.checked_add(width), saved.y.checked_add(height))
    else {
        return;
    };
    if width <= 0 || height <= 0 {
        return;
    }
    if !window
        .available_monitors()
        .any(|m| grip_reachable(saved, &m))
    {
        // The display layout changed. Leave the window at its normal launch position.
        window.set_maximized(saved.maximized);
        return;
    }
    placement.flags = 0;
    placement.rcNormalPosition.left = saved.x;
    placement.rcNormalPosition.top = saved.y;
    placement.rcNormalPosition.right = right;
    placement.rcNormalPosition.bottom = bottom;
    // A maximized HWND can still cover the full monitor immediately after leaving F11.
    // Windows only recalculates its maximized work area on an actual state transition.
    unsafe {
        if saved.maximized && is_maximized(window) {
            placement.showCmd = SW_SHOWNOACTIVATE as u32;
            SetWindowPlacement(window.hwnd() as _, &placement);
        }
        placement.showCmd = if saved.maximized {
            SW_SHOWMAXIMIZED
        } else {
            SW_SHOWNOACTIVATE
        } as u32;
        SetWindowPlacement(window.hwnd() as _, &placement);
    }
}
