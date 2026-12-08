"""Check native window restoration against a disposable connection and localhost page.

Run on Windows: python window_placement.py <path-to-KeyholeClient.exe>
Uses the same Python dependencies as borderless.py; no real account or input is used.
"""
import argparse
import contextlib
import ctypes
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import threading
import uuid

import win32api
import win32con
import win32gui
from borderless import Page, stop, target_socket, until, window


class Fixture(BaseHTTPRequestHandler):
    def do_GET(self):
        body = b"<!doctype html><title>Placement fixture</title>"
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


def run(executable, root):
    title = "Keyhole placement fixture"
    exe = shutil.copy2(executable, root)
    roaming, local = root / "Roaming", root / "Local"
    config_dir = roaming / "KeyholeClient"
    config_dir.mkdir(parents=True)
    config = config_dir / "profiles.json"
    env = dict(os.environ, APPDATA=str(roaming), LOCALAPPDATA=str(local),
               WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS="--remote-debugging-port=0")
    with contextlib.ExitStack() as cleanup:
        server = ThreadingHTTPServer(("127.0.0.1", 0), Fixture)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        cleanup.callback(server.server_close)
        cleanup.callback(server.shutdown)
        origin = f"http://127.0.0.1:{server.server_port}"
        profile = dict(name=title, url=origin+"/", id=str(uuid.uuid4()), browser_id=str(uuid.uuid4()),
                       remember_login=True, remember_password=False, close_to_tray=False, fit_window=False)
        screen = win32api.GetMonitorInfo(win32api.MonitorFromPoint((0, 0), win32con.MONITOR_DEFAULTTOPRIMARY))
        left, top, right, bottom = screen["Work"]
        legacy = dict(profile, name=title+" legacy", id=str(uuid.uuid4()), browser_id=str(uuid.uuid4()),
                      window=dict(x=left+80, y=top+80, width=620, height=420, maximized=False))
        away = dict(profile, name=title+" removed monitor", id=str(uuid.uuid4()), browser_id=str(uuid.uuid4()),
                    window=dict(x=1_000_000, y=1_000_000, width=620, height=420,
                                maximized=False, workspace_bounds=True))
        config.write_text(json.dumps(dict(version=1, profiles=[profile, legacy, away])), encoding="utf-8")
        args = [exe, "--profile", profile["id"]]
        owner = subprocess.Popen(args, env=env)
        cleanup.callback(stop, owner)
        live = lambda: window(owner.pid, title)
        hwnd = until(lambda: (h := live()) and win32gui.IsWindowVisible(h) and h, "first window")
        ready = lambda: target_socket(local / "KeyholeClient" / "Profiles" / profile["browser_id"], origin)
        until(ready, "fixture page").close()
        screen = win32api.GetMonitorInfo(win32api.MonitorFromWindow(hwnd, win32con.MONITOR_DEFAULTTONEAREST))
        left, top, right, bottom = screen["Work"]
        w, h = (right-left)//2, (bottom-top)//2
        x, y = left+(right-left)//5, top+(bottom-top)//5
        win32gui.SetWindowPos(hwnd, 0, x, y, w, h, win32con.SWP_NOZORDER | win32con.SWP_NOACTIVATE)
        normal = until(lambda: (rect := win32gui.GetWindowRect(hwnd)) and rect[:2] == (x, y) and rect,
                       "fixture window moved")
        normal_workspace = win32gui.GetWindowPlacement(hwnd)[4]

        def disconnect_then_reopen():
            win32gui.PostMessage(live(), win32con.WM_CLOSE, 0, 0)
            until(lambda: live() is None, "connection closed")
            # The native window is destroyed just before the configuration is saved.
            until(lambda: config.stat().st_mtime_ns > stamp, "saved placement")
            subprocess.run(args, env=env, check=True, timeout=6)
            return until(lambda: (h := live()) and win32gui.IsWindowVisible(h) and h, "reopened connection")

        for mode in ("maximized", "minimized from maximized", "fullscreen from maximized",
                     "fullscreen round-trip", "hidden from maximized", "hidden from normal"):
            stamp = config.stat().st_mtime_ns
            expect_max = mode != "hidden from normal"
            if expect_max:
                win32gui.ShowWindow(hwnd, win32con.SW_MAXIMIZE)
                until(lambda: ctypes.windll.user32.IsZoomed(hwnd), "maximized fixture")
            if mode == "minimized from maximized":
                win32gui.ShowWindow(hwnd, win32con.SW_MINIMIZE)
                until(lambda: win32gui.IsIconic(hwnd), "minimized fixture")
            if mode in ("fullscreen from maximized", "fullscreen round-trip"):
                with contextlib.closing(until(ready, "fullscreen fixture")) as ws:
                    page = Page(ws)
                    until(lambda: page.evaluate("document.readyState === 'complete' && typeof window.keyholeToggleToolbar === 'function'"), "current viewer hook")
                    previous_rect = win32gui.GetWindowRect(hwnd)
                    # Exercise the native transition without depending on which fixture owns
                    # keyboard focus. borderless.py separately verifies the F11 binding.
                    page.evaluate("window.ipc.postMessage('fullscreen')")
                    until(lambda: win32gui.GetWindowRect(hwnd) == screen["Monitor"], "fullscreen fixture")
                    if mode == "fullscreen round-trip":
                        page.evaluate("window.ipc.postMessage('fullscreen')")
                        until(lambda: win32gui.GetWindowRect(hwnd) == previous_rect and
                              ctypes.windll.user32.IsZoomed(hwnd), "F11 returning to maximized")
            if mode.startswith("hidden"):
                win32gui.ShowWindow(hwnd, win32con.SW_HIDE)
            hwnd = disconnect_then_reopen()
            persisted = json.loads(config.read_text(encoding="utf-8"))["profiles"][0]["window"]
            assert persisted and persisted["maximized"] == expect_max, (mode, persisted)
            until(lambda: bool(ctypes.windll.user32.IsZoomed(hwnd)) == expect_max, mode)
            if expect_max:
                win32gui.ShowWindow(hwnd, win32con.SW_RESTORE)
            until(lambda: not ctypes.windll.user32.IsZoomed(hwnd)
                  and win32gui.GetWindowRect(hwnd) == normal
                  and win32gui.GetWindowPlacement(hwnd)[4] == normal_workspace, f"normal rectangle after {mode}")
            print(f"PASS {mode}: restored {normal}")

        for sample in (legacy, away):
            subprocess.run([exe, "--profile", sample["id"]], env=env, timeout=6, check=True)
            hwnd = until(lambda: (h := window(owner.pid, sample["name"])) and win32gui.IsWindowVisible(h) and h,
                         sample["name"])
            rect = win32gui.GetWindowRect(hwnd)
            if sample is legacy:
                assert rect[:2] == (legacy["window"]["x"], legacy["window"]["y"]), rect
                assert win32gui.GetClientRect(hwnd)[2:] == (620, 420)
            else:
                x, y = (rect[0]+rect[2])//2, rect[1]+16
                m = win32api.MonitorFromPoint((x, y), win32con.MONITOR_DEFAULTTONULL)
                assert m, f"Offscreen grip: {rect}"
                l, t, r, b = win32api.GetMonitorInfo(m)["Work"]
                assert l <= x < r and t <= y < b, f"Unreachable grip: {rect}"
            print(f"PASS {sample['name']}: {rect}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable", type=Path)
    args = parser.parse_args()
    ctypes.windll.user32.SetProcessDpiAwarenessContext(ctypes.c_void_p(-4))
    directory = tempfile.mkdtemp(prefix="keyhole-window-placement-")
    try:
        run(args.executable.resolve(strict=True), Path(directory))
    finally:
        until(lambda: shutil.rmtree(directory) is None, "WebView2 releasing the fixture directory")
