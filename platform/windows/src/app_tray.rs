use crate::{
    icons,
    profiles::{unix_seconds, Profile},
    Event,
};
use anyhow::{ensure, Context, Result};
use std::{
    cell::{Cell, RefCell},
    io, mem, ptr,
    rc::Rc,
    time::{Duration, Instant},
};
use tao::{event_loop::EventLoopProxy, platform::windows::WindowExtWindows, window::Window};
use windows_sys::Win32::{
    Foundation::{HWND, LPARAM, LRESULT, POINT, WPARAM},
    UI::{Shell::*, WindowsAndMessaging::*},
};

const ICON_ID: u32 = 1; // The shell identity is (remote window HWND, ICON_ID).
const NIN_KEYSELECT: u32 = NIN_SELECT | 1;
const BLINK_INTERVAL: Duration = Duration::from_millis(480);
const BALLOON_COOLDOWN: Duration = Duration::from_secs(30);

pub(super) fn snooze_menu_action(muted: bool) -> (&'static str, &'static str) {
    if muted {
        ("resume-alerts", "恢复提醒")
    } else {
        ("snooze", "静音提醒 1 小时")
    }
}

struct Icon(HICON);

impl Icon {
    fn from_pixels(rgba: Vec<u8>) -> Result<Self> {
        ensure!(rgba.len() == 32 * 32 * 4, "托盘图标像素尺寸无效");
        let image = ico::IconImage::from_rgba_data(32, 32, rgba);
        let resource = ico::IconDirEntry::encode_as_bmp(&image)?;
        // Win32 requires a DWORD-aligned RT_ICON resource.
        let aligned: Vec<u32> = resource
            .data()
            .chunks(4)
            .map(|part| {
                let mut bytes = [0; 4];
                bytes[..part.len()].copy_from_slice(part);
                u32::from_le_bytes(bytes)
            })
            .collect();
        let icon = unsafe {
            CreateIconFromResourceEx(
                aligned.as_ptr().cast(),
                resource.data().len() as u32,
                1,
                0x0003_0000,
                32,
                32,
                LR_DEFAULTCOLOR,
            )
        };
        ensure!(!icon.is_null(), "无法创建 Windows 托盘图标");
        Ok(Icon(icon))
    }
}

impl Drop for Icon {
    fn drop(&mut self) {
        unsafe {
            DestroyIcon(self.0);
        }
    }
}

fn icon_pair(profile: &Profile) -> Result<[Icon; 2]> {
    Ok([
        Icon::from_pixels(icons::tray_pixels(profile, false)?)?,
        Icon::from_pixels(icons::tray_pixels(profile, true)?)?,
    ])
}

fn write_text(buffer: &mut [u16], text: &str) {
    let mut used = 0;
    for c in text.chars().filter(|c| *c != '\0') {
        let end = used + c.len_utf16();
        if end >= buffer.len() {
            break;
        }
        c.encode_utf16(&mut buffer[used..end]);
        used = end;
    }
    buffer[used] = 0;
}

fn registered_message(name: &str) -> Result<u32> {
    let text: Vec<u16> = name.encode_utf16().chain(Some(0)).collect();
    let message = unsafe { RegisterWindowMessageW(text.as_ptr()) };
    ensure!(message != 0, "无法注册 Windows 托盘消息");
    Ok(message)
}

#[derive(Default)]
struct Attention {
    unread: bool,
    // Four alternating transitions, ending on the badge.
    remaining: u8,
    next: Option<Instant>,
    last_balloon: Option<Instant>,
}

impl Attention {
    fn stop_pulsing(&mut self) {
        self.remaining = 0;
        self.next = None;
        self.last_balloon = None;
    }

    fn start(&mut self, now: Instant, snoozed: bool) -> Option<bool> {
        if snoozed {
            let was_unread = self.unread;
            self.unread = true;
            return (!was_unread).then_some(false);
        }
        let notify = self
            .last_balloon
            .is_none_or(|last| now - last >= BALLOON_COOLDOWN);
        if self.unread && !notify {
            return None;
        }
        self.unread = true;
        self.remaining = 4;
        self.next = Some(now + BLINK_INTERVAL);
        if notify {
            self.last_balloon = Some(now);
        }
        Some(notify)
    }

    fn step(&mut self, now: Instant) -> Option<bool> {
        if self.next.is_none_or(|next| now < next) {
            return None;
        }
        self.remaining -= 1;
        self.next = (self.remaining > 0).then_some(now + BLINK_INTERVAL);
        Some(self.remaining.is_multiple_of(2))
    }

    fn clear(&mut self) {
        self.unread = false;
        self.remaining = 0;
        self.next = None;
    }
}

struct Hook {
    hwnd: Cell<HWND>,
    callback: u32,
    explorer_ready: u32,
    id: String,
    name: RefCell<String>,
    icons: RefCell<[Icon; 2]>,
    badged: Cell<bool>,
    installed: Cell<bool>,
    snoozed_until: Cell<Option<u64>>,
    retries: Cell<u8>,
    proxy: EventLoopProxy<Event>,
}

impl Hook {
    fn data(&self, flags: u32) -> NOTIFYICONDATAW {
        NOTIFYICONDATAW {
            cbSize: mem::size_of::<NOTIFYICONDATAW>() as u32,
            hWnd: self.hwnd.get(),
            uID: ICON_ID,
            uFlags: flags,
            ..Default::default()
        }
    }

    fn presentation(&self) -> NOTIFYICONDATAW {
        let mut data = self.data(NIF_ICON | NIF_TIP | NIF_SHOWTIP);
        data.hIcon = self.icons.borrow()[usize::from(self.badged.get())].0;
        if self.is_snoozed() {
            write_text(
                &mut data.szTip,
                &format!("{} · 提醒已静音", self.name.borrow()),
            );
        } else {
            write_text(&mut data.szTip, &self.name.borrow());
        }
        data
    }

    fn is_snoozed(&self) -> bool {
        self.snoozed_until
            .get()
            .is_some_and(|end| unix_seconds() < end)
    }

    fn install(&self) {
        let hwnd = self.hwnd.get();
        if hwnd.is_null() {
            return;
        }
        let mut data = self.presentation();
        data.uFlags |= NIF_MESSAGE;
        data.uCallbackMessage = self.callback;
        unsafe {
            let mut ok =
                Shell_NotifyIconW(NIM_ADD, &data) != 0 || Shell_NotifyIconW(NIM_MODIFY, &data) != 0;
            if ok {
                let mut version = self.data(0);
                version.Anonymous.uVersion = NOTIFYICON_VERSION_4;
                ok = Shell_NotifyIconW(NIM_SETVERSION, &version) != 0;
                if !ok {
                    Shell_NotifyIconW(NIM_DELETE, &version);
                }
            }
            self.installed.set(ok);
            let timer = self.callback as usize;
            if ok || self.retries.get() >= 5 {
                KillTimer(hwnd, timer);
            } else {
                // Explorer can broadcast TaskbarCreated before accepting new entries.
                self.retries.set(self.retries.get() + 1);
                SetTimer(hwnd, timer, 1500, None);
            }
        }
    }

    fn update(&self, badge: bool, balloon: bool, dismiss: bool) -> Result<()> {
        self.badged.set(badge);
        if !self.installed.get() {
            return Ok(());
        }
        let mut data = self.presentation();
        if balloon || dismiss {
            data.uFlags |= NIF_INFO;
        }
        if balloon {
            data.uFlags |= NIF_REALTIME;
            data.dwInfoFlags = NIIF_INFO | NIIF_RESPECT_QUIET_TIME;
            write_text(&mut data.szInfoTitle, &self.name.borrow());
            write_text(&mut data.szInfo, "有新动态，点击打开应用。");
        }
        if unsafe { Shell_NotifyIconW(NIM_MODIFY, &data) } == 0 {
            // Explorer may have exited between receipt of activity and this update.
            // Restore only the current badge; a stale balloon must not steal focus
            // or turn a notification delivery problem into an error on the manager.
            self.retries.set(0);
            self.install();
        }
        Ok(())
    }

    fn send(&self, action: &str) {
        let _ = self
            .proxy
            .send_event(Event::Tray(format!("{action}:{}", self.id)));
    }

    fn menu(&self) {
        unsafe {
            let menu = CreatePopupMenu();
            if menu.is_null() {
                return;
            }
            // Let the menu take foreground ownership without bringing the app
            // window forward (which would acknowledge an unread notification).
            let class: Vec<_> = "STATIC".encode_utf16().chain(Some(0)).collect();
            let owner = CreateWindowExW(
                WS_EX_TOOLWINDOW,
                class.as_ptr(),
                ptr::null(),
                WS_POPUP,
                0,
                0,
                0,
                0,
                ptr::null_mut(),
                ptr::null_mut(),
                ptr::null_mut(),
                ptr::null(),
            );
            if owner.is_null() {
                DestroyMenu(menu);
                return;
            }
            let (alert_action, alert_label) = snooze_menu_action(self.is_snoozed());
            for (i, label) in ["打开窗口", "隐藏到托盘", "断开连接", alert_label]
                .iter()
                .enumerate()
            {
                let wide: Vec<u16> = label.encode_utf16().chain(Some(0)).collect();
                AppendMenuW(menu, MF_STRING, i + 1, wide.as_ptr());
            }
            let mut position = POINT::default();
            GetCursorPos(&mut position);
            SetForegroundWindow(owner);
            let selected = TrackPopupMenu(
                menu,
                TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON,
                position.x,
                position.y,
                0,
                owner,
                ptr::null(),
            );
            DestroyMenu(menu);
            PostMessageW(owner, WM_NULL, 0, 0);
            DestroyWindow(owner);
            // TrackPopupMenu runs a nested message loop. The window can be closed while it waits.
            if self.hwnd.get().is_null() {
                return;
            }
            match selected {
                1 => self.send("open"),
                2 => self.send("hide"),
                3 => self.send("disconnect"),
                4 => self.send(alert_action),
                _ => (),
            }
        }
    }

    fn detach(&self) {
        let hwnd = self.hwnd.replace(ptr::null_mut());
        if hwnd.is_null() {
            return;
        }
        unsafe {
            KillTimer(hwnd, self.callback as usize);
            let mut data = self.data(0);
            data.hWnd = hwnd;
            Shell_NotifyIconW(NIM_DELETE, &data);
            // The subclass owns an Rc from installation until it is removed.
            if RemoveWindowSubclass(hwnd, Some(tray_proc), self.callback as usize) != 0 {
                drop(Rc::from_raw(self as *const Hook));
            }
        }
    }
}

unsafe extern "system" fn tray_proc(
    hwnd: HWND,
    message: u32,
    wparam: WPARAM,
    lparam: LPARAM,
    _: usize,
    reference: usize,
) -> LRESULT {
    let pointer = reference as *const Hook;
    // Keep the callback state alive across nested message pumping or window destruction.
    unsafe {
        Rc::increment_strong_count(pointer);
    }
    let hook = unsafe { Rc::from_raw(pointer) };
    if message == hook.callback && (lparam as u32 >> 16) == ICON_ID {
        match lparam as u32 & 0xffff {
            WM_LBUTTONUP | NIN_SELECT | NIN_KEYSELECT | NIN_BALLOONUSERCLICK => hook.send("open"),
            WM_CONTEXTMENU => hook.menu(),
            _ => (),
        }
        return 0;
    }
    if message == hook.explorer_ready {
        hook.retries.set(0);
        hook.install();
    } else if message == WM_TIMER && wparam == hook.callback as usize {
        if !hook.installed.get() {
            hook.install();
        }
        return 0;
    } else if message == WM_NCDESTROY {
        hook.detach();
    }
    unsafe { DefSubclassProc(hwnd, message, wparam, lparam) }
}

pub struct AppTray {
    hook: Rc<Hook>,
    attention: Attention,
}

impl AppTray {
    pub fn new(profile: &Profile, window: &Window, proxy: EventLoopProxy<Event>) -> Result<Self> {
        let hwnd = window.hwnd() as HWND;
        let hook = Rc::new(Hook {
            hwnd: Cell::new(hwnd),
            callback: registered_message("Keyhole.ProfileTray.v1")?,
            explorer_ready: registered_message("TaskbarCreated")?,
            id: profile.id.clone(),
            name: RefCell::new(profile.name.clone()),
            icons: RefCell::new(icon_pair(profile)?),
            badged: Cell::new(false),
            installed: Cell::new(false),
            snoozed_until: Cell::new(profile.snoozed_until),
            retries: Cell::new(0),
            proxy,
        });
        let reference = Rc::into_raw(hook.clone());
        if unsafe {
            SetWindowSubclass(
                hwnd,
                Some(tray_proc),
                hook.callback as usize,
                reference as usize,
            )
        } == 0
        {
            unsafe {
                drop(Rc::from_raw(reference));
            }
            return Err(io::Error::last_os_error()).context("无法注册应用的托盘回调");
        }
        hook.install();
        Ok(Self {
            hook,
            attention: Attention::default(),
        })
    }

    pub fn attention(&mut self) -> Result<()> {
        if let Some(balloon) = self.attention.start(Instant::now(), self.hook.is_snoozed()) {
            self.hook.update(true, balloon, false)?;
        }
        Ok(())
    }

    pub fn acknowledge(&mut self) -> Result<()> {
        if !self.attention.unread {
            return Ok(());
        }
        self.attention.clear();
        self.hook.update(false, false, true)
    }

    pub fn has_attention(&self) -> bool {
        self.attention.unread
    }

    pub fn set_snoozed_until(&mut self, until: Option<u64>) -> Result<()> {
        self.hook.snoozed_until.set(until);
        if self.hook.is_snoozed() {
            self.attention.stop_pulsing();
            return self.hook.update(self.attention.unread, false, true);
        }
        // A new alert may already have arrived after the deadline. Expiry updates
        // the tooltip without cancelling that alert or replaying an old one.
        self.hook.update(self.hook.badged.get(), false, false)
    }

    pub fn advance(&mut self, now: Instant) -> Result<()> {
        if let Some(badge) = self.attention.step(now) {
            self.hook.update(badge, false, false)?;
        }
        Ok(())
    }

    pub fn next_tick(&self) -> Option<Instant> {
        self.attention.next
    }

    pub fn reload_icon(&mut self, profile: &Profile) -> Result<()> {
        let pair = icon_pair(profile)?;
        let _previous = self.hook.icons.replace(pair);
        self.hook.name.replace(profile.name.clone());
        self.hook.update(self.hook.badged.get(), false, false)
    }
}

impl Drop for AppTray {
    fn drop(&mut self) {
        self.hook.detach();
    }
}

#[cfg(test)]
mod native_tests;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bounded_flash_ends_on_badge_and_repeated_attention_does_not_restart() {
        let now = Instant::now();
        let mut state = Attention::default();
        assert_eq!(state.start(now, false), Some(true));
        assert_eq!(state.step(now), None);
        for (i, badge) in [false, true, false, true].into_iter().enumerate() {
            let when = now + BLINK_INTERVAL * (i as u32 + 1);
            assert_eq!(state.start(when, false), None);
            assert_eq!(state.step(when), Some(badge));
        }
        assert!(state.unread && state.next.is_none());
        assert_eq!(state.start(now + BALLOON_COOLDOWN, false), Some(true));
        state.clear();
        assert!(!state.unread);
        assert_eq!(
            state.start(now + BALLOON_COOLDOWN + Duration::from_secs(3), false),
            Some(false)
        );
        state.clear();
        assert_eq!(state.start(now + 2 * BALLOON_COOLDOWN, false), Some(true));
    }

    #[test]
    fn snooze_leaves_a_static_unread_mark_and_unlocks_only_new_alerts() {
        let mut state = Attention::default();
        let now = Instant::now();
        assert_eq!(state.start(now, false), Some(true));
        state.stop_pulsing();
        assert!(state.unread);
        assert!(state.next.is_none());
        assert_eq!(state.step(now + BLINK_INTERVAL), None);
        assert_eq!(state.start(now, true), None);
        state.clear();
        assert_eq!(state.start(now, true), Some(false));
        assert!(state.unread && state.next.is_none());
        assert_eq!(state.start(now + Duration::from_secs(1), true), None);
        assert!(state.last_balloon.is_none());
        // A manual resume less than one cooldown after the earlier balloon
        // allows the next new event to notify even with an existing unread dot.
        assert_eq!(state.start(now + Duration::from_secs(2), false), Some(true));
    }

    #[test]
    fn windows_tip_truncates_on_character_boundaries() {
        let mut buf = [0; 4];
        write_text(&mut buf, "界面🙂");
        assert_eq!(String::from_utf16(&buf[..2]).unwrap(), "界面");
        assert_eq!(buf[2], 0);
    }
}
