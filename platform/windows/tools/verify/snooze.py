"""Exercise per-profile snooze through real Windows tray menus and WebSocket events.

Run `python snooze.py <release EXE>` with the same dependencies as multi_window_pause.py.
Only fixture-owned HWNDs receive messages. The system clock and the user's profiles are untouched.
"""
import argparse
import contextlib
import ctypes
from ctypes import wintypes
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
from urllib.request import Request, urlopen

import win32con
import win32gui
import win32process

from borderless import stop, until, window
from multi_window_pause import drawn, fixture, has_tray, login, open_profile, report


USER = ctypes.WinDLL("user32", use_last_error=True)
USER.GetMenuStringW.argtypes = [wintypes.HMENU, wintypes.UINT, wintypes.LPWSTR, ctypes.c_int, wintypes.UINT]
TRAY_CALLBACK = win32gui.RegisterWindowMessage("Keyhole.ProfileTray.v1")
MUTE = "静音提醒 1 小时"
RESUME = "恢复提醒"


def windows(pid, tid, name):
    found = []
    def visit(h, _):
        thread, owner = win32process.GetWindowThreadProcessId(h)
        if owner == pid and thread == tid and win32gui.GetClassName(h) == name:
            found.append(h)
    win32gui.EnumWindows(visit, None)
    return found


def menu_text(menu, pos):
    text = ctypes.create_unicode_buffer(256)
    USER.GetMenuStringW(menu, pos, text, len(text), win32con.MF_BYPOSITION)
    return text.value


def menu_of(popup):
    _, menu = win32gui.SendMessageTimeout(popup, 0x1E1, 0, 0, win32con.SMTO_ABORTIFHUNG, 500)  # MN_GETHMENU
    return menu


def popup_window(owner, message, wparam, lparam):
    tid, pid = win32process.GetWindowThreadProcessId(owner)
    # WebView2 can finish activating its HWND after the shell icon registers, dismissing an
    # early popup on restart. Request again only when this fixture has no open popup.
    next_open = 0
    def show():
        nonlocal next_open
        menus = windows(pid, tid, "#32768")
        for h in menus:
            if win32gui.IsWindowVisible(h):
                return h
        if not menus and time.monotonic() >= next_open:
            win32gui.PostMessage(owner, message, wparam, lparam)
            next_open = time.monotonic() + 1
    return until(show, "fixture tray menu")


def named_position(menu, label):
    positions = [i for i in range(win32gui.GetMenuItemCount(menu)) if menu_text(menu, i) == label]
    assert len(positions) == 1, f"Expected one native menu command: {label}"
    return positions[0]


def select_total_tray(hwnd, label):
    # Resolve the ID from the real menu every time. This route also covers connections
    # whose profile has no persistent icon. All window messages target this fixture's PID.
    tid, pid = win32process.GetWindowThreadProcessId(hwnd)
    owners = windows(pid, tid, "tray_icon_app")
    assert len(owners) == 1
    owner = owners[0]
    popup = popup_window(owner, 6002, 0, win32con.WM_RBUTTONUP)  # tray-icon 0.25.1 callback
    try:
        menu = menu_of(popup)
        alerts = win32gui.GetSubMenu(menu, named_position(menu, "应用提醒"))
        position = named_position(alerts, win32gui.GetWindowText(hwnd) + " · " + label)
        command = win32gui.GetMenuItemID(alerts, position)
        assert 0 < command < 65536
        assert not win32gui.GetMenuState(alerts, position, win32con.MF_BYPOSITION) & win32con.MF_DISABLED
    finally:
        win32gui.PostMessage(owner, win32con.WM_CANCELMODE, 0, 0)
        until(lambda: not win32gui.IsWindow(popup), "closing total tray menu")
    win32gui.PostMessage(owner, win32con.WM_COMMAND, command, 0)


def tray_item(hwnd, expect, select=False):
    tid, pid = win32process.GetWindowThreadProcessId(hwnd)
    until(lambda: has_tray(hwnd), "this connection registering its native tray icon")
    assert not windows(pid, tid, "#32768"), "Fixture already has an open menu"
    # Standard version-4 Shell_NotifyIconW context-menu callback for this HWND's icon #1.
    popup = popup_window(hwnd, TRAY_CALLBACK, 0, (1 << 16) | win32con.WM_CONTEXTMENU)
    try:
        menu = menu_of(popup)
        position = named_position(menu, expect)
        assert win32gui.GetMenuItemID(menu, position) == 4
    finally:
        if win32gui.IsWindow(popup):
            owners = windows(pid, tid, "Static")
            assert len(owners) == 1, "Expected one synthetic tray menu owner"
            win32gui.PostMessage(owners[0], win32con.WM_CANCELMODE, 0, 0)
            until(lambda: not win32gui.IsWindow(popup), "closing the fixture menu")
    if select:
        select_total_tray(hwnd, expect)


def snoozed_at(config, profile):
    data = json.loads(config.read_text(encoding="utf-8"))
    return next(p for p in data["profiles"] if p["id"] == profile["id"]).get("snoozed_until") or 0


def activity(origin, page):
    page.evaluate("window.fixtureNotice=false;addEventListener('keyhole-attention',"
                  "()=>{window.fixtureNotice=true},{once:true})")
    with urlopen(Request(origin + "/__test/attention", method="POST"), timeout=2) as response:
        assert json.load(response)["viewers"] == 1
    until(lambda: page.evaluate("window.fixtureNotice"), "real WebSocket activity in this viewer")


def run(executable, root):
    with contextlib.ExitStack() as resources:
        a, origin_a, password_a = fixture(root, "muted", resources)
        b, origin_b, password_b = fixture(root, "unmuted", resources)
        b["close_to_tray"] = False  # an activity must create B's temporary Shell icon
        exe = shutil.copy2(executable, root)
        local, roaming = root / "Local", root / "Roaming"
        config = roaming / "KeyholeClient/profiles.json"
        config.parent.mkdir(parents=True)
        config.write_text(json.dumps(dict(version=1, profiles=[a, b])), encoding="utf-8")
        env = dict(os.environ, LOCALAPPDATA=str(local), APPDATA=str(roaming),
                   WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS="--remote-debugging-port=0")

        def launch():
            owner = subprocess.Popen([exe, "--profile", a["id"]], env=env)
            resources.callback(stop, owner)
            return owner, until(lambda: (h := window(owner.pid, a["name"])) and win32gui.IsWindowVisible(h) and h,
                                "A visible window")

        first, hwnd_a = launch()
        page_a = login(local, a, origin_a, password_a, resources)
        open_profile(exe, b, env)
        hwnd_b = until(lambda: window(first.pid, b["name"]), "B window")
        page_b = login(local, b, origin_b, password_b, resources)
        initial_frames = drawn(page_a), drawn(page_b)
        before = int(time.time())
        tray_item(hwnd_a, MUTE, select=True)
        deadline = until(lambda: snoozed_at(config, a), "persisting A snooze")
        assert before + 3599 <= deadline <= int(time.time()) + 3601
        assert snoozed_at(config, b) == 0
        tray_item(hwnd_a, RESUME)
        assert not has_tray(hwnd_b)
        select_total_tray(hwnd_b, MUTE)
        until(lambda: snoozed_at(config, b), "total tray snoozing B without a dedicated icon")
        select_total_tray(hwnd_b, RESUME)
        until(lambda: snoozed_at(config, b) == 0, "total tray restoring B")
        assert snoozed_at(config, a) == deadline and not has_tray(hwnd_b)
        until(lambda: drawn(page_a) > initial_frames[0] and drawn(page_b) > initial_frames[1],
              "both streams continuing after A was muted")
        for hwnd in [hwnd_a, hwnd_b]:
            win32gui.PostMessage(hwnd, win32con.WM_SYSCOMMAND, win32con.SC_MINIMIZE, 0)
            until(lambda: win32gui.IsIconic(hwnd), "minimizing fixture window")
        assert has_tray(hwnd_a) and not has_tray(hwnd_b)
        activity(origin_a, page_a)
        activity(origin_b, page_b)
        until(lambda: has_tray(hwnd_b), "B's unsnoozed event reaching the Shell")
        assert all(win32gui.IsIconic(h) for h in (hwnd_a, hwnd_b))
        assert all(report(origin)["wsConnections"] == 1 for origin in (origin_a, origin_b))
        tray_item(hwnd_a, RESUME, select=True)
        until(lambda: snoozed_at(config, a) == 0, "manual resume persisted")
        tray_item(hwnd_a, MUTE, select=True)
        saved = until(lambda: snoozed_at(config, a), "snooze before restart")

        stop(first)
        second, hwnd_a = launch()
        tray_item(hwnd_a, RESUME)
        assert snoozed_at(config, a) == saved, "Restart changed the original snooze deadline"
        stop(second)
        # Preserve the store shape, shorten only this disposable fixture's deadline.
        entries = json.loads(config.read_text(encoding="utf-8"))
        expiry = int(time.time()) + 12
        next(p for p in entries["profiles"] if p["id"] == a["id"])["snoozed_until"] = expiry
        config.write_text(json.dumps(entries), encoding="utf-8")
        _, hwnd_a = launch()
        tray_item(hwnd_a, RESUME)
        until(lambda: time.time() >= expiry + 0.1, "fixture snooze expiration", 16)
        tray_item(hwnd_a, MUTE)
        print("PASS: independent 1-hour snooze, live streams, manual resume, restart and wall-clock expiry")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable", type=Path)
    args = parser.parse_args()
    root = Path(tempfile.mkdtemp(prefix="keyhole-tray-snooze-")).resolve()
    try:
        run(args.executable.resolve(strict=True), root)
    finally:
        until(lambda: shutil.rmtree(root) is None, "fixture WebViews releasing files")
