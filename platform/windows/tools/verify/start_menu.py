"""Launch a real application-generated Start Menu .lnk twice through the Windows shell.

Run `python start_menu.py <release EXE>` from the checkout. Uses the same dependencies as
multi_window_pause.py, plus Cargo to run the fixture writer. Both the Programs folder and
the profiles are temporary. The real Windows Start Menu is never written.
"""
import argparse
import contextlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import uuid

import pythoncom
import win32api
import win32con
import win32event
import win32gui
import win32process
from win32com.shell import shell, shellcon

from borderless import REPO, until, window
from multi_window_pause import fixture, login, report


def launch_link(link, show=win32con.SW_SHOWNORMAL):
    # SEE_MASK_NOASYNC waits for shell activation before the calling thread continues.
    info = shell.ShellExecuteEx(lpFile=str(link), lpVerb="open", nShow=show,
                                fMask=shellcon.SEE_MASK_NOCLOSEPROCESS | 0x100)
    return info["hProcess"]


def check_shell_environment(root):
    # A shell broker that dropped our environment overrides could reach the running user's
    # client. Check with a harmless interpreter command before launching the Keyhole link.
    marker = str(uuid.uuid4())
    os.environ["KEYHOLE_VERIFY_ENV"] = marker
    probe_file = root / "check_environment.py"
    probe_file.write_text(
        "import json, os\nfrom pathlib import Path\n"
        "Path(__file__).with_suffix('.json').write_text(json.dumps("
        "[os.environ.get(k) for k in ('KEYHOLE_VERIFY_ENV','APPDATA','LOCALAPPDATA')]))\n",
        encoding="utf-8")
    link = pythoncom.CoCreateInstance(shell.CLSID_ShellLink, None, pythoncom.CLSCTX_INPROC_SERVER,
                                      shell.IID_IShellLink)
    link.SetPath(sys.executable)
    link.SetArguments(subprocess.list2cmdline([probe_file]))
    link.SetShowCmd(win32con.SW_HIDE)
    path = root / "check_environment.lnk"
    link.QueryInterface(pythoncom.IID_IPersistFile).Save(str(path), True)
    process = launch_link(path, win32con.SW_HIDE)
    try:
        assert win32event.WaitForSingleObject(process, 10000) == win32event.WAIT_OBJECT_0
        actual = json.loads(probe_file.with_suffix(".json").read_text())
        assert actual == [marker, os.environ["APPDATA"], os.environ["LOCALAPPDATA"]], "Shell did not isolate the fixture"
    finally:
        process.Close()


def run(executable, root):
    exe = root / "KeyholeClient.exe"
    shutil.copy2(executable, exe)
    with contextlib.ExitStack() as cleanup:
        p, origin, password = fixture(root, "launch", cleanup)
        (root / "profile.json").write_text(json.dumps(p), encoding="utf-8")
        manifest = REPO / "platform/windows/Cargo.toml"
        subprocess.run(["cargo", "test", "--release", "--locked", "--manifest-path", manifest,
                        "icons::tests::write_start_menu_launch_fixture", "--", "--ignored", "--exact"],
                       env=dict(os.environ, KEYHOLE_LNK_FIXTURE_ROOT=str(root)), check=True, timeout=180)
        links = list((root / "Programs/Keyhole").glob("*.lnk"))
        assert len(links) == 1 and p["name"] in links[0].stem, "Expected the app's named Start Menu shortcut"

        roaming, local = root / "Roaming", root / "Local"
        config = roaming / "KeyholeClient"
        config.mkdir(parents=True)
        (config / "profiles.json").write_text(json.dumps(dict(version=1, profiles=[p])), encoding="utf-8")
        # This standalone test process changes only its own environment.
        os.environ.update(APPDATA=str(roaming), LOCALAPPDATA=str(local),
                          WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS="--remote-debugging-port=0")
        check_shell_environment(root)
        owner = launch_link(links[0])
        try:
            pid = win32process.GetProcessId(owner)
            hwnd = until(lambda: window(pid, p["name"]), "shortcut opening the requested profile")
            page = login(local, p, origin, password, cleanup)
            win32gui.PostMessage(hwnd, win32con.WM_CLOSE, 0)
            until(lambda: not win32gui.IsWindowVisible(hwnd), "hiding original window")
            secondary = launch_link(links[0])
            try:
                assert win32event.WaitForSingleObject(secondary, 10000) == win32event.WAIT_OBJECT_0
                assert win32process.GetExitCodeProcess(secondary) == 0
            finally:
                secondary.Close()
            until(lambda: win32gui.IsWindowVisible(hwnd), "the second shortcut restoring the original HWND")
            assert window(pid, p["name"]) == hwnd
            assert page.evaluate("location.origin") == origin
            facts = report(origin)
            assert facts["wsConnections"] == 1 and facts["logins"]["ok"] == 1
            print("PASS: actual Start Menu ShellLink launched its profile, then restored the same window and session")
        finally:
            if win32event.WaitForSingleObject(owner, 0) == win32event.WAIT_TIMEOUT:
                win32api.TerminateProcess(owner, 0)  # handle belongs to this disposable fixture
                win32event.WaitForSingleObject(owner, 10000)
            owner.Close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable", type=Path)
    args = parser.parse_args()
    root = Path(tempfile.mkdtemp(prefix="keyhole-start-menu-")).resolve()
    try:
        run(args.executable.resolve(strict=True), root)
    finally:
        until(lambda: shutil.rmtree(root) is None, "fixture WebView2 releasing its files")
