import XCTest
import KeyholeCore
@testable import KeyholeHost

/// Uploads and downloads over the real listener on 127.0.0.1 (random port): the streamed request
/// body and the streamed response of docs/transfer.md T4.1, end to end inside one process.
final class TransferLiveTests: XCTestCase {
    final class Stack {
        let port: UInt16
        let queue = DispatchQueue(label: "dev.keyhole.test.live.transfer")
        let clock = OffsetClock()
        let server: HTTPWSServer
        let router: AppRouter
        let hub: Hub
        let board = FakePasteboard()
        let store: TransferStore
        let coordinator: TransferCoordinator
        let home: String

        init(_ test: XCTestCase) {
            port = LiveServerTests.freePort()
            let config = Fixtures.config(["--port", String(port), "--allow-upload", "--allow-clipboard-out", "--transfer-max-mb", "4",
                                          "--transfer-quota-mb", "16"])
            let auth = AuthState(auth: Fixtures.auth(), sessions: config.sessionStore(),
                                 deviceKey: [UInt8](repeating: 3, count: DeviceCookie.keyBytes))
            let sink = RecordingInputSink(allowTakeover: false)
            hub = Hub(config: config, queue: queue, clock: clock, auth: auth, source: TestPatternSource(clock: clock, fps: 5),
                      sink: sink, log: .disabled, audit: AuditLog(sink: MemorySink()),
                      target: ServerMessage.Target(name: "Test pattern", bundle: "dev.keyhole.test-pattern"))
            router = AppRouter(config: config, policy: config.hostPolicy(), assets: WebAssets(), auth: auth, hub: hub,
                               queue: queue, clock: clock, log: .disabled, audit: AuditLog(sink: MemorySink()))
            let base = TransferFixtures.directory(test)
            home = base + "/home"
            for path in [home, home + "/state", home + "/Documents"] { XCTAssertEqual(mkdir(path, 0o700), 0) }
            store = TransferStore(root: home + "/state/transfer", quotaBytes: config.transferQuotaBytes)
            store.freeSpace = { _ in Int64.max / 2 }
            XCTAssertTrue(store.prepare())
            coordinator = TransferCoordinator(
                config: config, store: store, pasteboard: board,
                access: PasteboardAccessMonitor(initial: .allow, fixed: true, now: clock.monotonic()),
                dependencies: .init(inputPossible: { true }, localIdle: { 3600 }, targetBundles: { [] }, home: home,
                                    privateDirectories: [home + "/state"]),
                net: queue, clock: clock, log: .disabled, audit: AuditLog(sink: MemorySink()), autoPoll: false)
            coordinator.start()
            hub.transfer = coordinator
            router.transfer = coordinator
            sink.transfer = coordinator
            server = HTTPWSServer(bind: config.bind, port: port, trustedProxies: [], maxWebSockets: config.maxClients,
                                  queue: queue, clock: clock, log: .disabled)
            server.delegate = router
            queue.sync { hub.start() }
        }

        func stop() {
            queue.sync {
                hub.shutdown()
                server.stop()
            }
        }

        var host: String { "127.0.0.1:\(port)" }

        func login() -> String? {
            guard let client = LoopbackClient(port: port) else { return nil }
            let body = "password=correct+horse+battery"
            client.send("POST /login HTTP/1.1\r\nHost: \(host)\r\nOrigin: http://\(host)\r\n"
                + "Content-Type: application/x-www-form-urlencoded\r\nContent-Length: \(body.count)\r\n\r\n\(body)")
            guard let response = client.readResponse(), response.status == 303 else { return nil }
            return response.headers["set-cookie"]?.components(separatedBy: "\n")
                .first { $0.hasPrefix("kh=") }.map { String($0.split(separator: ";")[0]) }
        }

        /// A controlling WebSocket; the returned client must stay alive.
        func control(cookie: String) -> LoopbackClient? {
            guard let client = LoopbackClient(port: port) else { return nil }
            client.send("GET /ws HTTP/1.1\r\nHost: \(host)\r\nOrigin: http://\(host)\r\nCookie: \(cookie)\r\n"
                + "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\n"
                + "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n")
            guard let response = client.readResponse(), response.status == 101 else { return nil }
            client.sendText(#"{"t":"hello","v":1,"codec":"jpeg","role":"control","dpr":1,"vw":800,"vh":600}"#)
            guard client.nextJSON("hello") != nil else { return nil }
            return client
        }

        func putHead(_ cookie: String, length: Int, query: String = "kind=file&name=live.bin") -> String {
            "POST /transfer/put?\(query) HTTP/1.1\r\nHost: \(host)\r\nOrigin: http://\(host)\r\nCookie: \(cookie)\r\n"
                + "Content-Length: \(length)\r\n\r\n"
        }

        var uploads: [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: store.root)) ?? []).filter { $0 != "out" }
        }

        func waitForUploads(_ count: Int) -> Bool {
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline {
                if uploads.count == count { return true }
                usleep(10_000)
            }
            return false
        }
    }

    private func started() throws -> Stack {
        for _ in 0..<5 {
            let stack = Stack(self)
            switch stack.server.start() {
            case .success:
                addTeardownBlock { stack.stop() }
                return stack
            case .failure(let error):
                guard error == .addressInUse else { throw error }
            }
        }
        throw HTTPWSServer.StartError.addressInUse
    }

    private func json(_ data: Data) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    func testAStreamedUploadIsStoredAndTheConnectionStaysUsable() throws {
        let stack = try started()
        let cookie = try XCTUnwrap(stack.login())
        let ws = try XCTUnwrap(stack.control(cookie: cookie))
        let body = Data((0..<1_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ ($0 >> 8)) })

        let client = try XCTUnwrap(LoopbackClient(port: stack.port))
        // The head and the start of the body in one write, the rest in pieces, and the next request
        // right behind the last body byte.
        client.send(Data(stack.putHead(cookie, length: body.count).utf8) + body.prefix(1000))
        var offset = 1000
        while offset < body.count {
            let end = min(body.count, offset + 150_000)
            if end == body.count {
                client.send(body[offset..<end] + Data("GET /healthz HTTP/1.1\r\nHost: \(stack.host)\r\n\r\n".utf8))
            } else {
                client.send(Data(body[offset..<end]))
            }
            offset = end
        }
        let response = try XCTUnwrap(client.readResponse())
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(response.headers["x-content-type-options"], "nosniff")
        XCTAssertNil(response.headers["connection"], "a successful upload keeps the connection")
        let answer = json(response.body)
        XCTAssertEqual(answer["size"] as? Int, body.count)
        let id = try XCTUnwrap(answer["id"] as? String)
        XCTAssertEqual(FileManager.default.contents(atPath: stack.store.directory(of: id) + "/live.bin"), body)
        // The bytes after the body were the next request, not part of the file.
        let next = try XCTUnwrap(client.readResponse())
        XCTAssertEqual(next.status, 200)
        XCTAssertEqual(String(decoding: next.body, as: UTF8.self), "ok")

        // A second upload on the same connection; `Expect: 100-continue` gets no interim response.
        client.send("POST /transfer/put?kind=file&name=two.txt HTTP/1.1\r\nHost: \(stack.host)\r\nOrigin: http://\(stack.host)\r\n"
            + "Cookie: \(cookie)\r\nExpect: 100-continue\r\nContent-Length: 3\r\n\r\nabc")
        let second = try XCTUnwrap(client.readResponse())
        XCTAssertEqual(second.status, 200)
        XCTAssertEqual(json(second.body)["size"] as? Int, 3)
        XCTAssertEqual(stack.uploads.count, 2)
        _ = ws
    }

    func testRefusalsCloseAndNothingIsStored() throws {
        let stack = try started()
        let cookie = try XCTUnwrap(stack.login())
        let ws = try XCTUnwrap(stack.control(cookie: cookie))

        // Refused from the head alone, although a large body follows.
        var client = try XCTUnwrap(LoopbackClient(port: stack.port))
        client.send(Data(stack.putHead(cookie, length: 4 * 1024 * 1024 + 1).utf8) + Data(count: 300_000))
        var response = try XCTUnwrap(client.readResponse())
        XCTAssertEqual(response.status, 413)
        XCTAssertEqual(json(response.body)["error"] as? String, "too_large")
        XCTAssertEqual(response.headers["connection"], "close")
        XCTAssertEqual(response.headers["content-type"]?.hasPrefix("application/json"), true)

        client = try XCTUnwrap(LoopbackClient(port: stack.port))
        client.send("POST /transfer/put?kind=file&name=a HTTP/1.1\r\nHost: \(stack.host)\r\nOrigin: http://\(stack.host)\r\nContent-Length: 3\r\n\r\nabc")
        response = try XCTUnwrap(client.readResponse())
        XCTAssertEqual(response.status, 401)
        XCTAssertEqual(json(response.body)["error"] as? String, "no_session")
        XCTAssertTrue(client.isClosedByPeer())

        // The 8192-byte limit of every other route is still there.
        for path in ["/login", "/logout", "/no/such/path"] {
            client = try XCTUnwrap(LoopbackClient(port: stack.port))
            client.send("POST \(path) HTTP/1.1\r\nHost: \(stack.host)\r\nOrigin: http://\(stack.host)\r\nCookie: \(cookie)\r\nContent-Length: 8193\r\n\r\n")
            XCTAssertEqual(try XCTUnwrap(client.readResponse()).status, 413, path)
        }

        // The connection ends in the middle of the body.
        do {
            let early = try XCTUnwrap(LoopbackClient(port: stack.port))
            early.send(stack.putHead(cookie, length: 1000) + "only this much")
            XCTAssertTrue(stack.waitForUploads(1), "the upload was accepted")
        }
        XCTAssertTrue(stack.waitForUploads(0), "the partial file is deleted when the connection ends")

        // A PNG is required for kind=image.
        client = try XCTUnwrap(LoopbackClient(port: stack.port))
        client.send(stack.putHead(cookie, length: 10, query: "kind=image") + "0123456789")
        response = try XCTUnwrap(client.readResponse())
        XCTAssertEqual(response.status, 400)
        XCTAssertEqual(json(response.body)["error"] as? String, "bad_request")
        XCTAssertTrue(stack.waitForUploads(0))
        _ = ws
    }

    func testABodyThatStallsIsAnsweredWith408() throws {
        let stack = try started()
        let cookie = try XCTUnwrap(stack.login())
        let ws = try XCTUnwrap(stack.control(cookie: cookie))
        let client = try XCTUnwrap(LoopbackClient(port: stack.port))
        // The largest upload of this server (4 MiB): its absolute deadline (30 s + size / 64 KiB/s =
        // 94 s) is far away, so only the rule "no byte for 30 s" can answer.
        let length = 4 * 1_048_576
        XCTAssertGreaterThan(WireLimits.transferDeadlineBase + Double(length) / Double(WireLimits.transferChunk),
                             2 * (WireLimits.transferStallDeadline + 1))
        client.send(stack.putHead(cookie, length: length) + "some")
        XCTAssertTrue(stack.waitForUploads(1))
        // Keep the WebSocket of the controller alive across the jump of the test clock.
        stack.clock.advance(by: WireLimits.transferStallDeadline + 1)
        let response = try XCTUnwrap(client.readResponse())
        XCTAssertEqual(response.status, 408)
        XCTAssertEqual(json(response.body)["error"] as? String, "timeout")
        XCTAssertTrue(stack.waitForUploads(0))
        _ = ws
    }

    func testAnOfferedFileIsStreamedWithItsHeaders() throws {
        let stack = try started()
        let cookie = try XCTUnwrap(stack.login())
        let ws = try XCTUnwrap(stack.control(cookie: cookie))
        let content = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        let path = TransferFixtures.file(stack.home + "/Documents/\u{62A5}\u{544A} 2.bin", content)

        // Remote input, then the target "copies" the file, then the watcher's polls.
        ws.sendText(#"{"t":"k","vk":0,"down":true,"ch":"a"}"#)
        ws.sendText(#"{"t":"ping","c":1}"#)
        XCTAssertNotNil(ws.nextJSON("pong"))
        XCTAssertTrue(stack.coordinator.watcher?.isArmed ?? false)
        stack.board.setFiles([path])
        let now = stack.clock.monotonic()
        stack.coordinator.watcher?.poll(now: now + 0.1)
        stack.coordinator.watcher?.poll(now: now + 0.3)
        let clip = try XCTUnwrap(ws.nextJSON("clip"))
        let file = try XCTUnwrap((clip["files"] as? [[String: Any]])?.first)
        XCTAssertEqual(file["size"] as? Int, content.count)
        let token = try XCTUnwrap(file["tok"] as? String)

        let client = try XCTUnwrap(LoopbackClient(port: stack.port))
        client.send("GET /transfer/get/\(token) HTTP/1.1\r\nHost: \(stack.host)\r\nCookie: \(cookie)\r\nSec-Fetch-Site: same-origin\r\n\r\n")
        let response = try XCTUnwrap(client.readResponse())
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(response.headers["content-length"], String(content.count))
        XCTAssertEqual(response.headers["content-type"], "application/octet-stream")
        XCTAssertEqual(response.headers["content-disposition"], "attachment; filename=\"______ 2.bin\"; filename*=UTF-8''%E6%8A%A5%E5%91%8A%202.bin")
        XCTAssertEqual(response.headers["x-content-type-options"], "nosniff")
        XCTAssertEqual(response.headers["cache-control"], "no-store")
        XCTAssertEqual(response.body, content)

        // Used: the same request again is a plain 404.
        let again = try XCTUnwrap(LoopbackClient(port: stack.port))
        again.send("GET /transfer/get/\(token) HTTP/1.1\r\nHost: \(stack.host)\r\nCookie: \(cookie)\r\n\r\n")
        XCTAssertEqual(try XCTUnwrap(again.readResponse()).status, 404)
    }
}
