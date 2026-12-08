use crate::{icons, profiles::Profile, remote, Event, Target};
use anyhow::{ensure, Result};
use std::collections::HashMap;
use tao::{
    dpi::LogicalSize,
    event_loop::EventLoopProxy,
    platform::windows::WindowBuilderExtWindows,
    window::{Window, WindowBuilder, WindowId},
};
use wry::WebView;

struct Preview {
    owner: String,
    generation: u64,
    web: WebView,
    window: Window,
}

impl Drop for Preview {
    fn drop(&mut self) {
        icons::release_window(&self.window);
    }
}

#[derive(Default)]
pub struct Previews(HashMap<WindowId, Preview>);

impl Previews {
    pub fn open(
        &mut self,
        profile: &Profile,
        generation: u64,
        ticket: &str,
        size: LogicalSize<u32>,
        target: &Target,
        events: &EventLoopProxy<Event>,
    ) -> Result<()> {
        ensure!(
            self.0.values().filter(|p| p.owner == profile.id).count() < 8,
            "请先关闭一个独立预览窗口"
        );
        let window = WindowBuilder::new()
            .with_title(format!("{} · 独立预览", profile.name))
            .with_visible(false)
            .with_always_on_top(profile.always_on_top)
            .with_inner_size(size)
            .with_window_icon(icons::window_icon(Some(profile)))
            .with_taskbar_icon(icons::taskbar_icon(Some(profile)))
            .build(target)?;
        let web = remote::open_preview(&window, profile, ticket, events.clone())?;
        icons::identify_window(profile, &window)?;
        window.set_visible(true);
        window.set_focus();
        self.0.insert(
            window.id(),
            Preview {
                owner: profile.id.clone(),
                generation,
                web,
                window,
            },
        );
        Ok(())
    }

    pub fn close(&mut self, id: WindowId) {
        self.0.remove(&id);
    }

    pub fn close_parent(&mut self, id: &str, generation: u64) {
        self.0
            .retain(|_, p| p.owner != id || p.generation != generation);
    }

    pub fn update_visibility(&self, id: WindowId) -> Result<()> {
        if let Some(p) = self.0.get(&id) {
            p.web
                .set_visible(!p.window.is_minimized() && p.window.is_visible())?;
        }
        Ok(())
    }
}
