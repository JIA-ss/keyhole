use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};
use tao::{event_loop::EventLoopProxy, window::Window};
use wry::{http::Response, NewWindowResponse, WebContext, WebView, WebViewBuilder};

use crate::{profiles::Profile, Event};

const DOCUMENT: &str = "khmanager://localhost/";
// Wry maps its custom protocol to this WebView2 URL on Windows. Every resource under the
// scheme is intercepted in-process. Only the root document has any content.
const WEBVIEW_DOCUMENT: &str = "http://khmanager.localhost/";

// This message can contain a password. Keep it out of diagnostics.
#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
pub enum Action {
    Ready,
    Open {
        id: String,
    },
    Shortcut {
        id: String,
    },
    StartMenu {
        id: String,
    },
    Delete {
        id: String,
    },
    Save {
        id: Option<String>,
        name: String,
        url: String,
        remember_login: bool,
        remember_password: bool,
        password: Option<String>,
        fit_window: bool,
        close_to_tray: bool,
    },
}

pub fn open(window: &Window, proxy: EventLoopProxy<Event>) -> Result<WebView> {
    let local = std::env::var_os("LOCALAPPDATA").context("找不到 Windows 本地应用目录")?;
    let dir = std::path::PathBuf::from(local)
        .join("KeyholeClient")
        .join("ManagerWebView2");
    std::fs::create_dir_all(&dir).context("无法建立管理页的浏览器目录")?;
    let mut context = WebContext::new(Some(dir));
    let html = include_str!("manager/page.html")
        .replace("/* MANAGER_CSS */", include_str!("manager/style.css"));
    let web = WebViewBuilder::new_with_web_context(&mut context)
        .with_incognito(true)
        .with_devtools(false)
        .with_general_autofill_enabled(false)
        .with_custom_protocol("khmanager".into(), move |_, request| {
            let found = request.method() == "GET" && *request.uri() == DOCUMENT;
            Response::builder()
                .status(if found { 200 } else { 404 })
                .header("Content-Type", "text/html; charset=utf-8")
                .header("Cache-Control", "no-store")
                .body(
                    if found {
                        html.as_bytes().to_vec()
                    } else {
                        Vec::new()
                    }
                    .into(),
                )
                .expect("fixed local manager response")
        })
        .with_url(DOCUMENT)
        .with_initialization_script(include_str!("manager/app.js"))
        .with_navigation_handler(|url| url == WEBVIEW_DOCUMENT)
        .with_new_window_req_handler(|_, _| NewWindowResponse::Deny)
        .with_download_started_handler(|_, _| false)
        .with_ipc_handler(move |request| {
            if *request.uri() != WEBVIEW_DOCUMENT || request.body().len() > 32 * 1024 {
                return;
            }
            if let Ok(action) = serde_json::from_str(request.body()) {
                let _ = proxy.send_event(Event::Manager(action));
            }
        })
        .build(window)?;
    Ok(web)
}

#[derive(Serialize)]
struct Entry<'a> {
    id: &'a str,
    name: &'a str,
    url: &'a str,
    remember_login: bool,
    remember_password: bool,
    fit_window: bool,
    close_to_tray: bool,
    opened: bool,
    icon: Option<String>,
}

pub fn refresh(
    web: &WebView,
    profiles: &[Profile],
    open_ids: &[String],
    error: Option<&str>,
) -> Result<()> {
    let entries: Vec<_> = profiles
        .iter()
        .map(|p| Entry {
            id: &p.id,
            name: &p.name,
            url: &p.url,
            remember_login: p.remember_login,
            remember_password: p.remember_password,
            fit_window: p.fit_window,
            close_to_tray: p.close_to_tray,
            opened: open_ids.contains(&p.id),
            icon: crate::icons::data_url(p),
        })
        .collect();
    let state = serde_json::to_string(&serde_json::json!({ "entries": entries, "error": error }))?;
    web.evaluate_script(&format!("window.keyholeRefresh?.({state})"))?;
    Ok(())
}

/// A refresh may come from another window while the editor is waiting for a save.
/// Only an acknowledgement of the originating command finishes that interaction.
pub fn completed(web: &WebView, action: &str) -> Result<()> {
    web.evaluate_script(&format!(
        "window.keyholeCompleted?.({})",
        serde_json::to_string(action)?
    ))?;
    Ok(())
}
