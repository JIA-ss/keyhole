#![windows_subsystem = "windows"]

mod app_tray;
mod icons;
mod instance;
mod manager;
mod placement;
mod previews;
mod profiles;
mod remote;
mod window_chrome;

use anyhow::{anyhow, ensure, Result};
use instance::{Command, Instance};
use manager::Action;
use profiles::{Placement, Profile, Store};
use std::{
    collections::HashMap,
    time::{Duration, Instant},
};
use tao::{
    dpi::{LogicalSize, PhysicalPosition, PhysicalSize},
    event::{Event as TaoEvent, WindowEvent},
    event_loop::{ControlFlow, EventLoopBuilder, EventLoopProxy, EventLoopWindowTarget},
    platform::windows::WindowBuilderExtWindows,
    window::{Fullscreen, Window, WindowBuilder},
};
use tray_icon::{
    menu::{IconMenuItem, Menu, MenuEvent, MenuItem, PredefinedMenuItem, Submenu},
    MouseButton, MouseButtonState, TrayIcon, TrayIconBuilder, TrayIconEvent,
};
use wry::WebView;

pub enum Event {
    Manager(Action),
    Activation,
    Launch(Command),
    Tray(String),
    Fullscreen(String),
    WindowControl(String, u64, window_chrome::Command),
    OpenPreview(String, u64, String, LogicalSize<u32>),
    ClosePreviews(String, u64),
    ClosePreview(tao::window::WindowId),
    Corners(String, u64, Option<window_chrome::Corners>),
    Fit(String, LogicalSize<u32>, LogicalSize<u32>),
    Reconnect(String),
    Icon(String, u64, Vec<u8>),
    Attention(String, u64),
    SaveOffer(String, u64, remote::SaveOffer),
    Drag(String),
    GripDrag(String),
    Resize(String, tao::window::ResizeDirection),
    Closed(String, u64),
}

type Target = EventLoopWindowTarget<Event>;
const SNOOZE_SECONDS: u64 = 60 * 60;

struct Connection {
    tray: Option<app_tray::AppTray>,
    web: WebView,
    window: Window,
    frame: window_chrome::Frame,
    view_visible: bool,
    profile: Profile,
    last_maximized: bool,
    before_fullscreen: Option<Placement>,
    generation: u64,
    closing: Option<Instant>,
    after_close: Option<Event>,
    forget_session: bool,
}

impl Connection {
    // WebView2 needs its own visibility update when the top-level HWND is
    // hidden or minimized. The page then sends its existing pause/resume message.
    fn set_view_visible(&mut self, visible: bool) -> Result<()> {
        if self.view_visible != visible {
            self.web.set_visible(visible)?;
            self.view_visible = visible;
        }
        Ok(())
    }

    fn show(&mut self) -> Result<()> {
        self.set_view_visible(true)?;
        activate(&self.window, &self.web);
        self.sync_chrome();
        self.acknowledge()?;
        Ok(())
    }

    fn acknowledge(&mut self) -> Result<()> {
        if let Some(tray) = &mut self.tray {
            tray.acknowledge()?;
        }
        if !self.profile.close_to_tray {
            self.tray = None;
        }
        Ok(())
    }

    fn hide_to_tray(&mut self) -> Result<()> {
        self.update_maximized();
        self.set_view_visible(false)?;
        self.window.set_visible(false);
        Ok(())
    }

    fn update_maximized(&mut self) {
        if self.window.fullscreen().is_none()
            && !self.window.is_minimized()
            && self.window.is_visible()
        {
            self.last_maximized = placement::is_maximized(&self.window);
        }
    }

    fn sync_chrome(&mut self) {
        self.frame.update(&self.window, self.profile.borderless);
        let expanded = self.window.fullscreen().is_some() || placement::is_maximized(&self.window);
        let pinned = self.profile.always_on_top;
        let _ = self.web.evaluate_script(&format!(
            "if(window.keyholeWindowExpanded!=={expanded}||window.keyholeWindowPinned!=={pinned}){{
                window.keyholeWindowExpanded={expanded};
                window.keyholeWindowPinned={pinned};
                window.dispatchEvent(new Event('keyhole-window-state'));
            }}"
        ));
    }

    fn saved_placement(&self) -> Option<Placement> {
        if self.window.fullscreen().is_some() {
            self.before_fullscreen.clone()
        } else {
            placement::capture(&self.window, self.last_maximized)
        }
    }

    fn toggle_fullscreen(&mut self) {
        if self.window.fullscreen().is_some() {
            self.window.set_fullscreen(None);
            if let Some(saved) = self.before_fullscreen.take() {
                placement::restore(&self.window, &saved);
            }
        } else {
            self.update_maximized();
            self.before_fullscreen = self.saved_placement();
            self.window
                .set_fullscreen(Some(Fullscreen::Borderless(self.window.current_monitor())));
        }
    }
}

// WebView2 can keep files open briefly after its last controller is dropped.
// Keep the profile unavailable until cleanup succeeds, including during quit.
struct Cleanup {
    profile: Profile,
    next: Instant,
    deadline: Instant,
    after: Option<Event>,
}

struct App {
    manager_web: WebView,
    manager_window: Window,
    tray: TrayIcon,
    store: Store,
    instance: Instance,
    proxy: EventLoopProxy<Event>,
    connections: HashMap<String, Connection>,
    previews: previews::Previews,
    cleaning: HashMap<String, Cleanup>,
    exiting: bool,
    next_generation: u64,
}

fn activate(window: &Window, web: &WebView) {
    window.set_visible(true);
    window.set_minimized(false);
    window.set_focus();
    let _ = web.focus();
}

fn local_drag_pressed(window: &Window, from_grip: bool) -> bool {
    use tao::platform::windows::WindowExtWindows;
    use windows_sys::Win32::Foundation::POINT;
    use windows_sys::Win32::UI::{
        Input::KeyboardAndMouse::{GetAsyncKeyState, VK_LBUTTON, VK_MENU},
        WindowsAndMessaging::{GetCursorPos, GetForegroundWindow},
    };
    unsafe {
        if GetForegroundWindow() as isize != window.hwnd()
            || GetAsyncKeyState(i32::from(VK_LBUTTON)) >= 0
        {
            return false;
        }
        if !from_grip {
            return GetAsyncKeyState(i32::from(VK_MENU)) < 0;
        }
        let Ok(origin) = window.inner_position() else {
            return false;
        };
        let mut pointer = POINT::default();
        if GetCursorPos(&mut pointer) == 0 {
            return false;
        }
        let scale = window.scale_factor();
        let x = (f64::from(pointer.x)
            - f64::from(origin.x)
            - f64::from(window.inner_size().width) / 2.0)
            / scale;
        let y = (f64::from(pointer.y) - f64::from(origin.y)) / scale;
        x.abs() <= 27.0 && (1.0..=19.0).contains(&y)
    }
}

impl App {
    fn refresh(&self, error: Option<&str>) -> Result<()> {
        self.refresh_tray()?;
        let ids: Vec<_> = self.connections.keys().cloned().collect();
        manager::refresh(&self.manager_web, &self.store.profiles, &ids, error)
    }

    fn refresh_tray(&self) -> Result<()> {
        let menu = Menu::new();
        menu.append(&MenuItem::with_id("manager", "管理应用…", true, None))?;
        for p in &self.store.profiles {
            menu.append(&IconMenuItem::with_id(
                format!("open:{}", p.id),
                p.name.replace('&', "&&"),
                true,
                icons::menu_icon(p),
                None,
            ))?;
        }
        if !self.connections.is_empty() {
            let reconnect = Submenu::new("重新连接", true);
            let fullscreen = Submenu::new("切换全屏", true);
            let controls = Submenu::new("显示 / 隐藏工具栏（F10）", true);
            let frame = Submenu::new("窗口边框", true);
            let alerts = Submenu::new("应用提醒", true);
            let now = profiles::unix_seconds();
            for c in self.connections.values().filter(|c| c.closing.is_none()) {
                let name = c.profile.name.replace('&', "&&");
                let muted = c.profile.snoozed_until.is_some_and(|end| now < end);
                let (action, label) = app_tray::snooze_menu_action(muted);
                alerts.append(&MenuItem::with_id(
                    format!("{action}:{}", c.profile.id),
                    format!("{name} · {label}"),
                    true,
                    None,
                ))?;
                reconnect.append(&MenuItem::with_id(
                    format!("reload:{}", c.profile.id),
                    &name,
                    true,
                    None,
                ))?;
                fullscreen.append(&MenuItem::with_id(
                    format!("fullscreen:{}", c.profile.id),
                    &name,
                    true,
                    None,
                ))?;
                controls.append(&MenuItem::with_id(
                    format!("tools:{}", c.profile.id),
                    &name,
                    true,
                    None,
                ))?;
                let mode = if c.profile.borderless {
                    "显示边框"
                } else {
                    "切换无边框"
                };
                frame.append(&MenuItem::with_id(
                    format!("frame:{}", c.profile.id),
                    format!("{name} · {mode}"),
                    true,
                    None,
                ))?;
            }
            menu.append(&reconnect)?;
            menu.append(&fullscreen)?;
            menu.append(&controls)?;
            menu.append(&frame)?;
            menu.append(&alerts)?;
        }
        menu.append(&PredefinedMenuItem::separator())?;
        menu.append(&MenuItem::with_id("exit", "退出 Keyhole", true, None))?;
        self.tray.set_menu(Some(Box::new(menu)));
        Ok(())
    }

    fn set_snoozed_until(&mut self, id: &str, until: Option<u64>) -> Result<()> {
        let Some(c) = self.connections.get_mut(id).filter(|c| c.closing.is_none()) else {
            return Ok(());
        };
        self.store.set_snoozed_until(id, until)?;
        c.profile.snoozed_until = until;
        if let Some(tray) = &mut c.tray {
            tray.set_snoozed_until(until)?;
        }
        self.refresh_tray()
    }

    fn expire_snoozes(&mut self) -> Result<()> {
        let now = profiles::unix_seconds();
        let mut expired = false;
        for c in self.connections.values_mut() {
            if c.profile.snoozed_until.is_some_and(|end| end <= now) {
                c.profile.snoozed_until = None;
                if let Some(tray) = &mut c.tray {
                    tray.set_snoozed_until(None)?;
                }
                expired = true;
            }
        }
        if expired {
            self.refresh_tray()?;
        }
        Ok(())
    }

    fn next_snooze_tick(&self) -> Option<Instant> {
        let end = self
            .connections
            .values()
            .filter_map(|c| c.profile.snoozed_until)
            .min()?;
        let delay = end
            .saturating_sub(profiles::unix_seconds())
            .min(SNOOZE_SECONDS);
        Some(Instant::now() + Duration::from_secs(delay))
    }

    fn show_manager(&self) {
        activate(&self.manager_window, &self.manager_web);
    }

    fn profile(&self, id: &str) -> Result<&Profile> {
        self.store
            .profiles
            .iter()
            .find(|p| p.id == id)
            .ok_or_else(|| anyhow!("这个连接已删除。"))
    }

    fn open(&mut self, id: &str, target: &Target) -> Result<()> {
        ensure!(
            !self.cleaning.contains_key(id),
            "浏览器正在清理，请稍后重新打开。"
        );
        if let Some(c) = self.connections.get_mut(id) {
            ensure!(c.closing.is_none(), "窗口正在关闭，请稍后重新打开。");
            return c.show();
        }
        let p = self.profile(id)?.clone();
        if !p.remember_login {
            profiles::clear_data(&p)?;
        }
        let mut builder = WindowBuilder::new()
            .with_title(&p.name)
            .with_visible(false)
            .with_decorations(!p.borderless)
            .with_always_on_top(p.always_on_top)
            .with_window_icon(icons::window_icon(Some(&p)))
            .with_taskbar_icon(icons::taskbar_icon(Some(&p)))
            .with_inner_size(LogicalSize::new(1080., 720.));
        if let Some(s) = p.window.as_ref().filter(|s| !s.workspace_bounds) {
            let visible = target.available_monitors().any(|m| {
                let pos = m.position();
                let size = m.size();
                i64::from(s.x) + i64::from(s.width) > i64::from(pos.x) + 40
                    && i64::from(s.y) >= i64::from(pos.y) - 20
                    && i64::from(s.x) < i64::from(pos.x) + i64::from(size.width) - 40
                    && i64::from(s.y) < i64::from(pos.y) + i64::from(size.height) - 40
            });
            if visible {
                builder = builder
                    .with_position(PhysicalPosition::new(s.x, s.y))
                    .with_inner_size(PhysicalSize::new(
                        s.width.clamp(240, 8192),
                        s.height.clamp(160, 8192),
                    ));
            }
            builder = builder.with_maximized(s.maximized);
        }
        let window = builder.build(target)?;
        window_chrome::Frame::border(&window, p.borderless);
        self.next_generation += 1;
        let web = remote::open(
            &window,
            &p,
            &profiles::data_dir(&p)?,
            self.proxy.clone(),
            self.next_generation,
        )?;
        icons::identify_window(&p, &window)?;
        let tray = if p.close_to_tray {
            Some(app_tray::AppTray::new(&p, &window, self.proxy.clone())?)
        } else {
            None
        };
        activate(&window, &web);
        if let Some(s) = p.window.as_ref().filter(|s| s.workspace_bounds) {
            // Apply the restore state after Tao has finished its initial visibility transition.
            placement::restore(&window, s);
        }
        let last_maximized = placement::is_maximized(&window);
        self.connections.insert(
            id.to_owned(),
            Connection {
                tray,
                web,
                window,
                frame: window_chrome::Frame::default(),
                view_visible: true,
                profile: p,
                last_maximized,
                before_fullscreen: None,
                closing: None,
                after_close: None,
                forget_session: false,
                generation: self.next_generation,
            },
        );
        self.refresh(None)
    }

    fn close(&mut self, id: &str, after: Option<Event>) -> Result<()> {
        let Some(c) = self.connections.get_mut(id) else {
            return Ok(());
        };
        ensure!(c.closing.is_none(), "窗口正在关闭。");
        if let Some(saved) = self.store.profiles.iter_mut().find(|p| p.id == id) {
            if let Some(latest) = c.saved_placement() {
                saved.window = Some(latest);
            }
        }
        c.closing = Some(Instant::now() + Duration::from_secs(8));
        self.previews.close_parent(id, c.generation);
        c.after_close = after;
        // Always finish teardown, including after a browser-process failure.
        let _ = c.set_view_visible(false);
        c.window.set_visible(false);
        let proxy = self.proxy.clone();
        let key = id.to_owned();
        let generation = c.generation;
        if remote::prepare_close(&c.web, &c.profile, move || {
            let _ = proxy.send_event(Event::Closed(key, generation));
        })
        .is_err()
        {
            c.forget_session = true;
            let _ = self
                .proxy
                .send_event(Event::Closed(id.to_owned(), generation));
        }
        Ok(())
    }

    fn closed(&mut self, id: &str, generation: u64, timed_out: bool) -> Result<()> {
        if !self
            .connections
            .get(id)
            .is_some_and(|c| c.closing.is_some() && c.generation == generation)
        {
            return Ok(());
        }
        let c = self.connections.remove(id).unwrap();
        drop(c.tray);
        drop(c.web);
        icons::release_window(&c.window);
        drop(c.window);
        if !c.profile.remember_login || c.forget_session || timed_out {
            let now = Instant::now();
            self.cleaning.insert(
                id.to_owned(),
                Cleanup {
                    profile: c.profile,
                    after: c.after_close,
                    next: now,
                    deadline: now + Duration::from_secs(10),
                },
            );
            self.retry_cleanup()
        } else {
            self.finish_close(c.after_close)
        }
    }

    fn finish_close(&self, after: Option<Event>) -> Result<()> {
        self.store.save()?;
        if !self.exiting {
            if let Some(event) = after {
                let _ = self.proxy.send_event(event);
            }
            self.refresh(None)?;
        }
        Ok(())
    }

    fn retry_cleanup(&mut self) -> Result<()> {
        let now = Instant::now();
        let due: Vec<_> = self
            .cleaning
            .iter()
            .filter(|(_, s)| s.next <= now)
            .map(|(id, _)| id.clone())
            .collect();
        for id in due {
            let s = self.cleaning.get_mut(&id).unwrap();
            match profiles::clear_data(&s.profile) {
                Ok(()) => {
                    let s = self.cleaning.remove(&id).unwrap();
                    self.finish_close(s.after)?;
                }
                Err(_) if now < s.deadline => s.next = now + Duration::from_millis(200),
                Err(err) => {
                    self.cleaning.remove(&id);
                    return Err(err);
                }
            }
        }
        Ok(())
    }

    fn action(&mut self, action: Action, target: &Target) -> Result<()> {
        let affected = match &action {
            Action::Delete { id } | Action::Save { id: Some(id), .. } => Some(id.clone()),
            _ => None,
        };
        if let Some(id) = &affected {
            ensure!(
                !self.cleaning.contains_key(id),
                "正在清理连接，请稍后再试。"
            );
            if let Some(c) = self.connections.get(id) {
                ensure!(c.closing.is_none(), "窗口正在关闭。");
                let keep_open = match &action {
                    Action::Save {
                        name,
                        url,
                        remember_login,
                        remember_password,
                        password,
                        ..
                    } => {
                        profiles::normalized_url(url)?.as_str() == c.profile.url
                            && name.trim() == c.profile.name
                            && *remember_login == c.profile.remember_login
                            && *remember_password == c.profile.remember_password
                            && password.as_deref().is_none_or(str::is_empty)
                    }
                    _ => false,
                };
                if !keep_open {
                    return self.close(id, Some(Event::Manager(action)));
                }
            }
        }
        let completed = match &action {
            Action::Save { .. } => Some("save"),
            Action::Delete { .. } => Some("delete"),
            Action::Shortcut { .. } => Some("shortcut"),
            Action::StartMenu { .. } => Some("start_menu"),
            _ => None,
        };
        let mut shortcut_warning = None;
        match action {
            Action::Ready => (),
            Action::Open { id } => return self.open(&id, target),
            Action::Shortcut { id } => icons::shortcut(self.profile(&id)?)?,
            Action::StartMenu { id } => icons::start_menu_shortcut(self.profile(&id)?)?,
            Action::Delete { id } => {
                let old = self.profile(&id)?.clone();
                // A locked shell entry can be retried from the same manager row.
                icons::forget(&old)?;
                self.store.remove(&id)?;
            }
            Action::Save {
                id,
                name,
                url,
                remember_login,
                remember_password,
                password,
                fit_window,
                close_to_tray,
            } => {
                let old = id.as_deref().and_then(|k| self.profile(k).ok()).cloned();
                let live = id.as_deref().and_then(|key| self.connections.get_mut(key));
                // Prepare the shell entry first. A failed disk commit drops this temporary entry
                // without changing the live connection's settings, geometry or visibility.
                let new_tray =
                    match &live {
                        Some(c) if close_to_tray && c.tray.is_none() => Some(
                            app_tray::AppTray::new(&c.profile, &c.window, self.proxy.clone())?,
                        ),
                        _ => None,
                    };
                let saved = self.store.upsert_with_preferences(
                    id.as_deref(),
                    &name,
                    &url,
                    remember_login,
                    password.as_deref(),
                    remember_password,
                    Some(fit_window),
                    Some(close_to_tray),
                )?;
                if let Some(c) = live {
                    if let Some(tray) = new_tray {
                        c.tray = Some(tray);
                    } else if !close_to_tray
                        && c.window.is_visible()
                        && !c.tray.as_ref().is_some_and(|tray| tray.has_attention())
                    {
                        c.tray = None;
                    }
                    c.profile.close_to_tray = close_to_tray;
                    let refit = fit_window && !c.profile.fit_window;
                    c.profile.fit_window = fit_window;
                    if refit && c.view_visible {
                        // A resize or the next document load will retry if Chromium is recovering.
                        let _ = c
                            .web
                            .evaluate_script("window.dispatchEvent(new Event('keyhole-refit'))");
                    }
                }
                if let Some(old) = old {
                    let updated = self.profile(&saved)?;
                    if old.name != updated.name || !profiles::same_origin(&old.url, &updated.url) {
                        if let Err(error) = icons::refresh_shortcuts_after_edit(&old, updated) {
                            // The connection settings have already committed. Finish the edit
                            // and show any separate Shell update failure outside the dialog.
                            shortcut_warning =
                                Some(format!("连接已保存，更新快捷方式时遇到问题：{error}"));
                        }
                    }
                }
            }
        }
        self.refresh(None)?;
        if let Some(action) = completed {
            manager::completed(&self.manager_web, action)?;
        }
        if let Some(warning) = shortcut_warning {
            self.refresh(Some(&warning))?;
        }
        Ok(())
    }

    fn handle(&mut self, event: Event, target: &Target) -> Result<()> {
        if self.exiting && !matches!(event, Event::Closed(..)) {
            return Ok(());
        }
        match event {
            Event::OpenPreview(id, generation, ticket, size) => {
                if let Some(c) = self
                    .connections
                    .get(&id)
                    .filter(|c| c.generation == generation && c.closing.is_none() && c.view_visible)
                {
                    self.previews.open(
                        &c.profile,
                        generation,
                        &ticket,
                        size,
                        target,
                        &self.proxy,
                    )?;
                }
            }
            Event::ClosePreviews(id, generation) => self.previews.close_parent(&id, generation),
            Event::ClosePreview(id) => self.previews.close(id),
            Event::Manager(action) => self.action(action, target)?,
            Event::Launch(Command::Open(id)) => self.open(&id, target)?,
            Event::Launch(Command::Manager) => self.show_manager(),
            Event::Activation => {
                for launch in self.instance.drain()? {
                    self.handle(Event::Launch(launch), target)?;
                }
            }
            Event::Tray(id) if id == "manager" => self.show_manager(),
            Event::Tray(id) if id == "exit" => {
                self.exiting = true;
                self.manager_window.set_visible(false);
                for key in self.connections.keys().cloned().collect::<Vec<_>>() {
                    if self.connections[&key].closing.is_none() {
                        self.close(&key, None)?;
                    }
                }
            }
            Event::Tray(key) => {
                if let Some(id) = key.strip_prefix("open:") {
                    self.open(id, target)?;
                } else if let Some(id) = key.strip_prefix("snooze:") {
                    self.set_snoozed_until(id, Some(profiles::unix_seconds() + SNOOZE_SECONDS))?;
                } else if let Some(id) = key.strip_prefix("resume-alerts:") {
                    self.set_snoozed_until(id, None)?;
                } else if let Some(id) = key.strip_prefix("hide:") {
                    if let Some(c) = self.connections.get_mut(id).filter(|c| c.closing.is_none()) {
                        c.hide_to_tray()?;
                    }
                } else if let Some(id) = key.strip_prefix("disconnect:") {
                    if self
                        .connections
                        .get(id)
                        .is_some_and(|c| c.closing.is_none())
                    {
                        self.close(id, None)?;
                    }
                } else if let Some(id) = key.strip_prefix("reload:") {
                    self.handle(Event::Reconnect(id.to_string()), target)?;
                } else if let Some(id) = key.strip_prefix("fullscreen:") {
                    self.handle(Event::Fullscreen(id.to_string()), target)?;
                } else if let Some(id) = key.strip_prefix("tools:") {
                    if let Some(c) = self.connections.get_mut(id).filter(|c| c.closing.is_none()) {
                        c.show()?;
                        c.web.evaluate_script("window.keyholeToggleToolbar?.()")?;
                    }
                } else if let Some(id) = key.strip_prefix("frame:") {
                    if let Some(c) = self.connections.get_mut(id) {
                        c.profile.borderless = !c.profile.borderless;
                        c.window.set_decorations(!c.profile.borderless);
                        window_chrome::Frame::border(&c.window, c.profile.borderless);
                        c.sync_chrome();
                        if let Some(p) = self.store.profiles.iter_mut().find(|p| p.id == id) {
                            p.borderless = c.profile.borderless;
                        }
                        self.store.save()?;
                        self.refresh(None)?;
                    }
                }
            }
            Event::Closed(id, generation) => self.closed(&id, generation, false)?,
            Event::Fullscreen(id) => {
                if let Some(c) = self.connections.get_mut(&id) {
                    c.toggle_fullscreen();
                    c.sync_chrome();
                }
            }
            Event::WindowControl(id, generation, cmd) => {
                if let Some(c) = self
                    .connections
                    .get_mut(&id)
                    .filter(|c| c.closing.is_none() && c.generation == generation && c.view_visible)
                {
                    match cmd {
                        window_chrome::Command::ReadState => c.sync_chrome(),
                        window_chrome::Command::TogglePin => {
                            let pinned = !c.profile.always_on_top;
                            self.store.set_always_on_top(&id, pinned)?;
                            c.profile.always_on_top = pinned;
                            c.window.set_always_on_top(pinned);
                            c.sync_chrome();
                        }
                        window_chrome::Command::Minimize => c.window.set_minimized(true),
                        window_chrome::Command::Maximize => {
                            if c.window.fullscreen().is_some() {
                                c.toggle_fullscreen();
                            } else {
                                c.window.set_maximized(!placement::is_maximized(&c.window));
                            }
                            c.sync_chrome();
                        }
                        window_chrome::Command::Close if c.profile.close_to_tray => {
                            c.hide_to_tray()?
                        }
                        window_chrome::Command::Close => self.close(&id, None)?,
                    }
                }
            }
            Event::Corners(id, generation, corners) => {
                if let Some(c) = self
                    .connections
                    .get_mut(&id)
                    .filter(|c| c.generation == generation && c.closing.is_none())
                {
                    c.frame.corners = corners;
                    c.sync_chrome();
                }
            }
            Event::Drag(ref id) | Event::GripDrag(ref id) => {
                if let Some(c) = self.connections.get(id) {
                    if c.closing.is_none()
                        && local_drag_pressed(&c.window, matches!(event, Event::GripDrag(_)))
                        && c.window.fullscreen().is_none()
                    {
                        c.window.drag_window()?;
                    }
                }
            }
            Event::Resize(id, direction) => {
                if let Some(c) = self.connections.get(&id) {
                    if c.closing.is_none()
                        && local_drag_pressed(&c.window, false)
                        && c.window.fullscreen().is_none()
                        && !placement::is_maximized(&c.window)
                    {
                        c.window.drag_resize_window(direction)?;
                    }
                }
            }
            Event::Fit(id, size, viewport) => {
                if let Some(c) = self.connections.get(&id) {
                    let now = c
                        .window
                        .inner_size()
                        .to_logical::<u32>(c.window.scale_factor());
                    if c.view_visible
                        && c.closing.is_none()
                        && c.profile.fit_window
                        && c.window.fullscreen().is_none()
                        && !placement::is_maximized(&c.window)
                        // A resize derived from the old fullscreen or monitor dimensions
                        // may arrive after the native window has already been restored.
                        && now.width.abs_diff(viewport.width) <= 1
                        && now.height.abs_diff(viewport.height) <= 1
                    {
                        c.window.set_inner_size(size);
                    }
                }
            }
            Event::Reconnect(id) => {
                if self
                    .connections
                    .get(&id)
                    .is_some_and(|c| c.closing.is_none())
                {
                    self.close(&id, Some(Event::Launch(Command::Open(id.clone()))))?;
                }
            }
            Event::Icon(id, generation, bytes) => {
                use tao::platform::windows::WindowExtWindows;
                if let Some(c) = self.connections.get_mut(&id) {
                    if c.generation == generation
                        && c.closing.is_none()
                        && icons::store_icon(&c.profile, &bytes)?
                    {
                        c.window
                            .set_window_icon(icons::window_icon(Some(&c.profile)));
                        c.window
                            .set_taskbar_icon(icons::taskbar_icon(Some(&c.profile)));
                        if let Some(tray) = &mut c.tray {
                            tray.reload_icon(&c.profile)?;
                        }
                        self.refresh(None)?;
                    }
                }
            }
            Event::SaveOffer(id, generation, offer) => {
                if let Some(c) = self.connections.get(&id) {
                    if c.generation == generation && c.closing.is_none() && c.view_visible {
                        offer.choose(&c.window, &c.web)?;
                    }
                }
            }
            Event::Attention(id, generation) => {
                use tao::platform::windows::WindowExtWindows;
                if let Some(c) = self.connections.get_mut(&id) {
                    let foreground = unsafe {
                        windows_sys::Win32::UI::WindowsAndMessaging::GetForegroundWindow()
                    };
                    if c.closing.is_none()
                        && c.generation == generation
                        && !(c.view_visible && foreground as isize == c.window.hwnd())
                    {
                        if c.tray.is_none() {
                            c.tray = Some(app_tray::AppTray::new(
                                &c.profile,
                                &c.window,
                                self.proxy.clone(),
                            )?);
                        }
                        if let Some(tray) = &mut c.tray {
                            tray.attention()?;
                        }
                    }
                }
            }
        }
        Ok(())
    }
}

fn run() -> Result<()> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let command = instance::command(&args)?;
    let Some(instance) = Instance::acquire(&command)? else {
        return Ok(());
    };
    let store = Store::load()?;
    // Repair the targets of previously added shortcuts when the EXE has moved.
    for profile in &store.profiles {
        let _ = icons::sync_shortcuts(profile);
    }
    let event_loop = EventLoopBuilder::<Event>::with_user_event().build();
    let proxy = event_loop.create_proxy();
    let manager_window = WindowBuilder::new()
        .with_title("Keyhole · 应用连接")
        .with_window_icon(icons::window_icon(None))
        .with_taskbar_icon(icons::taskbar_icon(None))
        .with_visible(false)
        .with_inner_size(LogicalSize::new(940., 630.))
        .with_min_inner_size(LogicalSize::new(480., 400.))
        .build(&event_loop)?;
    let manager_web = manager::open(&manager_window, proxy.clone())?;
    let tray = TrayIconBuilder::new()
        .with_icon(icons::tray_icon()?)
        .with_tooltip("Keyhole · 应用连接")
        .with_menu_on_left_click(false)
        .build()?;
    let mp = proxy.clone();
    MenuEvent::set_event_handler(Some(move |e: MenuEvent| {
        let _ = mp.send_event(Event::Tray(e.id.0));
    }));
    let tp = proxy.clone();
    TrayIconEvent::set_event_handler(Some(move |e: TrayIconEvent| {
        if matches!(
            e,
            TrayIconEvent::Click {
                button: MouseButton::Left,
                button_state: MouseButtonState::Up,
                ..
            }
        ) {
            let _ = tp.send_event(Event::Tray("manager".into()));
        }
    }));
    instance.listen(proxy.clone())?;
    let mut app = App {
        manager_web,
        manager_window,
        tray,
        store,
        instance,
        proxy: proxy.clone(),
        connections: HashMap::new(),
        previews: previews::Previews::default(),
        cleaning: HashMap::new(),
        exiting: false,
        next_generation: 0,
    };
    app.refresh(None)?;
    let _ = proxy.send_event(Event::Launch(command));
    event_loop.run(move |event, target, flow| {
        let result = match event {
            TaoEvent::UserEvent(e) => app.handle(e, target),
            TaoEvent::WindowEvent {
                event: WindowEvent::CloseRequested,
                window_id,
                ..
            } if window_id == app.manager_window.id() => {
                app.manager_window.set_visible(false);
                Ok(())
            }
            TaoEvent::WindowEvent {
                event: WindowEvent::CloseRequested,
                window_id,
                ..
            } => {
                app.previews.close(window_id);
                if let Some((id, c)) = app
                    .connections
                    .iter_mut()
                    .find(|(_, c)| c.window.id() == window_id)
                {
                    if c.profile.close_to_tray {
                        c.hide_to_tray()
                    } else {
                        let id = id.clone();
                        app.close(&id, None)
                    }
                } else {
                    Ok(())
                }
            }
            TaoEvent::WindowEvent {
                event: WindowEvent::Resized(_),
                window_id,
                ..
            } => {
                if let Some(c) = app
                    .connections
                    .values_mut()
                    .find(|c| c.window.id() == window_id)
                {
                    let visible =
                        c.closing.is_none() && c.window.is_visible() && !c.window.is_minimized();
                    c.update_maximized();
                    c.sync_chrome();
                    c.set_view_visible(visible)
                } else {
                    app.previews.update_visibility(window_id)
                }
            }
            TaoEvent::WindowEvent {
                event: WindowEvent::Focused(true),
                window_id,
                ..
            } => {
                if let Some(c) = app
                    .connections
                    .values_mut()
                    .find(|c| c.window.id() == window_id)
                {
                    let _ = c.web.focus();
                    c.acknowledge()
                } else {
                    Ok(())
                }
            }
            TaoEvent::NewEvents(_) => {
                let expired: Vec<_> = app
                    .connections
                    .iter()
                    .filter(|(_, c)| c.closing.is_some_and(|t| Instant::now() >= t))
                    .map(|(id, c)| (id.clone(), c.generation))
                    .collect();
                expired
                    .into_iter()
                    .try_for_each(|(id, g)| app.closed(&id, g, true))
                    .and_then(|()| app.retry_cleanup())
                    .and_then(|()| app.expire_snoozes())
                    .and_then(|()| {
                        let now = Instant::now();
                        app.connections
                            .values_mut()
                            .filter_map(|c| c.tray.as_mut())
                            .filter(|tray| tray.next_tick().is_some_and(|deadline| deadline <= now))
                            .try_for_each(|tray| tray.advance(now))
                    })
            }
            _ => Ok(()),
        };
        if let Err(e) = result {
            app.show_manager();
            let _ = app.refresh(Some(&e.to_string()));
        }
        *flow = if app.exiting && app.connections.is_empty() && app.cleaning.is_empty() {
            ControlFlow::Exit
        } else if let Some(t) = app
            .connections
            .values()
            .filter_map(|c| c.closing)
            .chain(app.cleaning.values().map(|s| s.next))
            .chain(app.next_snooze_tick())
            .chain(
                app.connections
                    .values()
                    .filter_map(|c| c.tray.as_ref()?.next_tick()),
            )
            .min()
        {
            ControlFlow::WaitUntil(t)
        } else {
            ControlFlow::Wait
        };
    })
}

fn main() {
    if let Err(e) = run() {
        let message: Vec<_> = format!("Keyhole 无法启动。\n\n{e:#}")
            .encode_utf16()
            .chain(Some(0))
            .collect();
        let title: Vec<_> = "Keyhole".encode_utf16().chain(Some(0)).collect();
        unsafe {
            windows_sys::Win32::UI::WindowsAndMessaging::MessageBoxW(
                std::ptr::null_mut(),
                message.as_ptr(),
                title.as_ptr(),
                0x10,
            );
        }
    }
}
