"""Verify clipboard/file transfer in the shipping Windows WebView2 executable.

Uses borderless.py's dependencies, Node and a disposable local profile. CDP supplies a
fixture file for drag-and-drop and a synthetic PNG paste. No system clipboard is read or
written. Windows Save As dialogs are driven only after validating the test process and
owner window. The Mac is represented by the repository's loopback protocol fixture.
"""
import argparse
import base64
import contextlib
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
import uuid
from concurrent.futures import ThreadPoolExecutor

from PIL import Image
import win32con
import win32gui
import win32process

from borderless import Page, REPO, stop, target_socket, until, window
from transfer_copy import verify_copy_offers


TITLE = "Keyhole transfer fixture"
SAVE_TITLE = "保存来自 Mac 的文件"
LINK = '#toasts [data-card="clip"] a[download]'


def encoded_image(kind):
    data = io.BytesIO()
    Image.new("RGB", (640, 400) if kind == "JPEG" else (2, 2), (38, 75, 115)).save(data, kind)
    return data.getvalue()


def b64(data):
    return base64.b64encode(data).decode("ascii")


class Fixture:
    def __init__(self, resources):
        self.process = subprocess.Popen(
            ["node", Path(__file__).with_name("transfer_fixture.mjs")],
            cwd=REPO, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
            encoding="utf-8", creationflags=subprocess.CREATE_NO_WINDOW,
        )
        resources.callback(self.close)
        ready = json.loads(self.process.stdout.readline())
        self.origin, self.other = ready["origin"], ready["other"]

    def command(self, op, **fields):
        self.process.stdin.write(json.dumps(dict(op=op, **fields)) + "\n")
        self.process.stdin.flush()
        response = json.loads(self.process.stdout.readline())
        if "error" in response:
            raise RuntimeError("Fixture: " + response["error"])
        return response["value"]

    def close(self):
        self.process.stdin.close()
        try:
            self.process.wait(timeout=4)
        except subprocess.TimeoutExpired:
            stop(self.process)
        self.process.stdout.close()


def center(page, selector):
    return page.evaluate(f"""(() => {{
        const e = document.querySelector({json.dumps(selector)}); if (!e) return null;
        const r = e.getBoundingClientRect();
        const point={{x:r.left+r.width/2,y:r.top+r.height/2}};
        return e.contains(document.elementFromPoint(point.x,point.y)) ? point : null;
    }})()""")


def click(page, selector):
    position = until(lambda: center(page, selector), "fixture link")
    for kind in ("mousePressed", "mouseReleased"):
        page.call("Input.dispatchMouseEvent", type=kind, button="left", clickCount=1, **position)


def paste_png(page, png):
    allowed = page.evaluate(f"""(() => {{
      const dt = new DataTransfer(), bytes = Uint8Array.from(atob({json.dumps(b64(png))}), c=>c.charCodeAt(0));
      dt.items.add(new File([bytes], 'fixture.png', {{type:'image/png'}}));
      const e = new ClipboardEvent('paste', {{clipboardData:dt, bubbles:true,cancelable:true}});
      document.getElementById('ime').dispatchEvent(e);
      return e.defaultPrevented;
    }})()""")
    assert allowed, "The viewer did not handle the fixture paste"


def save_dialog(pid, owner):
    found = []
    def collect(h, _):
        if win32process.GetWindowThreadProcessId(h)[1] != pid or win32gui.GetClassName(h) != "#32770":
            return
        if win32gui.GetWindowText(h) != SAVE_TITLE or not win32gui.IsWindowVisible(h):
            return
        parent = win32gui.GetWindow(h, win32con.GW_OWNER)
        while parent and parent != owner:
            parent = win32gui.GetWindow(parent, win32con.GW_OWNER)
        if parent == owner:
            found.append(h)
    win32gui.EnumWindows(collect, None)
    return next(iter(found), None)


def answer_dialog(dialog, filename):
    if filename is not None:
        edits = []
        def collect(h, _):
            if win32gui.GetClassName(h).lower() == "edit" and win32gui.IsWindowVisible(h):
                parent = win32gui.GetParent(h)
                if parent and win32gui.GetClassName(parent) == "ComboBox":
                    edits.append(h)
        win32gui.EnumChildWindows(dialog, collect, None)
        assert len(edits) == 1, "Expected only the dialog's File name edit"
        win32gui.SendMessage(edits[0], win32con.WM_SETTEXT, 0, str(filename))
    button = win32gui.GetDlgItem(dialog, win32con.IDOK if filename is not None else win32con.IDCANCEL)
    assert button and win32gui.GetClassName(button).lower() == "button", "Unexpected dialog control"
    win32gui.PostMessage(button, win32con.BM_CLICK, 0, 0)


def choose(page, pid, owner, filename, *, keyboard=False, before_answer=None):
    # Chromium may keep the clicked navigation waiting while the native dialog is open.
    until(lambda: win32gui.GetForegroundWindow() == owner and page.evaluate("document.hasFocus()"),
          "fixture holding focus before explicit download activation")
    # Ordinary status toasts disappear on a timer and move the file card beneath them.
    until(lambda: page.evaluate("!document.querySelector('#toasts > .toast:not(.card)')"),
          "offer card layout to settle")
    with ThreadPoolExecutor(max_workers=1) as threads:
        if keyboard:
            page.evaluate(f"document.querySelector({json.dumps(LINK)}).focus()")
            task = threads.submit(page.key, "Enter", win32con.VK_RETURN)
        else:
            task = threads.submit(click, page, LINK)
        dialog = until(lambda: save_dialog(pid, owner), "native Save As for this fixture window", 8)
        if before_answer:
            try:
                before_answer()
            except Exception:
                answer_dialog(dialog, None)
                raise
        answer_dialog(dialog, filename)
        until(lambda: not win32gui.IsWindow(dialog), "closing the Save As dialog", 8)
        task.result(timeout=10)


def verify_uploads(page, server, root, png):
    dropped = root / "中文 fixture.txt"
    dropped.write_bytes(b"Windows to Mac fixture\n")
    where = center(page, "#screen")
    data = {"items": [], "files": [str(dropped)], "dragOperationsMask": 1}
    for kind in ("dragEnter", "dragOver", "drop"):
        page.call("Input.dispatchDragEvent", type=kind, data=data, **where)
    assert server.command("ack") == 1
    paste_png(page, png)
    assert server.command("ack") == 1
    report = server.command("stats")
    assert [(p["kind"], p["name"], p["sha256"], p["status"]) for p in report["puts"]] == [
        ("file", dropped.name, hashlib.sha256(dropped.read_bytes()).hexdigest(), 200),
        ("image", "fixture.png", hashlib.sha256(png).hexdigest(), 200),
    ]

    server.command("role", control=False)
    until(lambda: page.evaluate("window.__keyhole.app.isController === false"), "viewer-only role")
    paste_png(page, png)
    time.sleep(.3)
    assert len(server.command("stats")["puts"]) == 2, "Viewer-only connection uploaded a file"
    server.command("role", control=True)
    until(lambda: page.evaluate("window.__keyhole.app.isController === true"), "controller role")
    print("PASS: dropped file and pasted PNG arrived byte-for-byte; viewer-only paste sent nothing")


def verify_downloads(page, server, root, pid, owner, profile_dir, png, baseline):
    content = b"Mac to Windows fixture\n"
    server.command("offer", kind="files", name="回传.txt", bytes=b64(content))
    until(lambda: page.evaluate(f"document.querySelector({json.dumps(LINK)})?.download === '回传.txt'"), "file offer")
    before = server.command("stats")["gets"]
    if baseline:
        click(page, LINK)
        time.sleep(1.2)
        assert not save_dialog(pid, owner), "This executable already handles the native Save As"
        print("BASELINE: the file offer had a Save link but clicking it did not open a native Save As")
        return

    choose(page, pid, owner, None)
    assert server.command("stats")["gets"] == before, "Cancel consumed the single-use file token"
    target = root / "保存的回传.txt"
    choose(page, pid, owner, target, keyboard=True)
    until(lambda: target.exists() and target.read_bytes() == content, "byte-exact file save")
    assert server.command("stats")["gets"] == before + [200]

    # Make the page's clipboard write fail; its real image fallback retains a fetched Blob.
    # Install before offering an image: the test must never write to the user's clipboard.
    assert page.evaluate("""(() => {
      const fail = () => Promise.reject(new DOMException('fixture', 'NotAllowedError'));
      Object.defineProperty(navigator,'clipboard',{configurable:true,value:{write:fail,writeText:fail}});
      return typeof ClipboardItem === 'function' && navigator.clipboard.write === fail;
    })()"""), "ClipboardItem unavailable or fixture clipboard stub could not be installed"
    server.command("offer", kind="image", name="image.png", bytes=b64(png))
    until(lambda: page.evaluate(f"document.querySelector({json.dumps(LINK)})?.href.startsWith('blob:')"),
          "already-fetched PNG save link")
    picture = root / "from-mac.png"
    choose(page, pid, owner, picture)
    until(lambda: picture.exists() and picture.read_bytes() == png, "byte-exact cached PNG save")
    assert server.command("stats")["gets"] == before + [200, 200], "Cached image was fetched twice"
    print("PASS: cancelled Save As preserved the token; keyboard save and cached PNG matched the offered bytes")

    server.command("offer", kind="files", name="another.txt", bytes=b64(content))
    until(lambda: page.evaluate(f"document.querySelector({json.dumps(LINK)})?.download === 'another.txt'"),
          "second file offer")
    revoked = root / "revoked.txt"
    def change_role():
        server.command("role", control=False)
        # The WebView's GUI event loop stays active during the STA file dialog.
        # Use a separate CDP connection; the click thread owns the original one.
        monitor = target_socket(profile_dir, server.origin)
        try:
            probe = Page(monitor)
            until(lambda: probe.evaluate("window.__keyhole.app.transfer.offer === null"), "revoked offer")
        finally:
            monitor.close()
    choose(page, pid, owner, revoked, before_answer=change_role)
    time.sleep(.3)
    assert not revoked.exists() and server.command("stats")["gets"] == before + [200, 200]
    server.command("role", control=True)
    until(lambda: page.evaluate("window.__keyhole.app.isController"), "returning control")
    print("PASS: losing control while Save As was open did not fetch or write the offered file")

    # File-link downloads need a second explicit gesture when the server's download
    # slots are busy. Unlike image prefetches, the viewer must not retry by itself.
    before = server.command("stats")["gets"]
    server.command("offer", kind="files", name="busy.txt", bytes=b64(content), busyOnce=True)
    until(lambda: page.evaluate(f"document.querySelector({json.dumps(LINK)})?.download === 'busy.txt'"),
          "file offer for the busy response")
    first = root / "busy-first.txt"
    choose(page, pid, owner, first)
    until(lambda: server.command("stats")["gets"] == before + [429], "server busy response")
    assert not first.exists() and not server.command("stats")["lastOfferUsed"]
    retry = root / "busy-retry.txt"
    choose(page, pid, owner, retry)
    until(lambda: retry.exists() and retry.read_bytes() == content, "immediate explicit retry of the same offer", 8)
    final = server.command("stats")
    assert final["gets"] == before + [429, 200] and final["lastOfferUsed"] and not first.exists()
    print("PASS: a busy file request left its token untouched; a second explicit save retrieved the same file")


def verify_denials(page, server, root, pid, owner, png):
    # Chromium's "allow" override would replace the native download delegate. Keep the
    # shipping default; the disposable WebView profile's download directory is the fixture.
    guard = root / "unintended"
    for url in (server.origin + "/favicon.svg", server.other + "/favicon.svg"):
        page.evaluate(f"""(() => {{
          document.getElementById('fixture-generic')?.remove();
          const a = document.createElement('a'); a.id='fixture-generic'; a.download='ordinary.svg';
          a.href={json.dumps(url)}; a.textContent='ordinary attachment';
          Object.assign(a.style,{{position:'fixed',left:'12px',top:'65px',zIndex:'9999'}});
          document.body.append(a);
        }})()""")
        click(page, "#fixture-generic")
        time.sleep(.4)
        assert not save_dialog(pid, owner) and not list(guard.iterdir()), "Ordinary page link initiated a save"
        assert page.evaluate("location.origin") == server.origin
    assert server.command("stats")["otherRequests"] == 0, "External fixture received traffic"

    page.call("Page.reload", ignoreCache=True)
    server.command("greet", legacy=True)
    until(lambda: page.evaluate("window.__keyhole?.app.hello?.server === 'fake'"), "legacy server hello")
    puts = server.command("stats")["puts"]
    paste_png(page, png)
    server.command("offer", kind="files", name="disabled.txt", bytes=b64(b"disabled"))
    time.sleep(.4)
    assert server.command("stats")["puts"] == puts
    assert not page.evaluate(f"!!document.querySelector({json.dumps(LINK)})")
    print("PASS: ordinary and external links stayed blocked; disabled/legacy capabilities did not transfer")


def run(executable, root, baseline=False):
    with contextlib.ExitStack() as resources:
        server = Fixture(resources)
        exe = shutil.copy2(executable, root / "KeyholeClient.exe")
        local, roaming = root / "local", root / "roaming"
        cfg = roaming / "KeyholeClient"
        cfg.mkdir(parents=True)
        profile = dict(name=TITLE, id=str(uuid.uuid4()), browser_id=str(uuid.uuid4()), url=server.origin + "/",
                       remember_login=True, remember_password=False, fit_window=False, close_to_tray=False)
        (cfg / "profiles.json").write_text(json.dumps(dict(version=1, profiles=[profile])), encoding="utf-8")
        directory = local / "KeyholeClient" / "Profiles" / profile["browser_id"]
        preferences = directory / "EBWebView" / "Default" / "Preferences"
        preferences.parent.mkdir(parents=True)
        guard = root / "unintended"
        guard.mkdir()
        preferences.write_text(json.dumps({"download": {"default_directory": str(guard)}}), encoding="utf-8")
        env = dict(os.environ, LOCALAPPDATA=str(local), APPDATA=str(roaming),
                   WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS="--remote-debugging-port=0")
        app = subprocess.Popen([exe, "--profile", profile["id"]], env=env)
        resources.callback(stop, app)
        connection = until(lambda: target_socket(directory, server.origin), "isolated WebView")
        resources.callback(connection.close)
        connection.settimeout(18)
        page = Page(connection)
        owner = until(lambda: window(app.pid, TITLE), "isolated remote HWND")
        server.command("greet")
        server.command("frame", jpg=b64(encoded_image("JPEG")))
        until(lambda: page.evaluate("window.__keyhole?.app.player.stats.drawn > 0"), "the streamed frame")
        png = encoded_image("PNG")
        verify_uploads(page, server, root, png)
        verify_copy_offers(page, server, png, click)
        verify_downloads(page, server, root, app.pid, owner, directory, png, baseline)
        if not baseline:
            verify_denials(page, server, root, app.pid, owner, png)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable", type=Path)
    parser.add_argument("--baseline", action="store_true", help="verify the previous shell blocks Save As")
    args = parser.parse_args()
    test_root = Path(tempfile.mkdtemp(prefix="keyhole-transfer-verify-")).resolve()
    try:
        run(args.executable.resolve(strict=True), test_root, args.baseline)
    finally:
        until(lambda: shutil.rmtree(test_root) is None, "disposable WebViews releasing files")
