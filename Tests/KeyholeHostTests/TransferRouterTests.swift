import XCTest
import KeyholeCore
@testable import KeyholeHost

/// The real router, Hub and transfer coordinator over an in-memory pasteboard, a recording input
/// sink and a manual clock (docs/transfer.md T4.1, T5.4, T6).
final class TransferHarness {
    let clock = ManualClock()
    let queue = DispatchQueue(label: "dev.keyhole.test.net")
    let source = FakeSource()
    let sink: RecordingInputSink
    let auth: AuthState
    let hub: Hub
    let router: AppRouter
    let gate = FakeGate()
    let config: Config
    let leak = LeakSink()
    let board = FakePasteboard()
    let store: TransferStore
    let coordinator: TransferCoordinator?
    let home: String
    let state: String
    let loopback = PeerAddress("127.0.0.1")!
    private var nextConnection: ConnectionID = 100

    static let forwarded = ["X-Forwarded-For: 198.51.100.7", "X-Forwarded-Proto: http", "X-Forwarded-Host: keyhole.example.com"]
    static let lanArguments = ["--behind-proxy", "--allowed-host", "keyhole.example.com"]

    init(_ test: XCTestCase, _ arguments: [String] = ["--allow-upload", "--allow-clipboard-out"], lan: Bool = false,
         transfer: Bool = true) {
        config = Fixtures.config(arguments)
        let base = TransferFixtures.directory(test)
        home = base + "/home"
        state = home + "/state"
        for path in [home, state, home + "/Documents"] { XCTAssertEqual(mkdir(path, 0o700), 0) }
        let log = Log(level: .debug, sinks: [leak], clock: clock)
        let audit = AuditLog(sink: leak, clock: clock)
        sink = RecordingInputSink(allowTakeover: config.allowTakeover)
        auth = AuthState(auth: Fixtures.auth(lan: lan), sessions: config.sessionStore(),
                         deviceKey: [UInt8](repeating: 7, count: DeviceCookie.keyBytes))
        hub = Hub(config: config, queue: queue, clock: clock, auth: auth, source: source, sink: sink, log: log, audit: audit,
                  target: ServerMessage.Target(name: "Fixture", bundle: "dev.keyhole.fixture"))
        router = AppRouter(config: config, policy: config.hostPolicy(bindAddresses: nil), assets: WebAssets(), auth: auth, hub: hub,
                           queue: queue, clock: clock, log: log, audit: audit)
        store = TransferStore(root: state + "/transfer", quotaBytes: config.transferQuotaBytes, log: log)
        store.freeSpace = { _ in Int64.max / 2 }
        XCTAssertTrue(store.prepare())
        leak.forbid(base)
        if transfer {
            let source = source
            let dependencies = TransferCoordinator.Dependencies(
                inputPossible: { source.status.session == .ok && source.status.target == .visible },
                localIdle: { 3600 }, targetBundles: { ["dev.keyhole.fixture"] }, home: home, privateDirectories: [state])
            let coordinator = TransferCoordinator(
                config: config, store: store, pasteboard: board,
                access: PasteboardAccessMonitor(initial: .allow, fixed: true, now: clock.monotonic()),
                dependencies: dependencies, net: queue, clock: clock, log: log, audit: audit, autoPoll: false)
            coordinator.start()
            hub.transfer = coordinator
            router.transfer = coordinator
            sink.transfer = coordinator
            self.coordinator = coordinator
        } else {
            coordinator = nil
        }
        hub.start()
    }

    // MARK: Requests

    private func connectionID() -> ConnectionID {
        nextConnection += 1
        return nextConnection
    }

    /// One buffered request through `handle`.
    func send(_ request: HTTPRequest, peer: PeerAddress? = nil) -> AppRouter.Reply {
        let peer = peer ?? loopback
        let id = connectionID()
        let done = DispatchSemaphore(value: 0)
        var result: AppRouter.Reply?
        queue.async {
            _ = self.gate.admission.accept(id: id, clientKey: ClientKey(peer), viaProxy: false, now: self.clock.monotonic())
            self.router.handle(request, peer: peer, connection: id, gate: self.gate) { reply in
                result = reply
                self.gate.admission.remove(id: id)
                done.signal()
            }
        }
        XCTAssertEqual(done.wait(timeout: .now() + 10), .success, "no reply")
        return result ?? .response(.text(599, "no reply"))
    }

    func response(_ request: HTTPRequest, file: StaticString = #filePath, line: UInt = #line) -> HTTPResponse {
        if case .response(let response) = send(request) { return response }
        XCTFail("expected a plain response", file: file, line: line)
        return .text(599, "other")
    }

    func login(lan: Bool = false, file: StaticString = #filePath, line: UInt = #line) -> String {
        let response: HTTPResponse
        if lan {
            response = self.response(Fixtures.post("/login", body: "password=another+long+password", origin: "http://keyhole.example.com",
                                                   headers: TransferHarness.forwarded))
        } else {
            response = self.response(Fixtures.post("/login", body: "password=correct+horse+battery"))
        }
        XCTAssertEqual(response.status, 303, file: file, line: line)
        return response.values(of: "Set-Cookie").map { String($0.split(separator: ";")[0]) }.joined(separator: "; ")
    }

    /// Opens a WebSocket for the session of `cookie` and says hello.
    func connect(_ cookie: String, role: String = "control", lan: Bool = false,
                 file: StaticString = #filePath, line: UInt = #line) -> (client: ClientSession, transport: FakeTransport) {
        let origin = lan ? "Origin: http://keyhole.example.com" : "Origin: http://127.0.0.1:8787"
        let headers = ["Upgrade: websocket", "Connection: Upgrade", "Sec-WebSocket-Version: 13",
                       "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==", origin, "Cookie: \(cookie)"] + (lan ? TransferHarness.forwarded : [])
        let transport = FakeTransport(id: connectionID())
        guard case .upgrade(_, let session, let requestClass, let host) = send(Fixtures.get("/ws", headers: headers)) else {
            XCTFail("no upgrade", file: file, line: line)
            fatalError("no upgrade")
        }
        var client: ClientSession!
        queue.sync {
            client = self.hub.attach(transport: transport, session: session, requestClass: requestClass, host: host)
            self.hub.received(text: #"{"t":"hello","v":1,"codec":"jpeg","role":"\#(role)","dpr":2,"vw":800,"vh":600}"#, from: client)
        }
        return (client, transport)
    }

    func received(_ text: String, from client: ClientSession) {
        queue.sync { self.hub.received(text: text, from: client) }
    }

    func settle() {
        queue.sync {}
    }

    func waitFor(_ what: String, timeout: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            var ok = false
            queue.sync { ok = condition() }
            if ok { return }
            usleep(2000)
        }
        XCTFail("timed out waiting for \(what)", file: file, line: line)
    }

    func tick() {
        queue.sync { self.hub.tick(now: self.clock.monotonic()) }
    }

    // MARK: Uploads

    struct Put {
        var cookie: String?
        var query = "kind=file&name=a.txt"
        var body = Data("hello".utf8)
        /// `nil`: no `Content-Length` header; otherwise the announced length.
        var length: Int?
        var origin: String? = "http://127.0.0.1:8787"
        var method = "POST"
        var headers: [String] = []
    }

    enum PutResult {
        case response(HTTPResponse)
        case stream(UploadSink)
    }

    /// The head of an upload through the head-first parser and the router's decision.
    func begin(_ put: Put, file: StaticString = #filePath, line: UInt = #line) -> PutResult {
        var lines = ["\(put.method) /transfer/put\(put.query.isEmpty ? "" : "?" + put.query) HTTP/1.1", "Host: 127.0.0.1:8787"]
        if let length = put.length { lines.append("Content-Length: \(length)") }
        if let origin = put.origin { lines.append("Origin: \(origin)") }
        if let cookie = put.cookie { lines.append("Cookie: \(cookie)") }
        lines += put.headers
        var parser = HTTPRequestParser(headFirst: true)
        guard case .head(let request, let contentLength) = parser.feed(Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)) else {
            XCTFail("the head did not parse", file: file, line: line)
            return .response(.text(599, "unparsable"))
        }
        let id = connectionID()
        var disposition = BodyDisposition.buffered
        queue.sync {
            _ = self.gate.admission.accept(id: id, clientKey: ClientKey(self.loopback), viaProxy: false, now: self.clock.monotonic())
            disposition = self.router.bodyDisposition(for: request, contentLength: contentLength, peer: self.loopback, connection: id,
                                                      gate: self.gate)
        }
        switch disposition {
        case .reject(let response):
            return .response(response)
        case .stream(let sink):
            return .stream(sink)
        case .buffered:
            // An ordinary request: the body is collected under the 8192-byte limit and routed.
            var result = parser.continueBuffered()
            if case .needMore = result { result = parser.feed(put.body) }
            guard case .request(let full) = result else { return .response(.text(413, "payload too large", close: true)) }
            if case .response(let response) = send(full) { return .response(response) }
            return .response(.text(599, "other"))
        }
    }

    func write(_ sink: UploadSink, _ chunk: Data) -> Bool {
        let done = DispatchSemaphore(value: 0)
        var ok = false
        queue.async {
            sink.write(chunk) { result in
                ok = result
                done.signal()
            }
        }
        XCTAssertEqual(done.wait(timeout: .now() + 10), .success)
        return ok
    }

    func finish(_ sink: UploadSink) -> HTTPResponse {
        let done = DispatchSemaphore(value: 0)
        var response = HTTPResponse.text(599, "no reply")
        queue.async {
            sink.finish { result in
                response = result
                done.signal()
            }
        }
        XCTAssertEqual(done.wait(timeout: .now() + 10), .success)
        return response
    }

    func abort(_ sink: UploadSink, _ end: UploadEnd) -> HTTPResponse? {
        var response: HTTPResponse?
        queue.sync { response = sink.abort(end) }
        // The partial file is deleted on the upload's I/O queue.
        usleep(50_000)
        return response
    }

    /// A whole upload. The body is sent in two pieces.
    func put(_ put: Put, file: StaticString = #filePath, line: UInt = #line) -> HTTPResponse {
        var put = put
        if put.length == nil, !put.headers.contains("X-No-Length: 1") { put.length = put.body.count }
        switch begin(put, file: file, line: line) {
        case .response(let response):
            return response
        case .stream(let sink):
            let half = put.body.count / 2
            for chunk in [put.body.prefix(half), put.body.suffix(put.body.count - half)] where !chunk.isEmpty {
                XCTAssertTrue(write(sink, Data(chunk)), file: file, line: line)
            }
            return finish(sink)
        }
    }

    /// Uploads and returns the id.
    func upload(_ cookie: String, name: String = "a.txt", body: Data = Data("hello".utf8), kind: String = "file",
                file: StaticString = #filePath, line: UInt = #line) -> String {
        let query = kind == "image" ? "kind=image" : "kind=file&name=\(TransferName.rfc5987(name))"
        let response = put(Put(cookie: cookie, query: query, body: body), file: file, line: line)
        XCTAssertEqual(response.status, 200, file: file, line: line)
        let id = TransferHarness.json(response)["id"] as? String ?? ""
        XCTAssertTrue(TransferName.isUploadId(id), file: file, line: line)
        leak.forbid(id)
        leak.forbid(name)
        return id
    }

    static func json(_ response: HTTPResponse) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: response.body) as? [String: Any]) ?? [:]
    }

    static func error(_ response: HTTPResponse) -> String {
        "\(response.status) \(json(response)["error"] as? String ?? "-")"
    }

    // MARK: Clipboard out

    /// Remote input from `client`, a copy by the target, and the watcher's two polls.
    func copy(from client: ClientSession, _ write: () -> Void) {
        clock.advance(by: WireLimits.clipOfferMinInterval)
        received(#"{"t":"k","vk":0,"down":true,"ch":"a"}"#, from: client)
        received(#"{"t":"k","vk":0,"down":false,"ch":"a"}"#, from: client)
        write()
        poll()
    }

    func poll() {
        guard let watcher = coordinator?.watcher else { return }
        clock.advance(by: WireLimits.clipPollInterval)
        watcher.poll(now: clock.monotonic())
        clock.advance(by: WireLimits.clipSettle)
        watcher.poll(now: clock.monotonic())
        settle()
    }

    func get(_ path: String, cookie: String?, headers: [String] = [], method: String = "GET") -> AppRouter.Reply {
        var lines = ["\(method) \(path) HTTP/1.1", "Host: 127.0.0.1:8787"] + headers
        if let cookie { lines.append("Cookie: \(cookie)") }
        return send(Fixtures.request(lines.joined(separator: "\r\n") + "\r\n\r\n"))
    }

    func status(_ reply: AppRouter.Reply) -> String {
        switch reply {
        case .response(let response): return TransferHarness.error(response)
        case .download: return "download"
        default: return "other"
        }
    }

    /// Reads a download to its end as the server does.
    func drain(_ source: DownloadSource) -> Data? {
        var out = Data()
        while out.count < source.length {
            let count = min(WireLimits.transferChunk, source.length - out.count)
            let done = DispatchSemaphore(value: 0)
            var piece: Data?
            queue.async {
                source.read(offset: out.count, count: count) { data in
                    piece = data
                    done.signal()
                }
            }
            XCTAssertEqual(done.wait(timeout: .now() + 10), .success)
            guard let piece else {
                queue.sync { source.ended(sent: out.count, complete: false) }
                return nil
            }
            out.append(piece)
        }
        queue.sync { source.ended(sent: out.count, complete: true) }
        return out
    }

    func tokens(_ transport: FakeTransport) -> [String] {
        guard let clip = transport.messages("clip").last else { return [] }
        var out: [String] = []
        if let token = clip["tok"] as? String { out.append(token) }
        for file in clip["files"] as? [[String: Any]] ?? [] {
            if let token = file["tok"] as? String { out.append(token) }
        }
        out.forEach(leak.forbid)
        return out
    }

    var auditEvents: [String] {
        leak.lines.compactMap { line in
            (try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])?["ev"] as? String
        }
    }

    var uploadDirectories: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: store.root)) ?? []).filter { $0 != "out" }
    }
}

final class TransferRouterTests: XCTestCase {
    private var harnesses: [TransferHarness] = []

    private func make(_ arguments: [String] = ["--allow-upload", "--allow-clipboard-out"], lan: Bool = false,
                      transfer: Bool = true) -> TransferHarness {
        let h = TransferHarness(self, arguments, lan: lan, transfer: transfer)
        harnesses.append(h)
        return h
    }

    override func tearDown() {
        // No name, path, id or token in any log or audit line any of these tests produced.
        for h in harnesses {
            h.settle()
            h.leak.verify()
        }
        harnesses = []
        super.tearDown()
    }

    private func assertError(_ response: HTTPResponse, _ expected: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(TransferHarness.error(response), expected, file: file, line: line)
        XCTAssertTrue(response.closesConnection, "no 4xx/5xx connection is kept alive", file: file, line: line)
        XCTAssertEqual(response.value(of: "X-Content-Type-Options"), "nosniff", file: file, line: line)
        XCTAssertEqual(response.value(of: "Cache-Control"), "no-store", file: file, line: line)
    }

    // MARK: POST /transfer/put

    func testTheUploadRouteNeedsItsFlag() {
        for h in [make([]), make(["--allow-clipboard-out"]), make(["--allow-upload"], transfer: false)] {
            let cookie = h.login()
            _ = h.connect(cookie)
            XCTAssertEqual(h.put(.init(cookie: cookie)).status, 404)
            XCTAssertEqual(h.put(.init(cookie: nil)).status, 404, "also without a session: the route does not exist")
            XCTAssertTrue(h.uploadDirectories.isEmpty)
        }
    }

    func testEveryCheckOfTheUploadTableInOrder() {
        let h = make(["--allow-upload", "--transfer-max-mb", "1", "--transfer-quota-mb", "2"])
        let cookie = h.login()
        let viewerCookie = h.login()
        let (controller, _) = h.connect(cookie)
        _ = h.connect(viewerCookie)
        typealias Put = TransferHarness.Put
        let tooLarge = 1024 * 1024 + 1

        // Method.
        XCTAssertEqual(h.put(Put(cookie: cookie, method: "GET", headers: ["X-No-Length: 1"])).status, 405)
        // Session.
        assertError(h.put(Put(cookie: nil)), "401 no_session")
        assertError(h.put(Put(cookie: "kh=" + String(repeating: "A", count: 43))), "401 no_session")
        assertError(h.put(Put(cookie: nil, query: "kind=zip", origin: "http://evil.example")), "401 no_session")
        // Origin.
        assertError(h.put(Put(cookie: cookie, origin: "http://evil.example")), "403 origin")
        assertError(h.put(Put(cookie: cookie, origin: "http://127.0.0.1:9999")), "403 origin")
        assertError(h.put(Put(cookie: viewerCookie, query: "", origin: "http://evil.example")), "403 origin")
        // Controller.
        assertError(h.put(Put(cookie: viewerCookie)), "403 not_controller")
        assertError(h.put(Put(cookie: viewerCookie, query: "kind=zip", headers: ["X-No-Length: 1"])), "403 not_controller")
        // Length present.
        assertError(h.put(Put(cookie: cookie, headers: ["X-No-Length: 1"])), "411 length_required")
        assertError(h.put(Put(cookie: cookie, query: "kind=zip", headers: ["X-No-Length: 1"])), "411 length_required")
        // The request itself.
        for query in ["", "kind=zip", "name=a.txt", "kind=file", "kind=file&name=", "kind=file&name=%ZZ", "kind=file&name=%FF",
                      "kind=file&name=" + String(repeating: "a", count: 256), "kind=file&name=a&extra=1",
                      "kind=file&kind=image&name=a", "kind=file&name=a&name=b", "kind=FILE&name=a", "kind=file&name=%C0%AF"] {
            assertError(h.put(Put(cookie: cookie, query: query)), "400 bad_request")
        }
        assertError(h.put(Put(cookie: cookie, body: Data(), length: 0)), "400 bad_request")
        assertError(h.put(Put(cookie: cookie, query: "kind=zip", length: tooLarge)), "400 bad_request")
        // Size.
        assertError(h.put(Put(cookie: cookie, length: tooLarge)), "413 too_large")
        assertError(h.put(Put(cookie: cookie, query: "kind=image", length: tooLarge)), "413 too_large")
        XCTAssertTrue(h.uploadDirectories.isEmpty, "a refused request leaves nothing behind")

        // Concurrency: two in progress for the session.
        guard case .stream(let first) = h.begin(Put(cookie: cookie, length: 1024 * 1024)),
              case .stream(let second) = h.begin(Put(cookie: cookie, length: 10)) else { return XCTFail("not accepted") }
        let busy = h.put(Put(cookie: cookie))
        assertError(busy, "429 busy")
        XCTAssertEqual(busy.value(of: "Retry-After"), "2")
        assertError(h.put(Put(cookie: cookie, length: tooLarge)), "413 too_large")
        // Busy comes before the quota: the two in progress already fill it.
        assertError(h.put(Put(cookie: cookie, length: 1024 * 1024)), "429 busy")
        XCTAssertNil(h.abort(second, .disconnected))
        // Quota: 1 MiB is in progress, 1 MiB + 1 more does not fit in 2 MiB... but exactly 1 MiB does.
        guard case .stream(let third) = h.begin(Put(cookie: cookie, length: 1024 * 1024)) else { return XCTFail("exactly the quota") }
        XCTAssertNil(h.abort(third, .disconnected))
        guard case .stream(let small) = h.begin(Put(cookie: cookie, length: 2)) else { return XCTFail("not accepted") }
        XCTAssertNil(h.abort(small, .disconnected))
        XCTAssertNil(h.abort(first, .disconnected))
        XCTAssertEqual(h.upload(cookie, body: Data(count: 1024 * 1024)).count, 22)
        XCTAssertEqual(h.upload(cookie, body: Data(count: 1024 * 1024 - 1)).count, 22)
        assertError(h.put(Put(cookie: cookie, body: Data(count: 2))), "507 quota")
        XCTAssertEqual(h.put(Put(cookie: cookie, body: Data(count: 1))).status, 200)
        // Free space.
        h.store.discardAllForTests()
        h.store.freeSpace = { _ in 5 }
        assertError(h.put(Put(cookie: cookie)), "507 quota")
        h.store.freeSpace = { _ in Int64.max / 2 }

        // The controller's session, from another tab that does not control, may upload too.
        let (_, tab) = h.connect(cookie)
        XCTAssertEqual(tab.messages("hello").first?["role"] as? String, "view")
        XCTAssertEqual(h.put(Put(cookie: cookie)).status, 200)
        _ = controller
    }

    func testViewOnlyServersAndClassesAreRefused() {
        let viewOnly = make(["--allow-upload", "--view-only"])
        var cookie = viewOnly.login()
        _ = viewOnly.connect(cookie)
        assertError(viewOnly.put(.init(cookie: cookie)), "403 view_only")
        assertError(viewOnly.put(.init(cookie: cookie, origin: "http://evil.example")), "403 origin")

        // A cleartext session without --lan-allow-input.
        let lan = make(["--allow-upload"] + TransferHarness.lanArguments, lan: true)
        cookie = lan.login(lan: true)
        _ = lan.connect(cookie, lan: true)
        let response = lan.put(.init(cookie: cookie, origin: "http://keyhole.example.com", headers: TransferHarness.forwarded))
        XCTAssertEqual(TransferHarness.error(response), "403 view_only")
        // The loopback class does not accept the cleartext cookie at all.
        XCTAssertEqual(TransferHarness.error(lan.put(.init(cookie: cookie))), "401 no_session")
    }

    func testAnUploadIsStoredUnderItsSanitisedName() throws {
        let h = make()
        let cookie = h.login()
        _ = h.connect(cookie)
        let body = Data((0..<70_000).map { UInt8(truncatingIfNeeded: $0) })
        let response = h.put(.init(cookie: cookie, query: "kind=file&name=..%2F..%2Fetc%2F%E6%8A%A5%E5%91%8A%202.bin", body: body,
                                   headers: ["Expect: 100-continue"]))
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(response.value(of: "Content-Type")?.hasPrefix("application/json"), true)
        XCTAssertEqual(response.value(of: "X-Content-Type-Options"), "nosniff")
        let json = TransferHarness.json(response)
        XCTAssertEqual(json["size"] as? Int, 70_000)
        XCTAssertEqual(Set(json.keys), ["id", "size"])
        let id = try XCTUnwrap(json["id"] as? String)
        h.leak.forbid(id)
        XCTAssertTrue(TransferName.isUploadId(id))
        XCTAssertEqual(h.uploadDirectories, [id])
        let directory = h.store.directory(of: id)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory), ["_.._etc_\u{62A5}\u{544A} 2.bin"])
        XCTAssertEqual(FileManager.default.contents(atPath: directory + "/_.._etc_\u{62A5}\u{544A} 2.bin"), body)
        XCTAssertEqual(h.auditEvents.filter { $0 == "transfer_upload" }.count, 1)
        XCTAssertTrue(h.leak.lines.contains { $0.contains("transfer upload") && $0.contains("70000") })
    }

    func testImageUploadsMustBePNG() throws {
        let h = make()
        let cookie = h.login()
        _ = h.connect(cookie)
        let id = h.upload(cookie, body: TransferFixtures.png, kind: "image")
        let names = try FileManager.default.contentsOfDirectory(atPath: h.store.directory(of: id))
        XCTAssertEqual(names.count, 1)
        XCTAssertTrue(names[0].hasPrefix("image-2027") && names[0].hasSuffix(".png"), "named by the server from the UTC time")
        XCTAssertEqual(names[0].count, "image-20270115-080000.png".count)
        // The name parameter is ignored for images.
        XCTAssertEqual(h.put(.init(cookie: cookie, query: "kind=image&name=x.exe", body: TransferFixtures.png)).status, 200)

        for body in [Data("GIF89a not a png".utf8), Data(TransferName.pngSignature.prefix(7)), Data([0x89])] {
            let refused = h.put(.init(cookie: cookie, query: "kind=image", body: body))
            XCTAssertEqual(TransferHarness.error(refused), "400 bad_request")
        }
        XCTAssertEqual(h.uploadDirectories.count, 2, "a refused image is deleted")
        // More than 32 MiB is refused for an image and accepted as a file.
        XCTAssertEqual(TransferHarness.error(h.put(.init(cookie: cookie, query: "kind=image", length: WireLimits.maxTransferImageBytes + 1))),
                       "413 too_large")
        guard case .stream(let sink) = h.begin(.init(cookie: cookie, length: WireLimits.maxTransferImageBytes + 1)) else {
            return XCTFail("a file of that size is fine")
        }
        XCTAssertNil(h.abort(sink, .disconnected))
    }

    func testAnUploadThatDoesNotCompleteLeavesNothingBehind() {
        let h = make()
        let cookie = h.login()
        let (client, _) = h.connect(cookie)
        typealias Put = TransferHarness.Put

        // The connection ends early.
        guard case .stream(let early) = h.begin(Put(cookie: cookie, length: 10)) else { return XCTFail("not accepted") }
        XCTAssertTrue(h.write(early, Data("0123".utf8)))
        XCTAssertEqual(h.uploadDirectories.count, 1)
        XCTAssertNil(h.abort(early, .disconnected))
        XCTAssertTrue(h.uploadDirectories.isEmpty)

        // A deadline passes.
        guard case .stream(let slow) = h.begin(Put(cookie: cookie, length: 10)) else { return XCTFail("not accepted") }
        let timeout = h.abort(slow, .timeout)
        XCTAssertEqual(timeout.map(TransferHarness.error), "408 timeout")
        XCTAssertEqual(timeout?.closesConnection, true)
        XCTAssertTrue(h.uploadDirectories.isEmpty)
        // A second end of the same upload is nothing.
        XCTAssertNil(h.abort(slow, .disconnected))

        // A write fails.
        guard case .stream(let failing) = h.begin(Put(cookie: cookie, length: 10)) else { return XCTFail("not accepted") }
        XCTAssertEqual(h.abort(failing, .failed).map(TransferHarness.error), "507 quota")
        XCTAssertTrue(h.uploadDirectories.isEmpty)

        // The session ends while the body arrives.
        guard case .stream(let orphan) = h.begin(Put(cookie: cookie, length: 10)) else { return XCTFail("not accepted") }
        XCTAssertTrue(h.write(orphan, Data("01234".utf8)))
        h.queue.sync { h.hub.endSessions([client.session.id], why: .logout) }
        XCTAssertFalse(h.write(orphan, Data("56789".utf8)), "the next write fails, which closes the connection")
        XCTAssertNil(h.abort(orphan, .failed))
        XCTAssertTrue(h.uploadDirectories.isEmpty)
        XCTAssertEqual(h.store.totalBytes, 0)
        XCTAssertEqual(h.auditEvents.filter { $0 == "transfer_upload" }.count, 0)
        XCTAssertEqual(h.leak.lines.filter { $0.contains("transfer upload") }.count, 4)
    }

    func testASessionThatEndsAtTheLastByteGetsNoStoredFile() {
        let h = make()
        let cookie = h.login()
        let (client, _) = h.connect(cookie)
        guard case .stream(let sink) = h.begin(.init(cookie: cookie, length: 5)) else { return XCTFail("not accepted") }
        XCTAssertTrue(h.write(sink, Data("hello".utf8)))
        h.queue.sync { h.hub.endSessions([client.session.id], why: .logout) }
        XCTAssertEqual(TransferHarness.error(h.finish(sink)), "401 no_session")
        usleep(50_000)
        XCTAssertTrue(h.uploadDirectories.isEmpty)
    }

    func testAnUploadCountsAsActivityOfItsSession() {
        let h = make()
        let cookie = h.login()
        _ = h.connect(cookie)
        var touched: [TimeInterval] = []
        h.coordinator?.touchSession = { _, now in touched.append(now) }
        guard case .stream(let sink) = h.begin(.init(cookie: cookie, length: 4)) else { return XCTFail("not accepted") }
        XCTAssertEqual(touched.count, 1)
        XCTAssertTrue(h.write(sink, Data("a".utf8)))
        h.clock.advance(by: WireLimits.uploadActivityInterval - 1)
        XCTAssertTrue(h.write(sink, Data("b".utf8)))
        XCTAssertEqual(touched.count, 1, "at most once per 30 s")
        h.clock.advance(by: 1)
        XCTAssertTrue(h.write(sink, Data("c".utf8)))
        XCTAssertEqual(touched.count, 2)
        XCTAssertTrue(h.write(sink, Data("d".utf8)))
        XCTAssertEqual(h.finish(sink).status, 200)
    }

    func testOtherRoutesKeepTheirBufferedBodies() {
        let h = make()
        // The router asks for a stream only for its upload route.
        for path in ["/login", "/logout", "/no/such/path", "/transfer/put/x", "/transfer/get/abc"] {
            var parser = HTTPRequestParser(headFirst: true)
            let text = "POST \(path) HTTP/1.1\r\nHost: 127.0.0.1:8787\r\nContent-Length: 9000\r\n\r\n"
            guard case .head(let request, let length) = parser.feed(Data(text.utf8)) else { return XCTFail("no head") }
            var disposition = BodyDisposition.reject(.text(599, "unset"))
            h.queue.sync {
                disposition = h.router.bodyDisposition(for: request, contentLength: length, peer: h.loopback, connection: 1, gate: h.gate)
            }
            guard case .buffered = disposition else { return XCTFail("\(path) must stay buffered") }
            XCTAssertEqual(parser.continueBuffered(), .error(.bodyTooLarge), path)
        }
    }

    // MARK: GET /transfer/get/<token>

    func testTheDownloadRouteNeedsItsFlag() {
        for h in [make([]), make(["--allow-upload"]), make(["--allow-clipboard-out"], transfer: false)] {
            let cookie = h.login()
            XCTAssertEqual(h.status(h.get("/transfer/get/" + TransferName.newToken(), cookie: cookie)), "404 -")
        }
    }

    func testEveryCheckOfTheDownloadTableAndTheTokenLifecycle() throws {
        let h = make()
        let cookie = h.login()
        let other = h.login()
        let (client, transport) = h.connect(cookie)
        let first = TransferFixtures.file(h.home + "/Documents/a b.txt", Data("first file".utf8))
        let second = TransferFixtures.file(h.home + "/Documents/\u{62A5}\u{544A}.pdf", Data(count: 70_000))
        h.leak.forbid("a b.txt")
        h.leak.forbid("\u{62A5}\u{544A}")

        func offer(line: UInt = #line) -> [String] {
            let before = transport.messages("clip").count
            h.copy(from: client) { h.board.setFiles([first, second]) }
            XCTAssertEqual(transport.messages("clip").count, before + 1, "no new offer", line: line)
            return h.tokens(transport)
        }
        var tokens = offer()
        XCTAssertEqual(tokens.count, 2)
        let clip = try XCTUnwrap(transport.messages("clip").last)
        XCTAssertEqual(clip["kind"] as? String, "files")
        XCTAssertEqual((clip["files"] as? [[String: Any]])?.map { $0["name"] as? String }, ["a b.txt", "\u{62A5}\u{544A}.pdf"])
        XCTAssertEqual((clip["files"] as? [[String: Any]])?.map { $0["size"] as? Int }, [10, 70_000])
        XCTAssertEqual(clip["skipped"] as? Int, 0)
        let path = "/transfer/get/" + tokens[0]

        // Path shape and query: 404 whatever else is wrong.
        XCTAssertEqual(h.status(h.get(path + "?x=1", cookie: cookie)), "404 -")
        XCTAssertEqual(h.status(h.get(path + "A", cookie: cookie)), "404 -")
        XCTAssertEqual(h.status(h.get(String(path.dropLast()), cookie: cookie)), "404 -")
        XCTAssertEqual(h.status(h.get("/transfer/get/", cookie: cookie)), "404 -")
        XCTAssertEqual(h.status(h.get(path + "/", cookie: nil)), "404 -")
        // Method.
        for method in ["HEAD", "POST"] {
            guard case .response(let response) = h.get(path, cookie: cookie, method: method) else { return XCTFail("served") }
            XCTAssertEqual(response.status, 405, method)
        }
        // Session, also for a token that does not exist: nothing about tokens is learnt without one.
        XCTAssertEqual(h.status(h.get(path, cookie: nil)), "401 no_session")
        XCTAssertEqual(h.status(h.get("/transfer/get/" + TransferName.newToken(), cookie: nil)), "401 no_session")
        // Fetch metadata.
        for site in ["cross-site", "same-site", "none"] {
            XCTAssertEqual(h.status(h.get(path, cookie: cookie, headers: ["Sec-Fetch-Site: \(site)"])), "403 origin")
        }
        // The token.
        XCTAssertEqual(h.status(h.get("/transfer/get/" + TransferName.newToken(), cookie: cookie)), "404 -")
        XCTAssertEqual(h.status(h.get(path, cookie: other)), "404 -", "issued to another session")
        XCTAssertEqual(h.coordinator?.offers.tokenCount, 2, "none of the refusals consumed a token")

        // The download.
        guard case .download(let headers, let source) = h.get(path, cookie: cookie, headers: ["Sec-Fetch-Site: same-origin", "Range: bytes=2-3"]) else {
            return XCTFail("no download")
        }
        func value(_ name: String) -> String? { headers.first { $0.name.lowercased() == name.lowercased() }?.value }
        XCTAssertEqual(value("Content-Type"), "application/octet-stream")
        XCTAssertEqual(value("Content-Disposition"), "attachment; filename=\"a b.txt\"; filename*=UTF-8''a%20b.txt")
        XCTAssertEqual(value("X-Content-Type-Options"), "nosniff")
        XCTAssertNotNil(value("Content-Security-Policy"))
        XCTAssertEqual(source.length, 10, "the size announced in the offer; Range is ignored")
        XCTAssertEqual(h.status(h.get(path, cookie: cookie)), "404 -", "consumed when the response starts")
        XCTAssertEqual(h.drain(source), Data("first file".utf8))
        XCTAssertEqual(h.auditEvents.filter { $0 == "transfer_download" }.count, 1)

        guard case .download(let headers2, let source2) = h.get("/transfer/get/" + tokens[1], cookie: cookie) else { return XCTFail("no download") }
        XCTAssertEqual(headers2.first { $0.name == "Content-Disposition" }?.value,
                       "attachment; filename=\"______.pdf\"; filename*=UTF-8''%E6%8A%A5%E5%91%8A.pdf")
        XCTAssertEqual(h.drain(source2)?.count, 70_000)
        XCTAssertEqual(h.coordinator?.offers.tokenCount, 0)

        // Expiry.
        tokens = offer()
        h.clock.advance(by: WireLimits.clipTokenLifetime)
        XCTAssertEqual(h.status(h.get("/transfer/get/" + tokens[0], cookie: cookie)), "404 -")
        // A new offer.
        tokens = offer()
        h.copy(from: client) { h.board.setText("newer") }
        XCTAssertEqual(transport.messages("clip").last?["s"] as? String, "newer")
        XCTAssertEqual(h.status(h.get("/transfer/get/" + tokens[0], cookie: cookie)), "404 -")
        // Control change.
        tokens = offer()
        let (second2, _) = h.connect(cookie)
        h.received(#"{"t":"ctl","a":"take"}"#, from: second2)
        XCTAssertEqual(h.status(h.get("/transfer/get/" + tokens[0], cookie: cookie)), "404 -")
        h.clock.advance(by: 60)
        h.received(#"{"t":"ctl","a":"take"}"#, from: client)
        // Connection close.
        let held = HeldFile.openCount
        tokens = offer()
        XCTAssertEqual(tokens.count, 2)
        XCTAssertEqual(HeldFile.openCount, held + 2)
        h.queue.sync { h.hub.detached(client, code: 1001) }
        XCTAssertEqual(h.status(h.get("/transfer/get/" + tokens[0], cookie: cookie)), "404 -")
        XCTAssertEqual(HeldFile.openCount, held, "every descriptor of a dead offer is closed")
    }

    func testSessionEndKillsTheOfferAndARunningDownload() {
        let h = make()
        let cookie = h.login()
        let (client, transport) = h.connect(cookie)
        let id = h.upload(cookie)
        let file = TransferFixtures.file(h.home + "/Documents/big.bin", Data(count: 200_000))
        h.copy(from: client) { h.board.setFiles([file, file]) }
        let tokens = h.tokens(transport)
        XCTAssertEqual(tokens.count, 2)
        guard case .download(_, let source) = h.get("/transfer/get/" + tokens[0], cookie: cookie) else { return XCTFail("no download") }
        XCTAssertEqual(h.response(Fixtures.post("/logout", body: "", headers: ["Cookie: \(cookie)"])).status, 303)
        XCTAssertNil(h.drain(source), "the next read fails and the connection closes")
        XCTAssertEqual(h.status(h.get("/transfer/get/" + tokens[1], cookie: cookie)), "401 no_session")
        XCTAssertEqual(h.coordinator?.offers.tokenCount, 0)
        XCTAssertTrue(h.uploadDirectories.isEmpty, "an upload that was never pasted goes with its session")
        _ = id
        XCTAssertTrue(h.leak.lines.contains { $0.contains("transfer download") && $0.contains("false") })
    }

    func testALockedMacKillsTheOfferAndDisarmsTheWatcher() {
        let h = make()
        let cookie = h.login()
        let (client, transport) = h.connect(cookie)
        let file = TransferFixtures.file(h.home + "/Documents/a.bin", Data(count: 10))
        h.copy(from: client) { h.board.setFiles([file]) }
        let tokens = h.tokens(transport)
        XCTAssertEqual(tokens.count, 1)
        // Fresh input arms the watcher again, then the Mac locks.
        h.received(#"{"t":"k","vk":0,"down":true,"ch":"a"}"#, from: client)
        XCTAssertTrue(h.coordinator?.watcher?.isArmed ?? false)
        h.source.currentStatus.session = .locked
        h.hub.frameSourceStatusDidChange(h.source)
        h.queue.sync {}
        XCTAssertFalse(h.coordinator?.watcher?.isArmed ?? true)
        XCTAssertEqual(h.coordinator?.offers.tokenCount, 0)
        h.source.currentStatus.session = .ok
        h.hub.frameSourceStatusDidChange(h.source)
        h.queue.sync {}
        XCTAssertEqual(h.status(h.get("/transfer/get/" + tokens[0], cookie: cookie)), "404 -", "the token died with the lock")
    }

    func testAnImageOfferAndTheDownloadLimit() throws {
        let h = make()
        let cookie = h.login()
        let (client, transport) = h.connect(cookie)
        h.copy(from: client) { h.board.set([[PasteboardEntry(PasteboardTypes.png, TransferFixtures.png)]]) }
        let clip = try XCTUnwrap(transport.messages("clip").last)
        XCTAssertEqual(clip["kind"] as? String, "image")
        XCTAssertEqual(clip["size"] as? Int, TransferFixtures.png.count)
        let token = try XCTUnwrap(h.tokens(transport).first)
        guard case .download(let headers, let source) = h.get("/transfer/get/" + token, cookie: cookie) else { return XCTFail("no download") }
        XCTAssertEqual(headers.first { $0.name == "Content-Type" }?.value, "image/png")
        XCTAssertEqual(headers.first { $0.name == "Content-Disposition" }?.value, "attachment; filename=\"image.png\"; filename*=UTF-8''image.png")
        XCTAssertEqual(h.drain(source), TransferFixtures.png)

        // Two downloads run; the third request is told to come back and keeps its token.
        let files = (0..<3).map { TransferFixtures.file(h.home + "/Documents/f\($0).bin", Data(count: 10)) }
        h.copy(from: client) { h.board.setFiles(files) }
        let tokens = h.tokens(transport)
        var running: [DownloadSource] = []
        for token in tokens.prefix(2) {
            guard case .download(_, let source) = h.get("/transfer/get/" + token, cookie: cookie) else { return XCTFail("no download") }
            running.append(source)
        }
        guard case .response(let busy) = h.get("/transfer/get/" + tokens[2], cookie: cookie) else { return XCTFail("a third download") }
        XCTAssertEqual(TransferHarness.error(busy), "429 busy")
        XCTAssertEqual(busy.value(of: "Retry-After"), "2")
        XCTAssertNotNil(h.drain(running[0]))
        guard case .download(_, let third) = h.get("/transfer/get/" + tokens[2], cookie: cookie) else { return XCTFail("room again") }
        XCTAssertNotNil(h.drain(running[1]))
        XCTAssertNotNil(h.drain(third))
    }
}

/// `paste` and `clip` through the Hub (docs/transfer.md T4.2, T4.3, T6).
final class TransferHubTests: XCTestCase {
    private var harnesses: [TransferHarness] = []

    private func make(_ arguments: [String] = ["--allow-upload", "--allow-clipboard-out"], transfer: Bool = true) -> TransferHarness {
        let h = TransferHarness(self, arguments, transfer: transfer)
        harnesses.append(h)
        return h
    }

    override func tearDown() {
        for h in harnesses {
            h.settle()
            h.leak.verify()
        }
        harnesses = []
        super.tearDown()
    }

    private let original = [[PasteboardEntry(PasteboardTypes.utf8Text, Data("the owner's clipboard".utf8))]]

    /// Sends a `paste` and returns its one answer as "ok" or the reason.
    private func paste(_ h: TransferHarness, _ ids: [String], from client: ClientSession, _ transport: FakeTransport, n: Int = 1,
                       file: StaticString = #filePath, line: UInt = #line) -> String {
        let before = transport.messages("paste").count
        let list = ids.map { "\"\($0)\"" }.joined(separator: ",")
        h.received(#"{"t":"paste","n":\#(n),"ids":[\#(list)]}"#, from: client)
        h.waitFor("the paste answer", file: file, line: line) { transport.messages("paste").count > before }
        var messages: [[String: Any]] = []
        h.queue.sync { messages = transport.messages("paste") }
        XCTAssertEqual(messages.count, before + 1, "exactly one answer", file: file, line: line)
        guard let answer = messages.last else { return "none" }
        XCTAssertEqual(answer["n"] as? Int, n, file: file, line: line)
        if answer["ok"] as? Bool == true {
            XCTAssertNil(answer["why"], file: file, line: line)
            return "ok"
        }
        return answer["why"] as? String ?? "?"
    }

    func testHelloAnnouncesTheCapabilities() {
        func caps(_ arguments: [String], transfer: Bool = true) -> (clipOut: Bool?, upload: Bool?, max: Int?) {
            let h = make(arguments, transfer: transfer)
            let (_, transport) = h.connect(h.login())
            let hello = transport.messages("hello").first
            let caps = hello?["caps"] as? [String: Any]
            return (caps?["clipOut"] as? Bool, caps?["upload"] as? Bool, (hello?["limits"] as? [String: Any])?["maxTransfer"] as? Int)
        }
        XCTAssertTrue(caps([]) == (false, false, 104_857_600))
        XCTAssertTrue(caps(["--allow-upload"]) == (false, true, 104_857_600))
        XCTAssertTrue(caps(["--allow-clipboard-out", "--transfer-max-mb", "5"]) == (true, false, 5_242_880))
        XCTAssertTrue(caps(["--allow-upload", "--allow-clipboard-out", "--view-only"]) == (false, false, 104_857_600))
        // The transfer directory was refused at start: both are off whatever the flags say.
        XCTAssertTrue(caps(["--allow-upload", "--allow-clipboard-out"], transfer: false) == (false, false, 104_857_600))
    }

    func testAPasteIsRecordedAnsweredAndThePasteboardComesBack() {
        let h = make()
        _ = h.board.write(original, currentHostOnly: false)
        let cookie = h.login()
        let (client, transport) = h.connect(cookie)
        let first = h.upload(cookie, name: "one.txt"), second = h.upload(cookie, name: "\u{62A5}\u{544A} 2.bin")

        XCTAssertEqual(paste(h, [first, second], from: client, transport, n: 7), "ok")
        XCTAssertEqual(h.sink.entries.last?.serialized(), #"{"kind":"paste","ids":2}"#)
        let items = h.board.current
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0].first?.type, PasteboardTypes.fileURL)
        XCTAssertEqual(items[0].first.flatMap { String(data: $0.data, encoding: .utf8) },
                       URL(fileURLWithPath: h.store.directory(of: first) + "/one.txt").absoluteString)
        XCTAssertEqual(Set(items[0].dropFirst().map(\.type)), [PasteboardTypes.transient, PasteboardTypes.autoGenerated, PasteboardTypes.own])
        XCTAssertEqual(items[1].map(\.type), [PasteboardTypes.fileURL])
        XCTAssertEqual(h.store.snapshot.filter { $0.pastedAt != nil }.count, 2)
        XCTAssertEqual(h.auditEvents.filter { $0 == "transfer_paste" }.count, 1)
        XCTAssertTrue(h.coordinator?.swap?.pendingRestore ?? false)

        // The restore runs two seconds later, on the server's tick.
        h.clock.advance(by: WireLimits.pasteRestoreDelay - 0.1)
        h.tick()
        XCTAssertEqual(h.board.current.count, 2)
        h.clock.advance(by: 0.1)
        h.tick()
        XCTAssertEqual(h.board.current.first?.first, original[0][0])
        XCTAssertEqual(h.board.current.first?.last?.type, PasteboardTypes.restored)
        XCTAssertTrue(h.leak.lines.contains { $0.contains("transfer restore") && $0.contains("restored") })

        // An id can be pasted again; a pasted upload outlives its session.
        XCTAssertEqual(paste(h, [first], from: client, transport, n: 8), "ok")
        h.queue.sync { h.hub.endSessions([client.session.id], why: .logout) }
        XCTAssertEqual(Set(h.uploadDirectories), [first, second])
    }

    func testAnImageIsPastedAsAnImageAndAmongFilesAsAFile() {
        let h = make()
        let cookie = h.login()
        let (client, transport) = h.connect(cookie)
        let image = h.upload(cookie, body: TransferFixtures.png, kind: "image")
        let file = h.upload(cookie)
        XCTAssertEqual(paste(h, [image], from: client, transport), "ok")
        XCTAssertEqual(h.board.current.count, 1)
        XCTAssertEqual(h.board.current[0].first, PasteboardEntry(PasteboardTypes.png, TransferFixtures.png))
        XCTAssertEqual(h.board.current[0].dropFirst().first?.type, PasteboardTypes.tiff)
        h.clock.advance(by: 1)
        XCTAssertEqual(paste(h, [image, file], from: client, transport), "ok")
        XCTAssertEqual(h.board.current.map { $0.first?.type }, [PasteboardTypes.fileURL, PasteboardTypes.fileURL])
        XCTAssertTrue(h.leak.lines.contains { $0.contains("transfer paste") && $0.contains("image") })
    }

    func testRefusals() {
        let h = make()
        _ = h.board.write(original, currentHostOnly: false)
        let count = h.board.changeCount
        let cookie = h.login()
        let otherCookie = h.login()
        let (client, transport) = h.connect(cookie)
        let (viewer, viewerTransport) = h.connect(otherCookie)
        let mine = h.upload(cookie)

        // A viewer.
        XCTAssertEqual(paste(h, [mine], from: viewer, viewerTransport), "not_controller")
        // Ids that are unknown, or another session's.
        XCTAssertEqual(paste(h, [TransferName.newUploadId()], from: client, transport), "bad_upload")
        h.clock.advance(by: 1)
        XCTAssertEqual(paste(h, [mine, TransferName.newUploadId()], from: client, transport), "bad_upload")
        h.received(#"{"t":"ctl","a":"take"}"#, from: viewer)
        h.clock.advance(by: 1)
        XCTAssertEqual(paste(h, [mine], from: viewer, viewerTransport), "bad_upload", "another session's upload")
        h.received(#"{"t":"ctl","a":"take"}"#, from: client)
        // An upload still arriving.
        guard case .stream(let sink) = h.begin(.init(cookie: cookie, length: 10)) else { return XCTFail("not accepted") }
        let receiving = (sink as? UploadReceiver)?.id ?? ""
        h.clock.advance(by: 1)
        XCTAssertEqual(paste(h, [receiving], from: client, transport), "bad_upload")
        XCTAssertNil(h.abort(sink, .disconnected))
        // A picture that cannot be decoded.
        var broken = Data(TransferName.pngSignature)
        broken.append(Data("garbage".utf8))
        let bad = h.upload(cookie, body: broken, kind: "image")
        h.clock.advance(by: 1)
        XCTAssertEqual(paste(h, [bad], from: client, transport), "bad_image")
        // The pasteboard is busy.
        XCTAssertTrue(h.coordinator?.gate.tryLock() ?? false)
        h.coordinator?.swap?.takeDeadline = 0.05
        h.clock.advance(by: 1)
        XCTAssertEqual(paste(h, [mine], from: client, transport), "paste_busy")
        h.coordinator?.gate.unlock()
        // The host session and the target.
        h.source.currentStatus.session = .locked
        h.clock.advance(by: 1)
        XCTAssertEqual(paste(h, [mine], from: client, transport), "locked")
        h.source.currentStatus.session = .ok
        h.source.currentStatus.target = .hidden
        h.clock.advance(by: 1)
        XCTAssertEqual(paste(h, [mine], from: client, transport), "outside_target")
        h.source.currentStatus.target = .visible

        XCTAssertEqual(h.board.changeCount, count, "no refusal touched the pasteboard")
        XCTAssertFalse(h.sink.entries.contains { $0.serialized().contains("paste") })
        XCTAssertEqual(h.auditEvents.filter { $0 == "transfer_paste" }.count, 0)
        // Malformed messages are bad messages, not paste answers.
        let answers = transport.messages("paste").count
        h.received(#"{"t":"paste","n":1,"ids":[]}"#, from: client)
        XCTAssertEqual(transport.messages("err").last?["code"] as? String, "bad_msg")
        XCTAssertEqual(transport.messages("paste").count, answers)
    }

    func testRateViewOnlyAndHiddenPresence() {
        var h = make()
        var cookie = h.login()
        var (client, transport) = h.connect(cookie)
        var id = h.upload(cookie)
        XCTAssertEqual(paste(h, [id], from: client, transport, n: 1), "ok")
        XCTAssertEqual(paste(h, [id], from: client, transport, n: 2), "rate")
        h.clock.advance(by: WireLimits.pasteMinInterval)
        XCTAssertEqual(paste(h, [id], from: client, transport, n: 3), "ok")

        // No --allow-upload: answered, never executed.
        for arguments in [["--allow-clipboard-out"], ["--allow-upload", "--view-only"], []] {
            h = make(arguments)
            (client, transport) = h.connect(h.login())
            XCTAssertEqual(paste(h, [TransferName.newUploadId()], from: client, transport), "view_only")
        }

        h = make(["--allow-upload", "--hide-presence"])
        cookie = h.login()
        (client, transport) = h.connect(cookie)
        id = h.upload(cookie)
        h.source.currentStatus.session = .locked
        XCTAssertEqual(paste(h, [id], from: client, transport), "busy", "a locked Mac is not revealed")
    }

    func testThePasteboardComesBackWhenControlMovesAndAtShutdown() {
        let h = make()
        _ = h.board.write(original, currentHostOnly: false)
        let cookie = h.login()
        let (client, transport) = h.connect(cookie)
        let (other, _) = h.connect(h.login())
        let id = h.upload(cookie)

        XCTAssertEqual(paste(h, [id], from: client, transport), "ok")
        XCTAssertEqual(h.board.current.first?.first?.type, PasteboardTypes.fileURL)
        h.received(#"{"t":"ctl","a":"take"}"#, from: other)
        h.waitFor("the restore on a control change") { h.board.current.first?.first == self.original[0][0] }

        h.received(#"{"t":"ctl","a":"take"}"#, from: client)
        h.clock.advance(by: 1)
        XCTAssertEqual(paste(h, [id], from: client, transport), "ok")
        XCTAssertEqual(h.board.current.first?.first?.type, PasteboardTypes.fileURL)
        h.queue.sync { h.hub.shutdown() }
        XCTAssertEqual(h.board.current.first?.first, original[0][0], "restored before the server exits")
        XCTAssertFalse(h.coordinator?.swap?.pendingRestore ?? true)
    }

    func testAClipGoesOnlyToTheController() {
        let h = make()
        let cookie = h.login()
        let (controller, controllerTransport) = h.connect(cookie)
        let (tab, tabTransport) = h.connect(cookie)
        let (viewer, viewerTransport) = h.connect(h.login())

        h.copy(from: controller) { h.board.setText("copied <text> & more") }
        XCTAssertEqual(controllerTransport.messages("clip").count, 1)
        XCTAssertEqual(controllerTransport.messages("clip").first?["s"] as? String, "copied <text> & more")
        XCTAssertEqual(controllerTransport.messages("clip").first?["kind"] as? String, "text")
        XCTAssertTrue(controllerTransport.texts.contains { $0.contains(#"\u003ctext\u003e \u0026"#) })
        XCTAssertTrue(tabTransport.messages("clip").isEmpty, "not even another tab of the same session")
        XCTAssertTrue(viewerTransport.messages("clip").isEmpty)
        XCTAssertEqual(h.auditEvents.filter { $0 == "clip_offer" }.count, 1)
        h.leak.forbid("copied")

        // Input of a viewer is refused and arms nothing.
        h.clock.advance(by: WireLimits.clipWindow + 1)
        h.poll()
        XCTAssertFalse(h.coordinator?.watcher?.isArmed ?? true)
        h.received(#"{"t":"k","vk":0,"down":true,"ch":"a"}"#, from: viewer)
        h.received(#"{"t":"k","vk":0,"down":true,"ch":"a"}"#, from: tab)
        XCTAssertFalse(h.coordinator?.watcher?.isArmed ?? true)
        // Moves, wheel and releases do not arm either.
        h.received(#"{"t":"m","g":1,"x":0.5,"y":0.5,"b":0}"#, from: controller)
        h.received(#"{"t":"w","g":1,"x":0.5,"y":0.5,"dx":0,"dy":-120}"#, from: controller)
        h.received(#"{"t":"k","vk":0,"down":false,"ch":"a"}"#, from: controller)
        h.received(#"{"t":"b","g":1,"x":0.5,"y":0.5,"btn":0,"down":false}"#, from: controller)
        XCTAssertFalse(h.coordinator?.watcher?.isArmed ?? true)
        h.board.setText("typed at the Mac")
        h.poll()
        XCTAssertEqual(controllerTransport.messages("clip").count, 1)
        // A button-down and text do.
        h.received(#"{"t":"b","g":1,"x":0.5,"y":0.5,"btn":0,"down":true}"#, from: controller)
        XCTAssertTrue(h.coordinator?.watcher?.isArmed ?? false)
        h.coordinator?.watcher?.disarm()
        h.received(#"{"t":"text","s":"x"}"#, from: controller)
        XCTAssertTrue(h.coordinator?.watcher?.isArmed ?? false)

        // A note names the reason to the controller only.
        h.copy(from: controller) { h.board.setText("secret", extra: [PasteboardEntry(PasteboardTypes.concealed)]) }
        h.leak.forbid("secret")
        let note = controllerTransport.messages("note").last
        XCTAssertEqual(note?["kind"] as? String, "clip")
        XCTAssertEqual(note?["why"] as? String, "clip_concealed")
        XCTAssertTrue(viewerTransport.messages("note").filter { $0["kind"] as? String == "clip" }.isEmpty)
        XCTAssertTrue(tabTransport.messages("note").filter { $0["kind"] as? String == "clip" }.isEmpty)
        XCTAssertEqual(controllerTransport.messages("clip").count, 1)

        // Control moves between the copy and the judgement: nothing is offered to anybody.
        h.clock.advance(by: 2)
        h.received(#"{"t":"k","vk":0,"down":true,"ch":"a"}"#, from: controller)
        h.board.setText("for the old controller")
        h.received(#"{"t":"ctl","a":"take"}"#, from: viewer)
        h.poll()
        XCTAssertEqual(controllerTransport.messages("clip").count, 1)
        XCTAssertTrue(viewerTransport.messages("clip").isEmpty)
    }

    func testKeyholesOwnPasteIsNotOfferedBack() {
        let h = make()
        _ = h.board.write(original, currentHostOnly: false)
        let cookie = h.login()
        let (client, transport) = h.connect(cookie)
        let id = h.upload(cookie)
        h.received(#"{"t":"b","g":1,"x":0.5,"y":0.5,"btn":0,"down":true}"#, from: client)
        XCTAssertEqual(paste(h, [id], from: client, transport), "ok")
        h.poll()
        h.clock.advance(by: WireLimits.pasteRestoreDelay)
        h.tick()
        h.poll()
        h.poll()
        XCTAssertTrue(transport.messages("clip").isEmpty, "neither the upload nor the restored content")
        XCTAssertTrue(transport.messages("note").filter { $0["kind"] as? String == "clip" }.isEmpty)
        XCTAssertEqual(h.board.dataReads, 1, "only the save read the pasteboard")
    }

    func testTheHourlyPruneRunsOnTheTick() {
        let h = make()
        let cookie = h.login()
        _ = h.connect(cookie)
        let id = h.upload(cookie)
        TransferFixtures.file(h.store.root + "/stray")
        h.clock.advance(by: WireLimits.transferPruneInterval)
        h.tick()
        XCTAssertEqual(h.uploadDirectories, [id])
        // The session lives on through activity; the upload does not live past 24 h.
        for _ in 0..<25 {
            h.clock.advance(by: 3600)
            h.queue.sync { h.auth.sessions.userActivity(id: SessionID(token: ""), now: h.clock.monotonic()) }
            h.queue.sync { h.coordinator?.tick(now: h.clock.monotonic()) }
        }
        XCTAssertTrue(h.uploadDirectories.isEmpty)
        XCTAssertTrue(h.leak.lines.contains { $0.contains("transfer prune") })
    }
}
