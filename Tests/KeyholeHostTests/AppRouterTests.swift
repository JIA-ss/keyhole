import XCTest
import AppKit
import KeyholeCore
@testable import KeyholeHost

/// Routing, the Host allowlist, login, cookies and the WebSocket upgrade decision (design 5.1, 10),
/// without a socket.
final class AppRouterTests: XCTestCase {
    final class Harness {
        let hub: HubHarness
        let router: AppRouter
        let gate = FakeGate()
        let loopback = PeerAddress("127.0.0.1")!
        private var nextConnection: ConnectionID = 100

        init(_ arguments: [String] = [], lan: Bool = false, bindAddresses: [PeerAddress]? = nil, targetIcon: Data? = nil) {
            hub = HubHarness(arguments, lan: lan)
            router = AppRouter(config: hub.config, policy: hub.config.hostPolicy(bindAddresses: bindAddresses),
                               assets: WebAssets(), auth: hub.auth, hub: hub.hub, queue: hub.queue, clock: hub.clock,
                               log: .disabled, audit: AuditLog(sink: hub.auditSink, clock: hub.clock), targetIcon: targetIcon)
        }

        /// Sends one request on its own connection and waits for the reply.
        func send(_ request: HTTPRequest, peer: PeerAddress? = nil) -> AppRouter.Reply {
            let peer = peer ?? loopback
            let id = nextConnection
            nextConnection += 1
            let done = DispatchSemaphore(value: 0)
            var result: AppRouter.Reply?
            hub.queue.async {
                _ = self.gate.admission.accept(id: id, clientKey: ClientKey(peer), viaProxy: false, now: self.hub.clock.monotonic())
                self.router.handle(request, peer: peer, connection: id, gate: self.gate) { reply in
                    result = reply
                    self.gate.admission.remove(id: id)
                    done.signal()
                }
            }
            XCTAssertEqual(done.wait(timeout: .now() + 10), .success, "no reply")
            return result ?? .response(.text(599, "no reply"))
        }

        func response(_ request: HTTPRequest, peer: PeerAddress? = nil, file: StaticString = #filePath, line: UInt = #line) -> HTTPResponse {
            if case .response(let response) = send(request, peer: peer) { return response }
            XCTFail("expected a response", file: file, line: line)
            return .text(599, "upgrade")
        }

        /// Logs in and returns the `Cookie` header value for later requests.
        func login(password: String = Fixtures.password, file: StaticString = #filePath, line: UInt = #line) -> String {
            let response = response(Fixtures.post("/login", body: "password=\(password.replacingOccurrences(of: " ", with: "+"))"))
            XCTAssertEqual(response.status, 303, file: file, line: line)
            return response.values(of: "Set-Cookie").map { String($0.split(separator: ";")[0]) }.joined(separator: "; ")
        }
    }

    static let upgradeHeaders = ["Upgrade: websocket", "Connection: Upgrade", "Sec-WebSocket-Version: 13",
                                 "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==", "Origin: http://127.0.0.1:8787"]

    // MARK: Host allowlist and headers

    func testAnUnknownHostIs421BeforeRoutingEvenWithAMatchingOrigin() {
        let h = Harness()
        for request in [
            Fixtures.get("/healthz", host: "evil.example.com"),
            Fixtures.get("/login", host: "evil.example.com:8787"),
            Fixtures.post("/login", body: "password=x", host: "evil.example.com", origin: "http://evil.example.com"),
            Fixtures.get("/ws", host: "evil.example.com", headers: AppRouterTests.upgradeHeaders),
            Fixtures.get("/", host: "127.0.0.1:9999"),
            Fixtures.get("/", host: "192.0.2.7:8787"),
        ] {
            let response = h.response(request)
            XCTAssertEqual(response.status, 421)
            XCTAssertTrue(response.closesConnection)
            XCTAssertEqual(response.value(of: "Cache-Control"), "no-store")
        }
        XCTAssertEqual(h.response(Fixtures.get("/healthz", host: "localhost:8787")).status, 200)
        XCTAssertEqual(h.response(Fixtures.get("/healthz", host: "[::1]:8787")).status, 200)
    }

    func testEveryResponseCarriesTheSecurityHeaders() {
        let h = Harness()
        let cookie = h.login()
        let requests: [HTTPRequest] = [
            Fixtures.get("/healthz"), Fixtures.get("/login"), Fixtures.get("/"), Fixtures.get("/app.js"),
            Fixtures.get("/nothing-here"), Fixtures.get("/api/status"),
            Fixtures.get("/", headers: ["Cookie: \(cookie)"]),
            Fixtures.post("/login", body: "password=wrong+password+here"),
        ]
        for request in requests {
            let response = h.response(request)
            XCTAssertEqual(response.value(of: "Cache-Control"), "no-store", request.path)
            XCTAssertEqual(response.value(of: "X-Content-Type-Options"), "nosniff", request.path)
            XCTAssertEqual(response.value(of: "X-Frame-Options"), "DENY", request.path)
            XCTAssertEqual(response.value(of: "Referrer-Policy"), "same-origin", request.path)
            let csp = response.value(of: "Content-Security-Policy") ?? ""
            XCTAssertTrue(csp.contains("default-src 'self'"), request.path)
            XCTAssertTrue(csp.contains("frame-ancestors 'none'"), request.path)
            XCTAssertTrue(csp.contains("ws://127.0.0.1:8787"), request.path)
        }
    }

    // MARK: Pages and static files

    func testPagesAndStaticFiles() {
        let h = Harness()
        XCTAssertEqual(h.response(Fixtures.get("/healthz")).text, "ok")

        let root = h.response(Fixtures.get("/"))
        XCTAssertEqual(root.status, 303)
        XCTAssertEqual(root.value(of: "Location"), "/login")

        let login = h.response(Fixtures.get("/login"))
        XCTAssertEqual(login.status, 200)
        XCTAssertEqual(login.value(of: "Content-Type"), "text/html; charset=utf-8")
        XCTAssertTrue(login.text.contains(#"<body class="login">"#))
        XCTAssertTrue(login.text.contains(#"name="password""#))

        let script = h.response(Fixtures.get("/app.js"))
        XCTAssertEqual(script.status, 200)
        XCTAssertEqual(script.value(of: "Content-Type"), "text/javascript; charset=utf-8")
        XCTAssertEqual(h.response(Fixtures.get("/app.css")).value(of: "Content-Type"), "text/css; charset=utf-8")

        // The pages are not reachable as static files, and nothing outside the table is.
        for path in ["/index.html", "/login.html", "/../Package.swift", "/app.js/", "/APP.JS", "/.git/config"] {
            XCTAssertEqual(h.response(Fixtures.get(path)).status, 404, path)
        }
        XCTAssertEqual(h.response(Fixtures.post("/app.js", body: "")).status, 405)
        XCTAssertEqual(h.response(Fixtures.post("/healthz", body: "")).status, 405)
        XCTAssertEqual(h.response(Fixtures.get("/logout")).status, 405)
        XCTAssertEqual(h.response(Fixtures.get("/api/test/input-log")).status, 404, "test routes need --test-hooks")
    }

    func testTheAppPageNeedsASession() {
        let h = Harness()
        let cookie = h.login()
        let page = h.response(Fixtures.get("/", headers: ["Cookie: \(cookie)"]))
        XCTAssertEqual(page.status, 200)
        XCTAssertTrue(page.text.contains(#"<canvas id="screen""#))
        XCTAssertEqual(h.response(Fixtures.get("/", headers: ["Cookie: kh=not-a-session"])).status, 303)
    }

    func testTargetIconIsPrivateAndSupportsGetAndHead() {
        let path = "/api/app-icon.png"
        let png = Data([137, 80, 78, 71, 13, 10, 26, 10])
        let h = Harness(targetIcon: png)
        XCTAssertEqual(h.response(Fixtures.get(path)).status, 401)
        let cookie = h.login()
        let get = h.response(Fixtures.get(path, headers: ["Cookie: \(cookie)"]))
        XCTAssertEqual(get.status, 200)
        XCTAssertEqual(get.value(of: "Content-Type"), "image/png")
        XCTAssertEqual(get.value(of: "Cache-Control"), "no-store")
        XCTAssertEqual(get.body, png)

        let head = h.response(Fixtures.request("HEAD \(path) HTTP/1.1\r\nHost: 127.0.0.1:8787\r\nCookie: \(cookie)\r\n\r\n"))
        XCTAssertEqual(head.status, 200)
        let headers = String(decoding: head.serialize(forHead: true), as: UTF8.self)
        XCTAssertTrue(headers.contains("Content-Length: \(png.count)\r\n"))
        XCTAssertTrue(headers.hasSuffix("\r\n\r\n"))
        let post = h.response(Fixtures.post(path, body: "", headers: ["Cookie: \(cookie)"]))
        XCTAssertEqual(post.status, 405)
        XCTAssertEqual(post.value(of: "Allow"), "GET, HEAD")

        let missing = Harness()
        XCTAssertEqual(missing.response(Fixtures.get(path)).status, 401)
        let missingCookie = missing.login()
        XCTAssertEqual(missing.response(Fixtures.get(path, headers: ["Cookie: \(missingCookie)"])).status, 404)
    }

    func testInstalledApplicationIconIsA128PixelPNG() throws {
        let png = try XCTUnwrap(TargetIcon.png(runningPID: nil, bundleID: "com.apple.finder"))
        XCTAssertEqual(Array(png.prefix(8)), [137, 80, 78, 71, 13, 10, 26, 10])
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: png))
        XCTAssertEqual(bitmap.pixelsWide, 128)
        XCTAssertEqual(bitmap.pixelsHigh, 128)
        XCTAssertNil(TargetIcon.png(runningPID: nil, bundleID: nil))
    }

    // MARK: Login

    func testLoginSetsAHostOnlySessionCookieAndADeviceCookie() {
        let h = Harness()
        let response = h.response(Fixtures.post("/login", body: "password=correct+horse+battery"))
        XCTAssertEqual(response.status, 303)
        XCTAssertEqual(response.value(of: "Location"), "/")
        let cookies = response.values(of: "Set-Cookie")
        XCTAssertEqual(cookies.count, 2)
        let session = cookies.first { $0.hasPrefix("kh=") } ?? ""
        XCTAssertTrue(session.contains("; HttpOnly"), session)
        XCTAssertTrue(session.contains("; SameSite=Strict"), session)
        XCTAssertTrue(session.contains("; Path=/"), session)
        XCTAssertFalse(session.contains("Max-Age"), "a session cookie, gone with the browser")
        XCTAssertFalse(session.contains("Domain"), session)
        XCTAssertFalse(session.contains("Secure"), "loopback is plain HTTP")
        let device = cookies.first { $0.hasPrefix("khd=") } ?? ""
        XCTAssertTrue(device.contains("; HttpOnly") && device.contains("Max-Age="), device)
        XCTAssertTrue(h.hub.auditEvents.contains("login_ok"))
        XCTAssertTrue(h.hub.auditEvents.contains("session_start"))
        // The audit log holds neither the password nor the token.
        let token = String(session.split(separator: ";")[0].dropFirst(3))
        for line in h.hub.auditSink.lines {
            XCTAssertFalse(line.contains(token))
            XCTAssertFalse(line.contains("horse"))
        }
    }

    func testAWrongPasswordIs401WithTheWrongVariant() {
        let h = Harness()
        let response = h.response(Fixtures.post("/login", body: "password=not+the+password"))
        XCTAssertEqual(response.status, 401)
        XCTAssertTrue(response.text.contains(#"<body class="login s-wrong">"#))
        XCTAssertTrue(response.values(of: "Set-Cookie").isEmpty)
        XCTAssertTrue(h.hub.auditEvents.contains("login_fail"))
    }

    func testRepeatedFailuresLockTheClientOutWithRetryAfter() {
        let h = Harness()
        var statuses: [Int] = []
        var last = HTTPResponse(status: 0)
        for _ in 0..<12 {
            last = h.response(Fixtures.post("/login", body: "password=not+the+password"))
            statuses.append(last.status)
            if last.status == 429 { break }
        }
        XCTAssertEqual(statuses.last, 429, "\(statuses)")
        XCTAssertTrue(statuses.dropLast().allSatisfy { $0 == 401 })
        XCTAssertGreaterThanOrEqual(Int(last.value(of: "Retry-After") ?? "") ?? 0, 1)
        XCTAssertTrue(last.text.contains(#"<body class="login s-limited">"#))
        // While locked, the right password is refused as well, without being checked.
        XCTAssertEqual(h.response(Fixtures.post("/login", body: "password=correct+horse+battery")).status, 429)
        XCTAssertTrue(h.hub.auditEvents.contains("login_locked"))

        // The owner clears the lock.
        h.hub.queue.sync { h.router.unlockLogins() }
        XCTAssertEqual(h.response(Fixtures.post("/login", body: "password=correct+horse+battery")).status, 303)
    }

    func testLoginNeedsAnAllowedOriginAndAPassword() {
        let h = Harness()
        XCTAssertEqual(h.response(Fixtures.post("/login", body: "password=correct+horse+battery",
                                                origin: "http://evil.example.com")).status, 403)
        XCTAssertEqual(h.response(Fixtures.post("/login", body: "password=correct+horse+battery", origin: nil)).status, 403)
        XCTAssertEqual(h.response(Fixtures.post("/login", body: "user=x")).status, 400)
        XCTAssertEqual(h.response(Fixtures.post("/login", body: "password=")).status, 400)
        XCTAssertFalse(h.hub.auditEvents.contains("login_fail"), "refused before any verification")
    }

    func testLoginIsRefusedWhenNoPasswordIsSet() {
        let h = Harness()
        h.hub.queue.sync { h.hub.auth.auth = nil }
        XCTAssertEqual(h.response(Fixtures.post("/login", body: "password=correct+horse+battery")).status, 503)
    }

    // MARK: Request classes

    func testAProxiedHTTPSLoginGetsSecureHostPrefixedCookies() {
        let h = Harness(["--behind-proxy", "--allowed-host", "keyhole.example.com"])
        let forwarded = ["X-Forwarded-For: 198.51.100.7", "X-Forwarded-Proto: https", "X-Forwarded-Host: keyhole.example.com"]
        let response = h.response(Fixtures.post("/login", body: "password=correct+horse+battery", host: "127.0.0.1:8787",
                                                origin: "https://keyhole.example.com", headers: forwarded))
        XCTAssertEqual(response.status, 303)
        let cookies = response.values(of: "Set-Cookie")
        let session = cookies.first { $0.hasPrefix("__Host-kh=") } ?? ""
        XCTAssertTrue(session.contains("; Secure") && session.contains("; HttpOnly") && session.contains("; SameSite=Strict"), "\(cookies)")
        XCTAssertTrue(cookies.contains { $0.hasPrefix("__Host-khd=") && $0.contains("; Secure") }, "\(cookies)")
        XCTAssertEqual(response.value(of: "Strict-Transport-Security") != nil, true)

        // The cookie of one class opens nothing in another.
        let token = String(session.split(separator: ";")[0].split(separator: "=", maxSplits: 1)[1])
        XCTAssertEqual(h.response(Fixtures.get("/api/status", headers: ["Cookie: kh=\(token)"])).status, 401)
        XCTAssertEqual(h.response(Fixtures.get("/api/status", headers: forwarded + ["Cookie: __Host-kh=\(token)"])).status, 200)
    }

    func testCleartextLoginsNeedTheLANPassword() {
        let forwarded = ["X-Forwarded-For: 198.51.100.7", "X-Forwarded-Proto: http", "X-Forwarded-Host: keyhole.example.com"]
        let arguments = ["--behind-proxy", "--allowed-host", "keyhole.example.com"]

        // Without a LAN password: refused, and the page says so.
        let none = Harness(arguments)
        let page = none.response(Fixtures.get("/login", headers: forwarded))
        XCTAssertTrue(page.text.contains(#"<body class="login s-cleartext s-no-lan">"#))
        let refused = none.response(Fixtures.post("/login", body: "password=correct+horse+battery",
                                                  origin: "http://keyhole.example.com", headers: forwarded))
        XCTAssertEqual(refused.status, 403)
        XCTAssertTrue(refused.text.contains(#"<body class="login s-cleartext s-no-lan">"#))
        XCTAssertTrue(refused.values(of: "Set-Cookie").isEmpty)

        // With one: only the LAN password opens a cleartext session, and its cookie is `khl`.
        let lan = Harness(arguments, lan: true)
        XCTAssertEqual(lan.response(Fixtures.post("/login", body: "password=correct+horse+battery",
                                                  origin: "http://keyhole.example.com", headers: forwarded)).status, 401)
        let ok = lan.response(Fixtures.post("/login", body: "password=another+long+password",
                                            origin: "http://keyhole.example.com", headers: forwarded))
        XCTAssertEqual(ok.status, 303)
        let session = ok.values(of: "Set-Cookie").first { $0.hasPrefix("khl=") } ?? ""
        XCTAssertFalse(session.isEmpty)
        XCTAssertFalse(session.contains("Secure"))
        XCTAssertTrue(lan.response(Fixtures.get("/login", headers: forwarded)).text.contains(#"<body class="login s-cleartext">"#))
    }

    // MARK: Status, logout, password change

    func testStatusNeedsASession() {
        let h = Harness()
        XCTAssertEqual(h.response(Fixtures.get("/api/status")).status, 401)
        let cookie = h.login()
        let status = h.response(Fixtures.get("/api/status", headers: ["Cookie: \(cookie)"]))
        XCTAssertEqual(status.status, 200)
        XCTAssertEqual(status.value(of: "Content-Type"), "application/json")
        XCTAssertTrue(status.text.contains(#""clients":0"#))
    }

    func testLogoutEndsTheSessionAndItsWebSockets() {
        let h = Harness()
        let cookie = h.login()
        var transport: FakeTransport?
        h.hub.queue.sync {
            let session = h.hub.auth.sessions.all[0]
            transport = h.hub.connect(session: session).transport
        }
        XCTAssertEqual(h.response(Fixtures.post("/logout", body: "", origin: "http://evil.example.com",
                                                headers: ["Cookie: \(cookie)"])).status, 403)
        let response = h.response(Fixtures.post("/logout", body: "", headers: ["Cookie: \(cookie)"]))
        XCTAssertEqual(response.status, 303)
        XCTAssertEqual(response.value(of: "Location"), "/login")
        XCTAssertTrue(response.value(of: "Set-Cookie")?.contains("Max-Age=0") ?? false)
        XCTAssertEqual(h.response(Fixtures.get("/api/status", headers: ["Cookie: \(cookie)"])).status, 401)
        XCTAssertEqual(transport?.messages("bye").first?["why"] as? String, "logout")
        XCTAssertEqual(transport?.closed?.code, WSCloseCode.sessionEnded)
    }

    func testAPasswordChangeRevokesEverySession() {
        let h = Harness()
        let cookie = h.login()
        var transport: FakeTransport?
        h.hub.queue.sync {
            transport = h.hub.connect(session: h.hub.auth.sessions.all[0]).transport
            // The same file again changes nothing.
            h.router.passwordFileChanged(.loaded(h.hub.auth.auth!))
        }
        XCTAssertNil(transport?.closed)
        let replaced = AuthFile(main: PasswordHash.makeRecord(password: "a brand new password", iterations: 1000), lan: nil)
        h.hub.queue.sync { h.router.passwordFileChanged(.loaded(replaced)) }
        XCTAssertEqual(transport?.messages("bye").first?["why"] as? String, "password_changed")
        XCTAssertEqual(transport?.closed?.code, WSCloseCode.sessionEnded)
        XCTAssertEqual(h.response(Fixtures.get("/api/status", headers: ["Cookie: \(cookie)"])).status, 401)
        XCTAssertEqual(h.response(Fixtures.post("/login", body: "password=correct+horse+battery")).status, 401)
        XCTAssertEqual(h.response(Fixtures.post("/login", body: "password=a+brand+new+password")).status, 303)
        XCTAssertTrue(h.hub.auditEvents.contains("password_changed"))
    }

    func testExpiredSessionsAreSweptByTheTick() {
        let h = Harness(["--idle-timeout-min", "1"])
        let cookie = h.login()
        h.hub.clock.advance(by: 61)
        h.hub.queue.sync { h.router.tick(now: h.hub.clock.monotonic()) }
        XCTAssertEqual(h.response(Fixtures.get("/api/status", headers: ["Cookie: \(cookie)"])).status, 401)
        XCTAssertTrue(h.hub.auditEvents.contains("session_end"))
    }

    // MARK: WebSocket upgrade

    func testTheUpgradeNeedsASessionAnAllowedOriginAndAValidHandshake() {
        let h = Harness()
        XCTAssertEqual(h.response(Fixtures.get("/ws", headers: AppRouterTests.upgradeHeaders)).status, 401)

        let cookie = h.login()
        var headers = AppRouterTests.upgradeHeaders + ["Cookie: \(cookie)"]
        headers[4] = "Origin: http://evil.example.com"
        XCTAssertEqual(h.response(Fixtures.get("/ws", headers: headers)).status, 403)
        headers.remove(at: 4)
        XCTAssertEqual(h.response(Fixtures.get("/ws", headers: headers)).status, 403, "no Origin at all")

        let plain = h.response(Fixtures.get("/ws", headers: ["Origin: http://127.0.0.1:8787", "Cookie: \(cookie)"]))
        XCTAssertEqual(plain.status, 426)
        XCTAssertEqual(h.response(Fixtures.post("/ws", body: "", headers: ["Cookie: \(cookie)"])).status, 405)

        guard case .upgrade(let accept, let session, let requestClass, let host) =
                h.send(Fixtures.get("/ws", headers: AppRouterTests.upgradeHeaders + ["Cookie: \(cookie)"])) else {
            return XCTFail("expected an upgrade")
        }
        XCTAssertEqual(accept, "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", "RFC 6455 sample key")
        XCTAssertEqual(requestClass, .loopback)
        XCTAssertEqual(host, "127.0.0.1:8787")
        XCTAssertTrue(session.logId.hasPrefix("s-"))
    }

    func testTheUpgradeIsRefusedWhenEveryClientSlotIsTaken() {
        let h = Harness(["--max-clients", "1"])
        h.gate.admission = {
            var limits = ConnectionAdmission.Limits()
            limits.webSockets = 1
            return ConnectionAdmission(limits: limits)
        }()
        let cookie = h.login()
        let request = Fixtures.get("/ws", headers: AppRouterTests.upgradeHeaders + ["Cookie: \(cookie)"])
        // The first upgrade keeps its slot: the harness removes the connection only after the reply,
        // so take the slot by hand.
        h.hub.queue.sync {
            _ = h.gate.admission.accept(id: 1, clientKey: ClientKey(h.loopback), viaProxy: false, now: h.hub.clock.monotonic())
            XCTAssertTrue(h.gate.admission.upgradeToWebSocket(id: 1))
        }
        XCTAssertEqual(h.response(request).status, 503)
        XCTAssertEqual(h.response(Fixtures.get("/api/status", headers: ["Cookie: \(cookie)"])).status, 503)
    }

    // MARK: Test hooks

    func testTestRoutesExistOnlyWithHooks() {
        let h = Harness()
        let clock = OffsetClock()
        let sink = RecordingInputSink(allowTakeover: false)
        _ = sink.submit(.text("hi"), from: "s-1")
        let hooks = TestHooks(clock: clock, sink: sink)
        var ticks = 0
        hooks.afterClockChange = { ticks += 1 }
        h.hub.queue.sync { h.router.hooks = hooks }

        let log = h.response(Fixtures.get("/api/test/input-log"))
        XCTAssertEqual(log.status, 200)
        XCTAssertTrue(log.text.contains(#""s":"hi""#))
        XCTAssertEqual(h.response(Fixtures.post("/api/test/input-log", body: "")).status, 200)
        XCTAssertTrue(sink.entries.isEmpty)

        let before = clock.monotonic()
        XCTAssertEqual(h.response(Fixtures.post("/api/test/clock?advance=600", body: "")).status, 200)
        XCTAssertGreaterThanOrEqual(clock.monotonic() - before, 600)
        XCTAssertEqual(ticks, 1)
        XCTAssertEqual(h.response(Fixtures.post("/api/test/clock?advance=-5", body: "")).status, 400)
        XCTAssertEqual(h.response(Fixtures.post("/api/test/clock", body: "")).status, 400)
        XCTAssertEqual(h.response(Fixtures.get("/api/test/unknown")).status, 404)
        XCTAssertEqual(ticks, 1)
    }
}
