import XCTest
@testable import KeyholeCore

// Tier-1 tests of the Core side of docs/transfer.md: wire vectors (T4.5), configuration (T1),
// names (T7.2) and the head-first HTTP parser (T4.1).

private let idA = String(repeating: "A", count: 22)
private let idB = String(repeating: "B", count: 22)
private let tokA = String(repeating: "A", count: 43)
private let tokB = String(repeating: "B", count: 43)

final class TransferWireTests: XCTestCase {
    private func assertBad(_ json: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try ClientMessage.parse(json), json, file: file, line: line) { error in
            XCTAssertEqual((error as? WireError)?.code, "bad_msg", json, file: file, line: line)
        }
    }

    func testClientPasteVectors() throws {
        XCTAssertEqual(try ClientMessage.parse(#"{"t":"paste","n":7,"ids":["AAAAAAAAAAAAAAAAAAAAAA"]}"#),
                       .paste(n: 7, ids: [idA]))
        XCTAssertEqual(try ClientMessage.parse(#"{"t":"paste","n":4294967295,"ids":["AAAAAAAAAAAAAAAAAAAAAA","BBBBBBBBBBBBBBBBBBBBBB"]}"#),
                       .paste(n: 4_294_967_295, ids: [idA, idB]))
        let message = try ClientMessage.parse(#"{"t":"paste","n":0,"ids":["AAAAAAAAAAAAAAAAAAAAAA"]}"#)
        XCTAssertEqual("\(message.typeName)", "paste")
        XCTAssertTrue(message.isUserActivity)
    }

    func testClientPasteRangeChecks() throws {
        func paste(n: String = "1", ids: [String]) -> String {
            #"{"t":"paste","n":\#(n),"ids":[\#(ids.map { "\"\($0)\"" }.joined(separator: ","))]}"#
        }
        let sixteen = (0..<16).map { String(format: "%022d", $0) }
        XCTAssertEqual(try ClientMessage.parse(paste(ids: sixteen)), .paste(n: 1, ids: sixteen))
        assertBad(paste(ids: []))
        assertBad(paste(ids: sixteen + [idA]))
        assertBad(paste(ids: [idA, idA]))
        assertBad(paste(ids: [String(idA.dropLast())]))
        assertBad(paste(ids: [idA + "A"]))
        assertBad(paste(ids: [String(repeating: "A", count: 21) + "="]))
        assertBad(paste(ids: [String(repeating: "A", count: 21) + "/"]))
        assertBad(paste(ids: [String(repeating: "A", count: 21) + "\u{e9}"]))
        assertBad(paste(ids: ["../" + String(repeating: "A", count: 19)]))
        assertBad(#"{"t":"paste","n":1,"ids":[7]}"#)
        assertBad(#"{"t":"paste","n":1,"ids":"AAAAAAAAAAAAAAAAAAAAAA"}"#)
        assertBad(#"{"t":"paste","n":1}"#)
        assertBad(#"{"t":"paste","ids":["AAAAAAAAAAAAAAAAAAAAAA"]}"#)
        assertBad(paste(n: "-1", ids: [idA]))
        assertBad(paste(n: "4294967296", ids: [idA]))
        assertBad(paste(n: "1.5", ids: [idA]))
        assertBad(paste(n: "\"1\"", ids: [idA]))
    }

    func testServerVectors() {
        XCTAssertEqual(ServerMessage.paste(n: 7, ok: true, why: nil).json(), #"{"t":"paste","n":7,"ok":true}"#)
        XCTAssertEqual(ServerMessage.paste(n: 7, ok: false, why: .badUpload).json(),
                       #"{"t":"paste","n":7,"ok":false,"why":"bad_upload"}"#)
        XCTAssertEqual(ServerMessage.clip(.init(id: 3, content: .text("a <b> & c\nd"))).json(),
                       #"{"t":"clip","id":3,"kind":"text","s":"a \u003cb\u003e \u0026 c\nd"}"#)
        XCTAssertEqual(ServerMessage.clip(.init(id: 4, content: .image(size: 68, tok: tokA))).json(),
                       #"{"t":"clip","id":4,"kind":"image","size":68,"tok":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"}"#)
        let files = [ServerMessage.ClipFile(name: "a b.txt", size: 12, tok: tokA),
                     ServerMessage.ClipFile(name: "\u{62A5}\u{544A}.pdf", size: 3, tok: tokB)]
        XCTAssertEqual(ServerMessage.clip(.init(id: 5, content: .files(files, skipped: 1))).json(),
                       "{\"t\":\"clip\",\"id\":5,\"kind\":\"files\",\"files\":[{\"name\":\"a b.txt\",\"size\":12,\"tok\":\"\(tokA)\"},"
                       + "{\"name\":\"\u{62A5}\u{544A}.pdf\",\"size\":3,\"tok\":\"\(tokB)\"}],\"skipped\":1}")
        XCTAssertEqual(ServerMessage.note(.init(kind: .clip, why: .clipConcealed)).json(),
                       #"{"t":"note","kind":"clip","why":"clip_concealed","n":1}"#)
    }

    /// The vectors above are the block of T4.5 in docs/transfer.md, the artifact this codec shares
    /// with `Web/proto.js` (whose test reads the same block). A change on either side that is not
    /// made in the specification fails here or there.
    func testTheVectorsAreTheSpecificationsBlock() throws {
        let spec = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("docs/transfer.md")
        let text = try String(contentsOf: spec, encoding: .utf8)
        let section = try XCTUnwrap(text.range(of: "### T4.5 Wire vectors"))
        var clientLines: [String] = [], serverLines: [String] = []
        for line in text[section.upperBound...].split(separator: "\n").prefix(20) {
            if line.hasPrefix("C->S  ") { clientLines.append(String(line.dropFirst(6))) }
            if line.hasPrefix("S->C  ") { serverLines.append(String(line.dropFirst(6))) }
        }
        XCTAssertEqual(clientLines.count, 2)
        XCTAssertEqual(clientLines.map { try? ClientMessage.parse($0) },
                       [.paste(n: 7, ids: [idA]), .paste(n: 4_294_967_295, ids: [idA, idB])])
        let files = [ServerMessage.ClipFile(name: "a b.txt", size: 12, tok: tokA),
                     ServerMessage.ClipFile(name: "\u{62A5}\u{544A}.pdf", size: 3, tok: tokB)]
        XCTAssertEqual(serverLines, [
            ServerMessage.paste(n: 7, ok: true, why: nil).json(),
            ServerMessage.paste(n: 7, ok: false, why: .badUpload).json(),
            ServerMessage.clip(.init(id: 3, content: .text("a <b> & c\nd"))).json(),
            ServerMessage.clip(.init(id: 4, content: .image(size: 68, tok: tokA))).json(),
            ServerMessage.clip(.init(id: 5, content: .files(files, skipped: 1))).json(),
            ServerMessage.note(.init(kind: .clip, why: .clipConcealed)).json(),
        ])
    }

    func testHelloCarriesTheNewMembers() {
        let hello = ServerMessage.hello(.init(
            role: .control, target: .init(name: "Fixture", bundle: "dev.keyhole.fixture"), conn: .loopback,
            caps: .init(input: true, drag: true, clipOut: true, upload: true),
            limits: .init(maxFps: 30, maxKbps: 12000, maxScale: 2, maxTransfer: 5 * 1024 * 1024),
            chords: []))
        let json = hello.json()
        XCTAssertTrue(json.contains(#""copy":false,"clipOut":true,"upload":true},"limits":{"maxText":4096,"maxFps":30,"maxKbps":12000,"maxScale":2,"maxTransfer":5242880}"#), json)
        // The vector of T4.5: the defaults.
        let plain = ServerMessage.hello(.init(
            role: .control, target: .init(name: "Fixture", bundle: "dev.keyhole.fixture"), conn: .loopback,
            caps: .init(input: true, drag: true), limits: .init(maxFps: 30, maxKbps: 12000, maxScale: 2), chords: []))
        XCTAssertTrue(plain.json().contains(#""caps":{"input":true,"rightClick":false,"hover":false,"takeover":false,"drag":true,"pointerMods":false,"paste":false,"copy":false,"clipOut":false,"upload":false},"limits":{"maxText":4096,"maxFps":30,"maxKbps":12000,"maxScale":2,"maxTransfer":104857600}"#), plain.json())
    }

    func testNoteKindsAndReasonsRoundTrip() {
        XCTAssertEqual(NoteKind(rawValue: "clip"), .clip)
        XCTAssertEqual(NoteKind(rawValue: "paste"), .paste)
        let reasons: [(NoteReason, String)] = [
            (.clipConcealed, "clip_concealed"), (.clipDenied, "clip_denied"), (.clipTooLarge, "clip_too_large"),
            (.clipUnreadable, "clip_unreadable"), (.clipRefused, "clip_refused"), (.clipUnsupported, "clip_unsupported"),
            (.badUpload, "bad_upload"), (.badImage, "bad_image"), (.pasteBusy, "paste_busy"),
        ]
        for (reason, text) in reasons {
            XCTAssertEqual(reason.rawValue, text)
            XCTAssertEqual(NoteReason(rawValue: text), reason)
            XCTAssertEqual(ServerMessage.note(.init(kind: .clip, why: reason)).json(),
                           #"{"t":"note","kind":"clip","why":"\#(text)","n":1}"#)
            XCTAssertEqual(reason.hidingPresence(true), reason, "transfer reasons say nothing about presence")
        }
    }

    func testHidePresenceSubstitutionInPasteWhy() {
        XCTAssertEqual(ServerMessage.paste(n: 1, ok: false, why: NoteReason.locked.hidingPresence(true)).json(),
                       #"{"t":"paste","n":1,"ok":false,"why":"busy"}"#)
        XCTAssertEqual(ServerMessage.paste(n: 1, ok: false, why: NoteReason.localUserActive.hidingPresence(true)).json(),
                       #"{"t":"paste","n":1,"ok":false,"why":"busy"}"#)
        XCTAssertEqual(ServerMessage.paste(n: 1, ok: false, why: NoteReason.locked.hidingPresence(false)).json(),
                       #"{"t":"paste","n":1,"ok":false,"why":"locked"}"#)
    }

    func testIdsAndTokens() {
        for _ in 0..<50 {
            let id = TransferName.newUploadId(), token = TransferName.newToken()
            XCTAssertEqual(id.utf8.count, 22)
            XCTAssertEqual(token.utf8.count, 43)
            XCTAssertTrue(TransferName.isUploadId(id))
            XCTAssertTrue(TransferName.isToken(token))
            XCTAssertFalse(TransferName.isToken(id))
            XCTAssertFalse(TransferName.isUploadId(token))
        }
        XCTAssertNotEqual(TransferName.newToken(), TransferName.newToken())
        XCTAssertFalse(TransferName.isUploadId("out"))
        XCTAssertFalse(TransferName.isUploadId(".part"))
        XCTAssertFalse(TransferName.isToken(String(repeating: "A", count: 42) + "."))
        XCTAssertTrue(TransferName.constantTimeEqual(tokA, tokA))
        XCTAssertFalse(TransferName.constantTimeEqual(tokA, tokB))
        XCTAssertFalse(TransferName.constantTimeEqual(tokA, String(tokA.dropLast())))
    }
}

final class TransferConfigTests: XCTestCase {
    private func config(_ args: [String]) throws -> Config {
        try Config.load(flags: try ArgParser.parse(["serve", "--target", "com.example.App"] + args).flags, environment: [:]) { _ in nil }
    }

    private func error(_ args: [String]) -> String? {
        do {
            _ = try config(args)
            return nil
        } catch {
            return "\(error)"
        }
    }

    func testDefaultsAreOff() throws {
        let c = try config([])
        XCTAssertFalse(c.allowClipboardOut)
        XCTAssertFalse(c.allowUpload)
        XCTAssertFalse(c.clipboardOutEnabled)
        XCTAssertFalse(c.uploadEnabled)
        XCTAssertEqual(c.transferMaxMB, 100)
        XCTAssertEqual(c.transferQuotaMB, 1024)
        XCTAssertEqual(c.transferMaxBytes, 104_857_600)
        XCTAssertNil(c.testPasteboard)
        XCTAssertFalse(c.riskFlags.contains("allow-upload"))
    }

    func testFlagsAndSizes() throws {
        let c = try config(["--allow-clipboard-out", "--allow-upload", "--transfer-max-mb", "5", "--transfer-quota-mb", "10"])
        XCTAssertTrue(c.clipboardOutEnabled)
        XCTAssertTrue(c.uploadEnabled)
        XCTAssertEqual(c.transferMaxBytes, 5 * 1024 * 1024)
        XCTAssertEqual(c.transferQuotaBytes, 10 * 1024 * 1024)
        XCTAssertEqual(Array(c.riskFlags.suffix(2)), ["allow-clipboard-out", "allow-upload"])
        XCTAssertEqual(try config(["--allow-upload"]).riskFlags, ["allow-upload"])
        XCTAssertEqual(try config(["--allow-upload", "--transfer-max-mb", "900"]).transferMaxMB, 900)
        XCTAssertEqual(try config(["--allow-upload", "--transfer-max-mb", "1", "--transfer-quota-mb", "1"]).transferQuotaMB, 1)
        XCTAssertEqual(try config(["--allow-upload", "--transfer-quota-mb", "102400"]).transferQuotaMB, 102_400)
    }

    func testRanges() {
        for bad in ["0", "901", "-1", "x", "1.5"] {
            XCTAssertNotNil(error(["--allow-upload", "--transfer-max-mb", bad]), bad)
        }
        for bad in ["0", "102401", "x"] {
            XCTAssertNotNil(error(["--allow-upload", "--transfer-quota-mb", bad]), bad)
        }
        XCTAssertEqual(error(["--allow-upload", "--transfer-max-mb", "200", "--transfer-quota-mb", "199"]),
                       error(["--allow-clipboard-out", "--transfer-max-mb", "200", "--transfer-quota-mb", "199"]))
        XCTAssertTrue(error(["--allow-upload", "--transfer-max-mb", "200", "--transfer-quota-mb", "199"])?
            .contains("--transfer-quota-mb: must be at least --transfer-max-mb (200)") ?? false)
        // The default maximum counts too.
        XCTAssertTrue(error(["--allow-upload", "--transfer-quota-mb", "50"])?.contains("must be at least --transfer-max-mb (100)") ?? false)
    }

    func testSizeOptionsNeedAFlag() {
        XCTAssertTrue(error(["--transfer-max-mb", "5"])?.contains("--transfer-max-mb needs --allow-clipboard-out or --allow-upload") ?? false)
        XCTAssertTrue(error(["--transfer-quota-mb", "500"])?.contains("--transfer-quota-mb needs --allow-clipboard-out or --allow-upload") ?? false)
    }

    func testViewOnlySwitchesBothOffAndSaysSo() throws {
        let c = try config(["--view-only", "--allow-clipboard-out", "--allow-upload"])
        XCTAssertTrue(c.allowUpload)
        XCTAssertFalse(c.uploadEnabled)
        XCTAssertFalse(c.clipboardOutEnabled)
        XCTAssertTrue(c.warnings.contains("--view-only is set; input options have no effect"))
        XCTAssertFalse(c.warnings.contains { $0.contains("Cmd+C") })
        XCTAssertTrue(try config(["--view-only", "--allow-upload"]).warnings.contains { $0.contains("--view-only is set") })
        XCTAssertTrue(try config(["--view-only", "--allow-clipboard-out"]).warnings.contains { $0.contains("--view-only is set") })
    }

    func testTheAllowCopyWarning() throws {
        let text = "Cmd+C is still refused (--allow-copy is off); only copies made with the pointer are offered"
        XCTAssertTrue(try config(["--allow-clipboard-out"]).warnings.contains(text))
        XCTAssertFalse(try config(["--allow-clipboard-out", "--allow-copy"]).warnings.contains(text))
        XCTAssertFalse(try config(["--allow-upload"]).warnings.contains(text))
    }

    func testTestPasteboardNeedsTestHooks() throws {
        XCTAssertTrue(error(["--allow-upload", "--test-pasteboard", "dev.keyhole.test.x"])?.contains("--test-pasteboard needs --test-hooks") ?? false)
        let c = try config(["--allow-upload", "--test-hooks", "--test-pasteboard", "dev.keyhole.test.x_1-2"])
        XCTAssertEqual(c.testPasteboard, "dev.keyhole.test.x_1-2")
        XCTAssertNotNil(error(["--test-hooks", "--test-pasteboard", "bad name"]))
        XCTAssertNotNil(error(["--test-hooks", "--test-pasteboard", "a/b"]))
    }

    func testHelpText() {
        for name in ["allow-clipboard-out", "allow-upload", "transfer-max-mb", "transfer-quota-mb"] {
            XCTAssertTrue(ArgParser.usage.contains("--\(name)"), name)
            XCTAssertFalse(ArgParser.spec(named: name)?.help.isEmpty ?? true, name)
        }
        XCTAssertFalse(ArgParser.usage.contains("test-pasteboard"), "a test aid is not advertised")
    }

    func testEnvironmentNames() throws {
        let c = try Config.load(flags: try ArgParser.parse(["serve", "--target", "com.example.App"]).flags,
                                environment: ["KEYHOLE_ALLOW_UPLOAD": "1", "KEYHOLE_TRANSFER_MAX_MB": "7"]) { _ in nil }
        XCTAssertTrue(c.allowUpload)
        XCTAssertEqual(c.transferMaxMB, 7)
    }
}

final class TransferNameTests: XCTestCase {
    func testSanitisingVectors() {
        let vectors: [(String, String)] = [
            ("a.txt", "a.txt"),
            ("../../etc/passwd", "_.._etc_passwd"),
            (".bashrc", "bashrc"),
            ("  x  ", "x"),
            ("a\u{202E}gnp.exe", "agnp.exe"),
            ("C:\\dir\\f.txt", "C__dir_f.txt"),
            ("", "upload"),
            ("...", "upload"),
            (String(repeating: "\u{e9}", count: 300) + ".pdf", String(repeating: "\u{e9}", count: 125) + ".pdf"),
        ]
        for (input, output) in vectors {
            XCTAssertEqual(TransferName.sanitize(input), output, input.prefix(20).description)
        }
        XCTAssertEqual(TransferName.sanitize(String(repeating: "\u{e9}", count: 300) + ".pdf").utf8.count, 254)
    }

    func testSanitisingRules() {
        // NFC.
        XCTAssertEqual(Array(TransferName.sanitize("e\u{301}.txt").unicodeScalars), Array("\u{e9}.txt".unicodeScalars))
        // Controls, bidirectional controls and the byte-order mark go.
        XCTAssertEqual(TransferName.sanitize("a\u{0}b\u{1F}c\u{7F}d\u{9F}e\u{200E}f\u{200F}g\u{2066}h\u{2069}i\u{FEFF}j\nk"), "abcdefghijk")
        XCTAssertEqual(TransferName.sanitize(" . .. hidden"), "hidden")
        XCTAssertEqual(TransferName.sanitize("\t\n"), "upload")
        XCTAssertEqual(TransferName.sanitize("a/b\\c:d"), "a_b_c_d")
        XCTAssertEqual(TransferName.sanitize("\u{62A5}\u{544A} 2.bin"), "\u{62A5}\u{544A} 2.bin")
        // An "extension" longer than 16 bytes is not one: the whole name is cut.
        let long = String(repeating: "a", count: 250) + "." + String(repeating: "b", count: 30)
        XCTAssertEqual(TransferName.sanitize(long).utf8.count, 255)
        XCTAssertTrue(TransferName.sanitize(String(repeating: "a", count: 300) + ".tar").hasSuffix(".tar"))
        XCTAssertEqual(TransferName.sanitize(String(repeating: "a", count: 300) + ".tar").utf8.count, 255)
        // Never cut inside a character.
        let emoji = String(repeating: "\u{1F600}", count: 100)
        let cut = TransferName.sanitize(emoji)
        XCTAssertLessThanOrEqual(cut.utf8.count, 255)
        XCTAssertEqual(cut.utf8.count % 4, 0)
        for name in ["a.txt", "..", "a/b", String(repeating: "x", count: 999), "\u{202E}", " . "] {
            let clean = TransferName.sanitize(name)
            XCTAssertFalse(clean.isEmpty)
            XCTAssertFalse(clean.hasPrefix("."))
            XCTAssertFalse(clean.contains("/"))
            XCTAssertLessThanOrEqual(clean.utf8.count, 255)
            XCTAssertEqual(TransferName.sanitize(clean), clean, "sanitising is idempotent")
        }
    }

    func testContentDisposition() {
        XCTAssertEqual(TransferName.asciiFallback("a b-c_d.TXT"), "a b-c_d.TXT")
        XCTAssertEqual(TransferName.asciiFallback("a\"b;c\\d.txt"), "a_b_c_d.txt")
        XCTAssertEqual(TransferName.asciiFallback("\u{62A5}.pdf"), "___.pdf")
        XCTAssertEqual(TransferName.rfc5987("a b.txt"), "a%20b.txt")
        XCTAssertEqual(TransferName.rfc5987("\u{62A5}\u{544A}.pdf"), "%E6%8A%A5%E5%91%8A.pdf")
        XCTAssertEqual(TransferName.rfc5987("a'b(c)*d%e\"f"), "a%27b%28c%29%2Ad%25e%22f")
        XCTAssertEqual(TransferName.rfc5987("!#$&+-.^_`|~"), "!#$&+-.^_`|~")
        XCTAssertEqual(TransferName.contentDisposition("a b.txt"), "attachment; filename=\"a b.txt\"; filename*=UTF-8''a%20b.txt")
        XCTAssertEqual(TransferName.contentDisposition("\u{62A5}\u{544A}.pdf"),
                       "attachment; filename=\"______.pdf\"; filename*=UTF-8''%E6%8A%A5%E5%91%8A.pdf")
        // A hostile name cannot break out of the header.
        let hostile = TransferName.contentDisposition("x\"\r\nSet-Cookie: a=b")
        XCTAssertFalse(hostile.contains("\r"))
        XCTAssertFalse(hostile.contains("\n"))
        XCTAssertEqual(hostile.filter { $0 == "\"" }.count, 2)
        XCTAssertEqual(TransferName.imageName, "image.png")
    }

    func testPercentDecodingOfTheName() {
        XCTAssertEqual(TransferName.decodeQueryName("a.txt"), "a.txt")
        XCTAssertEqual(TransferName.decodeQueryName("a%20b.txt"), "a b.txt")
        XCTAssertEqual(TransferName.decodeQueryName("%E6%8A%A5%e5%91%8a.pdf"), "\u{62A5}\u{544A}.pdf")
        XCTAssertEqual(TransferName.decodeQueryName("a+b"), "a+b", "a plus sign is a plus sign")
        XCTAssertNil(TransferName.decodeQueryName(""))
        XCTAssertNil(TransferName.decodeQueryName("%"))
        XCTAssertNil(TransferName.decodeQueryName("%4"))
        XCTAssertNil(TransferName.decodeQueryName("a%zz"))
        XCTAssertNil(TransferName.decodeQueryName("%FF"), "not UTF-8")
        XCTAssertNil(TransferName.decodeQueryName("%C3"), "truncated UTF-8")
        XCTAssertNil(TransferName.decodeQueryName("%C0%AF"), "overlong")
        XCTAssertNil(TransferName.decodeQueryName("%ED%A0%80"), "a surrogate")
        XCTAssertNil(TransferName.decodeQueryName("a%00b"), "a NUL byte")
        // A leading byte order mark is valid UTF-8 and must survive decoding (sanitising removes it).
        XCTAssertEqual(TransferName.decodeQueryName("%EF%BB%BF%E2%80%8F"), "\u{FEFF}\u{200F}")
        XCTAssertEqual(TransferName.decodeQueryName("%EF%BB%BFa.txt").map(TransferName.sanitize), "a.txt")
        XCTAssertEqual(TransferName.decodeQueryName(String(repeating: "a", count: 255))?.utf8.count, 255)
        XCTAssertNil(TransferName.decodeQueryName(String(repeating: "a", count: 256)))
        XCTAssertNil(TransferName.decodeQueryName(String(repeating: "%C3%A9", count: 128)), "256 bytes decoded")
        XCTAssertNotNil(TransferName.decodeQueryName(String(repeating: "%C3%A9", count: 127)))
    }

    func testRawQuery() {
        XCTAssertEqual(TransferName.rawQuery("kind=file&name=a%20b"), ["kind": "file", "name": "a%20b"])
        XCTAssertEqual(TransferName.rawQuery(""), [:])
        XCTAssertNil(TransferName.rawQuery("kind=file&kind=image"), "a repeated parameter")
        XCTAssertNil(TransferName.rawQuery("kind"))
    }

    func testImageUploadName() {
        XCTAssertEqual(TransferName.imageUploadName(unixTime: 0), "image-19700101-000000.png")
        XCTAssertEqual(TransferName.imageUploadName(unixTime: 1_700_000_000), "image-20231114-221320.png")
    }
}

final class TransferHTTPParserTests: XCTestCase {
    private let head = "POST /transfer/put?kind=file&name=a HTTP/1.1\r\nHost: a\r\nContent-Length: 10\r\n\r\n"

    func testHeadFirstDeliversTheHeadBeforeAnyBodyByte() {
        var parser = HTTPRequestParser(headFirst: true)
        guard case .head(let request, let length) = parser.feed(Data((head + "0123").utf8)) else { return XCTFail("no head") }
        XCTAssertEqual(request.path, "/transfer/put")
        XCTAssertEqual(request.query, "kind=file&name=a")
        XCTAssertEqual(length, 10)
        XCTAssertTrue(request.body.isEmpty)
        // Nothing more happens until the owner decides.
        XCTAssertEqual(parser.feed(Data()), .needMore)
        XCTAssertEqual(parser.feed(Data("45".utf8)), .needMore)
    }

    func testHeadWithoutLength() {
        var parser = HTTPRequestParser(headFirst: true)
        guard case .head(_, let length) = parser.feed(Data("POST /transfer/put HTTP/1.1\r\nHost: a\r\n\r\n".utf8)) else { return XCTFail("no head") }
        XCTAssertNil(length)
        guard case .request(let request) = parser.continueBuffered() else { return XCTFail("no request") }
        XCTAssertTrue(request.body.isEmpty)
    }

    func testBufferedContinuationBehavesAsBefore() {
        var parser = HTTPRequestParser(headFirst: true)
        guard case .head = parser.feed(Data("POST /login HTTP/1.1\r\nHost: a\r\nContent-Length: 4\r\n\r\nab".utf8)) else { return XCTFail("no head") }
        XCTAssertEqual(parser.continueBuffered(), .needMore)
        guard case .request(let request) = parser.feed(Data("cdGET / HTTP/1.1\r\nHost: a\r\n\r\n".utf8)) else { return XCTFail("no request") }
        XCTAssertEqual(String(decoding: request.body, as: UTF8.self), "abcd")
        // The pipelined request comes out as a head again.
        guard case .head(let next, let length) = parser.feed(Data()) else { return XCTFail("no second head") }
        XCTAssertEqual(next.method, .get)
        XCTAssertNil(length)
        guard case .request = parser.continueBuffered() else { return XCTFail("no second request") }
    }

    func testTheBufferedLimitIsUnchangedForOtherRoutes() {
        for path in ["/login", "/logout", "/no/such/path"] {
            var parser = HTTPRequestParser(headFirst: true)
            let text = "POST \(path) HTTP/1.1\r\nHost: a\r\nContent-Length: \(WireLimits.maxHTTPBody + 1)\r\n\r\n"
            guard case .head(_, let length) = parser.feed(Data(text.utf8)) else { return XCTFail("no head for \(path)") }
            XCTAssertEqual(length, WireLimits.maxHTTPBody + 1)
            XCTAssertEqual(parser.continueBuffered(), .error(.bodyTooLarge), path)

            var exact = HTTPRequestParser(headFirst: true)
            let ok = "POST \(path) HTTP/1.1\r\nHost: a\r\nContent-Length: \(WireLimits.maxHTTPBody)\r\n\r\n"
            guard case .head = exact.feed(Data(ok.utf8)) else { return XCTFail("no head") }
            XCTAssertEqual(exact.continueBuffered(), .needMore)
            guard case .request(let request) = exact.feed(Data(count: WireLimits.maxHTTPBody)) else { return XCTFail("no request") }
            XCTAssertEqual(request.body.count, WireLimits.maxHTTPBody)
        }
        XCTAssertEqual(WireLimits.maxHTTPBody, 8192)
        // Without the mode nothing changed either.
        var plain = HTTPRequestParser()
        XCTAssertEqual(plain.feed(Data("POST /login HTTP/1.1\r\nHost: a\r\nContent-Length: 8193\r\n\r\n".utf8)), .error(.bodyTooLarge))
    }

    func testStreamedBodyWithExactLength() {
        var parser = HTTPRequestParser(headFirst: true)
        guard case .head = parser.feed(Data((head + "0123").utf8)) else { return XCTFail("no head") }
        parser.continueStreamed()
        XCTAssertEqual(parser.streamRemaining, 10)
        XCTAssertEqual(parser.feed(Data()), .body(Data("0123".utf8), last: false))
        XCTAssertEqual(parser.feed(Data()), .needMore)
        XCTAssertEqual(parser.feed(Data("45".utf8)), .body(Data("45".utf8), last: false))
        XCTAssertEqual(parser.feed(Data("6789".utf8)), .body(Data("6789".utf8), last: true))
        XCTAssertEqual(parser.streamRemaining, 0)
        XCTAssertEqual(parser.feed(Data()), .needMore)
    }

    func testStreamedBodyLeavesTheNextRequestAlone() {
        var parser = HTTPRequestParser(headFirst: true)
        guard case .head = parser.feed(Data((head + "0123456789GET /x HTTP/1.1\r\nHost: a\r\n\r\n").utf8)) else { return XCTFail("no head") }
        parser.continueStreamed()
        XCTAssertEqual(parser.feed(Data()), .body(Data("0123456789".utf8), last: true))
        guard case .head(let next, _) = parser.feed(Data()) else { return XCTFail("the next request was eaten") }
        XCTAssertEqual(next.path, "/x")
    }

    func testStreamedBodyComesInBoundedPieces() {
        let size = WireLimits.transferChunk * 2 + 5
        var parser = HTTPRequestParser(headFirst: true)
        let text = "POST /transfer/put HTTP/1.1\r\nHost: a\r\nContent-Length: \(size)\r\n\r\n"
        guard case .head = parser.feed(Data(text.utf8)) else { return XCTFail("no head") }
        parser.continueStreamed()
        var pieces: [Int] = []
        var result = parser.feed(Data(repeating: 7, count: size))
        var done = false
        while case .body(let data, let last) = result {
            XCTAssertLessThanOrEqual(data.count, WireLimits.transferChunk)
            pieces.append(data.count)
            done = last
            if last { break }
            result = parser.feed(Data())
        }
        XCTAssertTrue(done)
        XCTAssertEqual(pieces.reduce(0, +), size)
        XCTAssertEqual(pieces.count, 3)
    }

    func testEarlyCloseLeavesTheBodyIncomplete() {
        var parser = HTTPRequestParser(headFirst: true)
        guard case .head = parser.feed(Data((head + "01234").utf8)) else { return XCTFail("no head") }
        parser.continueStreamed()
        XCTAssertEqual(parser.feed(Data()), .body(Data("01234".utf8), last: false))
        // The connection ends here: the owner sees that 5 bytes never came.
        XCTAssertEqual(parser.feed(Data()), .needMore)
        XCTAssertEqual(parser.streamRemaining, 5)
    }

    func testAZeroLengthStreamedBodyEndsAtOnce() {
        var parser = HTTPRequestParser(headFirst: true)
        guard case .head(_, let length) = parser.feed(Data("POST /transfer/put HTTP/1.1\r\nHost: a\r\nContent-Length: 0\r\n\r\nGET / HTTP/1.1\r\nHost: a\r\n\r\n".utf8)) else { return XCTFail("no head") }
        XCTAssertEqual(length, 0)
        parser.continueStreamed()
        guard case .head = parser.feed(Data()) else { return XCTFail("no next head") }
    }

    func testContentLengthRulesAreUnchanged() {
        func result(_ lines: String) -> ParseResult {
            var parser = HTTPRequestParser(headFirst: true)
            return parser.feed(Data("POST /transfer/put HTTP/1.1\r\nHost: a\r\n\(lines)\r\n".utf8))
        }
        XCTAssertEqual(result("Content-Length: 1\r\nContent-Length: 1\r\n"), .error(.badRequest(.duplicateContentLength)))
        XCTAssertEqual(result("Content-Length: +1\r\n"), .error(.badRequest(.contentLengthSyntax)))
        XCTAssertEqual(result("Content-Length: 1, 1\r\n"), .error(.badRequest(.contentLengthSyntax)))
        XCTAssertEqual(result("Content-Length: 0x10\r\n"), .error(.badRequest(.contentLengthSyntax)))
        XCTAssertEqual(result("Transfer-Encoding: chunked\r\n"), .error(.badRequest(.transferEncoding)))
        // More than nine digits never reaches a route.
        XCTAssertEqual(result("Content-Length: 1000000000\r\n"), .error(.bodyTooLarge))
        guard case .head(_, let length) = result("Content-Length: 943718400\r\n") else { return XCTFail("900 MiB must reach the route") }
        XCTAssertEqual(length, 943_718_400)
        var get = HTTPRequestParser(headFirst: true)
        XCTAssertEqual(get.feed(Data("GET /transfer/get/x HTTP/1.1\r\nHost: a\r\nContent-Length: 1\r\n\r\n".utf8)), .error(.badRequest(.bodyOnGet)))
    }
}
