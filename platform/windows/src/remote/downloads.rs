use super::read_string;
use crate::Event;
use anyhow::{ensure, Result};
use serde::Deserialize;
use std::{
    collections::HashMap,
    ffi::OsString,
    os::windows::ffi::OsStringExt,
    path::PathBuf,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use tao::{event_loop::EventLoopProxy, window::Window};
use url::Url;
use webview2_com::{Microsoft::Web::WebView2::Win32::*, *};
use windows::{
    core::{w, Interface, HRESULT, HSTRING},
    Win32::{
        Foundation::HWND,
        System::Com::{
            CoCreateInstance, CoInitializeEx, CoTaskMemFree, CoUninitialize, CLSCTX_INPROC_SERVER,
            COINIT_APARTMENTTHREADED,
        },
        UI::Shell::{
            FileSaveDialog, IFileSaveDialog, FOS_DONTADDTORECENT, FOS_FORCEFILESYSTEM,
            FOS_NOCHANGEDIR, FOS_NOTESTFILECREATE, FOS_OVERWRITEPROMPT, FOS_PATHMUSTEXIST,
            SIGDN_FILESYSPATH,
        },
    },
};
use windows_sys::Win32::UI::WindowsAndMessaging::GetForegroundWindow;
use wry::{WebView, WebViewExtWindows};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Click {
    id: String,
    href: String,
    name: String,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Kind {
    Attachment,
    ImageBlob,
}

fn kind(origin: &str, href: &str) -> Option<Kind> {
    if let Some(token) = href.strip_prefix(&format!("{origin}/transfer/get/")) {
        if token.len() == 43
            && token
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || c == b'-' || c == b'_')
        {
            return Some(Kind::Attachment);
        }
    }
    if let Some(id) = href.strip_prefix(&format!("blob:{origin}/")) {
        if uuid::Uuid::parse_str(id).is_ok_and(|uuid| uuid.hyphenated().to_string() == id) {
            return Some(Kind::ImageBlob);
        }
    }
    None
}

fn suggested_name(name: &str) -> String {
    // The offered name is a display label, never a path or device name. Windows'
    // common dialog owns the user's chosen absolute destination.
    let cleaned: String = name
        .chars()
        .map(|c| {
            if c.is_control()
                || "<>:\"/\\|?*".contains(c)
                || matches!(c, '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
            {
                '_'
            } else {
                c
            }
        })
        .collect();
    let name = cleaned.trim_matches([' ', '.']);
    let stem = name
        .split('.')
        .next()
        .unwrap_or("")
        .trim_end()
        .to_ascii_uppercase();
    let reserved = matches!(
        stem.as_str(),
        "CON" | "PRN" | "AUX" | "NUL" | "CONIN$" | "CONOUT$"
    ) || ["COM", "LPT"].iter().any(|prefix| {
        stem.strip_prefix(prefix).is_some_and(|n| {
            n.len() == 1 && n.as_bytes()[0].is_ascii_digit() || matches!(n, "¹" | "²" | "³")
        })
    });
    let candidate = if name.is_empty() {
        "download".into()
    } else if reserved {
        format!("_{name}")
    } else {
        name.into()
    };
    if candidate.encode_utf16().count() <= 255 {
        candidate
    } else {
        "download".into()
    }
}

struct Grant {
    id: String,
    path: PathBuf,
    kind: Kind,
    deadline: Instant,
}

#[derive(Default)]
struct Pending {
    document: u64,
    picking: bool,
    grants: HashMap<String, Grant>,
}

#[derive(Clone)]
pub(super) struct Downloads {
    origin: String,
    channel: String,
    state: Arc<Mutex<Pending>>,
}

impl Downloads {
    pub(super) fn new(home: &Url) -> Self {
        Self {
            origin: home.origin().ascii_serialization(),
            channel: format!("kh-save-{}:", uuid::Uuid::new_v4()),
            state: Arc::new(Mutex::new(Pending::default())),
        }
    }

    pub(super) fn script(&self) -> Result<String> {
        Ok(format!(
            "({})({}, {})",
            include_str!("save_offer.js"),
            serde_json::to_string(&self.origin)?,
            serde_json::to_string(&self.channel)?
        ))
    }

    pub(super) fn handle_click(
        &self,
        message: &str,
        hwnd: isize,
        profile: &str,
        generation: u64,
        proxy: &EventLoopProxy<Event>,
    ) -> bool {
        let Some(payload) = message.strip_prefix(&self.channel) else {
            return false;
        };
        let Ok(click) = serde_json::from_str::<Click>(payload) else {
            return true;
        };
        let Some(kind) = kind(&self.origin, &click.href) else {
            return true;
        };
        if click.id.len() != 32
            || !click.id.bytes().all(|c| c.is_ascii_hexdigit())
            || click.name.len() > 1024
            || unsafe { GetForegroundWindow() as isize } != hwnd
            || (kind == Kind::ImageBlob && click.name != "image.png")
        {
            return true;
        }
        let document = {
            let mut pending = self.state.lock().unwrap();
            pending
                .grants
                .retain(|_, grant| grant.deadline >= Instant::now());
            if pending.picking
                || pending.grants.contains_key(&click.href)
                || pending.grants.len() >= 2
            {
                return true;
            }
            pending.picking = true;
            pending.document
        };
        let gate = self.clone();
        let profile = profile.to_owned();
        let proxy = proxy.clone();
        // A modal IFileDialog on WebView2's callback stack prevents callbacks from
        // finishing. Give it its own STA and keep every WebView on the GUI thread.
        if std::thread::Builder::new()
            .name("keyhole-save".into())
            .spawn(move || {
                let selection = pick_path(hwnd, &suggested_name(&click.name))
                    .map_err(|_| ())
                    .transpose();
                let mut pending = gate.state.lock().unwrap();
                pending.picking = false;
                if pending.document != document {
                    return;
                }
                drop(pending);
                let Some(selection) = selection else {
                    return;
                };
                let offer = SaveOffer {
                    gate,
                    click,
                    kind,
                    document,
                    selection,
                };
                let _ = proxy.send_event(Event::SaveOffer(profile, generation, offer));
            })
            .is_err()
        {
            self.state.lock().unwrap().picking = false;
        }
        true
    }

    pub(super) fn install(&self, web: &WebView) -> Result<()> {
        let core = web.webview();
        let reset = self.state.clone();
        let state = self.state.clone();
        let origin = self.origin.clone();
        let channel = self.channel.clone();
        let responses = self.clone();
        unsafe {
            let mut token = 0;
            core.add_ContentLoading(
                &ContentLoadingEventHandler::create(Box::new(move |_, _| {
                    let mut pending = reset.lock().unwrap();
                    pending.document = pending.document.wrapping_add(1);
                    pending.grants.clear();
                    Ok(())
                })),
                &mut token,
            )?;
            // A rejected GET need not turn into a WebView download. In particular
            // 429 leaves the token valid. Release that one approval immediately so
            // a later user click can open the picker again, without fetching it here.
            core.cast::<ICoreWebView2_2>()?
                .add_WebResourceResponseReceived(
                    &WebResourceResponseReceivedEventHandler::create(Box::new(
                        move |core, args| {
                            let (Some(core), Some(args)) = (core, args) else {
                                return Ok(());
                            };
                            if responses.state.lock().unwrap().grants.is_empty() {
                                return Ok(());
                            }
                            let mut status = 0;
                            args.Response()?.StatusCode(&mut status)?;
                            if status == 200 {
                                return Ok(());
                            }
                            let request = args.Request()?;
                            if read_string(|p| request.Method(p))? != "GET" {
                                return Ok(());
                            }
                            let uri = read_string(|p| request.Uri(p))?;
                            let grant = responses.state.lock().unwrap().grants.remove(&uri);
                            if let Some(grant) = grant {
                                let phase = if status == 429 { "busy" } else { "release" };
                                release_click(&core, &responses.channel, phase, &grant.id)?;
                            }
                            Ok(())
                        },
                    )),
                    &mut token,
                )?;
            core.cast::<ICoreWebView2_4>()?.add_DownloadStarting(
                &DownloadStartingEventHandler::create(Box::new(move |core, args| {
                    let Some(args) = args else {
                        return Ok(());
                    };
                    args.SetCancel(true)?;
                    args.SetHandled(true)?;
                    let Some(core) = core else {
                        return Ok(());
                    };
                    let source = read_string(|p| core.Source(p))?;
                    if !Url::parse(&source).is_ok_and(|u| {
                        u.origin().ascii_serialization() == origin && u.path() == "/"
                    }) {
                        return Ok(());
                    }
                    let download = args.DownloadOperation()?;
                    let uri = read_string(|p| download.Uri(p))?;
                    let mime = read_string(|p| download.MimeType(p))?.to_ascii_lowercase();
                    let (grant, document) = {
                        let mut pending = state.lock().unwrap();
                        let Some(grant) = pending.grants.remove(&uri) else {
                            return Ok(());
                        };
                        (grant, pending.document)
                    };
                    if grant.deadline < Instant::now()
                        || !(mime == "image/png"
                            || (grant.kind == Kind::Attachment
                                && mime == "application/octet-stream"))
                    {
                        return release_click(&core, &channel, "release", &grant.id);
                    }
                    // The offer or its controller may have changed while the download's
                    // response was in flight. Recheck the same live page before writing.
                    let deferral = args.GetDeferral()?;
                    let complete = deferral.clone();
                    let still = state.clone();
                    let check = dispatch(&channel, "commit", &grant.id);
                    let callback =
                        ExecuteScriptCompletedHandler::create(Box::new(move |hr, approved| {
                            let result = if hr.is_ok()
                                && approved == "true"
                                && still.lock().unwrap().document == document
                            {
                                args.SetResultFilePath(&HSTRING::from(grant.path.as_os_str()))
                                    .and_then(|()| args.SetCancel(false))
                            } else {
                                Ok(())
                            };
                            complete.Complete()?;
                            result
                        }));
                    if core
                        .ExecuteScript(&HSTRING::from(check), &callback)
                        .is_err()
                    {
                        deferral.Complete()?;
                    }
                    Ok(())
                })),
                &mut token,
            )?;
        }
        Ok(())
    }
}

// Both identifiers are locally generated and contain only ASCII hex/dashes.
fn dispatch(channel: &str, phase: &str, id: &str) -> String {
    format!("!window.dispatchEvent(new CustomEvent('{channel}{phase}',{{cancelable:true,detail:'{id}'}}))")
}

fn release_click(
    core: &ICoreWebView2,
    channel: &str,
    phase: &str,
    id: &str,
) -> windows::core::Result<()> {
    unsafe {
        core.ExecuteScript(
            &HSTRING::from(dispatch(channel, phase, id)),
            &ExecuteScriptCompletedHandler::create(Box::new(|_, _| Ok(()))),
        )
    }
}

pub struct SaveOffer {
    gate: Downloads,
    click: Click,
    kind: Kind,
    document: u64,
    selection: std::result::Result<PathBuf, ()>,
}

impl SaveOffer {
    /// Back on the originating window's event loop after explicit file selection.
    pub fn choose(self, window: &Window, web: &WebView) -> Result<()> {
        if !window.is_visible() || window.is_minimized() {
            return Ok(());
        }
        let path = self
            .selection
            .map_err(|_| anyhow::anyhow!("无法打开系统另存为对话框"))?;
        ensure!(
            path.is_absolute() && path.file_name().is_some(),
            "保存位置无效"
        );
        let start = dispatch(&self.gate.channel, "start", &self.click.id);
        let id = self.click.id;
        let state = self.gate.state;
        {
            let mut pending = state.lock().unwrap();
            if pending.document != self.document {
                return Ok(());
            }
            pending.grants.insert(
                self.click.href.clone(),
                Grant {
                    id: id.clone(),
                    path,
                    kind: self.kind,
                    deadline: Instant::now() + Duration::from_secs(30),
                },
            );
        }
        let core = web.webview();
        unsafe {
            let completed = state.clone();
            let callback = ExecuteScriptCompletedHandler::create(Box::new(move |hr, started| {
                if hr.is_err() || started != "true" {
                    let mut pending = completed.lock().unwrap();
                    pending.grants.retain(|_, g| g.id != id);
                }
                Ok(())
            }));
            if let Err(error) = core.ExecuteScript(&HSTRING::from(start), &callback) {
                state.lock().unwrap().grants.remove(&self.click.href);
                return Err(error.into());
            }
        }
        Ok(())
    }
}

fn pick_path(hwnd: isize, name: &str) -> windows::core::Result<Option<PathBuf>> {
    struct Apartment;
    impl Drop for Apartment {
        fn drop(&mut self) {
            unsafe {
                CoUninitialize();
            }
        }
    }
    unsafe {
        CoInitializeEx(None, COINIT_APARTMENTTHREADED).ok()?;
        let _apartment = Apartment;
        let dialog: IFileSaveDialog =
            CoCreateInstance(&FileSaveDialog, None, CLSCTX_INPROC_SERVER)?;
        dialog.SetOptions(
            dialog.GetOptions()?
                | FOS_FORCEFILESYSTEM
                | FOS_PATHMUSTEXIST
                | FOS_OVERWRITEPROMPT
                | FOS_NOCHANGEDIR
                | FOS_DONTADDTORECENT
                | FOS_NOTESTFILECREATE,
        )?;
        dialog.SetTitle(w!("保存来自 Mac 的文件"))?;
        dialog.SetFileName(&HSTRING::from(name))?;
        if let Err(e) = dialog.Show(Some(HWND(hwnd as _))) {
            if e.code() == HRESULT::from_win32(1223) {
                return Ok(None);
            }
            return Err(e);
        }
        let raw = dialog.GetResult()?.GetDisplayName(SIGDN_FILESYSPATH)?;
        let path: PathBuf = OsString::from_wide(raw.as_wide()).into();
        CoTaskMemFree(Some(raw.0.cast()));
        Ok(Some(path))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_exact_transfer_urls_or_same_origin_image_blob_ids_are_candidates() {
        let origin = "https://example.test:8443";
        let path = format!("/transfer/get/{}", "Z".repeat(43));
        assert!(kind(origin, &format!("{origin}{path}")).is_some());
        for url in [
            format!("{origin}{path}?x"),
            format!("{origin}{path}/"),
            format!("https://example.test{path}"),
            format!("{origin}/index.html"),
        ] {
            assert!(kind(origin, &url).is_none());
        }
        let id = uuid::Uuid::new_v4();
        assert!(kind(origin, &format!("blob:{origin}/{id}")) == Some(Kind::ImageBlob));
        assert!(kind(origin, &format!("blob:https://other.test/{id}")).is_none());
    }

    #[test]
    fn offered_filenames_are_plain_labels_in_the_dialog() {
        assert_eq!(suggested_name("CON.txt"), "_CON.txt");
        assert_eq!(
            suggested_name(" ../folder\\name:file. "),
            "_folder_name_file"
        );
        assert_eq!(suggested_name(".."), "download");
        assert_eq!(suggested_name("周末计划.pdf"), "周末计划.pdf");
        let long = format!("{}.pdf", "a".repeat(251));
        assert_eq!(suggested_name(&long), long);
    }
}
