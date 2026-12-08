"""Run against the Windows release EXE: python borderless.py <path-to-KeyholeClient.exe>

Requires Node and Python with Pillow, pywin32 and websocket-client. Uses a temporary
copy of the EXE, isolated user data and a synthetic two-colour frame on localhost.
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
import socket
import subprocess
import tempfile
import time
from urllib.request import urlopen
import uuid

from PIL import Image, ImageDraw
import websocket
import win32api
import win32con
import win32gui
import win32process


REPO = Path(__file__).resolve().parents[4]
TITLE = "Keyhole borderless fixture"


def until(check, description, timeout=20):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            result = check()
            if result:
                return result
        except (OSError, StopIteration, ValueError):
            pass
        time.sleep(0.12)
    raise AssertionError(f"Timed out waiting for {description}")


def available_port_pair():
    for _ in range(200):
        with socket.socket() as first, socket.socket() as second:
            first.bind(("127.0.0.1", 0))
            port = first.getsockname()[1]
            if port < 65535:
                try:
                    second.bind(("127.0.0.1", port + 1))
                    return port
                except OSError:
                    continue
    raise RuntimeError("No free loopback port pair for the fixture")


def stop(process):
    if process.poll() is None:
        process.terminate()
    process.wait(timeout=8)


def window(pid, title):
    found = []

    def collect(hwnd, _):
        if win32process.GetWindowThreadProcessId(hwnd)[1] == pid and win32gui.GetWindowText(hwnd) == title:
            found.append(hwnd)

    win32gui.EnumWindows(collect, None)
    return next(iter(found), None)


def target_socket(profile_dir, origin):
    port_file = next(profile_dir.rglob("DevToolsActivePort"))
    port = int(port_file.read_text().splitlines()[0])
    with urlopen(f"http://127.0.0.1:{port}/json/list", timeout=2) as response:
        pages = json.load(response)
    target = next(page for page in pages if page["type"] == "page" and page["url"].startswith(origin + "/"))
    return websocket.create_connection(target["webSocketDebuggerUrl"], suppress_origin=True, timeout=5)


class Page:
    def __init__(self, connection):
        self.connection = connection
        self.sequence = 0

    def call(self, method, **params):
        self.sequence += 1
        self.connection.send(json.dumps(dict(id=self.sequence, method=method, params=params)))
        while True:
            reply = json.loads(self.connection.recv())
            if reply.get("id") == self.sequence:
                if "error" in reply:
                    raise RuntimeError(f"WebView2 command failed: {method}")
                return reply["result"]

    def evaluate(self, expression):
        reply = self.call("Runtime.evaluate", expression=expression, returnByValue=True)
        if "exceptionDetails" in reply:
            raise RuntimeError("Fixture page evaluation failed")
        return reply["result"].get("value")

    def key(self, key, vk):
        # Chromium dispatches the native button's Enter activation on keypress.
        text = {"text": "\r"} if key == "Enter" else {}
        self.call("Input.dispatchKeyEvent", type="keyDown" if text else "rawKeyDown",
                  key=key, code=key, windowsVirtualKeyCode=vk, **text)
        self.call("Input.dispatchKeyEvent", type="keyUp", key=key, code=key, windowsVirtualKeyCode=vk)


def rect_near(left, right, tolerance=2):
    return max(abs(a - b) for a, b in zip(left, right)) <= tolerance


def caption_at(window, point):
    # Identify the native draggable region belonging to this test's WebView.
    # WindowFromPoint could see another application's overlapping window.
    matches = []
    x, y = point
    packed = ((y & 0xffff) << 16) | (x & 0xffff)

    def check(child, _):
        left, top, right, bottom = win32gui.GetWindowRect(child)
        if win32gui.IsWindowVisible(child) and left <= x < right and top <= y < bottom:
            _, part = win32gui.SendMessageTimeout(child, win32con.WM_NCHITTEST, 0, packed,
                                                  win32con.SMTO_ABORTIFHUNG, 500)
            if part == win32con.HTCAPTION:
                matches.append(child)

    win32gui.EnumChildWindows(window, check, None)
    return next(iter(matches), None)


def client_insets(hwnd, visible_frame=False):
    if visible_frame:
        bounds = wintypes.RECT()
        hr = ctypes.windll.dwmapi.DwmGetWindowAttribute(
            wintypes.HWND(hwnd), 9, ctypes.byref(bounds), ctypes.sizeof(bounds))
        if hr != 0:
            raise RuntimeError(f"DwmGetWindowAttribute failed: {hr}")
        left, top, right, bottom = bounds.left, bounds.top, bounds.right, bounds.bottom
    else:
        left, top, right, bottom = win32gui.GetWindowRect(hwnd)
    _, _, width, height = win32gui.GetClientRect(hwnd)
    x, y = win32gui.ClientToScreen(hwnd, (0, 0))
    return (x - left, y - top, right - x - width, bottom - y - height)


def picture(page):
    return page.evaluate("""(() => {
      const rect = id => {
        const {x, y, width, height} = document.getElementById(id).getBoundingClientRect();
        return [x, y, width, height];
      };
      const canvas = document.getElementById('screen'), ctx = canvas.getContext('2d');
      const rgb = x => [...ctx.getImageData(x, 400, 1, 1).data].slice(0,3);
      return {page:[0,0,innerWidth,innerHeight], canvas:rect('screen'), viewport:rect('viewport'),
              toolbar:rect('toolbar')[3], left:rgb(200), right:rgb(1000)};
    })()""")


def native_region(hwnd):
    ctypes.windll.gdi32.CreateRectRgn.restype = wintypes.HANDLE
    region = ctypes.windll.gdi32.CreateRectRgn(0, 0, 0, 0)
    try:
        if not ctypes.windll.user32.GetWindowRgn(wintypes.HWND(hwnd), wintypes.HANDLE(region)):
            return None
        box = wintypes.RECT()
        ctypes.windll.gdi32.GetRgnBox(wintypes.HANDLE(region), ctypes.byref(box))
        return [box.left, box.top, box.right, box.bottom], [
            bool(ctypes.windll.gdi32.PtInRegion(wintypes.HANDLE(region), x, y))
            for x, y in [(box.left+1,box.top+1), (box.right-2,box.top+1),
                         (box.left+1,box.bottom-2), (box.right-2,box.bottom-2),
                         ((box.left+box.right)//2,box.top+1)]]
    finally:
        ctypes.windll.gdi32.DeleteObject(wintypes.HANDLE(region))


def click_control(page, action):
    def hover():
        # Maximize/restore changes both the HWND and the WebView asynchronously.
        point = page.evaluate(f"""(() => {{
          const box=document.querySelector('#keyhole-window-controls [data-action={action}]').getBoundingClientRect();
          return [box.x+box.width/2,box.y+box.height/2];
        }})()""")
        x, y = point
        page.call("Input.dispatchMouseEvent", type="mouseMoved", x=x, y=y+40)
        page.call("Input.dispatchMouseEvent", type="mouseMoved", x=x, y=y)
        return point if page.evaluate("document.getElementById('keyhole-window-controls').style.pointerEvents === 'auto'") else None
    x, y = until(hover, "hover revealing local window controls")
    for event in ("mousePressed", "mouseReleased"):
        page.call("Input.dispatchMouseEvent", type=event, x=x, y=y, button="left", clickCount=1)


def run(executable, root, rounded):
    port = available_port_pair()
    origin = f"http://127.0.0.1:{port}"
    password = secrets.token_urlsafe(20)
    # Both fixtures have the same dark matte. Only the first has four curved rims.
    image = Image.new("RGB", (1280, 800), (30, 30, 30))
    mask = Image.new("L", image.size, 0)
    ImageDraw.Draw(mask).rounded_rectangle((3, 3, 1275, 792), radius=32 if rounded else 0, fill=255)
    fill = Image.new("RGB", image.size, (23, 142, 87))
    fill.paste((221, 93, 49), (640, 0, 1280, 800))
    image.paste(fill, (0, 0), mask)
    (root / "media").mkdir()
    image.save(root / "media" / "pattern.jpg", quality=95)
    server = shutil.copy(REPO / "platform/windows/tools/testserver/server.mjs", root)
    local_exe = shutil.copy(executable, root)
    local, roaming = root / "Local", root / "Roaming"
    config = roaming / "KeyholeClient"
    config.mkdir(parents=True)
    profile = dict(id=str(uuid.uuid4()), browser_id=str(uuid.uuid4()), name=TITLE, url=origin + "/",
                   fit_window=True, remember_login=True, remember_password=False, close_to_tray=True)
    # An omitted borderless flag exercises the default used by older connection files.
    (config / "profiles.json").write_text(json.dumps(dict(version=1, profiles=[profile])), encoding="utf-8")
    env = dict(os.environ, APPDATA=str(roaming), LOCALAPPDATA=str(local),
               WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS="--remote-debugging-port=0 --remote-debugging-address=127.0.0.1")
    with contextlib.ExitStack() as resources:
        fixture = subprocess.Popen(["node", server, "--repo", REPO, "--port", str(port), "--password", password],
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                   creationflags=subprocess.CREATE_NO_WINDOW)
        resources.callback(stop, fixture)
        until(lambda: urlopen(origin + "/healthz", timeout=1).read() == b"ok", "fixture startup")
        app = subprocess.Popen([local_exe, "--profile", profile["id"]], env=env)
        resources.callback(stop, app)
        remote = until(lambda: window(app.pid, TITLE), "native remote window")
        manager = until(lambda: window(app.pid, "Keyhole · 应用连接"), "native manager window")
        manager_data = local / "KeyholeClient/ManagerWebView2"
        manager_socket = until(lambda: target_socket(manager_data, "http://khmanager.localhost"), "local manager WebView2")
        resources.callback(manager_socket.close)
        manager_page = Page(manager_socket)
        until(lambda: manager_page.evaluate("document.getElementById('add')?.disabled === false"), "ready manager button")
        assert manager_page.evaluate("document.getElementById('add').click(); document.getElementById('editor').open")
        manager_page.evaluate("document.getElementById('cancel-edit').click()")

        data = local / "KeyholeClient/Profiles" / profile["browser_id"]
        connection = until(lambda: target_socket(data, origin), "fixture WebView2 endpoint")
        resources.callback(connection.close)
        page = Page(connection)
        until(lambda: page.evaluate("!!document.querySelector('input[name=password]')"), "sign-in form")
        page.evaluate("document.querySelector('input[name=password]').value=" + json.dumps(password) +
                      ";document.querySelector('form').requestSubmit()")
        until(lambda: page.evaluate("window.__keyhole?.app.player.stats.drawn > 0"), "first decoded test picture")
        until(lambda: win32gui.IsWindowVisible(remote), "visible remote window")
        remote_style = win32gui.GetWindowLong(remote, win32con.GWL_STYLE) & 0xffffffff
        manager_style = win32gui.GetWindowLong(manager, win32con.GWL_STYLE) & 0xffffffff
        assert manager_style & win32con.WS_CAPTION == win32con.WS_CAPTION, f"Manager lost its caption: {manager_style:#010x}"
        # Tao retains WS_CAPTION for top-level windows, including undecorated ones,
        # and implements the decoration choice in WM_NCCALCSIZE. Measure the real
        # caption using the screen coordinates of the client area.
        remote_insets, manager_insets = client_insets(remote, True), client_insets(manager)
        if not rounded:
            assert rect_near(remote_insets, (0, 0, 0, 0)), f"Remote has visible frame insets: {remote_insets} (window {client_insets(remote)})"
        assert manager_insets[1] > 8, f"Manager has no native title bar: {manager_insets}"

        def fills_window():
            frame = picture(page)
            return frame if frame["toolbar"] == 0 and rect_near(frame["viewport"], frame["page"]) and rect_near(frame["canvas"], frame["page"]) else None

        frame = until(fills_window, "edge-to-edge test picture")
        assert rect_near(frame["left"], (23, 142, 87), 6) and rect_near(frame["right"], (221, 93, 49), 6), frame
        if rounded:
            region = until(lambda: native_region(remote), "rounded native window region")
            assert region[1] == [False, False, False, False, True], region
        else:
            time.sleep(.4)
            assert not native_region(remote), "Rectangular content on a dark matte was clipped"
        original = win32gui.GetWindowRect(remote)
        css_mid, dpr = page.evaluate("[innerWidth / 2, devicePixelRatio]")
        grip_point = win32gui.ClientToScreen(remote, (round(css_mid*dpr), round(10*dpr)))
        def reveal_grip():
            page.call("Input.dispatchMouseEvent", type="mouseMoved", x=css_mid, y=27)
            return caption_at(remote, grip_point)
        grip = until(reveal_grip, "native WebView2 caption hit on the drag handle")
        assert not caption_at(remote, (grip_point[0], grip_point[1]+round(64*dpr))), "Picture steals normal clicks"
        # Target only the test HWND. A title-bar double click must operate on
        # the actual top-level window without moving the user's physical mouse.
        packed = ((grip_point[1] & 0xffff) << 16) | (grip_point[0] & 0xffff)
        def maximize_via_grip():
            if ctypes.windll.user32.IsZoomed(remote):
                return True
            # WebView2 can recreate its native caption child during a deferred fit.
            active_grip = reveal_grip()
            if active_grip:
                win32gui.SendMessageTimeout(active_grip, win32con.WM_NCLBUTTONDBLCLK, win32con.HTCAPTION,
                                            packed, win32con.SMTO_ABORTIFHUNG, 500)
            return ctypes.windll.user32.IsZoomed(remote)
        until(maximize_via_grip, "grab handle maximizes the top-level window")
        until(lambda: not native_region(remote), "rectangular maximized window")
        win32gui.ShowWindow(remote, win32con.SW_RESTORE)
        until(lambda: rect_near(win32gui.GetWindowRect(remote), original), "grab handle restores the test window")
        until(fills_window, "edge-to-edge picture after restoration")
        page.key("F10", win32con.VK_F10)
        toolbar_height = until(lambda: picture(page)["toolbar"], "F10 showing the toolbar")
        until(lambda: not native_region(remote), "uncropped toolbar")
        page.key("F10", win32con.VK_F10)
        until(fills_window, "F10 restoring the edge-to-edge view")

        monitor = win32api.GetMonitorInfo(win32api.MonitorFromWindow(remote, win32con.MONITOR_DEFAULTTONEAREST))["Monitor"]
        page.key("F11", win32con.VK_F11)
        until(lambda: rect_near(win32gui.GetWindowRect(remote), monitor), "F11 entering monitor-sized fullscreen")
        def fullscreen_fit():
            rendered = picture(page)
            x, y, w, h = rendered["viewport"]
            scale = min(w / 1280, h / 800)
            expected = (x + (w-1280*scale)/2, y + (h-800*scale)/2, 1280*scale, 800*scale)
            return rendered if rect_near(rendered["canvas"], expected) else None
        largest = until(fullscreen_fit, "largest complete, centered fullscreen picture")
        page.key("F11", win32con.VK_F11)
        until(lambda: rect_near(win32gui.GetWindowRect(remote), original), "F11 restoring the original window rectangle")
        until(fills_window, "picture after leaving fullscreen")
        click_control(page, "maximize")
        until(lambda: ctypes.windll.user32.IsZoomed(remote), "maximize button")
        until(lambda: page.evaluate("document.querySelector('[data-action=maximize]').title === '还原窗口'"), "restore button label")
        click_control(page, "maximize")
        until(lambda: rect_near(win32gui.GetWindowRect(remote), original), "restore button")
        page.key("F6", win32con.VK_F6)
        until(lambda: page.evaluate("document.activeElement?.dataset.action === 'minimize'"), "keyboard focus on window controls")
        page.key("Enter", win32con.VK_RETURN)
        until(lambda: win32gui.IsIconic(remote), "keyboard minimizing the window")
        win32gui.ShowWindow(remote, win32con.SW_RESTORE)
        until(fills_window, "picture after minimization")
        if rounded:
            until(lambda: native_region(remote), "rounded window after restoration")
        click_control(page, "close")
        until(lambda: not win32gui.IsWindowVisible(remote), "close button hides to tray")
        assert win32gui.IsWindow(remote) and app.poll() is None
        print(json.dumps(dict(remote_style=f"{remote_style:#010x}", manager_style=f"{manager_style:#010x}",
                             remote_insets=remote_insets, manager_insets=manager_insets, window=original,
                             monitor=monitor, frame=frame, fullscreen_canvas=largest["canvas"],
                             grab_handle="HTCAPTION", toolbar_height=toolbar_height, rounded=rounded,
                             window_controls=["minimize","maximize","restore","close to tray"])))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable", type=Path)
    args = parser.parse_args()
    ctypes.windll.user32.SetProcessDpiAwarenessContext(ctypes.c_void_p(-4))
    directory = tempfile.mkdtemp(prefix="keyhole-borderless-")
    try:
        for kind in ["square", "rounded"]:
            case = Path(directory) / kind
            case.mkdir()
            run(args.executable.resolve(strict=True), case, kind == "rounded")
    finally:
        # After the host exits, Edge can still be flushing files in this test's own profile.
        until(lambda: shutil.rmtree(directory) is None, "WebView2 releasing the temporary test directory")
