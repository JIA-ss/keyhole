import XCTest
import KeyholeCore
@testable import KeyholeHost

/// A blocking TCP client for 127.0.0.1, enough for these tests.
final class LoopbackClient {
    let fd: Int32

    init?(port: UInt16) {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard result == 0 else {
            close(fd)
            return nil
        }
    }

    deinit { close(fd) }

    func send(_ data: Data) {
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = Darwin.send(fd, raw.baseAddress! + offset, raw.count - offset, 0)
                if n <= 0 { return }
                offset += n
            }
        }
    }

    func send(_ text: String) { send(Data(text.utf8)) }

    private var buffer = Data()

    /// Reads more bytes; `false` at end of stream or on timeout.
    private func fill() -> Bool {
        var chunk = [UInt8](repeating: 0, count: 65536)
        let n = recv(fd, &chunk, chunk.count, 0)
        guard n > 0 else { return false }
        buffer.append(contentsOf: chunk[0..<n])
        return true
    }

    private func take(_ count: Int) -> Data? {
        while buffer.count < count { if !fill() { return nil } }
        let out = buffer.prefix(count)
        buffer = Data(buffer.dropFirst(count))
        return Data(out)
    }

    /// One HTTP response: status, lower-cased headers, body (by `Content-Length`).
    func readResponse(toHead: Bool = false) -> (status: Int, headers: [String: String], body: Data)? {
        let separator = Data("\r\n\r\n".utf8)
        while buffer.range(of: separator) == nil { if !fill() { return nil } }
        let end = buffer.range(of: separator)!
        let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
        buffer = Data(buffer[end.upperBound...])
        let lines = head.components(separatedBy: "\r\n")
        let status = Int(lines[0].split(separator: " ").dropFirst().first ?? "") ?? 0
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = headers[name].map { $0 + "\n" + value } ?? value
        }
        let length = toHead ? 0 : Int(headers["content-length"] ?? "0") ?? 0
        guard let body = take(length) else { return nil }
        return (status, headers, body)
    }

    /// `true` when the server closed the connection (end of stream, not a timeout).
    func isClosedByPeer() -> Bool {
        var byte: UInt8 = 0
        return recv(fd, &byte, 1, 0) == 0
    }

    // MARK: WebSocket (client side: masked frames)

    func sendFrame(opcode: UInt8, payload: Data) {
        var frame = Data([0x80 | opcode])
        let mask: [UInt8] = [0x11, 0x22, 0x33, 0x44]
        if payload.count < 126 {
            frame.append(0x80 | UInt8(payload.count))
        } else {
            frame.append(0x80 | 126)
            frame.append(UInt8(payload.count >> 8))
            frame.append(UInt8(payload.count & 0xFF))
        }
        frame.append(contentsOf: mask)
        frame.append(contentsOf: payload.enumerated().map { $1 ^ mask[$0 % 4] })
        send(frame)
    }

    func sendText(_ text: String) { sendFrame(opcode: 1, payload: Data(text.utf8)) }

    /// The next frame from the server (unfragmented, as this server sends them).
    func readFrame() -> (opcode: UInt8, payload: Data)? {
        guard let head = take(2) else { return nil }
        let bytes = [UInt8](head)
        var length = Int(bytes[1] & 0x7F)
        if length == 126 {
            guard let more = take(2) else { return nil }
            length = Int(more[more.startIndex]) << 8 | Int(more[more.startIndex + 1])
        } else if length == 127 {
            guard let more = take(8) else { return nil }
            length = more.reduce(0) { $0 << 8 | Int($1) }
        }
        guard let payload = take(length) else { return nil }
        return (bytes[0] & 0x0F, payload)
    }

    /// Reads frames until one satisfies `match`; pings are answered on the way.
    func nextFrame(limit: Int = 50, _ match: (UInt8, Data) -> Bool) -> (opcode: UInt8, payload: Data)? {
        for _ in 0..<limit {
            guard let frame = readFrame() else { return nil }
            if frame.opcode == 9 { sendFrame(opcode: 10, payload: frame.payload) }
            if match(frame.opcode, frame.payload) { return frame }
        }
        return nil
    }

    func nextJSON(_ type: String) -> [String: Any]? {
        var found: [String: Any]?
        _ = nextFrame { opcode, payload in
            guard opcode == 1, let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
                  object["t"] as? String == type else { return false }
            found = object
            return true
        }
        return found
    }
}

/// The real listener on 127.0.0.1 with a random port: HTTP, keep-alive, parser errors, the WebSocket
/// upgrade and test-pattern frames, end to end inside one process.
final class LiveServerTests: XCTestCase {
    static func freePort() -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        return UInt16(bigEndian: address.sin_port)
    }

    final class Stack {
        let port: UInt16
        let queue = DispatchQueue(label: "dev.keyhole.test.live")
        let clock = OffsetClock()
        let server: HTTPWSServer
        let router: AppRouter
        let hub: Hub
        let auth: AuthState
        let source: TestPatternSource

        init(_ arguments: [String] = []) {
            port = LiveServerTests.freePort()
            let config = Fixtures.config(["--port", String(port)] + arguments)
            auth = AuthState(auth: Fixtures.auth(), sessions: config.sessionStore(),
                             deviceKey: [UInt8](repeating: 3, count: DeviceCookie.keyBytes))
            source = TestPatternSource(clock: clock, fps: 30)
            hub = Hub(config: config, queue: queue, clock: clock, auth: auth, source: source,
                      sink: RecordingInputSink(allowTakeover: false), log: .disabled, audit: AuditLog(sink: MemorySink()),
                      target: ServerMessage.Target(name: "Test pattern", bundle: "dev.keyhole.test-pattern"))
            router = AppRouter(config: config, policy: config.hostPolicy(), assets: WebAssets(), auth: auth, hub: hub,
                               queue: queue, clock: clock, log: .disabled, audit: AuditLog(sink: MemorySink()))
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

        /// Logs in over the wire and returns the session cookie pair.
        func login() -> String? {
            guard let client = LoopbackClient(port: port) else { return nil }
            let body = "password=correct+horse+battery"
            client.send("POST /login HTTP/1.1\r\nHost: \(host)\r\nOrigin: http://\(host)\r\n"
                + "Content-Type: application/x-www-form-urlencoded\r\nContent-Length: \(body.count)\r\n\r\n\(body)")
            guard let response = client.readResponse(), response.status == 303 else { return nil }
            return response.headers["set-cookie"]?.components(separatedBy: "\n")
                .first { $0.hasPrefix("kh=") }.map { String($0.split(separator: ";")[0]) }
        }

        func openWebSocket(cookie: String) -> LoopbackClient? {
            guard let client = LoopbackClient(port: port) else { return nil }
            client.send("GET /ws HTTP/1.1\r\nHost: \(host)\r\nOrigin: http://\(host)\r\nCookie: \(cookie)\r\n"
                + "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\n"
                + "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n")
            guard let response = client.readResponse(), response.status == 101,
                  response.headers["sec-websocket-accept"] == "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=" else { return nil }
            return client
        }
    }

    /// A started stack. Another process can take the probed port before the listener binds it, so a
    /// busy port is retried with a new one.
    private func started(_ arguments: [String] = []) throws -> Stack {
        var lastError: HTTPWSServer.StartError = .timeout
        for _ in 0..<5 {
            let stack = Stack(arguments)
            switch stack.server.start() {
            case .success:
                addTeardownBlock { stack.stop() }
                return stack
            case .failure(let error):
                lastError = error
                guard error == .addressInUse else { throw error }
            }
        }
        throw lastError
    }

    func testRequestsAreAnsweredAndTheConnectionIsKeptAlive() throws {
        let stack = try started()
        let client = try XCTUnwrap(LoopbackClient(port: stack.port))
        for _ in 0..<3 {
            client.send("GET /healthz HTTP/1.1\r\nHost: \(stack.host)\r\n\r\n")
            let response = try XCTUnwrap(client.readResponse())
            XCTAssertEqual(response.status, 200)
            XCTAssertEqual(String(decoding: response.body, as: UTF8.self), "ok")
            XCTAssertEqual(response.headers["cache-control"], "no-store")
            XCTAssertNil(response.headers["connection"])
        }
        // HEAD: the length of the body, without the body.
        client.send("HEAD /login HTTP/1.1\r\nHost: \(stack.host)\r\n\r\nGET /healthz HTTP/1.1\r\nHost: \(stack.host)\r\n\r\n")
        let head = try XCTUnwrap(client.readResponse(toHead: true))
        XCTAssertEqual(head.status, 200)
        XCTAssertGreaterThan(Int(head.headers["content-length"] ?? "0") ?? 0, 100)
        // No body followed the HEAD answer: the next bytes are the next response.
        XCTAssertEqual(String(decoding: try XCTUnwrap(client.readResponse()).body, as: UTF8.self), "ok")
    }

    func testPipelinedRequestsAreAnsweredInOrder() throws {
        let stack = try started()
        let client = try XCTUnwrap(LoopbackClient(port: stack.port))
        client.send("GET /healthz HTTP/1.1\r\nHost: \(stack.host)\r\n\r\nGET /nothing HTTP/1.1\r\nHost: \(stack.host)\r\n\r\n")
        XCTAssertEqual(client.readResponse()?.status, 200)
        let second = try XCTUnwrap(client.readResponse())
        XCTAssertEqual(second.status, 404)
        XCTAssertEqual(second.headers["connection"], "close")
        XCTAssertTrue(client.isClosedByPeer())
    }

    func testAForeignHostIs421AndTheConnectionIsClosed() throws {
        let stack = try started()
        let client = try XCTUnwrap(LoopbackClient(port: stack.port))
        client.send("GET /login HTTP/1.1\r\nHost: evil.example.com\r\n\r\n")
        let response = try XCTUnwrap(client.readResponse())
        XCTAssertEqual(response.status, 421)
        XCTAssertEqual(response.headers["connection"], "close")
        XCTAssertTrue(client.isClosedByPeer())
    }

    func testRequestsTheParserRefusesGetAnErrorWithSecurityHeaders() throws {
        let stack = try started()
        let shapes: [(String, Int)] = [
            ("GET /healthz HTTP/1.1\r\nHost: \(stack.host)\r\nHost: \(stack.host)\r\n\r\n", 400),
            ("POST /login HTTP/1.1\r\nHost: \(stack.host)\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\nhello", 400),
            ("POST /login HTTP/1.1\r\nHost: \(stack.host)\r\nContent-Length: 5\r\nContent-Length: 6\r\n\r\nhello", 400),
            ("GET /healthz HTTP/1.1\r\nHost: \(stack.host)\r\n folded: x\r\n\r\n", 400),
            ("DELETE /healthz HTTP/1.1\r\nHost: \(stack.host)\r\n\r\n", 405),
            ("POST /login HTTP/1.1\r\nHost: \(stack.host)\r\nContent-Length: 999999\r\n\r\n", 413),
        ]
        for (text, status) in shapes {
            let client = try XCTUnwrap(LoopbackClient(port: stack.port))
            client.send(text)
            let response = try XCTUnwrap(client.readResponse(), text)
            XCTAssertEqual(response.status, status, text)
            XCTAssertEqual(response.headers["connection"], "close", text)
            XCTAssertEqual(response.headers["cache-control"], "no-store", text)
            XCTAssertEqual(response.headers["x-content-type-options"], "nosniff", text)
            XCTAssertTrue(client.isClosedByPeer(), text)
        }
    }

    func testAHeadThatNeverCompletesIsAnsweredWith408() throws {
        let stack = try started()
        let client = try XCTUnwrap(LoopbackClient(port: stack.port))
        client.send("GET /healthz HTTP/1.1\r\nHost: \(stack.host)\r\n")
        Thread.sleep(forTimeInterval: 0.2)
        stack.clock.advance(by: WireLimits.headDeadline + 1)
        stack.queue.sync { stack.server.tick() }
        let response = try XCTUnwrap(client.readResponse())
        XCTAssertEqual(response.status, 408)
        XCTAssertTrue(client.isClosedByPeer())
    }

    func testAnIdleConnectionIsClosedAfterTheKeepAliveTime() throws {
        let stack = try started()
        let client = try XCTUnwrap(LoopbackClient(port: stack.port))
        client.send("GET /healthz HTTP/1.1\r\nHost: \(stack.host)\r\n\r\n")
        XCTAssertEqual(client.readResponse()?.status, 200)
        Thread.sleep(forTimeInterval: 0.2)
        stack.clock.advance(by: WireLimits.idleKeepAliveDirect + 1)
        stack.queue.sync { stack.server.tick() }
        XCTAssertTrue(client.isClosedByPeer())
        XCTAssertEqual(stack.queue.sync { stack.server.connectionCount }, 0)
    }

    func testABusyPortIsReportedAsAddressInUse() throws {
        let stack = try started()
        let second = HTTPWSServer(bind: PeerAddress("127.0.0.1"), port: stack.port, trustedProxies: [], maxWebSockets: 4,
                                  queue: DispatchQueue(label: "dev.keyhole.test.second"), clock: SystemClock(), log: .disabled)
        XCTAssertEqual(second.start().failureValue, .addressInUse)
        // The first one still serves.
        let client = try XCTUnwrap(LoopbackClient(port: stack.port))
        client.send("GET /healthz HTTP/1.1\r\nHost: \(stack.host)\r\n\r\n")
        XCTAssertEqual(client.readResponse()?.status, 200)
    }

    func testTheWebSocketCarriesTheProtocolAndTestPatternFrames() throws {
        let stack = try started()
        let cookie = try XCTUnwrap(stack.login())
        let ws = try XCTUnwrap(stack.openWebSocket(cookie: cookie))
        ws.sendText(#"{"t":"hello","v":1,"codec":"jpeg","role":"control","dpr":1,"vw":800,"vh":600}"#)

        let hello = try XCTUnwrap(ws.nextJSON("hello"))
        XCTAssertEqual(hello["role"] as? String, "control")
        XCTAssertEqual((hello["target"] as? [String: Any])?["name"] as? String, "Test pattern")
        let config = try XCTUnwrap(ws.nextJSON("config"))
        XCTAssertEqual(config["codec"] as? String, "jpeg")
        XCTAssertEqual(config["w"] as? Int, 640)
        XCTAssertNotNil(ws.nextJSON("geom"))

        let frame = try XCTUnwrap(ws.nextFrame { opcode, _ in opcode == 2 })
        let bytes = [UInt8](frame.payload)
        XCTAssertEqual(bytes[0], 2)
        XCTAssertEqual(bytes[4], 1, "seq 1")
        XCTAssertEqual(Array(bytes[20..<22]), [0xFF, 0xD8])
        XCTAssertEqual(Array(bytes.suffix(2)), [0xFF, 0xD9])
        let decoded = try TestPatternTests.pixels(Data(bytes[20...]))
        XCTAssertEqual(decoded.width, 640)
        TestPatternTests.assertColor(decoded.at(160, 96), TestPatternSource.red, "top left")

        ws.sendText(#"{"t":"ping","c":77}"#)
        XCTAssertEqual(try XCTUnwrap(ws.nextJSON("pong"))["c"] as? Double, 77)

        // Close handshake: the server echoes the code and ends the connection.
        ws.sendFrame(opcode: 8, payload: Data([0x03, 0xE8]))
        let close = try XCTUnwrap(ws.nextFrame { opcode, _ in opcode == 8 })
        XCTAssertEqual([UInt8](close.payload.prefix(2)), [0x03, 0xE8])
        XCTAssertTrue(ws.isClosedByPeer())
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertEqual(stack.queue.sync { stack.hub.clientCount }, 0)
    }

    func testAnUnmaskedClientFrameIsAProtocolError() throws {
        let stack = try started()
        let ws = try XCTUnwrap(stack.openWebSocket(cookie: try XCTUnwrap(stack.login())))
        ws.send(Data([0x81, 0x02, 0x68, 0x69]))
        let close = try XCTUnwrap(ws.nextFrame { opcode, _ in opcode == 8 })
        XCTAssertEqual([UInt8](close.payload.prefix(2)), [0x03, 0xEA], "1002")
    }

    func testASilentWebSocketIsPingedAndThenClosed() throws {
        let stack = try started()
        let ws = try XCTUnwrap(stack.openWebSocket(cookie: try XCTUnwrap(stack.login())))
        ws.sendText(#"{"t":"hello","v":1,"codec":"jpeg","role":"view","dpr":1,"vw":800,"vh":600}"#)
        XCTAssertNotNil(ws.nextJSON("hello"))
        ws.sendText(#"{"t":"set","paused":true}"#)
        Thread.sleep(forTimeInterval: 0.2)

        stack.clock.advance(by: WireLimits.serverPingInterval + 1)
        stack.queue.sync { stack.server.tick() }
        XCTAssertNotNil(ws.readFramesUntil(opcode: 9), "server ping")

        stack.clock.advance(by: WireLimits.clientSilenceTimeout)
        stack.queue.sync { stack.server.tick() }
        let close = try XCTUnwrap(ws.readFramesUntil(opcode: 8))
        XCTAssertEqual([UInt8](close.prefix(2)), [0x03, 0xE9], "1001")
    }

    func testAWriteAfterALongQuietTimeIsNotAStall() throws {
        let stack = try started()
        let ws = try XCTUnwrap(stack.openWebSocket(cookie: try XCTUnwrap(stack.login())))
        ws.sendText(#"{"t":"hello","v":1,"codec":"jpeg","role":"view","dpr":1,"vw":800,"vh":600}"#)
        XCTAssertNotNil(ws.nextJSON("hello"))
        ws.sendText(#"{"t":"set","paused":true}"#)
        Thread.sleep(forTimeInterval: 0.2)
        // 40 s pass without a write; then bytes are queued and the deadlines are checked before the
        // write has had a chance to complete.
        stack.queue.sync {
            stack.clock.advance(by: 40)
            stack.server.webSocketPeers.first?.sendText("after the quiet time")
            stack.server.tick()
        }
        let frame = try XCTUnwrap(ws.nextFrame { opcode, payload in opcode == 1 && String(decoding: payload, as: UTF8.self) == "after the quiet time" })
        XCTAssertEqual(frame.opcode, 1)
        ws.sendText(#"{"t":"ping","c":5}"#)
        XCTAssertNotNil(ws.nextJSON("pong"), "the connection is still there")
    }

    func testAWriteThatMakesNoProgressFor30SecondsClosesTheConnection() throws {
        let stack = try started()
        let ws = try XCTUnwrap(stack.openWebSocket(cookie: try XCTUnwrap(stack.login())))
        ws.sendText(#"{"t":"hello","v":1,"codec":"jpeg","role":"view","dpr":1,"vw":800,"vh":600}"#)
        XCTAssertNotNil(ws.nextJSON("hello"))
        Thread.sleep(forTimeInterval: 0.2)
        // Bytes are queued and the clock jumps past the stall limit before their write completes.
        stack.queue.sync {
            stack.server.webSocketPeers.first?.sendText("never acknowledged in time")
            stack.clock.advance(by: WireLimits.writeStallDeadline + 1)
            stack.server.tick()
        }
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(stack.queue.sync { stack.server.webSocketPeers.count }, 0)
        XCTAssertEqual(stack.queue.sync { stack.hub.clientCount }, 0)
    }

    func testTheFifthWebSocketIsRefused() throws {
        let stack = try started()
        let cookie = try XCTUnwrap(stack.login())
        var open: [LoopbackClient] = []
        for _ in 0..<WireLimits.maxWSClients { open.append(try XCTUnwrap(stack.openWebSocket(cookie: cookie))) }
        XCTAssertNil(stack.openWebSocket(cookie: cookie))
        let status = try XCTUnwrap(LoopbackClient(port: stack.port))
        status.send("GET /api/status HTTP/1.1\r\nHost: \(stack.host)\r\nCookie: \(cookie)\r\n\r\n")
        XCTAssertEqual(status.readResponse()?.status, 503)
        // A slot comes back when a client leaves.
        open.removeLast().sendFrame(opcode: 8, payload: Data([0x03, 0xE8]))
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertNotNil(stack.openWebSocket(cookie: cookie))
    }
}

private extension LoopbackClient {
    /// Reads frames (without answering pings) until one has `opcode`; returns its payload.
    func readFramesUntil(opcode: UInt8) -> Data? {
        for _ in 0..<50 {
            guard let frame = readFrame() else { return nil }
            if frame.opcode == opcode { return frame.payload }
        }
        return nil
    }
}

private extension Result {
    var failureValue: Failure? {
        if case .failure(let failure) = self { return failure }
        return nil
    }
}
