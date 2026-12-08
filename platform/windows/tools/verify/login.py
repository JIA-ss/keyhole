"""Regression test for saved-password sign-in using the production Windows executable.

Run from the repo with Python 3.11+ and the pywin32, websocket-client and
cryptography packages. Pass the Release executable with --exe if needed.
Only this process's temporary WebView2 profiles expose loopback DevTools. Its
real HTTPS fixture first presents an untrusted certificate (which must fail),
then a certificate pinned only in the disposable browser process. The HTTP
server verifies the final request body on the wire, without recording it.
"""
import argparse
import base64
import datetime
import hashlib
import ipaddress
import json
import os
from pathlib import Path
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import secrets
import shutil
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


def certificate(directory, name):
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    subject = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "localhost")])
    now = datetime.datetime.now(datetime.UTC)
    cert = (x509.CertificateBuilder().issuer_name(subject).subject_name(subject)
            .public_key(key.public_key()).serial_number(x509.random_serial_number())
            .not_valid_before(now - datetime.timedelta(minutes=1))
            .not_valid_after(now + datetime.timedelta(days=1))
            .add_extension(x509.SubjectAlternativeName([x509.IPAddress(ipaddress.ip_address("127.0.0.1"))]), False)
            .sign(key, hashes.SHA256()))
    cert_file, key_file = directory / f"{name}.pem", directory / f"{name}-key.pem"
    cert_file.write_bytes(cert.public_bytes(serialization.Encoding.PEM))
    key_file.write_bytes(key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                          serialization.NoEncryption()))
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(cert_file, key_file)
    der = key.public_key().public_bytes(serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo)
    return context, base64.b64encode(hashlib.sha256(der).digest()).decode("ascii")


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, status, title, location=None):
        body = f"<title>{title}</title><body></body>".encode()
        self.send_response(status)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Security-Policy", "default-src 'self'; form-action 'self'; base-uri 'none'")
        self.send_header("Referrer-Policy", "same-origin")
        if status == 303:
            self.send_header("Set-Cookie", "__Host-kh=fixture; Secure; HttpOnly; SameSite=Strict; Path=/")
        if location:
            self.send_header("Location", location)
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self.server.gets.append(self.path)
        if self.path == "/login":
            self.reply(200, "login")
        elif self.path == "/" and "__Host-kh=fixture" in self.headers.get("Cookie", ""):
            self.reply(200, "welcome")
        else:
            self.reply(404, "missing")

    def do_POST(self):
        size = int(self.headers.get("Content-Length", 0))
        fields = parse_qs(self.rfile.read(size).decode("utf-8")) if 0 < size <= 4096 else {}
        correct = fields == {"password": [self.server.secret]}
        self.server.posts.append((self.path, self.headers.get("Origin"), correct))
        case = self.server.case
        if self.path != "/login" or not correct:
            self.reply(400, "invalid request")
        elif case == "wrong":
            self.reply(401, "wrong")
        elif case == "success":
            self.reply(303, "redirect", "/")
        else:
            self.reply(307, "redirect", self.server.redirect_url)


class Endpoint(ThreadingHTTPServer):
    def __init__(self, context):
        super().__init__(("127.0.0.1", 0), Handler)
        self.context = context
        self.origin = f"https://127.0.0.1:{self.server_port}"
        self.gets, self.posts = [], []
        self.secret, self.case, self.redirect_url = "", "", ""
        self.thread = threading.Thread(target=self.serve_forever, daemon=True)
        self.thread.start()

    def get_request(self):
        client, address = super().get_request()
        client.settimeout(2)
        try:
            return self.context.wrap_socket(client, server_side=True), address
        except OSError:
            client.close()
            raise

    def close(self):
        self.shutdown()
        self.server_close()
        self.thread.join(timeout=2)


class Page:
    def __init__(self, data, url=None):
        port_file = wait(lambda: next(data.rglob("DevToolsActivePort"), None), "isolated debugger")
        port = wait(lambda: int(port_file.read_text().splitlines()[0]), "debugger port")

        def target():
            with urllib.request.urlopen(f"http://127.0.0.1:{port}/json/list", timeout=1) as response:
                return next((p["webSocketDebuggerUrl"] for p in json.load(response)
                             if p["type"] == "page" and (url is None or p["url"] == url)), None)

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



def run_case(exe, case, base, untrusted, trusted, pin):
    endpoint, other = Endpoint(untrusted), Endpoint(trusted)
    try:
        test_session(exe, case, base, endpoint, other, trusted, pin)
    finally:
        endpoint.close()
        other.close()


def test_session(exe, case, base, endpoint, other, trusted, pin):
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
               WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS=f"--remote-debugging-port=0 --ignore-certificate-errors-spki-list={pin}")
    process = subprocess.Popen([str(exe), "--profile", profile_id], env=env)
    page = None
    try:
        page = Page(local / "Profiles" / browser_id)
        wait(lambda: page.title() == "连接失败", "certificate error page")
        assert not endpoint.gets and not endpoint.posts, "WebView2 trusted the unrelated fixture certificate"
        endpoint.secret = secret
        endpoint.case = case
        endpoint.redirect_url = (origin if case == "redirect-path" else other.origin) + "/other"
        # Rotate to the fixture key allowed only in this disposable process.
        endpoint.context = trusted
        page.send("Page.navigate", {"url": origin + "/login"})
        final_title = {"wrong": "wrong", "success": "welcome", "redirect-path": "连接失败", "redirect-origin": "连接失败"}[case]
        wait(lambda: endpoint.posts, "HTTPS server receiving the form")
        assert endpoint.posts == [("/login", origin, True)], "Server received an incorrect path, Origin, or body"
        wait(lambda: page.title() == final_title, f"expected {case} navigation outcome")
        time.sleep(0.4)
        assert endpoint.gets.count("/login") == 1 and len(endpoint.posts) == 1, "Repeated automatic sign-in"
        assert "/other" not in endpoint.gets and not other.gets and not other.posts, "Unapproved redirect reached server"
        if case == "success":
            from borderless import window
            import win32gui
            ticket = uuid.uuid4().hex
            page.send("Runtime.evaluate", {"expression":
                "dispatchEvent(new CustomEvent('keyhole-open-window',{cancelable:true,detail:{token:"
                + json.dumps(ticket) + "}}))"})
            child = wait(lambda: window(process.pid, profile["name"] + " · 独立预览"), "separate preview HWND")
            preview = Page(local / "Profiles" / browser_id, origin + "/#window=" + ticket)
            try:
                wait(lambda: preview.title() == "welcome", "preview using the authenticated parent cookie")
                assert len(endpoint.posts) == 1 and all(ticket not in path for path in endpoint.gets)
                page.send("Runtime.evaluate", {"expression": "dispatchEvent(new Event('keyhole-close-windows'))"})
                wait(lambda: not win32gui.IsWindow(child), "preview closed with its owner scope")
                assert page.title() == "welcome"
            finally:
                preview.socket.close()
            # The browser reconnect tests check which close/status pairs emit the renewal event.
            # Exercise its WebView2 consumer and inspect every real HTTPS form submission.
            renew = {"expression": "dispatchEvent(new Event('keyhole-session-renew', {cancelable:true}))"}
            page.send("Runtime.evaluate", renew)
            wait(lambda: len(endpoint.posts) == 2 and page.title() == "welcome", "session renewal")
            endpoint.case = "wrong"
            page.send("Runtime.evaluate", renew)
            wait(lambda: len(endpoint.posts) == 3 and page.title() == "wrong", "failed renewal")
            page.send("Page.navigate", {"url": origin + "/login"})
            wait(lambda: page.title() == "login", "manual form after failed renewal")
            time.sleep(0.4)
            assert endpoint.posts == [("/login", origin, True)] * 3, "Renewal retried a rejected password"
            page.send("Page.navigate", {"url": origin + "/"})
            wait(lambda: page.title() == "welcome", "restored cookie")
            page.send("Page.navigate", {"url": origin + "/login"})
            wait(lambda: page.title() == "login", "ordinary login after logout")
            time.sleep(0.4)
            assert len(endpoint.posts) == 3, "An ordinary visit to the form submitted a saved password"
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
    try:
        exe = directory / "KeyholeClient.exe"
        shutil.copy2(args.exe, exe)
        untrusted, _ = certificate(directory, "rejected")
        trusted, pin = certificate(directory, "accepted")
        for case in ("wrong", "success", "redirect-path", "redirect-origin"):
            run_case(exe, case, directory, untrusted, trusted, pin)
    finally:
        # WebView2 can hold temporary profile files briefly after the parent exits.
        for attempt in range(60):
            try:
                shutil.rmtree(directory)
                break
            except OSError as error:
                if attempt == 59 or error.winerror not in (5, 32, 145):
                    raise
                time.sleep(0.2)


if __name__ == "__main__":
    main()
