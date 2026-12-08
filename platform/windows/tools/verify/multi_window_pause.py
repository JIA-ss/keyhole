"""Verify per-window stream demand with two real Windows WebViews and loopback fixtures.

Run on Windows: python multi_window_pause.py <KeyholeClient.exe>. Dependencies match
borderless.py. The fixture keeps producing JPEGs even when paused; this test checks
the actual viewer's WebSocket requests, independent connection and decoded frames.
"""

import argparse
import contextlib
import ctypes
from ctypes import wintypes
import json
import os
from pathlib import Path
import secrets
import shutil
import struct
import subprocess
import tempfile
from urllib.request import Request, urlopen
import uuid

from PIL import Image
import win32con
import win32file
import win32gui

from borderless import Page, REPO, available_port_pair, click_control, stop, target_socket, until, window


def fixture(root, name, resources, icon_color=None):
    directory = root / name
    (directory / "media").mkdir(parents=True)
    Image.new("RGB", (1280, 800), (42, 102, 162)).save(directory / "media/pattern.jpg")
    server = shutil.copy(REPO / "platform/windows/tools/testserver/server.mjs", directory)
    icon_args = []
    if icon_color is not None:
        icon_path = directory / "media/app-icon.png"
        Image.new("RGB", (128, 128), icon_color).save(icon_path)
        icon_args = ["--icon", str(icon_path)]
    password = secrets.token_urlsafe(20)
    for attempt in range(3):
        port = available_port_pair()
        origin = f"http://127.0.0.1:{port}"
        process = subprocess.Popen(["node", server, "--repo", REPO, "--port", str(port), "--password", password, *icon_args],
                                   stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
                                   creationflags=subprocess.CREATE_NO_WINDOW)
        def ready():
            if process.poll() is not None:
                raise RuntimeError("test server exited")
            return urlopen(origin + "/healthz", timeout=1).read() == b"ok"
        try:
            until(ready, name + " ready")
        except Exception:
            stop(process)
            stderr = process.stderr.read()
            process.stderr.close()
            if attempt < 2 and (b"EADDRINUSE" in stderr or b"EACCES" in stderr):
                continue
            raise
        resources.callback(process.stderr.close)
        resources.callback(stop, process)
        break
    profile = dict(id=str(uuid.uuid4()), browser_id=str(uuid.uuid4()), name="Keyhole pause fixture " + name,
                   url=origin + "/", remember_login=True, remember_password=False, fit_window=False,
                   close_to_tray=True)
    return profile, origin, password


def login(local, profile, origin, password, resources):
    directory = local / "KeyholeClient/Profiles" / profile["browser_id"]
    conn = until(lambda: target_socket(directory, origin), "connection to fixture " + profile["name"])
    resources.callback(conn.close)
    page = Page(conn)
    until(lambda: page.evaluate("!!document.querySelector('input[name=password]')"), "sign-in")
    page.evaluate("document.querySelector('input[name=password]').value=" + json.dumps(password) +
                  ";document.querySelector('form').requestSubmit()")
    until(lambda: drawn(page) > 0, "first decoded JPEG")
    return page


def drawn(page):
    return page.evaluate("window.__keyhole?.app.player.stats.drawn || 0")


def report(origin):
    with urlopen(origin + "/__test/events", timeout=2) as response:
        return json.load(response)


def pause_messages(origin, after):
    return [event["paused"] for event in report(origin)["events"][after:]
            if event["t"] == "set" and "paused" in event]


def open_profile(executable, profile, env):
    subprocess.run([executable, "--profile", profile["id"]], env=env, check=True, timeout=10)


def icon_center(hwnd, kind):
    icon = win32gui.SendMessage(hwnd, win32con.WM_GETICON, kind, 0)
    if not icon:
        return None
    side = 32
    # Top-down 32-bit BITMAPINFOHEADER, no colour table. Only this DIB is drawn on.
    header = struct.pack("<IiiHHIIiiII", 40, side, -side, 1, 32, win32con.BI_RGB, 0, 0, 0, 0, 0)
    create = ctypes.windll.gdi32.CreateDIBSection
    create.restype = wintypes.HBITMAP
    create.argtypes = (wintypes.HDC, ctypes.c_void_p, wintypes.UINT, ctypes.POINTER(ctypes.c_void_p),
                       wintypes.HANDLE, wintypes.DWORD)
    pixels = ctypes.c_void_p()
    with contextlib.ExitStack() as cleanup:
        dc = win32gui.CreateCompatibleDC(0)
        cleanup.callback(win32gui.DeleteDC, dc)
        bitmap = create(dc, header, win32con.DIB_RGB_COLORS, ctypes.byref(pixels), None, 0)
        if not bitmap:
            raise ctypes.WinError()
        cleanup.callback(win32gui.DeleteObject, bitmap)
        original = win32gui.SelectObject(dc, bitmap)
        cleanup.callback(win32gui.SelectObject, dc, original)
        win32gui.DrawIconEx(dc, 0, 0, icon, side, side, 0, 0, win32con.DI_NORMAL)
        rgb = win32gui.GetPixel(dc, side // 2, side // 2)
        return (rgb & 255, (rgb >> 8) & 255, (rgb >> 16) & 255)


def verify_window_icons(hwnd, name, expected):
    for label, kind in [("ICON_BIG", win32con.ICON_BIG), ("ICON_SMALL", win32con.ICON_SMALL)]:
        until(lambda: icon_center(hwnd, kind) == expected, f"{name} {label} to render {expected}")
        print(f"{name} {label}: centre pixel {expected}")


def has_tray(hwnd):
    class Identifier(ctypes.Structure):
        _fields_ = [("size", wintypes.DWORD), ("window", wintypes.HWND), ("icon_id", wintypes.UINT),
                    ("guid", ctypes.c_byte * 16)]

    identifier = Identifier(ctypes.sizeof(Identifier), hwnd, 1)
    rect = wintypes.RECT()
    return ctypes.windll.shell32.Shell_NotifyIconGetRect(ctypes.byref(identifier), ctypes.byref(rect)) >= 0


def verify_attention(hwnd_a, hwnd_b, origin_b, page_b):

    # A has a permanent tray entry; B uses close-to-disconnect and creates its
    # first entry only when the background app actually has new activity.
    until(lambda: has_tray(hwnd_a), "A per-window tray entry")
    assert not has_tray(hwnd_b), "B unexpectedly acquired an icon before any activity"
    offset = len(report(origin_b)["events"])
    win32gui.PostMessage(hwnd_b, win32con.WM_SYSCOMMAND, win32con.SC_MINIMIZE, 0)
    until(lambda: win32gui.IsIconic(hwnd_b) and True in pause_messages(origin_b, offset), "minimized B paused")
    page_b.evaluate("window.fixtureAlerts=0;addEventListener('keyhole-attention',()=>++window.fixtureAlerts)")
    for _ in range(2):
        with urlopen(Request(origin_b + "/__test/attention", method="POST"), timeout=2) as response:
            assert response.status == 200
    until(lambda: page_b.evaluate("window.fixtureAlerts") == 2, "two real WebSocket attention events")
    until(lambda: has_tray(hwnd_b), "B creating its own OS tray icon in response")
    assert win32gui.IsIconic(hwnd_b), "A new event brought B to the foreground"
    assert win32gui.IsWindowVisible(hwnd_a) and not win32gui.IsIconic(hwnd_a)

    # Drive Windows' version-4 notification-click callback without touching the user's mouse.
    callback = win32gui.RegisterWindowMessage("Keyhole.ProfileTray.v1")
    offset = len(report(origin_b)["events"])
    win32gui.PostMessage(hwnd_b, callback, 0, (1 << 16) | 1029)  # NIN_BALLOONUSERCLICK
    until(lambda: not win32gui.IsIconic(hwnd_b) and False in pause_messages(origin_b, offset), "click restoring B")
    assert win32gui.IsWindowVisible(hwnd_a) and not win32gui.IsIconic(hwnd_a)
    win32gui.PostMessage(hwnd_b, win32con.WM_CLOSE, 0)
    until(lambda: not win32gui.IsWindow(hwnd_b) and not has_tray(hwnd_b), "closing B removing its tray entry")
    assert has_tray(hwnd_a), "Closing B also removed A's icon"
    print("attention: B created its tray while minimized; notification activation resumed B; closing B removed only its entry")


def verify_preferences(manager, config_file, profile, hwnd, page, reopen):
    def save(fit, tray, *, address=None, expect_error=False):
        name = json.dumps("编辑 " + profile["name"])
        manager.evaluate(f"document.querySelector('button[aria-label=' + JSON.stringify({name}) + ']').click()")
        assert manager.evaluate("document.getElementById('editor').open")
        manager.evaluate("document.getElementById('fit-window').checked=" + json.dumps(fit) +
                         ";document.getElementById('close-to-tray').checked=" + json.dumps(tray))
        if address is not None:
            manager.evaluate("document.getElementById('address').value=" + json.dumps(address))
        manager.evaluate("document.getElementById('save').click()")
        if expect_error:
            until(lambda: manager.evaluate("!document.getElementById('editor-error').hidden"),
                  "save failure shown in editor")
            manager.evaluate("new Promise(resolve => { document.getElementById('editor').addEventListener("
                             "'close', () => resolve(true), {once:true}); document.getElementById('cancel-edit').click(); })")
        else:
            until(lambda: manager.evaluate("!document.getElementById('editor').open"), "saved preferences")
        stored = next(p for p in json.loads(config_file.read_text(encoding="utf-8"))["profiles"]
                      if p["id"] == profile["id"])
        return stored

    until(lambda: has_tray(hwnd), "initial permanent tray icon")
    assert abs(page.evaluate("innerWidth / innerHeight") - 1.6) > 0.02
    saved = save(True, False)
    assert saved["fit_window"] and not saved["close_to_tray"]
    assert win32gui.IsWindow(hwnd), "Saving local preferences destroyed the window"
    until(lambda: not has_tray(hwnd), "permanent icon removed")
    until(lambda: abs(page.evaluate("innerWidth / innerHeight") - 1.6) < 0.01,
          "existing window immediately fitted to the 1280×800 frame")

    # Deny replacement of the isolated fixture settings to exercise the commit failure path.
    lock = win32file.CreateFile(str(config_file), win32con.GENERIC_READ, win32con.FILE_SHARE_READ,
                                None, win32con.OPEN_EXISTING, win32con.FILE_ATTRIBUTE_NORMAL, 0)
    try:
        saved = save(False, True, expect_error=True)
        assert saved["fit_window"] and not saved["close_to_tray"]
        assert win32gui.IsWindow(hwnd) and not has_tray(hwnd)
    finally:
        lock.Close()

    saved = save(False, True)
    assert not saved["fit_window"] and saved["close_to_tray"], "Retry did not persist the new tray preference"
    assert win32gui.IsWindow(hwnd), "Retry closed the original window"
    until(lambda: has_tray(hwnd), "new permanent icon registered")
    win32gui.PostMessage(hwnd, win32con.WM_CLOSE, 0, 0)
    until(lambda: not win32gui.IsWindowVisible(hwnd), "window hidden using updated preference")
    save(False, False)
    assert has_tray(hwnd), "Hidden window lost its shell recovery entry"
    before_resume = drawn(page)
    reopen()
    until(lambda: win32gui.IsWindowVisible(hwnd) and not has_tray(hwnd), "window restored and temporary icon removed")
    until(lambda: drawn(page) > before_resume, "same WebView resumed decoding")
    assert win32gui.IsWindow(hwnd)
    print("preferences: window survived edits, write failure and hidden tray policy change")
    # A different path on the same origin must still use the full close/reconfigure path.
    saved = save(False, False, address=profile["url"] + "login")
    assert saved["url"].endswith("/login") and not win32gui.IsWindow(hwnd)


def topmost(hwnd):
    return bool(win32gui.GetWindowLong(hwnd, win32con.GWL_EXSTYLE) & win32con.WS_EX_TOPMOST)


def verify_pin(hwnd_a, page_a, hwnd_b, page_b, config, id_a, id_b, origin_a):
    def button_state(page):
        return page.evaluate("document.querySelector('[data-action=pin]')?.getAttribute('aria-pressed')")

    def check(pinned):
        expected = str(pinned).lower()
        until(lambda: topmost(hwnd_a) == pinned and button_state(page_a) == expected, "A pin state " + expected)
        assert not topmost(hwnd_b) and button_state(page_b) == "false", "B inherited A's pin"
        saved = {p["id"]: p.get("always_on_top", False) for p in json.loads(config.read_text("utf-8"))["profiles"]}
        assert saved[id_a] is pinned and not saved[id_b], saved

    check(False)  # existing profiles without the field
    offset = len(report(origin_a)["events"])
    click_control(page_a, "pin")
    check(True)
    assert not any(e["t"] == "b" for e in report(origin_a)["events"][offset:]), "local pin sent a remote click"
    page_a.call("Page.reload")
    until(lambda: drawn(page_a) > 0 and button_state(page_a) == "true", "reloaded document reads native preference")
    normal = win32gui.GetWindowRect(hwnd_a)
    page_a.key("F11", win32con.VK_F11)
    until(lambda: win32gui.GetWindowRect(hwnd_a) != normal, "A enters fullscreen")
    check(True)
    click_control(page_a, "pin")
    check(False)
    page_a.key("F11", win32con.VK_F11)
    until(lambda: win32gui.GetWindowRect(hwnd_a) == normal, "A exits fullscreen")
    check(False)
    click_control(page_a, "pin")
    check(True)


def verify_follow(hwnd, page, origin):
    page.evaluate("if (document.getElementById('toolbar').hidden) window.keyholeToggleToolbar()")
    until(lambda: page.evaluate("(() => { const b = document.getElementById('btn-window-follow'); return !b.hidden && !b.disabled; })()"),
          "follow is advertised by both the WebView and the host")
    page.evaluate("document.getElementById('btn-window-follow').click()")
    until(lambda: page.evaluate("window.__keyhole.app.state.windowFollowing === true"), "follow confirmed")
    flags = win32con.SWP_NOACTIVATE | win32con.SWP_NOZORDER | win32con.SWP_NOMOVE
    win32gui.SetWindowPos(hwnd, 0, 0, 0, 560, 460, flags)
    win32gui.SetWindowPos(hwnd, 0, 0, 0, 620, 560, flags)

    def matched():
        target = page.evaluate("[document.getElementById('viewport').offsetWidth, document.getElementById('viewport').offsetHeight]")
        changes = [e for e in report(origin)["events"] if e.get("t") == "resize" and e.get("a") == "update"]
        return changes and [changes[-1]["w"], changes[-1]["h"]] == target

    until(matched, "the final native window size reaching the stream host")
    left, top, right, bottom = win32gui.GetWindowRect(hwnd)
    assert (right - left, bottom - top) == (620, 560), "automatic fit overwrote the dragged native size"
    page.evaluate("document.getElementById('btn-window-follow').click()")
    until(lambda: page.evaluate("window.__keyhole.app.state.windowFollowing === false"), "follow restored")
    assert sum(e.get("a") == "restore" and e.get("t") == "resize" for e in report(origin)["events"]) == 1
    print("follow: native HWND resize reached the host; aspect fit did not overwrite it; restored once")


def run(executable, root, attention=False, preferences=False, pin=False, follow_size=False):
    exe = shutil.copy(executable, root)
    local, roaming = root / "Local", root / "Roaming"
    env = dict(os.environ, APPDATA=str(roaming), LOCALAPPDATA=str(local),
               WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS="--remote-debugging-port=0 --remote-debugging-address=127.0.0.1")
    with contextlib.ExitStack() as resources:
        color_a, color_b = (31, 173, 77), (210, 54, 106)
        a, origin_a, pass_a = fixture(root, "A", resources, color_a)
        b, origin_b, pass_b = fixture(root, "B", resources, color_b)
        if attention:
            b["close_to_tray"] = False
        if follow_size:
            a["fit_window"] = True
        config = roaming / "KeyholeClient"
        config.mkdir(parents=True)
        (config / "profiles.json").write_text(json.dumps(dict(version=1, profiles=[a, b])), encoding="utf-8")

        app = subprocess.Popen([exe, "--profile", a["id"]], env=env)
        resources.callback(stop, app)
        hwnd_a = until(lambda: window(app.pid, a["name"]), "A native window")
        page_a = login(local, a, origin_a, pass_a, resources)
        a_offset = len(report(origin_a)["events"])
        open_profile(exe, b, env)
        hwnd_b = until(lambda: window(app.pid, b["name"]), "B native window")

        # Separate the two test windows without synthesizing desktop mouse or keyboard input.
        flags = win32con.SWP_NOACTIVATE | win32con.SWP_NOZORDER
        win32gui.SetWindowPos(hwnd_a, 0, 10, 25, 400, 300, flags)
        win32gui.SetWindowPos(hwnd_b, 0, 430, 25, 400, 300, flags)
        page_b = login(local, b, origin_b, pass_b, resources)
        verify_window_icons(hwnd_a, a["name"], color_a)
        verify_window_icons(hwnd_b, b["name"], color_b)
        if follow_size:
            verify_follow(hwnd_a, page_a, origin_a)
            return
        if pin:
            verify_pin(hwnd_a, page_a, hwnd_b, page_b, config / "profiles.json", a["id"], b["id"], origin_a)
            page_a.connection.close()
            page_b.connection.close()
            stop(app)
            reopened = subprocess.Popen([exe, "--profile", a["id"]], env=env)
            resources.callback(stop, reopened)
            until(lambda: (h := window(reopened.pid, a["name"])) and topmost(h), "pin restored after process restart")
            open_profile(exe, b, env)
            until(lambda: (h := window(reopened.pid, b["name"])) and not topmost(h), "B restores at normal level")
            print("pin: independent native HWND styles, mouse toggle, reload, F11 and process restart verified")
            return
        if preferences:
            b_frames = drawn(page_b)
            socket = until(lambda: target_socket(local / "KeyholeClient/ManagerWebView2",
                                                 "http://khmanager.localhost"), "manager WebView")
            resources.callback(socket.close)
            manager = Page(socket)
            until(lambda: manager.evaluate("document.querySelector('button[aria-label^=\"编辑 \"]') !== null"),
                  "manager app rows ready")
            verify_preferences(manager, config / "profiles.json", a, hwnd_a, page_a,
                               lambda: open_profile(exe, a, env))
            until(lambda: drawn(page_b) > b_frames, "B still playing during edits to A")
            for origin in (origin_a, origin_b):
                assert report(origin)["wsConnections"] == 1 and report(origin)["logins"]["ok"] == 1
            print("preferences: both streams kept one login and one WebSocket; an address edit closed only A")
            return
        b_offset = len(report(origin_b)["events"])
        a_frames, b_frames = drawn(page_a), drawn(page_b)
        until(lambda: drawn(page_a) > a_frames and drawn(page_b) > b_frames, "both visible streams drawing")
        assert True not in pause_messages(origin_a, a_offset), "Opening B paused the still-visible A"
        failures = []
        for mode in ["minimize", "tray"]:
            a_offset = len(report(origin_a)["events"])
            b_frames = drawn(page_b)
            if mode == "minimize":
                win32gui.ShowWindow(hwnd_a, win32con.SW_MINIMIZE)
                until(lambda: win32gui.IsIconic(hwnd_a), "A minimized")
            else:
                win32gui.PostMessage(hwnd_a, win32con.WM_CLOSE, 0)
                until(lambda: not win32gui.IsWindowVisible(hwnd_a), "A hidden to tray")
            try:
                until(lambda: True in pause_messages(origin_a, a_offset), "A sent paused=true for " + mode, 8)
            except AssertionError as error:
                failures.append(str(error))
            until(lambda: drawn(page_b) > b_frames, "B drawing while A is hidden")
            a_frames = drawn(page_a)
            resume_offset = len(report(origin_a)["events"])
            open_profile(exe, a, env)
            until(lambda: win32gui.IsWindowVisible(hwnd_a) and not win32gui.IsIconic(hwnd_a), "A restored")
            try:
                until(lambda: False in pause_messages(origin_a, resume_offset), "A sent paused=false for " + mode, 8)
            except AssertionError as error:
                failures.append(str(error))
            # More than one draw rules out counting only the cached picture released on resume.
            until(lambda: drawn(page_a) >= a_frames + 2, "A drawing new full JPEG frames")
            assert True not in pause_messages(origin_b, b_offset), "Other visible stream unexpectedly paused"
            assert report(origin_a)["wsConnections"] == report(origin_b)["wsConnections"] == 1, "Unexpected reconnect"
            print(f"{mode}: A pause transitions {pause_messages(origin_a, a_offset)}, B stayed active")
        if failures:
            raise AssertionError("; ".join(failures))
        if attention:
            verify_attention(hwnd_a, hwnd_b, origin_b, page_b)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable", type=Path)
    parser.add_argument("--attention", action="store_true", help="exercise real per-app shell notifications")
    parser.add_argument("--preferences", action="store_true", help="exercise live edits and disk failure")
    parser.add_argument("--pin", action="store_true", help="verify per-window always-on-top and its persisted state")
    parser.add_argument("--follow-size", action="store_true", help="resize a native HWND and verify the latest shared size and restore")
    args = parser.parse_args()
    test_root = Path(tempfile.mkdtemp(prefix="keyhole-multi-pause-"))
    try:
        run(args.executable.resolve(strict=True), test_root, args.attention, args.preferences, args.pin, args.follow_size)
    finally:
        until(lambda: shutil.rmtree(test_root) is None, "WebView2 releasing the temporary test directory")
