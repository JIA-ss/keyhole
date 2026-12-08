use super::*;
use std::{
    cell::RefCell,
    time::{SystemTime, UNIX_EPOCH},
};

type WinResult<T> = windows::core::Result<T>;

pub(super) fn promote(core: &ICoreWebView2, home: &str) -> WinResult<()> {
    update(core, home, false, |_| {})
}

// Bind a persistent __Host- cookie by URL. Setting Domain explicitly would
// invalidate its host-only guarantee. Keep all token handling inside WebView2.
fn host_cookie(cookie: &ICoreWebView2Cookie, home: &str, expires: f64) -> WinResult<HSTRING> {
    unsafe {
        let value = read_string(|p| cookie.Value(p))?;
        let mut same_site = COREWEBVIEW2_COOKIE_SAME_SITE_KIND_LAX;
        cookie.SameSite(&mut same_site)?;
        let same_site = if same_site == COREWEBVIEW2_COOKIE_SAME_SITE_KIND_STRICT {
            "Strict"
        } else if same_site == COREWEBVIEW2_COOKIE_SAME_SITE_KIND_NONE {
            "None"
        } else {
            "Lax"
        };
        let request = serde_json::json!({
            "name": "__Host-kh", "value": value, "url": home, "path": "/",
            "secure": true, "httpOnly": true, "sameSite": same_site, "expires": expires
        });
        Ok(HSTRING::from(request.to_string()))
    }
}

fn process_list(
    manager: &ICoreWebView2CookieManager,
    list: &ICoreWebView2CookieList,
    home: &str,
    host: &str,
    purge: bool,
) -> WinResult<Option<HSTRING>> {
    let expires = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs_f64()
        + 7.0 * 86400.0;
    let mut host_session = None;
    unsafe {
        let mut count = 0;
        list.Count(&mut count)?;
        for index in 0..count {
            let cookie = list.GetValueAtIndex(index)?;
            let domain = read_string(|p| cookie.Domain(p))?;
            if !domain.eq_ignore_ascii_case(host) {
                if purge {
                    manager.DeleteCookie(&cookie)?;
                }
                continue;
            }
            let name = read_string(|p| cookie.Name(p))?;
            if !matches!(name.as_str(), "__Host-kh" | "kh" | "khl") {
                continue;
            }
            let mut session = BOOL::default();
            let mut http_only = BOOL::default();
            let mut secure = BOOL::default();
            cookie.IsSession(&mut session)?;
            cookie.IsHttpOnly(&mut http_only)?;
            cookie.IsSecure(&mut secure)?;
            if !session.as_bool() || !http_only.as_bool() || read_string(|p| cookie.Path(p))? != "/"
            {
                continue;
            }
            if name == "__Host-kh" {
                if secure.as_bool() && home.starts_with("https://") {
                    host_session = Some(host_cookie(&cookie, home, expires)?);
                }
            } else {
                cookie.SetExpires(expires)?;
                manager.AddOrUpdateCookie(&cookie)?;
            }
        }
    }
    Ok(host_session)
}

fn update(
    core: &ICoreWebView2,
    home: &str,
    purge: bool,
    done: impl FnOnce(bool) + 'static,
) -> WinResult<()> {
    let Ok(url) = Url::parse(home) else {
        done(false);
        return Ok(());
    };
    let host = url.host_str().unwrap_or_default().to_owned();
    let home = format!("{}/", url.origin().ascii_serialization());
    let core = core.clone();
    unsafe {
        let manager = core.cast::<ICoreWebView2_2>()?.CookieManager()?;
        let handle = manager.clone();
        let uri = HSTRING::from(if purge { "" } else { &home });
        manager.GetCookies(
            &uri,
            &GetCookiesCompletedHandler::create(Box::new(move |status, list| {
                let result = match (status, list) {
                    (Ok(()), Some(list)) => process_list(&handle, &list, &home, &host, purge),
                    _ => {
                        done(false);
                        return Ok(());
                    }
                };
                match result {
                    Ok(Some(request)) => {
                        let done = Rc::new(RefCell::new(Some(done)));
                        let complete = done.clone();
                        let started = core.CallDevToolsProtocolMethod(
                            w!("Network.setCookie"),
                            &request,
                            &CallDevToolsProtocolMethodCompletedHandler::create(Box::new(
                                move |hr, response| {
                                    let ok = hr.is_ok()
                                        && serde_json::from_str::<serde_json::Value>(&response)
                                            .ok()
                                            .and_then(|v| {
                                                v.get("success").and_then(|s| s.as_bool())
                                            })
                                            .unwrap_or(false);
                                    if let Some(f) = complete.borrow_mut().take() {
                                        f(ok);
                                    }
                                    Ok(())
                                },
                            )),
                        );
                        if started.is_err() {
                            if let Some(f) = done.borrow_mut().take() {
                                f(false);
                            }
                        }
                    }
                    Ok(None) => done(true),
                    Err(_) => done(false),
                }
                Ok(())
            })),
        )
    }
}

pub(super) fn close(
    core: &ICoreWebView2,
    profile: &Profile,
    on_done: impl FnOnce() + 'static,
) -> Result<()> {
    unsafe {
        let store = core
            .cast::<ICoreWebView2_13>()?
            .Profile()?
            .cast::<ICoreWebView2Profile2>()?;
        if !profile.remember_login {
            store.ClearBrowsingDataAll(&ClearBrowsingDataCompletedHandler::create(Box::new(
                move |_| {
                    on_done();
                    Ok(())
                },
            )))?;
            return Ok(());
        }
        update(core, &profile.url, true, move |keep| {
            // Composite flags such as ALL_PROFILE include cookies; use the explicit non-cookie kinds.
            let kinds = COREWEBVIEW2_BROWSING_DATA_KINDS(
                COREWEBVIEW2_BROWSING_DATA_KINDS_ALL_DOM_STORAGE.0
                    | COREWEBVIEW2_BROWSING_DATA_KINDS_DISK_CACHE.0
                    | COREWEBVIEW2_BROWSING_DATA_KINDS_DOWNLOAD_HISTORY.0
                    | COREWEBVIEW2_BROWSING_DATA_KINDS_GENERAL_AUTOFILL.0
                    | COREWEBVIEW2_BROWSING_DATA_KINDS_PASSWORD_AUTOSAVE.0
                    | COREWEBVIEW2_BROWSING_DATA_KINDS_BROWSING_HISTORY.0
                    | COREWEBVIEW2_BROWSING_DATA_KINDS_SETTINGS.0,
            );
            let done = Rc::new(RefCell::new(Some(on_done)));
            let complete = done.clone();
            let callback = ClearBrowsingDataCompletedHandler::create(Box::new(move |_| {
                if let Some(f) = complete.borrow_mut().take() {
                    f();
                }
                Ok(())
            }));
            let result = if keep {
                store.ClearBrowsingData(kinds, &callback)
            } else {
                store.ClearBrowsingDataAll(&callback)
            };
            if result.is_err() {
                if let Some(f) = done.borrow_mut().take() {
                    f();
                }
            }
        })?;
    }
    Ok(())
}
