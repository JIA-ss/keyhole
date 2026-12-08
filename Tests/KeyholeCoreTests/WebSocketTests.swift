import XCTest
@testable import KeyholeCore

final class WebSocketCodecTests: XCTestCase {
    private let key: [UInt8] = [0x37, 0xFA, 0x21, 0x3D]

    private func clientText(_ s: String, fin: Bool = true, opcode: WSOpcode = .text) -> Data {
        WSFrameEncoder.frame(opcode, Data(s.utf8), fin: fin, maskKey: key)
    }

    private func assertViolation(_ events: [WSEvent], _ code: UInt16, file: StaticString = #filePath, line: UInt = #line) {
        guard case .violation(let got, _)? = events.last else {
            return XCTFail("expected violation \(code), got \(events)", file: file, line: line)
        }
        XCTAssertEqual(got, code, file: file, line: line)
    }

    func testAcceptKeyMatchesRFC6455Example() {
        XCTAssertEqual(wsAcceptKey("dGhlIHNhbXBsZSBub25jZQ=="), "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
    }

    func testServerFramesAreUnmaskedAndUseTheShortestLength() {
        XCTAssertEqual([UInt8](WSFrameEncoder.text("Hello")), [0x81, 0x05, 0x48, 0x65, 0x6C, 0x6C, 0x6F])
        let f125 = WSFrameEncoder.binary(Data(count: 125))
        XCTAssertEqual([UInt8](f125.prefix(2)), [0x82, 125])
        XCTAssertEqual(f125.count, 127)
        let f126 = WSFrameEncoder.binary(Data(count: 126))
        XCTAssertEqual([UInt8](f126.prefix(4)), [0x82, 126, 0x00, 0x7E])
        let f65535 = WSFrameEncoder.binary(Data(count: 65535))
        XCTAssertEqual([UInt8](f65535.prefix(4)), [0x82, 126, 0xFF, 0xFF])
        let f65536 = WSFrameEncoder.binary(Data(count: 65536))
        XCTAssertEqual([UInt8](f65536.prefix(10)), [0x82, 127, 0, 0, 0, 0, 0, 1, 0, 0])
        XCTAssertEqual(f65536.count, 65546)
    }

    func testMaskedExampleFromRFC6455() {
        // Section 5.7: a single-frame masked text message "Hello".
        let frame = WSFrameEncoder.frame(.text, Data("Hello".utf8), maskKey: key)
        XCTAssertEqual([UInt8](frame), [0x81, 0x85, 0x37, 0xFA, 0x21, 0x3D, 0x7F, 0x9F, 0x4D, 0x51, 0x58])
        var decoder = WSFrameDecoder()
        XCTAssertEqual(decoder.feed(frame), [.text("Hello")])
    }

    func testControlFrameBuilders() {
        XCTAssertEqual([UInt8](WSFrameEncoder.ping()), [0x89, 0x00])
        XCTAssertEqual([UInt8](WSFrameEncoder.pong(Data([1, 2]))), [0x8A, 0x02, 1, 2])
        XCTAssertEqual([UInt8](WSFrameEncoder.close(code: 1000)), [0x88, 0x02, 0x03, 0xE8])
        XCTAssertEqual([UInt8](WSFrameEncoder.close(code: 4001, reason: "x")), [0x88, 0x03, 0x0F, 0xA1, 0x78])
        // Control payloads never exceed 125 bytes, and a cut reason stays valid UTF-8.
        let long = WSFrameEncoder.close(code: 1008, reason: String(repeating: "é", count: 100))
        XCTAssertLessThanOrEqual(long.count, 127)
        XCTAssertNotNil(String(data: long.dropFirst(4), encoding: .utf8))
        XCTAssertEqual(WSFrameEncoder.ping(Data(count: 300)).count, 127)
    }

    func testRoundTripOfEveryLengthClass() {
        for length in [0, 1, 125, 126, 127, 1000, 16384] {
            let text = String(repeating: "a", count: length)
            var decoder = WSFrameDecoder()
            XCTAssertEqual(decoder.feed(clientText(text)), [.text(text)], "length \(length)")
        }
    }

    func testUTF8TextSurvivesMasking() {
        var decoder = WSFrameDecoder()
        XCTAssertEqual(decoder.feed(clientText("你好, keyhole 😀")), [.text("你好, keyhole 😀")])
    }

    func testALeadingByteOrderMarkIsValidText() {
        // U+FEFF is valid UTF-8; strict decoding must not drop it and then call the bytes invalid.
        var decoder = WSFrameDecoder()
        XCTAssertEqual(decoder.feed(clientText("\u{FEFF}x")), [.text("\u{FEFF}x")])
    }

    func testByteAtATime() {
        var decoder = WSFrameDecoder()
        let frame = clientText(String(repeating: "slow", count: 100))
        var events: [WSEvent] = []
        for byte in frame { events += decoder.feed(Data([byte])) }
        XCTAssertEqual(events, [.text(String(repeating: "slow", count: 100))])
        XCTAssertEqual(decoder.bufferedCount, 0)
    }

    func testSeveralFramesInOneRead() {
        var decoder = WSFrameDecoder()
        let events = decoder.feed(clientText("a") + clientText("b") + WSFrameEncoder.frame(.ping, Data([9]), maskKey: key))
        XCTAssertEqual(events, [.text("a"), .text("b"), .ping(Data([9]))])
    }

    func testFragmentsAreReassembled() {
        var decoder = WSFrameDecoder()
        var events = decoder.feed(clientText("Hel", fin: false))
        XCTAssertEqual(events, [])
        events = decoder.feed(clientText("lo, ", fin: false, opcode: .continuation))
        XCTAssertEqual(events, [])
        events = decoder.feed(clientText("world", fin: true, opcode: .continuation))
        XCTAssertEqual(events, [.text("Hello, world")])
    }

    func testControlFramesMayInterleaveWithFragments() {
        var decoder = WSFrameDecoder()
        let stream = clientText("a", fin: false) + WSFrameEncoder.frame(.ping, Data("p".utf8), maskKey: key)
            + clientText("b", fin: true, opcode: .continuation)
        XCTAssertEqual(decoder.feed(stream), [.ping(Data("p".utf8)), .text("ab")])
    }

    func testAMultiByteCharacterSplitAcrossFragmentsIsValid() {
        let bytes = Array("é".utf8)
        var decoder = WSFrameDecoder()
        let stream = WSFrameEncoder.frame(.text, Data([bytes[0]]), fin: false, maskKey: key)
            + WSFrameEncoder.frame(.continuation, Data([bytes[1]]), fin: true, maskKey: key)
        XCTAssertEqual(decoder.feed(stream), [.text("é")])
    }

    func testFragmentSequencingErrors() {
        var a = WSFrameDecoder()
        assertViolation(a.feed(clientText("x", fin: true, opcode: .continuation)), 1002)
        var b = WSFrameDecoder()
        assertViolation(b.feed(clientText("x", fin: false) + clientText("y", fin: true, opcode: .text)), 1002)
    }

    func testUnmaskedClientFrameIs1002() {
        var decoder = WSFrameDecoder()
        assertViolation(decoder.feed(WSFrameEncoder.text("unmasked")), 1002)
        XCTAssertTrue(decoder.isFinished)
        XCTAssertEqual(decoder.feed(clientText("later")), [], "nothing is processed after a violation")
    }

    func testReservedBitsAre1002() {
        for rsv: UInt8 in [0x40, 0x20, 0x10] {
            var frame = clientText("x")
            frame[0] |= rsv
            var decoder = WSFrameDecoder()
            assertViolation(decoder.feed(frame), 1002)
        }
    }

    func testUnknownOpcodesAre1002() {
        for opcode: UInt8 in [0x3, 0x7, 0xB, 0xF] {
            var decoder = WSFrameDecoder()
            assertViolation(decoder.feed(Data([0x80 | opcode, 0x80, 1, 2, 3, 4])), 1002)
        }
    }

    func testBinaryFromAClientIs1003() {
        var decoder = WSFrameDecoder()
        assertViolation(decoder.feed(WSFrameEncoder.frame(.binary, Data([1, 2, 3]), maskKey: key)), 1003)
    }

    func testInvalidUTF8Is1007() {
        var whole = WSFrameDecoder()
        assertViolation(whole.feed(WSFrameEncoder.frame(.text, Data([0xC3, 0x28]), maskKey: key)), 1007)
        var fragmented = WSFrameDecoder()
        let stream = WSFrameEncoder.frame(.text, Data([0xE2]), fin: false, maskKey: key)
            + WSFrameEncoder.frame(.continuation, Data([0x28, 0xA1]), fin: true, maskKey: key)
        assertViolation(fragmented.feed(stream), 1007)
        var surrogate = WSFrameDecoder()
        assertViolation(surrogate.feed(WSFrameEncoder.frame(.text, Data([0xED, 0xA0, 0x80]), maskKey: key)), 1007)
    }

    func testMessageCapIsEnforcedFromTheLengthHeader() {
        // 16385 bytes announced; only the header arrives. The decoder must not wait for the payload.
        var decoder = WSFrameDecoder()
        assertViolation(decoder.feed(Data([0x81, 0x80 | 126, 0x40, 0x01])), 1009)
        // 50 MB announced with a 64-bit length.
        var huge = WSFrameDecoder()
        assertViolation(huge.feed(Data([0x81, 0x80 | 127, 0, 0, 0, 0, 0x03, 0x20, 0, 0])), 1009)
        XCTAssertEqual(huge.bufferedCount, 0)
        // Exactly at the cap is accepted.
        var atCap = WSFrameDecoder()
        XCTAssertEqual(atCap.feed(clientText(String(repeating: "a", count: 16384))).count, 1)
    }

    func testFragmentsCannotAddUpPastTheCap() {
        var decoder = WSFrameDecoder()
        XCTAssertEqual(decoder.feed(clientText(String(repeating: "a", count: 10000), fin: false)), [])
        // The second fragment's header alone pushes the total over 16384.
        let second = clientText(String(repeating: "b", count: 7000), fin: true, opcode: .continuation)
        assertViolation(decoder.feed(second.prefix(4)), 1009)
    }

    func testCustomCap() {
        var decoder = WSFrameDecoder(maxMessage: 10)
        XCTAssertEqual(decoder.feed(clientText("0123456789")), [.text("0123456789")])
        assertViolation(decoder.feed(clientText("0123456789a")), 1009)
    }

    func testControlFrameRules() {
        var longPing = WSFrameDecoder()
        assertViolation(longPing.feed(WSFrameEncoder.frame(.ping, Data(count: 126), maskKey: key)), 1002)
        var fragmentedPing = WSFrameDecoder()
        assertViolation(fragmentedPing.feed(WSFrameEncoder.frame(.ping, Data(), fin: false, maskKey: key)), 1002)
    }

    func testNonMinimalLengthsAre1002() {
        var a = WSFrameDecoder()
        assertViolation(a.feed(Data([0x81, 0x80 | 126, 0x00, 0x05, 1, 2, 3, 4])), 1002)
        var b = WSFrameDecoder()
        assertViolation(b.feed(Data([0x81, 0x80 | 127, 0, 0, 0, 0, 0, 0, 0x01, 0x00])), 1002)
        var c = WSFrameDecoder()
        assertViolation(c.feed(Data([0x81, 0x80 | 127, 0x80, 0, 0, 0, 0, 0, 0, 0])), 1002)
    }

    func testCloseFrames() {
        var normal = WSFrameDecoder()
        var payload = Data([0x03, 0xE8])
        payload.append(Data("bye".utf8))
        XCTAssertEqual(normal.feed(WSFrameEncoder.frame(.close, payload, maskKey: key)), [.close(code: 1000, reason: "bye")])
        XCTAssertTrue(normal.isFinished)
        XCTAssertEqual(normal.feed(clientText("after close")), [])

        var empty = WSFrameDecoder()
        XCTAssertEqual(empty.feed(WSFrameEncoder.frame(.close, Data(), maskKey: key)), [.close(code: nil, reason: "")])

        var oneByte = WSFrameDecoder()
        assertViolation(oneByte.feed(WSFrameEncoder.frame(.close, Data([0x03]), maskKey: key)), 1002)

        for bad: UInt16 in [0, 999, 1004, 1005, 1006, 1015, 2999, 5000] {
            var decoder = WSFrameDecoder()
            assertViolation(decoder.feed(WSFrameEncoder.frame(.close, Data([UInt8(bad >> 8), UInt8(bad & 0xFF)]), maskKey: key)), 1002)
        }
        for good: UInt16 in [1000, 1001, 1003, 1008, 3000, 4001, 4999] {
            var decoder = WSFrameDecoder()
            XCTAssertEqual(decoder.feed(WSFrameEncoder.frame(.close, Data([UInt8(good >> 8), UInt8(good & 0xFF)]), maskKey: key)),
                           [.close(code: good, reason: "")])
        }

        var badReason = WSFrameDecoder()
        assertViolation(badReason.feed(WSFrameEncoder.frame(.close, Data([0x03, 0xE8, 0xFF]), maskKey: key)), 1007)
    }

    func testEventsBeforeAViolationAreStillDelivered() {
        var decoder = WSFrameDecoder()
        let events = decoder.feed(clientText("ok") + WSFrameEncoder.text("unmasked"))
        XCTAssertEqual(events.first, .text("ok"))
        assertViolation(events, 1002)
    }

    func testDecoderForServerFramesAcceptsUnmasked() {
        var decoder = WSFrameDecoder(maxMessage: 1 << 20, requireMask: false)
        XCTAssertEqual(decoder.feed(WSFrameEncoder.text("from server")), [.text("from server")])
    }

    func testCloseCodeConstants() {
        XCTAssertEqual(WSCloseCode.sessionEnded, 4001)
        XCTAssertEqual(WSCloseCode.shutdown, 4003)
        XCTAssertEqual(WSCloseCode.versionUnsupported, 4004)
        XCTAssertEqual(WSCloseCode.policyViolation, 1008)
        XCTAssertEqual(WSCloseCode.messageTooBig, 1009)
    }
}

final class WSHandshakeTests: XCTestCase {
    private func request(_ headers: [(String, String)], method: HTTPMethod = .get) -> HTTPRequest {
        HTTPRequest(method: method, target: "/ws", headers: HTTPHeaders(headers))
    }

    private let good: [(String, String)] = [
        ("Host", "localhost:8787"), ("Upgrade", "websocket"), ("Connection", "keep-alive, Upgrade"),
        ("Sec-WebSocket-Version", "13"), ("Sec-WebSocket-Key", "dGhlIHNhbXBsZSBub25jZQ=="),
        ("Sec-WebSocket-Extensions", "permessage-deflate; client_max_window_bits"),
        ("Sec-WebSocket-Protocol", "chat"),
    ]

    func testValidHandshake() {
        XCTAssertEqual(WSHandshake.validate(request(good)), .success("s3pPLMBiTxaQ9kYGzzhZRbK+xOo="))
    }

    func testResponseNeverEchoesExtensionsOrSubprotocols() {
        let text = String(decoding: WSHandshake.response(accept: "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="), as: UTF8.self)
        XCTAssertEqual(text, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n")
        XCTAssertFalse(text.lowercased().contains("extensions"))
        XCTAssertFalse(text.lowercased().contains("protocol:"))
    }

    func testFailures() {
        func without(_ name: String) -> [(String, String)] { good.filter { $0.0 != name } }
        func replacing(_ name: String, _ value: String) -> [(String, String)] { without(name) + [(name, value)] }
        XCTAssertEqual(WSHandshake.validate(request(without("Upgrade"))), .failure(.upgradeRequired))
        XCTAssertEqual(WSHandshake.validate(request(without("Connection"))), .failure(.upgradeRequired))
        XCTAssertEqual(WSHandshake.validate(request(replacing("Connection", "keep-alive"))), .failure(.upgradeRequired))
        XCTAssertEqual(WSHandshake.validate(request(replacing("Upgrade", "h2c"))), .failure(.upgradeRequired))
        XCTAssertEqual(WSHandshake.validate(request(replacing("Sec-WebSocket-Version", "8"))), .failure(.upgradeRequired))
        XCTAssertEqual(WSHandshake.validate(request(without("Sec-WebSocket-Key"))), .failure(.upgradeRequired))
        XCTAssertEqual(WSHandshake.validate(request(replacing("Sec-WebSocket-Key", "c2hvcnQ="))), .failure(.upgradeRequired))
        XCTAssertEqual(WSHandshake.validate(request(replacing("Sec-WebSocket-Key", "not base64 at all!!!!!!!"))), .failure(.upgradeRequired))
        XCTAssertEqual(WSHandshake.validate(request(good + [("Sec-WebSocket-Key", "dGhlIHNhbXBsZSBub25jZQ==")])), .failure(.upgradeRequired),
                       "a repeated key has no single value")
        XCTAssertEqual(WSHandshake.validate(request(good, method: .post)), .failure(.upgradeRequired))
    }

    func testUpgradeRequiredResponse() {
        let r = WSHandshake.upgradeRequiredResponse()
        XCTAssertEqual(r.status, 426)
        XCTAssertTrue(r.headers.contains(.init("Sec-WebSocket-Version", "13")))
        XCTAssertTrue(r.closesConnection)
    }
}
