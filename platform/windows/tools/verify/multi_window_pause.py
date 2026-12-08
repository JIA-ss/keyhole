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
import subprocess
import tempfile
from urllib.request import Request, urlopen
import uuid

from PIL import Image
import win32con
import win32gui

from borderless import Page, REPO, available_port_pair, stop, target_socket, until, window


def fixture(root, name, resources):
    directory = root / name
    (directory / "media").mkdir(parents=True)
    Image.new("RGB", (1280, 800), (42, 102, 162)).save(directory / "media/pattern.jpg")
    server = shutil.copy(REPO / "platform/windows/tools/testserver/server.mjs", directory)
    password = secrets.token_urlsafe(20)
    for attempt in range(3):
        port = available_port_pair()
        origin = f"http://127.0.0.1:{port}"
        process = subprocess.Popen(["node", server, "--repo", REPO, "--port", str(port), "--password", password],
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


def verify_attention(hwnd_a, hwnd_b, origin_b, page_b):
    class Identifier(ctypes.Structure):
        _fields_ = [("size", wintypes.DWORD), ("window", wintypes.HWND), ("icon_id", wintypes.UINT),
                    ("guid", ctypes.c_byte * 16)]

    def has_tray(hwnd):
        identifier = Identifier(ctypes.sizeof(Identifier), hwnd, 1)
        rect = wintypes.RECT()
        return ctypes.windll.shell32.Shell_NotifyIconGetRect(ctypes.byref(identifier), ctypes.byref(rect)) >= 0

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


def run(executable, root, attention=False):
    exe = shutil.copy(executable, root)
    local, roaming = root / "Local", root / "Roaming"
    env = dict(os.environ, APPDATA=str(roaming), LOCALAPPDATA=str(local),
               WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS="--remote-debugging-port=0 --remote-debugging-address=127.0.0.1")
    with contextlib.ExitStack() as resources:
        a, origin_a, pass_a = fixture(root, "A", resources)
        b, origin_b, pass_b = fixture(root, "B", resources)
        if attention:
            b["close_to_tray"] = False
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
    args = parser.parse_args()
    test_root = Path(tempfile.mkdtemp(prefix="keyhole-multi-pause-"))
    try:
        run(args.executable.resolve(strict=True), test_root, args.attention)
    finally:
        until(lambda: shutil.rmtree(test_root) is None, "WebView2 releasing the temporary test directory")
