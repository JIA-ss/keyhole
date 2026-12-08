use crate::{
    profiles::{self, Profile},
    Event,
};
use anyhow::{Context, Result};
use base64::{engine::general_purpose::STANDARD, Engine};
use std::{
    cell::{Cell, RefCell},
    path::Path,
    rc::Rc,
};
use tao::{event_loop::EventLoopProxy, platform::windows::WindowExtWindows, window::Window};
use url::Url;
use webview2_com::{Microsoft::Web::WebView2::Win32::*, *};
use windows::{
    core::{w, Interface, BOOL, HSTRING, PWSTR},
    Win32::{System::Com::STREAM_SEEK_SET, UI::Shell::SHCreateMemStream},
};
use wry::{
    NewWindowResponse, PermissionResponse, WebContext, WebView, WebViewBuilder,
    WebViewBuilderExtWindows, WebViewExtWindows,
};

mod cookies;
mod downloads;
mod preview;
pub use downloads::SaveOffer;
pub use preview::open_preview;

// Executed only in the top-level frame. The native receiver checks the sending origin again.
const WINDOW_HOOKS: &str = include_str!("remote/window.js");

fn client_builder<'a>(context: &'a mut WebContext, url: &Url) -> WebViewBuilder<'a> {
    WebViewBuilder::new_with_web_context(context)
        .with_browser_accelerator_keys(false)
        .with_default_context_menus(false)
        .with_devtools(false)
        .with_browser_extensions_enabled(false)
        .with_additional_browser_args(browser_flags(url))
        .with_permission_handler(|_| PermissionResponse::Deny)
        .with_new_window_req_handler(|_, _| NewWindowResponse::Deny)
}

pub fn open(
    window: &Window,
    profile: &Profile,
    data_dir: &Path,
    proxy: EventLoopProxy<Event>,
    generation: u64,
) -> Result<WebView> {
    let url = Url::parse(&profile.url)?;
    let home = profile.url.clone();
    let ipc_home = home.clone();
    let id = profile.id.clone();
    let events = proxy.clone();
    let hwnd = window.hwnd();
    let control_channel = format!("window-control:{}:", uuid::Uuid::new_v4());
    let allow_error = Rc::new(ErrorPage {
        address: format!("https://keyhole-error.invalid/{}", uuid::Uuid::new_v4()),
        html: RefCell::new(None),
    });
    let error_window_uri = allow_error.address.clone();
    let downloads = downloads::Downloads::new(&url);
    let download_ipc = downloads.clone();
    let mut context = WebContext::new(Some(data_dir.to_owned()));
    let web = client_builder(&mut context, &url)
        .with_initialization_script(
            WINDOW_HOOKS.replace("__KEYHOLE_WINDOW_COMMAND__", &control_channel),
        )
        .with_initialization_script(include_str!("remote/corners.js"))
        .with_initialization_script(downloads.script()?)
        .with_ipc_handler(move |req| {
            let uri = req.uri().to_string();
            let msg = req.body();
            if !(profiles::same_origin(&ipc_home, &uri)
                || uri == error_window_uri && msg.starts_with(&control_channel))
            {
                return;
            }
            if msg.len() > ICON_MAX * 4 / 3 + 16 {
                return;
            }
            if req.uri().path() == "/"
                && download_ipc.handle_click(msg, hwnd, &id, generation, &events)
            {
                return;
            }
            if req.uri().path() == "/" && profiles::same_origin(&ipc_home, &uri) {
                if let Some((ticket, size)) = msg
                    .strip_prefix("open-preview:")
                    .and_then(|s| s.split_once('@'))
                    .filter(|(ticket, _)| preview::valid_ticket(ticket))
                    .and_then(|(ticket, size)| Some((ticket, parse_window_size(size)?)))
                {
                    let _ = events.send_event(Event::OpenPreview(
                        id.clone(),
                        generation,
                        ticket.to_owned(),
                        size,
                    ));
                    return;
                }
                if msg == "close-previews" {
                    let _ = events.send_event(Event::ClosePreviews(id.clone(), generation));
                    return;
                }
            }
            if let Some(action) = msg.strip_prefix(&control_channel) {
                use crate::window_chrome::Command;
                let cmd = match action {
                    "state" => Command::ReadState,
                    "pin" => Command::TogglePin,
                    "minimize" => Command::Minimize,
                    "maximize" => Command::Maximize,
                    "close" => Command::Close,
                    _ => return,
                };
                let _ = events.send_event(Event::WindowControl(id.clone(), generation, cmd));
            } else if let Some(shape) = msg
                .strip_prefix("corners:")
                .filter(|_| req.uri().path() == "/")
            {
                let corners = crate::window_chrome::Corners::parse(shape);
                if shape == "clear" || corners.is_some() {
                    let _ = events.send_event(Event::Corners(id.clone(), generation, corners));
                }
            } else if msg == "attention" && req.uri().path() == "/" {
                let _ = events.send_event(Event::Attention(id.clone(), generation));
            } else if msg == "fullscreen" {
                let _ = events.send_event(Event::Fullscreen(id.clone()));
            } else if msg == "drag" {
                let _ = events.send_event(Event::Drag(id.clone()));
            } else if msg == "drag-grip" {
                let _ = events.send_event(Event::GripDrag(id.clone()));
            } else if let Some(edge) = msg.strip_prefix("resize:") {
                use tao::window::ResizeDirection::*;
                let direction = match edge {
                    "n" => North,
                    "ne" => NorthEast,
                    "e" => East,
                    "se" => SouthEast,
                    "s" => South,
                    "sw" => SouthWest,
                    "w" => West,
                    "nw" => NorthWest,
                    _ => return,
                };
                let _ = events.send_event(Event::Resize(id.clone(), direction));
            } else if let Some(size) = msg.strip_prefix("fit:") {
                if let Some((target, viewport)) =
                    size.split_once('@').and_then(|(target, viewport)| {
                        Some((parse_window_size(target)?, parse_window_size(viewport)?))
                    })
                {
                    let _ = events.send_event(Event::Fit(id.clone(), target, viewport));
                }
            } else if let Some(data) = msg.strip_prefix("icon:") {
                if req.uri().path() == "/" {
                    if let Ok(bytes) = STANDARD.decode(data) {
                        if valid_icon_header(&bytes) {
                            let _ = events.send_event(Event::Icon(id.clone(), generation, bytes));
                        }
                    }
                }
            }
        })
        .build(window)
        .context("无法创建 WebView2 窗口，请确认已安装 Edge WebView2 Runtime")?;
    // Install every boundary before issuing the first network request.
    downloads.install(&web)?;
    let loading_id = profile.id.clone();
    let loading_events = proxy.clone();
    unsafe {
        web.webview().add_ContentLoading(
            &ContentLoadingEventHandler::create(Box::new(move |_, _| {
                let _ =
                    loading_events.send_event(Event::ClosePreviews(loading_id.clone(), generation));
                let _ =
                    loading_events.send_event(Event::Corners(loading_id.clone(), generation, None));
                Ok(())
            })),
            &mut 0,
        )?;
    }
    let auto_post = Rc::new(Cell::new(false));
    let pending = Rc::new(RefCell::new(None));
    configure(
        &web,
        &home,
        allow_error.clone(),
        auto_post.clone(),
        pending.clone(),
    )?;
    on_navigation(
        &web,
        profile.clone(),
        allow_error,
        auto_post,
        pending,
        proxy,
    )?;
    web.load_url(&home)?;
    Ok(web)
}

fn parse_window_size(value: &str) -> Option<tao::dpi::LogicalSize<u32>> {
    let (width, height) = value.split_once('x')?;
    let size = tao::dpi::LogicalSize::new(width.parse().ok()?, height.parse().ok()?);
    ((1..=8192).contains(&size.width) && (1..=8192).contains(&size.height)).then_some(size)
}

const ICON_MAX: usize = 128 * 1024;
fn valid_icon_header(bytes: &[u8]) -> bool {
    if bytes.len() < 33
        || bytes.len() > ICON_MAX
        || &bytes[..8] != b"\x89PNG\r\n\x1a\n"
        || &bytes[12..16] != b"IHDR"
    {
        return false;
    }
    let w = u32::from_be_bytes(bytes[16..20].try_into().unwrap());
    let h = u32::from_be_bytes(bytes[20..24].try_into().unwrap());
    (64..=128).contains(&w) && (64..=128).contains(&h)
}

fn browser_flags(url: &Url) -> String {
    let mut flags = "--disable-background-networking --disable-component-update --disable-domain-reliability --disable-sync --no-first-run --no-pings --disable-breakpad --disable-gpu-shader-disk-cache --disk-cache-size=1 --disable-features=msSmartScreenProtection,msEdgeTranslate,Translate,AutofillServerCommunication,OptimizationHints,MediaRouter".to_owned();
    if let Some(host) = url.host_str().filter(|h| {
        h.bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-' | b'_'))
    }) {
        flags.push_str(&format!(
            " --host-resolver-rules=\"MAP * ~NOTFOUND , EXCLUDE {host}\""
        ));
    }
    flags
}

fn read_string(
    get: impl FnOnce(*mut PWSTR) -> windows::core::Result<()>,
) -> windows::core::Result<String> {
    let mut text = PWSTR::null();
    get(&mut text)?;
    Ok(take_pwstr(text))
}

fn allowed_resource(home: &str, uri: &str) -> bool {
    if let Some(rest) = uri.strip_prefix("wss://") {
        return profiles::same_origin(home, &format!("https://{rest}"));
    }
    if let Some(rest) = uri.strip_prefix("ws://") {
        return profiles::same_origin(home, &format!("http://{rest}"));
    }
    uri.starts_with("data:")
        || uri.starts_with("blob:")
        || uri == "about:blank"
        || profiles::same_origin(home, uri)
}

fn configure(
    web: &WebView,
    home: &str,
    allow_error: Rc<ErrorPage>,
    posting: Rc<Cell<bool>>,
    pending: Rc<RefCell<Option<SignIn>>>,
) -> Result<()> {
    let core = web.webview();
    let env = web.environment();
    let navigation_home = home.to_owned();
    let login_redirect = posting.clone();
    let error_page = allow_error.clone();
    let error_response = allow_error.clone();
    let certificate_error = allow_error.clone();
    let certificate_home = home.to_owned();
    let frame_home = home.to_owned();
    let resource_home = home.to_owned();
    let login_url = Url::parse(home)?.join("/login")?.to_string();
    unsafe {
        let settings = core.Settings()?;
        settings.SetIsStatusBarEnabled(false)?;
        settings.SetIsZoomControlEnabled(false)?;
        settings.SetAreHostObjectsAllowed(false)?;
        settings.SetAreDefaultScriptDialogsEnabled(false)?;
        settings.SetIsBuiltInErrorPageEnabled(false)?;
        if let Ok(s) = settings.cast::<ICoreWebView2Settings4>() {
            s.SetIsPasswordAutosaveEnabled(false)?;
            s.SetIsGeneralAutofillEnabled(false)?;
        }
        if let Ok(s) = settings.cast::<ICoreWebView2Settings5>() {
            s.SetIsPinchZoomEnabled(false)?;
        }
        if let Ok(s) = settings.cast::<ICoreWebView2Settings6>() {
            s.SetIsSwipeNavigationEnabled(false)?;
        }
        if let Ok(s) = settings.cast::<ICoreWebView2Settings9>() {
            // Windowed WebView2 translates the small app-region in window.js into
            // native title-bar hit tests. On older runtimes the handle uses IPC.
            let _ = s.SetIsNonClientRegionSupportEnabled(true);
        }
        if let Ok(s) = settings.cast::<ICoreWebView2Settings8>() {
            s.SetIsReputationCheckingRequired(false)?;
        }
        let profile = core.cast::<ICoreWebView2_13>()?.Profile()?;
        if let Ok(p) = profile.cast::<ICoreWebView2Profile6>() {
            p.SetIsPasswordAutosaveEnabled(false)?;
            p.SetIsGeneralAutofillEnabled(false)?;
        }

        let mut token = 0;
        core.add_NavigationStarting(
            &NavigationStartingEventHandler::create(Box::new(move |core, e| {
                if let Some(e) = e {
                    let target = read_string(|p| e.Uri(p))?;
                    let mut redirected = BOOL::default();
                    e.IsRedirected(&mut redirected)?;
                    // Never follow a redirect with the native request object. A successful
                    // Keyhole sign-in sets its cookie then redirects to /. Open a new GET.
                    if redirected.as_bool() && login_redirect.replace(false) {
                        e.SetCancel(true)?;
                        if let Some(core) = core {
                            if profiles::same_origin(&navigation_home, &target)
                                && Url::parse(&target)
                                    .is_ok_and(|u| u.path() == "/" && u.query().is_none())
                            {
                                core.Navigate(&HSTRING::from(&navigation_home))?;
                            } else {
                                show_connection_error(&core, &navigation_home, &error_page, false)?;
                            }
                        }
                        return Ok(());
                    }
                    if !(profiles::same_origin(&navigation_home, &target)
                        || target == allow_error.address && allow_error.html.borrow().is_some())
                    {
                        e.SetCancel(true)?;
                        if redirected.as_bool() {
                            if let Some(core) = core {
                                show_connection_error(&core, &navigation_home, &error_page, false)?;
                            }
                        }
                    }
                }
                Ok(())
            })),
            &mut token,
        )?;
        core.add_FrameNavigationStarting(
            &NavigationStartingEventHandler::create(Box::new(move |_, e| {
                if let Some(e) = e {
                    let target = read_string(|p| e.Uri(p))?;
                    e.SetCancel(!profiles::same_origin(&frame_home, &target))?;
                }
                Ok(())
            })),
            &mut token,
        )?;
        if let Ok(v) = core.cast::<ICoreWebView2_22>() {
            v.AddWebResourceRequestedFilterWithRequestSourceKinds(
                w!("*"),
                COREWEBVIEW2_WEB_RESOURCE_CONTEXT_ALL,
                COREWEBVIEW2_WEB_RESOURCE_REQUEST_SOURCE_KINDS_ALL,
            )?;
        } else {
            core.AddWebResourceRequestedFilter(w!("*"), COREWEBVIEW2_WEB_RESOURCE_CONTEXT_ALL)?;
        }
        core.add_WebResourceRequested(
            &WebResourceRequestedEventHandler::create(Box::new(move |_, e| {
                if let Some(e) = e {
                    let request = e.Request()?;
                    let uri = read_string(|p| request.Uri(p))?;
                    if uri == error_response.address {
                        if let Some(html) = error_response.html.borrow().as_ref() {
                            let stream = SHCreateMemStream(Some(html.as_bytes()))
                                .ok_or_else(windows::core::Error::from_thread)?;
                            e.SetResponse(&env.CreateWebResourceResponse(&stream, 200, w!("OK"),
                                w!("Content-Type: text/html; charset=utf-8\r\nCache-Control: no-store\r\nContent-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'"))?)?;
                            return Ok(());
                        }
                    }
                    if uri == login_url && posting.get() && read_string(|p| request.Method(p))? == "POST" {
                        let mut context = COREWEBVIEW2_WEB_RESOURCE_CONTEXT_ALL;
                        e.ResourceContext(&mut context)?;
                        if context == COREWEBVIEW2_WEB_RESOURCE_CONTEXT_DOCUMENT {
                            let mut slot = pending.borrow_mut();
                            if let Some(sign_in) = slot.as_ref() {
                                if replace_marker(&request, sign_in)? { slot.take(); }
                            }
                        }
                    }
                    // A 307/308 redirect must not replay the native sign-in POST at another URL.
                    let forbidden_post = posting.get()
                        && uri != login_url
                        && read_string(|p| request.Method(p))? == "POST";
                    if forbidden_post || !allowed_resource(&resource_home, &uri) {
                        e.SetResponse(&env.CreateWebResourceResponse(
                            None,
                            403,
                            w!("Blocked"),
                            w!("Content-Type: text/plain"),
                        )?)?;
                    }
                }
                Ok(())
            })),
            &mut token,
        )?;
        core.cast::<ICoreWebView2_14>()?
            .add_ServerCertificateErrorDetected(
                &ServerCertificateErrorDetectedEventHandler::create(Box::new(move |core, e| {
                    if let Some(e) = e {
                        e.SetAction(COREWEBVIEW2_SERVER_CERTIFICATE_ERROR_ACTION_CANCEL)?;
                        if let Some(core) = core {
                            let uri = read_string(|p| e.RequestUri(p))?;
                            if uri == certificate_home {
                                show_connection_error(
                                    &core,
                                    &certificate_home,
                                    &certificate_error,
                                    false,
                                )?;
                            }
                        }
                    }
                    Ok(())
                })),
                &mut token,
            )?;
        if let Ok(v) = core.cast::<ICoreWebView2_18>() {
            v.add_LaunchingExternalUriScheme(
                &LaunchingExternalUriSchemeEventHandler::create(Box::new(|_, e| {
                    if let Some(e) = e {
                        e.SetCancel(true)?;
                    }
                    Ok(())
                })),
                &mut token,
            )?;
        }
        if let Ok(v) = core.cast::<ICoreWebView2_10>() {
            v.add_BasicAuthenticationRequested(
                &BasicAuthenticationRequestedEventHandler::create(Box::new(|_, e| {
                    if let Some(e) = e {
                        e.SetCancel(true)?;
                    }
                    Ok(())
                })),
                &mut token,
            )?;
        }
        if let Ok(v) = core.cast::<ICoreWebView2_5>() {
            v.add_ClientCertificateRequested(
                &ClientCertificateRequestedEventHandler::create(Box::new(|_, e| {
                    if let Some(e) = e {
                        e.SetCancel(true)?;
                        e.SetHandled(true)?;
                    }
                    Ok(())
                })),
                &mut token,
            )?;
        }
        if let Ok(v) = core.cast::<ICoreWebView2_27>() {
            v.add_ScreenCaptureStarting(
                &ScreenCaptureStartingEventHandler::create(Box::new(|_, e| {
                    if let Some(e) = e {
                        e.SetCancel(true)?;
                        e.SetHandled(true)?;
                    }
                    Ok(())
                })),
                &mut token,
            )?;
        }
    }
    Ok(())
}

fn on_navigation(
    web: &WebView,
    profile: Profile,
    allow_error: Rc<ErrorPage>,
    posting: Rc<Cell<bool>>,
    pending: Rc<RefCell<Option<SignIn>>>,
    proxy: EventLoopProxy<Event>,
) -> Result<()> {
    let endpoint = Url::parse(&profile.url)?.join("/login")?;
    let home_page = endpoint.join("/")?;
    let eligible = profile.remember_password && endpoint.scheme() == "https";
    let id = profile.id.clone();
    let core = web.webview();
    unsafe {
        let mut token = 0;
        let sign_in = RefCell::new(RememberedSignIn::default());
        core.add_NavigationCompleted(
            &NavigationCompletedEventHandler::create(Box::new(move |core, e| {
                let (Some(core), Some(e)) = (core, e) else {
                    return Ok(());
                };
                let source = read_string(|p| core.Source(p))?;
                let mut success = BOOL::default();
                let mut status = 0;
                e.IsSuccess(&mut success)?;
                e.cast::<ICoreWebView2NavigationCompletedEventArgs2>()?
                    .HttpStatusCode(&mut status)?;
                if !success.as_bool() && status == 0 {
                    let mut reason = COREWEBVIEW2_WEB_ERROR_STATUS_UNKNOWN;
                    e.WebErrorStatus(&mut reason)?;
                    if reason != COREWEBVIEW2_WEB_ERROR_STATUS_OPERATION_CANCELED {
                        let retry = matches!(
                            reason,
                            COREWEBVIEW2_WEB_ERROR_STATUS_HOST_NAME_NOT_RESOLVED
                                | COREWEBVIEW2_WEB_ERROR_STATUS_SERVER_UNREACHABLE
                                | COREWEBVIEW2_WEB_ERROR_STATUS_CANNOT_CONNECT
                                | COREWEBVIEW2_WEB_ERROR_STATUS_TIMEOUT
                                | COREWEBVIEW2_WEB_ERROR_STATUS_DISCONNECTED
                        );
                        show_connection_error(&core, &profile.url, &allow_error, retry)?;
                    }
                    return Ok(());
                }
                posting.set(false);
                pending.borrow_mut().take();
                if source == "about:blank" || source == allow_error.address {
                    return Ok(());
                }
                if !profiles::same_origin(&profile.url, &source) {
                    return Ok(());
                }
                let mut sign_in = sign_in.borrow_mut();
                if eligible && sign_in.take_attempt(&source, endpoint.as_str(), status) {
                    if let Ok(Some(secret)) = profiles::password(&profile) {
                        posting.set(true);
                        let marker = uuid::Uuid::new_v4().to_string();
                        pending.replace(Some(SignIn {
                            marker: marker.clone(),
                            secret,
                        }));
                        if submit_marker(&core, &source, &endpoint, &marker).is_err() {
                            posting.set(false);
                            pending.borrow_mut().take();
                        }
                    }
                } else if source != endpoint.as_str() && status == 200 {
                    if eligible && source == home_page.as_str() {
                        // Only this instance of the authenticated page gets this one-time URL.
                        let mut renewal = endpoint.clone();
                        renewal.set_fragment(Some(&uuid::Uuid::new_v4().to_string()));
                        let page = serde_json::Value::from(source.as_str());
                        let target = serde_json::Value::from(renewal.as_str());
                        let script = format!(
                            r#"if (location.href === {page}) {{
                            addEventListener('keyhole-session-renew', e => {{
                                if (location.href === {page}) {{
                                    e.preventDefault();
                                    location.replace({target});
                                }}
                            }}, {{once: true}});
                        }}"#
                        );
                        sign_in.renewal_page = Some(renewal.to_string());
                        core.ExecuteScript(&HSTRING::from(script), None)?;
                    }
                    if profile.remember_login {
                        cookies::promote(&core, &profile.url)?;
                    }
                }
                Ok(())
            })),
            &mut token,
        )?;
        core.add_ProcessFailed(
            &ProcessFailedEventHandler::create(Box::new(move |_, e| {
                if let Some(e) = e {
                    let mut kind = COREWEBVIEW2_PROCESS_FAILED_KIND_BROWSER_PROCESS_EXITED;
                    e.ProcessFailedKind(&mut kind)?;
                    if kind == COREWEBVIEW2_PROCESS_FAILED_KIND_BROWSER_PROCESS_EXITED
                        || kind == COREWEBVIEW2_PROCESS_FAILED_KIND_RENDER_PROCESS_EXITED
                    {
                        let _ = proxy.send_event(Event::Reconnect(id.clone()));
                    }
                }
                Ok(())
            })),
            &mut token,
        )?;
    }
    Ok(())
}

#[derive(Default)]
struct RememberedSignIn {
    attempted: bool,
    renewal_page: Option<String>,
}

impl RememberedSignIn {
    fn take_attempt(&mut self, source: &str, endpoint: &str, status: i32) -> bool {
        let renewal = self.renewal_page.take();
        let requested =
            renewal.as_deref() == Some(source) || (source == endpoint && !self.attempted);
        // A restored cookie, failed POST, logout or manual visit must also consume startup sign-in.
        self.attempted = true;
        status == 200 && requested
    }
}

struct SignIn {
    marker: String,
    secret: String,
}

// A first-party form submission gets the same Origin and Fetch Metadata as a
// manual login. Only a random one-time marker appears in the document.
fn submit_marker(
    core: &ICoreWebView2,
    source: &str,
    url: &Url,
    marker: &str,
) -> windows::core::Result<()> {
    let page = serde_json::Value::from(source);
    let location = serde_json::Value::from(url.as_str());
    let script = format!(
        r#"(()=>{{if(location.href!=={page})return;
      if(location.href!=={location})history.replaceState(null,'',{location});
      const form=document.createElement('form'),field=document.createElement('input');
      form.method='post';form.action={location};form.hidden=true;
      field.type='hidden';field.name='keyhole_native';field.value='{marker}';form.append(field);
      document.body.append(form);HTMLFormElement.prototype.submit.call(form);}})()"#
    );
    unsafe { core.ExecuteScript(&HSTRING::from(script), None) }
}

// Validate the expected native navigation, rewind any unmatched request and
// exchange the marker for the actual password directly in the network request.
fn replace_marker(
    request: &ICoreWebView2WebResourceRequest,
    sign_in: &SignIn,
) -> windows::core::Result<bool> {
    let expected = format!("keyhole_native={}", sign_in.marker);
    let mut actual = vec![0u8; expected.len() + 1];
    let mut got = 0;
    unsafe {
        let stream = request.Content()?;
        stream.Seek(0, STREAM_SEEK_SET, None)?;
        let result = stream.Read(
            actual.as_mut_ptr().cast(),
            actual.len() as u32,
            Some(&mut got),
        );
        stream.Seek(0, STREAM_SEEK_SET, None)?;
        result.ok()?;
        if &actual[..got as usize] != expected.as_bytes() {
            return Ok(false);
        }
    }
    let body = url::form_urlencoded::Serializer::new(String::new())
        .append_pair("password", &sign_in.secret)
        .finish();
    unsafe {
        let stream = SHCreateMemStream(Some(body.as_bytes()))
            .ok_or_else(windows::core::Error::from_thread)?;
        request.SetContent(&stream)?;
    }
    Ok(true)
}

// Serve the retry page directly through WebView2's resource filter. It has
// its own isolated origin and its response is never read from the network.
struct ErrorPage {
    address: String,
    html: RefCell<Option<String>>,
}

fn show_connection_error(
    core: &ICoreWebView2,
    home: &str,
    allow_error: &ErrorPage,
    retry: bool,
) -> windows::core::Result<()> {
    let href = home
        .replace('&', "&amp;")
        .replace('"', "&quot;")
        .replace('<', "&lt;")
        .replace('>', "&gt;");
    let refresh = if retry {
        format!(r#"<meta http-equiv="refresh" content="10;url={href}">"#)
    } else {
        String::new()
    };
    let tip = if retry {
        "检查网络和服务地址。10 秒后会自动重试。"
    } else {
        "请检查服务地址、服务器证书或跨站重定向。"
    };
    let page = format!(
        r#"<!doctype html><html lang="zh-CN"><meta charset="utf-8"><meta name="color-scheme" content="light dark">{refresh}<title>连接失败</title><main style="font:16px system-ui;max-width:36rem;margin:12vh auto;padding:2rem"><h2>无法连接到 Keyhole</h2><p>{tip}</p><a href="{href}">重新连接</a></main></html>"#
    );
    allow_error.html.replace(Some(page));
    unsafe { core.Navigate(&HSTRING::from(&allow_error.address)) }
}

pub fn prepare_close(
    web: &WebView,
    profile: &Profile,
    on_done: impl FnOnce() + 'static,
) -> Result<()> {
    cookies::close(&web.webview(), profile, on_done)
}

#[cfg(test)]
mod remembered_sign_in_tests {
    use super::RememberedSignIn;

    const HOME: &str = "https://fixture.invalid/";
    const LOGIN: &str = "https://fixture.invalid/login";
    const RENEW: &str = "https://fixture.invalid/login#one-time-fixture";

    #[test]
    fn wrong_password_stops_even_if_the_form_is_reloaded() {
        let mut state = RememberedSignIn::default();
        assert!(state.take_attempt(LOGIN, LOGIN, 200));
        assert!(!state.take_attempt(LOGIN, LOGIN, 401));
        assert!(!state.take_attempt(LOGIN, LOGIN, 200));
    }

    #[test]
    fn restored_session_leaves_logout_and_manual_login_alone() {
        let mut state = RememberedSignIn::default();
        assert!(!state.take_attempt(HOME, LOGIN, 200));
        state.renewal_page = Some(RENEW.into());
        assert!(!state.take_attempt(LOGIN, LOGIN, 200));
        assert!(!state.take_attempt(RENEW, LOGIN, 200));
    }

    #[test]
    fn expiry_gets_one_attempt_on_its_exact_page() {
        let mut state = RememberedSignIn::default();
        assert!(!state.take_attempt(HOME, LOGIN, 200));
        state.renewal_page = Some(RENEW.into());
        assert!(state.take_attempt(RENEW, LOGIN, 200));
        assert!(!state.take_attempt(RENEW, LOGIN, 200));
        assert!(!state.take_attempt(LOGIN, LOGIN, 401));
    }
}
