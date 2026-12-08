use super::*;
use tao::window::WindowId;

pub(super) fn valid_ticket(ticket: &str) -> bool {
    ticket.len() == 32
        && ticket
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

/// Use the parent's isolated WebView2 profile so the same-origin session cookie accompanies the
/// handshake. A preview receives no saved-password handler, file transfer bridge or window launcher.
pub fn open_preview(
    window: &Window,
    profile: &Profile,
    ticket: &str,
    proxy: EventLoopProxy<Event>,
) -> Result<WebView> {
    let mut url = Url::parse(&profile.url)?.join("/")?;
    anyhow::ensure!(
        url.scheme() == "https" && valid_ticket(ticket),
        "无效的独立预览地址"
    );
    let home = url.to_string();
    url.set_fragment(Some(&format!("window={ticket}")));
    let id: WindowId = window.id();
    let nav_events = proxy.clone();
    let nav_url = url.to_string();
    let ipc_home = home.clone();
    let mut context = WebContext::new(Some(profiles::data_dir(profile)?));
    let web = client_builder(&mut context, &url)
        .with_initialization_script(
            "if (self === top) { window.keyholeNativeWindows = true; addEventListener('keyhole-close-preview', () => window.ipc.postMessage('close-preview')); }",
        )
        .with_download_started_handler(|_, _| false)
        .with_navigation_handler(move |dest| {
            if dest == nav_url || dest == "about:blank" { return true; }
            let _ = nav_events.send_event(Event::ClosePreview(id));
            false
        })
        .with_ipc_handler(move |req| {
            if req.body() == "close-preview" && req.uri().path() == "/" &&
                profiles::same_origin(&ipc_home, &req.uri().to_string()) {
                let _ = proxy.send_event(Event::ClosePreview(id));
            }
        })
        .build(window)?;
    configure(
        &web,
        &home,
        Rc::new(ErrorPage {
            address: format!("https://keyhole-error.invalid/{}", uuid::Uuid::new_v4()),
            html: RefCell::new(None),
        }),
        Rc::new(Cell::new(false)),
        Rc::new(RefCell::new(None)),
    )?;
    web.load_url(url.as_str())?;
    Ok(web)
}
