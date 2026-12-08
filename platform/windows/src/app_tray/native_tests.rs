use super::*;
use std::sync::atomic::{AtomicBool, Ordering};
use tao::{
    event_loop::{ControlFlow, EventLoopBuilder},
    platform::{run_return::EventLoopExtRunReturn, windows::EventLoopBuilderExtWindows},
    window::WindowBuilder,
};
use uuid::Uuid;

static BALLOON_SHOWN: AtomicBool = AtomicBool::new(false);

unsafe extern "system" fn watch_balloon(
    hwnd: HWND,
    message: u32,
    wparam: WPARAM,
    lparam: LPARAM,
    _: usize,
    callback: usize,
) -> LRESULT {
    if message as usize == callback && lparam as u32 & 0xffff == NIN_BALLOONSHOW {
        BALLOON_SHOWN.store(true, Ordering::Relaxed);
    }
    unsafe { DefSubclassProc(hwnd, message, wparam, lparam) }
}

#[test]
#[ignore = "Requires the interactive Windows shell and displays one synthetic notification"]
fn local_shell_accepts_notification_and_routes_activation_to_its_profile() -> Result<()> {
    let mut event_loop = EventLoopBuilder::<Event>::with_user_event()
        .with_any_thread(true)
        .build();
    let window = WindowBuilder::new()
        .with_visible(false)
        .with_title("Keyhole tray fixture")
        .build(&event_loop)?;
    let profile: Profile = serde_json::from_value(serde_json::json!({
        "id": Uuid::new_v4().to_string(), "name": "Keyhole 托盘测试", "url": "http://127.0.0.1/",
        "remember_login": false, "remember_password": false, "browser_id": Uuid::new_v4().to_string()
    }))?;
    let mut tray = AppTray::new(&profile, &window, event_loop.create_proxy())?;
    assert!(
        tray.hook.installed.get(),
        "The interactive Explorer shell did not accept the tray"
    );
    let normal = tray.hook.presentation().hIcon;
    let callback = tray.hook.callback;
    let hwnd = window.hwnd() as HWND;
    unsafe {
        assert_ne!(
            SetWindowSubclass(hwnd, Some(watch_balloon), 2, callback as usize),
            0
        );
    }
    BALLOON_SHOWN.store(false, Ordering::Relaxed);
    tray.attention()?;
    assert_ne!(tray.hook.presentation().hIcon, normal);
    let deadline = Instant::now() + Duration::from_secs(4);
    event_loop.run_return(|_, _, flow| {
        *flow = if BALLOON_SHOWN.load(Ordering::Relaxed) || Instant::now() >= deadline {
            ControlFlow::Exit
        } else {
            ControlFlow::WaitUntil(deadline)
        };
    });
    println!(
        "Shell accepted NIF_INFO; NIN_BALLOONSHOW observed = {}",
        BALLOON_SHOWN.load(Ordering::Relaxed)
    );
    // Exercise the documented shell callback without injecting a desktop mouse click.
    unsafe {
        assert_ne!(
            PostMessageW(
                hwnd,
                callback,
                0,
                ((ICON_ID << 16) | NIN_BALLOONUSERCLICK) as LPARAM
            ),
            0
        );
    }
    let mut opened = false;
    let deadline = Instant::now() + Duration::from_secs(3);
    event_loop.run_return(|event, _, flow| {
        if let tao::event::Event::UserEvent(Event::Tray(command)) = event {
            opened = command == format!("open:{}", profile.id);
        }
        *flow = if opened || Instant::now() >= deadline {
            ControlFlow::Exit
        } else {
            ControlFlow::WaitUntil(deadline)
        };
    });
    assert!(
        opened,
        "Notification activation did not target the original connection"
    );
    tray.acknowledge()?;
    assert_eq!(tray.hook.presentation().hIcon, normal);
    tray.set_snoozed_until(Some(unix_seconds() + 3600))?;
    tray.attention()?;
    assert_ne!(tray.hook.presentation().hIcon, normal);
    assert!(tray.attention.unread && tray.next_tick().is_none());
    assert!(tray.attention.last_balloon.is_none());
    tray.set_snoozed_until(None)?;
    assert!(
        tray.attention.last_balloon.is_none(),
        "Resume replayed old activity"
    );
    tray.attention()?;
    assert!(tray.attention.last_balloon.is_some() && tray.next_tick().is_some());
    tray.set_snoozed_until(Some(unix_seconds() + 3600))?;
    tray.set_snoozed_until(Some(unix_seconds()))?;
    assert!(!tray.hook.is_snoozed() && tray.next_tick().is_none());
    assert!(tray.has_attention() && tray.attention.last_balloon.is_none());
    tray.attention()?;
    assert!(tray.attention.last_balloon.is_some() && tray.next_tick().is_some());
    tray.acknowledge()?;
    unsafe {
        RemoveWindowSubclass(hwnd, Some(watch_balloon), 2);
    }
    Ok(())
}
