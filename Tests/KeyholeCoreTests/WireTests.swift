import XCTest
@testable import KeyholeCore

final class VideoFrameHeaderTests: XCTestCase {
    func testLayoutIsLittleEndianAndTwentyBytes() {
        let header = VideoFrameHeader(type: .h264, flags: [.key, .masked], epoch: 0x0102, seq: 0x0A0B0C0D,
                                      captureTsMs: 1.5, geomId: 0xDEADBEEF)
        let bytes = [UInt8](header.encode())
        XCTAssertEqual(bytes.count, 20)
        XCTAssertEqual(bytes[0], 0x01)
        XCTAssertEqual(bytes[1], 0b101)
        XCTAssertEqual(Array(bytes[2..<4]), [0x02, 0x01])
        XCTAssertEqual(Array(bytes[4..<8]), [0x0D, 0x0C, 0x0B, 0x0A])
        // 1.5 as IEEE 754 double is 0x3FF8000000000000.
        XCTAssertEqual(Array(bytes[8..<16]), [0, 0, 0, 0, 0, 0, 0xF8, 0x3F])
        XCTAssertEqual(Array(bytes[16..<20]), [0xEF, 0xBE, 0xAD, 0xDE])
    }

    func testRoundTrip() throws {
        let cases = [
            VideoFrameHeader(type: .h264, flags: [], epoch: 0, seq: 1, captureTsMs: 0, geomId: 0),
            VideoFrameHeader(type: .jpeg, flags: [.key], epoch: 65535, seq: UInt32.max, captureTsMs: 123456789.125, geomId: UInt32.max),
            VideoFrameHeader(type: .h264, flags: [.key, .refresh, .masked], epoch: 7, seq: 42, captureTsMs: 9.75e9, geomId: 3),
        ]
        for header in cases {
            XCTAssertEqual(try VideoFrameHeader.decode(header.encode()), header)
        }
    }

    func testMessageAppendsPayloadAndDecodeIgnoresIt() throws {
        let header = VideoFrameHeader(type: .jpeg, flags: [.key], epoch: 1, seq: 2, captureTsMs: 3, geomId: 4)
        let message = header.message(payload: Data([0xFF, 0xD8, 0xFF]))
        XCTAssertEqual(message.count, 23)
        XCTAssertEqual([UInt8](message.suffix(3)), [0xFF, 0xD8, 0xFF])
        XCTAssertEqual(try VideoFrameHeader.decode(message), header)
    }

    func testDecodeWorksOnADataSliceWithNonZeroStartIndex() throws {
        let header = VideoFrameHeader(type: .h264, flags: [.refresh], epoch: 9, seq: 10, captureTsMs: 11, geomId: 12)
        let padded = Data([1, 2, 3]) + header.encode()
        XCTAssertEqual(try VideoFrameHeader.decode(padded.dropFirst(3)), header)
    }

    func testRejections() {
        let good = VideoFrameHeader(type: .h264, flags: [], epoch: 0, seq: 1, captureTsMs: 0, geomId: 0).encode()
        XCTAssertThrowsError(try VideoFrameHeader.decode(good.prefix(19)))
        var unknownType = good
        unknownType[0] = 0x03
        XCTAssertThrowsError(try VideoFrameHeader.decode(unknownType))
        var reservedFlag = good
        reservedFlag[1] = 0x08
        XCTAssertThrowsError(try VideoFrameHeader.decode(reservedFlag))
        var nan = good
        for i in 8..<16 { nan[i] = 0xFF }
        XCTAssertThrowsError(try VideoFrameHeader.decode(nan))
    }

    func testNonFiniteTimestampIsEncodedAsZero() throws {
        let header = VideoFrameHeader(type: .h264, flags: [], epoch: 0, seq: 1, captureTsMs: .infinity, geomId: 0)
        XCTAssertEqual(try VideoFrameHeader.decode(header.encode()).captureTsMs, 0)
    }

    func testSeqMathWraps() {
        XCTAssertEqual(SeqMath.distance(5, 3), 2)
        XCTAssertEqual(SeqMath.distance(3, 5), -2)
        XCTAssertEqual(SeqMath.distance(1, UInt32.max), 2)
        XCTAssertEqual(SeqMath.distance(UInt32.max, 1), -2)
        XCTAssertTrue(SeqMath.lessOrEqual(UInt32.max, 0))
        XCTAssertFalse(SeqMath.lessOrEqual(0, UInt32.max))
    }
}

/// A JSON unicode escape (backslash, "u", four hex digits) built at run time, so the source file
/// never contains the sequence itself.
func jsonEscape(_ hex: String) -> String {
    "\u{5C}u" + hex
}

final class ClientMessageTests: XCTestCase {
    private func keyJSON(ch: String) -> String {
        #"{"t":"k","vk":0,"down":true,"ch":""# + ch + #""}"#
    }

    private func parse(_ json: String) throws -> ClientMessage {
        try ClientMessage.parse(json)
    }

    private func assertBad(_ json: String, code: String = "bad_msg", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try ClientMessage.parse(json), "\(json)", file: file, line: line) { error in
            XCTAssertEqual((error as? WireError)?.code, code, "\(json)", file: file, line: line)
        }
    }

    func testHello() throws {
        let m = try parse(#"{"t":"hello","v":1,"codec":"h264","role":"control","dpr":2,"vw":1280,"vh":720}"#)
        XCTAssertEqual(m, .hello(.init(v: 1, codec: .h264, role: .control, dpr: 2, vw: 1280, vh: 720)))
        let j = try parse(#"{"t":"hello","v":1,"codec":"jpeg","role":"view","dpr":1.25,"vw":800.4,"vh":599.6,"extra":"ignored"}"#)
        XCTAssertEqual(j, .hello(.init(v: 1, codec: .jpeg, role: .view, dpr: 1.25, vw: 800, vh: 600)))
    }

    func testHelloKeepsAnUnsupportedVersionSoTheServerCanClose4004() throws {
        guard case .hello(let h) = try parse(#"{"t":"hello","v":2,"codec":"h264","role":"view","dpr":1,"vw":10,"vh":10}"#) else {
            return XCTFail("not hello")
        }
        XCTAssertEqual(h.v, 2)
    }

    func testHelloRejections() {
        assertBad(#"{"t":"hello","v":1,"codec":"vp9","role":"control","dpr":1,"vw":1,"vh":1}"#)
        assertBad(#"{"t":"hello","v":1,"codec":"h264","role":"admin","dpr":1,"vw":1,"vh":1}"#)
        assertBad(#"{"t":"hello","v":1,"codec":"h264","role":"control","dpr":0,"vw":1,"vh":1}"#)
        assertBad(#"{"t":"hello","v":1,"codec":"h264","role":"control","dpr":1,"vw":-5,"vh":1}"#)
        assertBad(#"{"t":"hello","v":1,"codec":"h264","role":"control","dpr":1,"vw":99999,"vh":1}"#)
        assertBad(#"{"t":"hello","codec":"h264","role":"control","dpr":1,"vw":1,"vh":1}"#)
        assertBad(#"{"t":"hello","v":1.5,"codec":"h264","role":"control","dpr":1,"vw":1,"vh":1}"#)
        assertBad(#"{"t":"hello","v":"1","codec":"h264","role":"control","dpr":1,"vw":1,"vh":1}"#)
    }

    func testViewportZeroIsStoredAsOne() throws {
        guard case .hello(let h) = try parse(#"{"t":"hello","v":1,"codec":"jpeg","role":"view","dpr":1,"vw":0,"vh":0}"#) else {
            return XCTFail("not hello")
        }
        XCTAssertEqual(h.vw, 1)
        XCTAssertEqual(h.vh, 1)
    }

    func testSet() throws {
        XCTAssertEqual(try parse(#"{"t":"set"}"#), .set(.init()))
        XCTAssertEqual(try parse(#"{"t":"set","quality":"host"}"#), .set(.init(quality: .host)))
        XCTAssertTrue(ClientMessage.SetParams(quality: .detail).hasControllerFields)
        XCTAssertEqual(try parse(#"{"t":"resize","a":"match","g":12,"w":1280,"h":720}"#), .resize(.match(g: 12, width: 1280, height: 720)))
        XCTAssertEqual(try parse(#"{"t":"resize","a":"restore"}"#), .resize(.restore))
        assertBad(#"{"t":"resize","a":"match","g":12,"w":3841,"h":720}"#)
        assertBad(#"{"t":"resize","a":"match","w":600,"h":400}"#)
        assertBad(#"{"t":"set","quality":"custom"}"#)
        assertBad(#"{"t":"set","quality":"saver","kbps":1000}"#)
        let all = try parse(#"{"t":"set","codec":"jpeg","vw":640,"vh":480,"dpr":1.5,"paused":true,"fps":60,"scale":0,"kbps":20000,"mode":"takeover"}"#)
        XCTAssertEqual(all, .set(.init(codec: .jpeg, vw: 640, vh: 480, dpr: 1.5, paused: true, fps: 60, scale: 0, kbps: 20000, mode: .takeover)))
        guard case .set(let p) = try parse(#"{"t":"set","paused":false}"#) else { return XCTFail("not set") }
        XCTAssertEqual(p.paused, false)
        XCTAssertFalse(p.hasControllerFields)
        guard case .set(let q) = try parse(#"{"t":"set","fps":5}"#) else { return XCTFail("not set") }
        XCTAssertTrue(q.hasControllerFields)
    }

    func testSetRangeChecks() {
        assertBad(#"{"t":"set","fps":4}"#)
        assertBad(#"{"t":"set","fps":61}"#)
        assertBad(#"{"t":"set","scale":3}"#)
        assertBad(#"{"t":"set","scale":-1}"#)
        assertBad(#"{"t":"set","kbps":199}"#)
        assertBad(#"{"t":"set","kbps":20001}"#)
        assertBad(#"{"t":"set","mode":"hid"}"#)
        assertBad(#"{"t":"set","paused":1}"#)
        assertBad(#"{"t":"set","paused":"true"}"#)
        assertBad(#"{"t":"set","fps":true}"#)
    }

    func testSimpleMessages() throws {
        XCTAssertEqual(try parse(#"{"t":"idr"}"#), .idr)
        XCTAssertEqual(try parse(#"{"t":"ua"}"#), .ua)
        XCTAssertEqual(try parse(#"{"t":"ack","seq":0}"#), .ack(seq: 0))
        XCTAssertEqual(try parse(#"{"t":"ack","seq":4294967295}"#), .ack(seq: UInt32.max))
        XCTAssertEqual(try parse(#"{"t":"ping","c":12345.5}"#), .ping(c: 12345.5))
        XCTAssertEqual(try parse(#"{"t":"act","a":"release"}"#), .act(.release))
        XCTAssertEqual(try parse(#"{"t":"act","a":"restore"}"#), .act(.restore))
        XCTAssertEqual(try parse(#"{"t":"ctl","a":"take"}"#), .ctl(.take))
        XCTAssertEqual(try parse(#"{"t":"ctl","a":"release"}"#), .ctl(.release))
    }

    func testSimpleMessageRejections() {
        assertBad(#"{"t":"ack"}"#)
        assertBad(#"{"t":"ack","seq":-1}"#)
        assertBad(#"{"t":"ack","seq":4294967296}"#)
        assertBad(#"{"t":"ack","seq":1.5}"#)
        assertBad(#"{"t":"ack","seq":"7"}"#)
        assertBad(#"{"t":"ping"}"#)
        assertBad(#"{"t":"ping","c":"now"}"#)
        assertBad(#"{"t":"ping","c":1e999}"#)
        assertBad(#"{"t":"act","a":"quit"}"#)
        assertBad(#"{"t":"ctl","a":"steal"}"#)
        assertBad(#"{"t":"ctl"}"#)
    }

    func testPointerMove() throws {
        XCTAssertEqual(try parse(#"{"t":"m","g":7,"x":0,"y":1,"b":1,"mods":9}"#),
                       .m(.init(g: 7, x: 0, y: 1, buttons: 1, mods: [.shift, .command])))
        XCTAssertEqual(try parse(#"{"t":"m","g":7,"x":0.5,"y":0.25}"#),
                       .m(.init(g: 7, x: 0.5, y: 0.25, buttons: 0, mods: [])))
        assertBad(#"{"t":"m","g":7,"x":1.0001,"y":0}"#)
        assertBad(#"{"t":"m","g":7,"x":-0.0001,"y":0}"#)
        assertBad(#"{"t":"m","g":7,"x":0}"#)
        assertBad(#"{"t":"m","x":0,"y":0}"#)
        assertBad(#"{"t":"m","g":-1,"x":0,"y":0}"#)
        assertBad(#"{"t":"m","g":7,"x":"0","y":0}"#)
        assertBad(#"{"t":"m","g":7,"x":0,"y":0,"b":64}"#)
    }

    func testModsAreMaskedToFourBits() throws {
        // 16 (CapsLock) and 32 (Fn) are reserved and ignored.
        guard case .m(let m) = try parse(#"{"t":"m","g":1,"x":0,"y":0,"mods":63}"#) else { return XCTFail("not m") }
        XCTAssertEqual(m.mods.rawValue, 15)
        guard case .k(let k) = try parse(#"{"t":"k","vk":0,"down":true,"mods":48}"#) else { return XCTFail("not k") }
        XCTAssertEqual(k.mods, [])
        assertBad(#"{"t":"k","vk":0,"down":true,"mods":256}"#)
        assertBad(#"{"t":"k","vk":0,"down":true,"mods":-1}"#)
        assertBad(#"{"t":"k","vk":0,"down":true,"mods":1.5}"#)
        XCTAssertEqual(Mods(rawValue: 0xFF).rawValue, 0x0F)
        XCTAssertEqual(Mods(wire: 16 + 2), .control)
    }

    func testButton() throws {
        XCTAssertEqual(try parse(#"{"t":"b","g":3,"x":0.1,"y":0.9,"btn":0,"down":true,"n":2,"mods":1}"#),
                       .b(.init(g: 3, x: 0.1, y: 0.9, btn: 0, down: true, n: 2, mods: .shift)))
        XCTAssertEqual(try parse(#"{"t":"b","g":3,"x":0.1,"y":0.9,"btn":2,"down":false}"#),
                       .b(.init(g: 3, x: 0.1, y: 0.9, btn: 2, down: false, n: 1, mods: [])))
        // Middle and side buttons do not exist in the protocol.
        assertBad(#"{"t":"b","g":3,"x":0,"y":0,"btn":1,"down":true}"#)
        assertBad(#"{"t":"b","g":3,"x":0,"y":0,"btn":3,"down":true}"#)
        assertBad(#"{"t":"b","g":3,"x":0,"y":0,"btn":0}"#)
        assertBad(#"{"t":"b","g":3,"x":0,"y":0,"btn":0,"down":1}"#)
        assertBad(#"{"t":"b","g":3,"x":0,"y":0,"btn":0,"down":true,"n":-1}"#)
    }

    func testClickCountIsClampedWhenConvertedToAnEvent() throws {
        let msg = try parse(#"{"t":"b","g":3,"x":0,"y":0,"btn":0,"down":true,"n":9}"#)
        guard case .button(_, _, _, _, _, let count, _)? = InputEvent(msg) else { return XCTFail("not button") }
        XCTAssertEqual(count, 3)
        let zero = try parse(#"{"t":"b","g":3,"x":0,"y":0,"btn":0,"down":true,"n":0}"#)
        guard case .button(_, _, _, _, _, let low, _)? = InputEvent(zero) else { return XCTFail("not button") }
        XCTAssertEqual(low, 1)
    }

    func testWheel() throws {
        XCTAssertEqual(try parse(#"{"t":"w","g":1,"x":0.5,"y":0.5,"dx":-2000,"dy":2000,"mods":4}"#),
                       .w(.init(g: 1, x: 0.5, y: 0.5, dx: -2000, dy: 2000, mods: .option)))
        assertBad(#"{"t":"w","g":1,"x":0.5,"y":0.5,"dx":2001,"dy":0}"#)
        assertBad(#"{"t":"w","g":1,"x":0.5,"y":0.5,"dx":0,"dy":-2001}"#)
        assertBad(#"{"t":"w","g":1,"x":0.5,"y":0.5,"dx":0.5,"dy":0}"#)
        assertBad(#"{"t":"w","g":1,"x":0.5,"y":0.5,"dx":0}"#)
    }

    func testKey() throws {
        XCTAssertEqual(try parse(#"{"t":"k","vk":36,"down":true,"mods":8,"rep":false}"#),
                       .k(.init(vk: 36, down: true, mods: .command, rep: false, ch: nil)))
        XCTAssertEqual(try parse(#"{"t":"k","vk":0,"down":false,"mods":0,"rep":true,"ch":"a"}"#),
                       .k(.init(vk: 0, down: false, mods: [], rep: true, ch: "a")))
        // Upper case is folded; one scalar outside the BMP is fine.
        guard case .k(let upper) = try parse(#"{"t":"k","vk":0,"down":true,"ch":"A"}"#) else { return XCTFail("not k") }
        XCTAssertEqual(upper.ch, "a")
        guard case .k(let emoji) = try parse(#"{"t":"k","vk":0,"down":true,"ch":"😀"}"#) else { return XCTFail("not k") }
        XCTAssertEqual(emoji.ch, "😀")
        guard case .k(let e) = try parse(#"{"t":"k","vk":0,"down":true,"ch":"é"}"#) else { return XCTFail("not k") }
        XCTAssertEqual(e.ch, "é")
    }

    func testKeyRejections() {
        assertBad(#"{"t":"k","vk":128,"down":true}"#)
        assertBad(#"{"t":"k","vk":-1,"down":true}"#)
        assertBad(#"{"t":"k","down":true}"#)
        assertBad(#"{"t":"k","vk":0}"#)
        assertBad(#"{"t":"k","vk":0,"down":true,"rep":1}"#)
        assertBad(#"{"t":"k","vk":0,"down":true,"ch":""}"#)
        assertBad(#"{"t":"k","vk":0,"down":true,"ch":"ab"}"#)
        assertBad(#"{"t":"k","vk":0,"down":true,"ch":7}"#)
        assertBad(#"{"t":"k","vk":0,"down":true,"ch":"\n"}"#)
        assertBad(keyJSON(ch: jsonEscape("0000")))
        assertBad(keyJSON(ch: jsonEscape("007f")))
        assertBad(keyJSON(ch: "\u{2028}"))
        // AppKit function-key code points act as arrows and F-keys.
        assertBad(keyJSON(ch: "\u{F700}"))
        assertBad(keyJSON(ch: "\u{F8FF}"))
        // A base letter plus a combining mark is two scalars.
        assertBad(keyJSON(ch: "e\u{301}"))
    }

    func testText() throws {
        XCTAssertEqual(try parse(#"{"t":"text","s":"héllo 你好"}"#), .text("héllo 你好"))
        let max = String(repeating: "a", count: 4096)
        XCTAssertEqual(try parse(#"{"t":"text","s":""# + max + #""}"#), .text(max))
        assertBad(#"{"t":"text","s":""}"#)
        assertBad(#"{"t":"text"}"#)
        assertBad(#"{"t":"text","s":5}"#)
        assertBad(#"{"t":"text","s":""# + max + #"a"}"#)
        // 2049 astral characters are 4098 UTF-16 units.
        assertBad(#"{"t":"text","s":""# + String(repeating: "😀", count: 2049) + #""}"#)
        XCTAssertNoThrow(try parse(#"{"t":"text","s":""# + String(repeating: "😀", count: 2048) + #""}"#))
    }

    func testEnvelopeErrors() {
        assertBad("")
        assertBad("not json")
        assertBad("[1,2,3]")
        assertBad("\"hello\"")
        assertBad("null")
        assertBad(#"{"t":"idr""#)
        assertBad(#"{"t":"bogus"}"#, code: "unknown_type")
        assertBad(#"{"t":5}"#, code: "unknown_type")
        assertBad(#"{}"#, code: "unknown_type")
        assertBad(#"{"T":"idr"}"#, code: "unknown_type")
    }

    func testOversizedMessageIsRefusedBeforeParsing() {
        let big = #"{"t":"idr","pad":""# + String(repeating: "x", count: WireLimits.maxClientMessage) + #""}"#
        assertBad(big)
    }

    func testUserActivityClassification() throws {
        let active = [#"{"t":"ua"}"#, #"{"t":"m","g":1,"x":0,"y":0}"#, #"{"t":"text","s":"a"}"#, #"{"t":"ctl","a":"take"}"#,
                      #"{"t":"act","a":"release"}"#, #"{"t":"k","vk":0,"down":true}"#]
        for json in active { XCTAssertTrue(try parse(json).isUserActivity, json) }
        let passive = [#"{"t":"ping","c":1}"#, #"{"t":"ack","seq":1}"#, #"{"t":"idr"}"#, #"{"t":"set"}"#]
        for json in passive { XCTAssertFalse(try parse(json).isUserActivity, json) }
    }

    func testErrorsCarryNoClientData() {
        do {
            _ = try ClientMessage.parse(#"{"t":"text","s":5,"secret":"hunter2hunter2"}"#)
            XCTFail("should throw")
        } catch {
            XCTAssertFalse(error.message.contains("hunter2"))
            XCTAssertEqual(ServerMessage.err(error).json(), #"{"t":"err","code":"bad_msg","msg":"bad field: s"}"#)
        }
    }
}

final class ServerMessageTests: XCTestCase {
    func testHelloJSONIsDeterministic() {
        let hello = ServerMessage.hello(.init(
            role: .control,
            target: .init(name: "Fixture", bundle: "dev.keyhole.fixture"),
            conn: .loopback,
            caps: .init(input: true, rightClick: false, hover: false, takeover: false, drag: false, pointerMods: false, paste: false, copy: false),
            limits: .init(maxFps: 30, maxKbps: 12000, maxScale: 2),
            chords: ["Cmd+A", "Cmd+Z"]))
        let expected = #"{"t":"hello","v":1,"server":"0.1.0","role":"control","target":{"name":"Fixture","bundle":"dev.keyhole.fixture"},"conn":"loopback","caps":{"input":true,"rightClick":false,"hover":false,"takeover":false,"drag":false,"pointerMods":false,"paste":false,"copy":false,"clipOut":false,"upload":false},"limits":{"maxText":4096,"maxFps":30,"maxKbps":12000,"maxScale":2,"maxTransfer":104857600},"chords":["Cmd+A","Cmd+Z"]}"#
        XCTAssertEqual(hello.json(), expected)
        XCTAssertEqual(hello.json(), hello.json())
    }

    func testConfig() {
        let avcC = Data([1, 0x64, 0, 0x28])
        XCTAssertEqual(ServerMessage.config(.init(epoch: 3, codec: "avc1.640028", w: 1600, h: 1000, desc: avcC)).json(),
                       #"{"t":"config","epoch":3,"codec":"avc1.640028","w":1600,"h":1000,"desc":"AWQAKA=="}"#)
        XCTAssertEqual(ServerMessage.config(.init(epoch: 4, codec: "jpeg", w: 800, h: 600)).json(),
                       #"{"t":"config","epoch":4,"codec":"jpeg","w":800,"h":600}"#)
    }

    func testGeomNumbers() {
        XCTAssertEqual(ServerMessage.geom(.init(g: 9, w: 800, h: 600, k: 2, ox: 0, oy: -16)).json(),
                       #"{"t":"geom","g":9,"w":800,"h":600,"k":2,"ox":0,"oy":-16}"#)
        XCTAssertEqual(ServerMessage.geom(.init(g: 9, w: 800, h: 600, k: 1.5, ox: 0.5, oy: 0)).json(),
                       #"{"t":"geom","g":9,"w":800,"h":600,"k":1.5,"ox":0.5,"oy":0}"#)
    }

    func testState() {
        let state = ServerMessage.state(.init(target: .noWindow, session: .offConsole, perm: .init(capture: true, input: false),
                                              capture: .paused, input: .cleartextViewOnly, mode: .background,
                                              controller: .other, viewers: 2))
        XCTAssertEqual(state.json(), #"{"t":"state","target":"no_window","session":"off_console","perm":{"capture":true,"input":false},"capture":"paused","input":"cleartext_view_only","mode":"background","hover":false,"controller":false,"viewers":2,"quality":"host"}"#)
    }

    func testPongNoteByeErr() {
        XCTAssertEqual(ServerMessage.pong(c: 1234.5, s: 99).json(), #"{"t":"pong","c":1234.5,"s":99}"#)
        XCTAssertEqual(ServerMessage.note(.init(kind: .key, why: .policyChord, n: 3)).json(),
                       #"{"t":"note","kind":"key","why":"policy_chord","n":3}"#)
        XCTAssertEqual(ServerMessage.note(.init(kind: .control, why: .controlTaken, by: "s-12ab")).json(),
                       #"{"t":"note","kind":"control","why":"control_taken","n":1,"by":"s-12ab"}"#)
        XCTAssertEqual(ServerMessage.bye(.passwordChanged).json(), #"{"t":"bye","why":"password_changed"}"#)
        XCTAssertEqual(ServerMessage.err(code: "bad_msg", msg: "x").json(), #"{"t":"err","code":"bad_msg","msg":"x"}"#)
        XCTAssertEqual(ServerMessage.err(.unknownType).json(), #"{"t":"err","code":"unknown_type","msg":"unknown message type"}"#)
    }

    func testEveryOutputIsValidJSONWithItsTypeName() throws {
        let messages: [ServerMessage] = [
            .hello(.init(role: .view, target: .init(name: "A \"quoted\" name\n<b>", bundle: "x.y"), conn: .https, caps: .init(),
                         limits: .init(maxFps: 30, maxKbps: 1, maxScale: 1), chords: [])),
            .config(.init(epoch: 1, codec: "jpeg", w: 2, h: 2)),
            .geom(.init(g: 1, w: 1, h: 1, k: 1, ox: .nan, oy: .infinity)),
            .state(.init(target: .visible, session: .ok, perm: .init(capture: true, input: true), capture: .running,
                         input: .on, mode: .takeover, controller: .you, viewers: 0)),
            .pong(c: 0, s: 0), .note(.init(kind: .text, why: .newlineRemoved)), .bye(.logout), .err(code: "c", msg: "m\u{2028}"),
        ]
        for message in messages {
            let text = message.json()
            let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any], text)
            XCTAssertEqual(object["t"] as? String, "\(message.typeName)")
            XCTAssertFalse(text.contains("\n"))
            XCTAssertFalse(text.contains("<"))
        }
    }

    func testStringValuesRoundTripThroughAJSONParser() throws {
        let name = "Tab\there \"q\" back\\slash é 😀 \u{0001} </script>"
        let text = ServerMessage.hello(.init(role: .view, target: .init(name: name, bundle: "b"), conn: .https, caps: .init(),
                                             limits: .init(maxFps: 1, maxKbps: 1, maxScale: 1), chords: [])).json()
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        XCTAssertEqual((object["target"] as? [String: Any])?["name"] as? String, name)
    }

    func testWireNamesOfEnums() {
        XCTAssertEqual(TargetState.allCases.map(\.rawValue), ["visible", "hidden", "no_window", "not_running"])
        XCTAssertEqual(InputState.allCases.map(\.rawValue), ["on", "view_only", "paused", "no_permission", "no_panel_guard", "cleartext_view_only"])
        XCTAssertEqual(CaptureState.allCases.map(\.rawValue), ["running", "starting", "failed", "paused"])
        XCTAssertEqual(ByeReason.allCases.map(\.rawValue), ["logout", "expired", "shutdown", "password_changed"])
        let reasons = Set(NoteReason.allCases.map(\.rawValue))
        for expected in ["policy_chord", "policy_key", "outside_target", "blocked_window", "right_click_off", "not_controller",
                         "view_only", "locked", "no_permission", "stale_geom", "local_user_active", "newline_removed",
                         "text_rejected", "drag_unsupported", "side_effect", "rate", "input_overflow", "secure_input",
                         "control_taken"] {
            XCTAssertTrue(reasons.contains(expected), expected)
        }
    }

    func testHidePresence() {
        XCTAssertEqual(HostSessionState.locked.hidingPresence(true), .unavailable)
        XCTAssertEqual(HostSessionState.displayAsleep.hidingPresence(true), .unavailable)
        XCTAssertEqual(HostSessionState.ok.hidingPresence(true), .ok)
        XCTAssertEqual(HostSessionState.locked.hidingPresence(false), .locked)
        XCTAssertEqual(NoteReason.localUserActive.hidingPresence(true), .busy)
        XCTAssertEqual(NoteReason.locked.hidingPresence(true), .busy)
        XCTAssertEqual(NoteReason.policyChord.hidingPresence(true), .policyChord)
        XCTAssertEqual(NoteReason.localUserActive.hidingPresence(false), .localUserActive)
    }

    func testNoteThrottleSendsAtMostTwoPerSecondAndFoldsRepeats() {
        var throttle = NoteThrottle()
        XCTAssertEqual(throttle.add(kind: .key, why: .policyChord, now: 0).map(\.n), [1])
        XCTAssertEqual(throttle.add(kind: .pointer, why: .staleGeom, now: 0.1).map(\.n), [1])
        // Third and later within the second are held and folded.
        XCTAssertEqual(throttle.add(kind: .key, why: .policyChord, now: 0.2), [])
        XCTAssertEqual(throttle.add(kind: .key, why: .policyChord, now: 0.3), [])
        XCTAssertEqual(throttle.add(kind: .text, why: .textRejected, now: 0.4), [])
        XCTAssertTrue(throttle.hasPending)
        XCTAssertEqual(throttle.drain(now: 0.9), [])
        let later = throttle.drain(now: 1.05)
        XCTAssertEqual(later, [ServerMessage.Note(kind: .key, why: .policyChord, n: 2)])
        let last = throttle.drain(now: 1.2)
        XCTAssertEqual(last, [ServerMessage.Note(kind: .text, why: .textRejected, n: 1)])
        XCTAssertFalse(throttle.hasPending)
    }
}

final class JSONWriterTests: XCTestCase {
    func testNumbers() {
        XCTAssertEqual(JSONValue.double(1).serialized(), "1")
        XCTAssertEqual(JSONValue.double(-0.25).serialized(), "-0.25")
        XCTAssertEqual(JSONValue.double(1e21).serialized(), "1e+21")
        XCTAssertEqual(JSONValue.double(.nan).serialized(), "null")
        XCTAssertEqual(JSONValue.int(Int64.min).serialized(), "-9223372036854775808")
        XCTAssertEqual(JSONValue.int(UInt32.max).serialized(), "4294967295")
    }

    func testEscapes() {
        XCTAssertEqual(JSONValue.string("a\"b\\c\n\r\t\u{1}").serialized(), "\"a\\\"b\\\\c\\n\\r\\t" + jsonEscape("0001") + "\"")
        XCTAssertEqual(JSONValue.string("<>&").serialized(), "\"" + jsonEscape("003c") + jsonEscape("003e") + jsonEscape("0026") + "\"")
        XCTAssertEqual(JSONValue.string("é😀").serialized(), "\"é😀\"")
    }

    func testObjectsKeepOrderAndDropNil() {
        let v = JSONValue.obj(("z", .bool(true)), ("a", nil), ("m", .array([.null, .int(2)])))
        XCTAssertEqual(v.serialized(), #"{"z":true,"m":[null,2]}"#)
    }
}
