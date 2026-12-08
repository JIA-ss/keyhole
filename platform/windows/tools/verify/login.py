"""Regression test for saved-password sign-in using the production Windows executable.

Run from the repo with Python 3.11+ and the pywin32, websocket-client and
cryptography packages. Pass the Release executable with --exe if needed.
Only this process's temporary WebView2 profiles expose loopback DevTools.
Its real TLS endpoint uses an untrusted ephemeral certificate: WebView2 must
reject it. Subsequent Chromium responses are synthetic, with no TLS override.
"""
import argparse
import base64
import datetime
import ipaddress
import json
import os
from pathlib import Path
import secrets
import shutil
import socket
import ssl
import subprocess
import tempfile
import threading
import time
import urllib.request
import uuid
from urllib.parse import parse_qs

import websocket
import win32crypt
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import rsa
from cryptography.x509.oid import NameOID


def wait(check, description, timeout=20):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            result = check()
            if result:
                return result
        except (OSError, StopIteration, ValueError):
            pass
        time.sleep(0.1)
    raise AssertionError(f"Timed out waiting for {description}")


class Endpoint:
    def __init__(self, directory):
        cert_key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
        subject = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "localhost")])
        now = datetime.datetime.now(datetime.UTC)
        cert = (x509.CertificateBuilder().issuer_name(subject).subject_name(subject)
                .public_key(cert_key.public_key()).serial_number(x509.random_serial_number())
                .not_valid_before(now - datetime.timedelta(minutes=1))
                .not_valid_after(now + datetime.timedelta(days=1))
                .add_extension(x509.SubjectAlternativeName([x509.IPAddress(ipaddress.ip_address("127.0.0.1"))]), False)
                .sign(cert_key, hashes.SHA256()))
        cert_file, key_file = directory / "fixture.pem", directory / "fixture-key.pem"
        cert_file.write_bytes(cert.public_bytes(serialization.Encoding.PEM))
        key_file.write_bytes(cert_key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                                   serialization.NoEncryption()))
        self.context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        self.context.load_cert_chain(cert_file, key_file)
        self.socket = socket.socket()
        self.socket.bind(("127.0.0.1", 0))
        self.origin = f"https://127.0.0.1:{self.socket.getsockname()[1]}"
        self.socket.listen()
        self.socket.settimeout(0.1)
        self.http_requests = 0
        self.stopped = threading.Event()
        self.thread = threading.Thread(target=self.serve, daemon=True)
        self.thread.start()

    def serve(self):
        while not self.stopped.is_set():
            try:
                sock, _ = self.socket.accept()
            except (TimeoutError, OSError):
                continue
            try:
                with sock:
                    sock.settimeout(1)
                    with self.context.wrap_socket(sock, server_side=True) as connection:
                        if connection.recv(1):
                            self.http_requests += 1
            except OSError:
                pass

    def close(self):
        self.stopped.set()
        self.socket.close()
        self.thread.join(timeout=2)


class Page:
    def __init__(self, data):
        port_file = wait(lambda: next(data.rglob("DevToolsActivePort"), None), "isolated debugger")
        port = wait(lambda: int(port_file.read_text().splitlines()[0]), "debugger port")

        def target():
            with urllib.request.urlopen(f"http://127.0.0.1:{port}/json/list", timeout=1) as response:
                return next((p["webSocketDebuggerUrl"] for p in json.load(response) if p["type"] == "page"), None)

        self.socket = websocket.create_connection(wait(target, "fixture target"), suppress_origin=True, timeout=2)
        self.serial = 0

    def send(self, method, params=None):
        self.serial += 1
        self.socket.send(json.dumps(dict(id=self.serial, method=method, params=params or {})))
        return self.serial

    def title(self):
        command = self.send("Runtime.evaluate", dict(expression="document.title", returnByValue=True))
        while True:
            event = json.loads(self.socket.recv())
            if event.get("id") == command:
                return event.get("result", {}).get("result", {}).get("value")

    def fulfill(self, request_id, status=200, title="login", extra=None):
        headers = {"Content-Type": "text/html; charset=utf-8", "Referrer-Policy": "same-origin",
                   "Content-Security-Policy": "default-src 'self'; form-action 'self'; base-uri 'none'",
                   "Cache-Control": "no-store", **(extra or {})}
        body = base64.b64encode(f"<title>{title}</title><body></body>".encode()).decode()
        self.send("Fetch.fulfillRequest", dict(requestId=request_id, responseCode=status,
                                               responseHeaders=[dict(name=k, value=v) for k, v in headers.items()], body=body))


def run_case(exe, case, base, endpoint):
    directory = base / case
    config = directory / "roaming" / "KeyholeClient"
    local = directory / "local" / "KeyholeClient"
    config.mkdir(parents=True)
    vault = local / "vault"
    vault.mkdir(parents=True)
    profile_id, browser_id, secret_id = (str(uuid.uuid4()) for _ in range(3))
    secret = secrets.token_urlsafe(24) + "&+"
    origin = endpoint.origin
    entropy = f"KeyholeClient/v1/{profile_id}/{origin}".encode()
    (vault / secret_id).write_bytes(win32crypt.CryptProtectData(secret.encode(), None, entropy, None, None, 1))
    profile = dict(id=profile_id, name="Keyhole login fixture", url=origin + "/", remember_password=True,
                   remember_login=False, browser_id=browser_id, secret_id=secret_id)
    (config / "profiles.json").write_text(json.dumps(dict(version=1, profiles=[profile])), encoding="utf-8")
    env = dict(os.environ, APPDATA=str(config.parent), LOCALAPPDATA=str(local.parent),
               WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS="--remote-debugging-port=0")
    process = subprocess.Popen([str(exe), "--profile", profile_id], env=env)
    page = None
    try:
        page = Page(local / "Profiles" / browser_id)
        wait(lambda: page.title() == "连接失败", "certificate error page")
        assert endpoint.http_requests == 0, "WebView2 trusted the fixture's self-signed certificate"
        page.send("Fetch.enable", {"patterns": [{"urlPattern": "*", "requestStage": "Request"}]})
        page.send("Page.enable")
        page.send("Page.navigate", {"url": origin + "/login"})
        final_title = {"wrong": "wrong", "success": "welcome", "redirect-path": "连接失败", "redirect-origin": "连接失败"}[case]
        posts = 0
        gets = 0
        reached = False
        until = time.monotonic() + 12
        while time.monotonic() < until:
            try:
                event = json.loads(page.socket.recv())
            except websocket.WebSocketTimeoutException:
                if posts and page.title() == final_title:
                    reached = True
                    break
                continue
            if event.get("method") != "Fetch.requestPaused":
                continue
            fetch = event["params"]
            request, rid = fetch["request"], fetch["requestId"]
            method, uri = request["method"], request["url"]
            if method == "POST":
                assert uri == origin + "/login", "Replayed POST at an unapproved URL"
                posts += 1
                assert posts == 1, "Sign-in repeated without user action"
                headers = {k.lower(): v for k, v in request["headers"].items()}
                assert headers.get("origin") == origin, "Mac HostPolicy would reject Origin"
                assert parse_qs(request.get("postData", "")) == {"password": [secret]}, "Incorrect request body"
                if case == "wrong":
                    page.fulfill(rid, 401, "wrong")
                elif case == "success":
                    page.fulfill(rid, 303, extra={"Location": "/", "Set-Cookie": "__Host-kh=fixture; Path=/; HttpOnly; Secure; SameSite=Strict"})
                else:
                    destination = origin + "/other" if case == "redirect-path" else "https://localhost:1/other"
                    page.fulfill(rid, 307, extra={"Location": destination})
            elif uri == origin + "/login":
                gets += 1
                page.fulfill(rid)
            elif uri == origin + "/":
                page.fulfill(rid, title="welcome")
            elif uri.startswith("https://keyhole-error.invalid/"):
                page.send("Fetch.continueRequest", dict(requestId=rid))
            else:
                page.fulfill(rid, 404, title="missing")
        assert posts == 1 and gets == 1 and reached, f"Missing expected outcome: {case}"
        assert endpoint.http_requests == 0, "Unexpected traffic reached the TLS endpoint"
        print(f"PASS {case}")
    finally:
        if page:
            page.socket.close()
        process.terminate()
        process.wait(timeout=10)


def main():
    parser = argparse.ArgumentParser()
    default = Path(__file__).resolve().parents[2] / "target" / "release" / "KeyholeClient.exe"
    parser.add_argument("--exe", type=Path, default=default)
    args = parser.parse_args()
    directory = Path(tempfile.mkdtemp(prefix="keyhole-login-regression-"))
    endpoint = None
    try:
        exe = directory / "KeyholeClient.exe"
        shutil.copy2(args.exe, exe)
        endpoint = Endpoint(directory)
        for case in ("wrong", "success", "redirect-path", "redirect-origin"):
            run_case(exe, case, directory, endpoint)
    finally:
        if endpoint:
            endpoint.close()
        # WebView2 can hold temporary profile files briefly after the parent exits.
        for attempt in range(60):
            try:
                shutil.rmtree(directory)
                break
            except PermissionError:
                if attempt == 59:
                    raise
                time.sleep(0.2)


if __name__ == "__main__":
    main()
