import XCTest
@testable import KeyholeCore

final class HTTPParserTests: XCTestCase {
    private func feedAll(_ text: String, maxHead: Int = WireLimits.maxHTTPHead, maxBody: Int = WireLimits.maxHTTPBody) -> ParseResult {
        var parser = HTTPRequestParser(maxHead: maxHead, maxBody: maxBody)
        return parser.feed(Data(text.utf8))
    }

    private func assertBad(_ text: String, _ reason: BadRequestReason, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(feedAll(text), .error(.badRequest(reason)), file: file, line: line)
    }

    func testSimpleGet() {
        let result = feedAll("GET /index.html?codec=jpeg&x=1 HTTP/1.1\r\nHost: localhost:8787\r\nAccept: */*\r\n\r\n")
        guard case .request(let r) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(r.method, .get)
        XCTAssertEqual(r.target, "/index.html?codec=jpeg&x=1")
        XCTAssertEqual(r.path, "/index.html")
        XCTAssertEqual(r.query, "codec=jpeg&x=1")
        XCTAssertEqual(r.headers["host"], "localhost:8787")
        XCTAssertEqual(r.headers["HOST"], "localhost:8787")
        XCTAssertEqual(r.headers["accept"], "*/*")
        XCTAssertNil(r.headers["missing"])
        XCTAssertTrue(r.body.isEmpty)
        XCTAssertFalse(r.wantsClose)
    }

    func testPostWithBody() {
        let result = feedAll("POST /login HTTP/1.1\r\nHost: a\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: 13\r\n\r\npassword=abcd")
        guard case .request(let r) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(r.method, .post)
        XCTAssertEqual(String(decoding: r.body, as: UTF8.self), "password=abcd")
    }

    func testHeadAndPostWithoutLength() {
        guard case .request(let head) = feedAll("HEAD / HTTP/1.1\r\nHost: a\r\n\r\n") else { return XCTFail() }
        XCTAssertEqual(head.method, .head)
        guard case .request(let post) = feedAll("POST /logout HTTP/1.1\r\nHost: a\r\n\r\n") else { return XCTFail() }
        XCTAssertTrue(post.body.isEmpty)
        guard case .request(let zero) = feedAll("GET / HTTP/1.1\r\nHost: a\r\nContent-Length: 0\r\n\r\n") else { return XCTFail() }
        XCTAssertEqual(zero.method, .get)
    }

    func testByteAtATimeDelivery() {
        let text = "POST /login HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\n\r\nhello"
        var parser = HTTPRequestParser()
        let bytes = Array(text.utf8)
        for (i, b) in bytes.enumerated() {
            let result = parser.feed(Data([b]))
            if i < bytes.count - 1 {
                XCTAssertEqual(result, .needMore, "byte \(i)")
            } else {
                guard case .request(let r) = result else { return XCTFail("\(result)") }
                XCTAssertEqual(String(decoding: r.body, as: UTF8.self), "hello")
            }
        }
        XCTAssertEqual(parser.phase, .idle)
    }

    func testPhases() {
        var parser = HTTPRequestParser()
        XCTAssertEqual(parser.phase, .idle)
        XCTAssertEqual(parser.feed(Data("POST / HT".utf8)), .needMore)
        XCTAssertEqual(parser.phase, .head)
        XCTAssertEqual(parser.feed(Data("TP/1.1\r\nHost: a\r\nContent-Length: 3\r\n\r\nab".utf8)), .needMore)
        XCTAssertEqual(parser.phase, .body)
        guard case .request = parser.feed(Data("c".utf8)) else { return XCTFail() }
        XCTAssertEqual(parser.phase, .idle)
    }

    func testPipelinedRequestsComeOutOneAtATime() {
        var parser = HTTPRequestParser()
        let two = "GET /a HTTP/1.1\r\nHost: a\r\n\r\nGET /b HTTP/1.1\r\nHost: a\r\n\r\n"
        guard case .request(let first) = parser.feed(Data(two.utf8)) else { return XCTFail() }
        XCTAssertEqual(first.path, "/a")
        guard case .request(let second) = parser.feed(Data()) else { return XCTFail() }
        XCTAssertEqual(second.path, "/b")
        XCTAssertEqual(parser.feed(Data()), .needMore)
    }

    func testBodyIsNotParsedAsASecondRequest() {
        // The classic smuggling shape: the body looks like a request.
        var parser = HTTPRequestParser()
        let text = "POST /login HTTP/1.1\r\nHost: a\r\nContent-Length: 29\r\n\r\nGET /ws HTTP/1.1\r\nHost: a\r\n\r\n"
        guard case .request(let r) = parser.feed(Data(text.utf8)) else { return XCTFail() }
        XCTAssertEqual(r.body.count, 29)
        XCTAssertEqual(parser.feed(Data()), .needMore)
        XCTAssertEqual(parser.bufferedCount, 0)
    }

    func testLeadingEmptyLinesAreTolerated() {
        guard case .request(let r) = feedAll("\r\n\r\nGET / HTTP/1.1\r\nHost: a\r\n\r\n") else { return XCTFail() }
        XCTAssertEqual(r.path, "/")
    }

    func testTakeRemainderHandsOverBytesAfterTheUpgradeRequest() {
        var parser = HTTPRequestParser()
        let text = "GET /ws HTTP/1.1\r\nHost: a\r\n\r\n"
        guard case .request = parser.feed(Data(text.utf8) + Data([0x81, 0x80, 1, 2, 3, 4])) else { return XCTFail() }
        XCTAssertEqual([UInt8](parser.takeRemainder()), [0x81, 0x80, 1, 2, 3, 4])
        XCTAssertEqual(parser.bufferedCount, 0)
    }

    // MARK: Strictness (design 5.1)

    func testTransferEncodingIsAlwaysRefused() {
        assertBad("POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n", .transferEncoding)
        assertBad("POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: identity\r\nContent-Length: 0\r\n\r\n", .transferEncoding)
        assertBad("GET / HTTP/1.1\r\nHost: a\r\ntransfer-encoding:\r\n\r\n", .transferEncoding)
    }

    func testContentLengthRules() {
        assertBad("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 1\r\nContent-Length: 1\r\n\r\na", .duplicateContentLength)
        assertBad("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\nab", .duplicateContentLength)
        assertBad("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: +1\r\n\r\na", .contentLengthSyntax)
        assertBad("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: -1\r\n\r\n", .contentLengthSyntax)
        assertBad("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 0x10\r\n\r\n", .contentLengthSyntax)
        assertBad("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 1,1\r\n\r\na", .contentLengthSyntax)
        assertBad("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 1 1\r\n\r\na", .contentLengthSyntax)
        assertBad("POST / HTTP/1.1\r\nHost: a\r\nContent-Length:\r\n\r\n", .contentLengthSyntax)
        assertBad("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 1.0\r\n\r\na", .contentLengthSyntax)
    }

    func testBodyOnGetOrHeadIsRefused() {
        assertBad("GET / HTTP/1.1\r\nHost: a\r\nContent-Length: 4\r\n\r\nbody", .bodyOnGet)
        assertBad("HEAD / HTTP/1.1\r\nHost: a\r\nContent-Length: 1\r\n\r\nb", .bodyOnGet)
    }

    func testBareLineFeedsAndCarriageReturns() {
        assertBad("GET / HTTP/1.1\nHost: a\n\n", .bareLF)
        assertBad("GET / HTTP/1.1\r\nHost: a\n\r\n", .bareLF)
        assertBad("GET / HTTP/1.1\r\nHost: a\r\n\n", .bareLF)
        assertBad("GET / HTTP/1.1\r\nHost: a\rb\r\n\r\n", .bareCR)
        assertBad("GET / HTTP/1.1\r\rHost: a\r\n\r\n", .bareCR)
    }

    func testBareLFIsCaughtBeforeTheHeadIsComplete() {
        var parser = HTTPRequestParser()
        XCTAssertEqual(parser.feed(Data("GET / HTTP/1.1\nHost".utf8)), .error(.badRequest(.bareLF)))
        // The parser stays failed.
        XCTAssertEqual(parser.feed(Data(": a\r\n\r\n".utf8)), .error(.badRequest(.bareLF)))
        XCTAssertEqual(parser.phase, .failed)
    }

    func testLineFoldingAndWhitespaceBeforeColon() {
        assertBad("GET / HTTP/1.1\r\nHost: a\r\n folded: x\r\n\r\n", .lineFolding)
        assertBad("GET / HTTP/1.1\r\nHost: a\r\n\tfolded\r\n\r\n", .lineFolding)
        assertBad("GET / HTTP/1.1\r\nHost : a\r\n\r\n", .whitespaceBeforeColon)
        assertBad("GET / HTTP/1.1\r\nHost\t: a\r\n\r\n", .whitespaceBeforeColon)
    }

    func testHeaderSyntax() {
        assertBad("GET / HTTP/1.1\r\nHost a\r\n\r\n", .headerSyntax)
        assertBad("GET / HTTP/1.1\r\n: value\r\n\r\n", .headerSyntax)
        assertBad("GET / HTTP/1.1\r\nBad Name: x\r\n\r\n", .headerSyntax)
        assertBad("GET / HTTP/1.1\r\nBad(Name): x\r\n\r\n", .headerSyntax)
        assertBad("GET / HTTP/1.1\r\nHost: a\r\nX: a\u{0}b\r\n\r\n", .controlCharacter)
        assertBad("GET / HTTP/1.1\r\nHost: a\r\nX: a\u{7F}b\r\n\r\n", .controlCharacter)
        assertBad("GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n", .duplicateHost)
    }

    func testRequestLineRules() {
        assertBad("GET  / HTTP/1.1\r\nHost: a\r\n\r\n", .requestLine)
        assertBad("GET /\tHTTP/1.1\r\nHost: a\r\n\r\n", .requestLine)
        assertBad("GET / HTTP/1.1 \r\nHost: a\r\n\r\n", .requestLine)
        assertBad(" GET / HTTP/1.1\r\nHost: a\r\n\r\n", .requestLine)
        assertBad("GET /\r\nHost: a\r\n\r\n", .requestLine)
        assertBad("G(T / HTTP/1.1\r\nHost: a\r\n\r\n", .requestLine)
        assertBad("GET / HTTP/1.0\r\nHost: a\r\n\r\n", .version)
        assertBad("GET / HTTP/2\r\nHost: a\r\n\r\n", .version)
        assertBad("GET / http/1.1\r\nHost: a\r\n\r\n", .version)
        assertBad("GET http://localhost/ HTTP/1.1\r\nHost: a\r\n\r\n", .target)
        assertBad("GET * HTTP/1.1\r\nHost: a\r\n\r\n", .target)
        assertBad("GET /a#frag HTTP/1.1\r\nHost: a\r\n\r\n", .target)
        assertBad("GET /caf\u{E9} HTTP/1.1\r\nHost: a\r\n\r\n", .target)
    }

    func testUnsupportedMethods() {
        for method in ["PUT", "DELETE", "OPTIONS", "CONNECT", "PATCH", "TRACE", "get"] {
            XCTAssertEqual(feedAll("\(method) / HTTP/1.1\r\nHost: a\r\n\r\n"), .error(.methodNotAllowed), method)
        }
        XCTAssertEqual(HTTPParseError.methodNotAllowed.status, 405)
    }

    func testLimits() {
        // Exactly at the head limit is fine; one byte more is 431.
        let prefix = "GET / HTTP/1.1\r\nHost: a\r\nX: "
        let suffix = "\r\n\r\n"
        let fill = WireLimits.maxHTTPHead - prefix.utf8.count - suffix.utf8.count
        guard case .request = feedAll(prefix + String(repeating: "a", count: fill) + suffix) else { return XCTFail("at limit") }
        XCTAssertEqual(feedAll(prefix + String(repeating: "a", count: fill + 1) + suffix), .error(.headTooLarge))
        // A head that never ends is cut off as soon as it passes the limit.
        XCTAssertEqual(feedAll("GET / HTTP/1.1\r\nX: " + String(repeating: "a", count: WireLimits.maxHTTPHead)), .error(.headTooLarge))
        XCTAssertEqual(HTTPParseError.headTooLarge.status, 431)

        XCTAssertEqual(feedAll("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 8193\r\n\r\n"), .error(.bodyTooLarge))
        XCTAssertEqual(feedAll("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 99999999999999999999999\r\n\r\n"), .error(.bodyTooLarge))
        XCTAssertEqual(feedAll("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 8192\r\n\r\n"), .needMore)
        XCTAssertEqual(HTTPParseError.bodyTooLarge.status, 413)
        XCTAssertEqual(HTTPParseError.badRequest(.bareLF).status, 400)
    }

    func testSlowHeadStaysInHeadPhaseForTheDeadline() {
        var parser = HTTPRequestParser()
        XCTAssertEqual(parser.feed(Data("G".utf8)), .needMore)
        XCTAssertEqual(parser.phase, .head)
        let deadlines = ConnectionDeadlines(viaProxy: false)
        XCTAssertFalse(deadlines.isExpired(.head(since: 100), now: 104.9))
        XCTAssertTrue(deadlines.isExpired(.head(since: 100), now: 105))
        XCTAssertTrue(deadlines.isExpired(.body(since: 100), now: 110))
        XCTAssertFalse(deadlines.isExpired(.idle(since: 100), now: 114))
        XCTAssertTrue(deadlines.isExpired(.idle(since: 100), now: 115))
        XCTAssertFalse(ConnectionDeadlines(viaProxy: true).isExpired(.idle(since: 100), now: 249))
        XCTAssertTrue(ConnectionDeadlines(viaProxy: true).isExpired(.idle(since: 100), now: 250))
        XCTAssertTrue(deadlines.isExpired(.writing(lastProgress: 100), now: 130))
    }

    func testHeaderHelpers() {
        guard case .request(let r) = feedAll("GET / HTTP/1.1\r\nHost: a\r\nConnection: keep-alive, Upgrade\r\nX-Forwarded-For: 192.0.2.1\r\nX-Forwarded-For: 192.0.2.2\r\nValue:   padded \t\r\n\r\n") else {
            return XCTFail()
        }
        XCTAssertTrue(r.headers.hasToken("connection", "upgrade"))
        XCTAssertTrue(r.headers.hasToken("Connection", "KEEP-ALIVE"))
        XCTAssertFalse(r.headers.hasToken("connection", "close"))
        XCTAssertEqual(r.headers.all("x-forwarded-for"), ["192.0.2.1", "192.0.2.2"])
        // A repeated field has no single value.
        XCTAssertNil(r.headers["x-forwarded-for"])
        XCTAssertEqual(r.headers.count(of: "X-Forwarded-For"), 2)
        XCTAssertEqual(r.headers["value"], "padded")
    }

    func testConnectionCloseIsReported() {
        guard case .request(let r) = feedAll("GET / HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n") else { return XCTFail() }
        XCTAssertTrue(r.wantsClose)
    }

    func testObsTextInValuesDoesNotBreakParsing() {
        var parser = HTTPRequestParser()
        var data = Data("GET / HTTP/1.1\r\nHost: a\r\nX-Name: ".utf8)
        data.append(contentsOf: [0xC3, 0x28, 0xFF])
        data.append(Data("\r\n\r\n".utf8))
        guard case .request(let r) = parser.feed(data) else { return XCTFail() }
        XCTAssertEqual(r.headers["x-name"]?.unicodeScalars.count, 3)
    }
}

final class URLEncodedFormTests: XCTestCase {
    func testDecoding() {
        XCTAssertEqual(URLEncodedForm.parse(Data("password=correct+horse%21&x=%E4%BD%A0".utf8)), ["password": "correct horse!", "x": "你"])
        XCTAssertEqual(URLEncodedForm.parse(Data("a=&b".utf8)), ["a": "", "b": ""])
        XCTAssertEqual(URLEncodedForm.parse(Data()), [:])
        XCTAssertEqual(URLEncodedForm.parse(Data("p=a%3Db%26c".utf8)), ["p": "a=b&c"])
    }

    func testRejections() {
        XCTAssertNil(URLEncodedForm.parse(Data("a=%".utf8)))
        XCTAssertNil(URLEncodedForm.parse(Data("a=%4".utf8)))
        XCTAssertNil(URLEncodedForm.parse(Data("a=%zz".utf8)))
        XCTAssertNil(URLEncodedForm.parse(Data("a=%FF".utf8)), "invalid UTF-8")
        XCTAssertNil(URLEncodedForm.parse(Data("password=a&password=b".utf8)), "repeated name")
    }
}

final class HTTPResponseTests: XCTestCase {
    func testSerialisation() {
        let r = HTTPResponse.text(200, "ok")
        XCTAssertEqual(String(decoding: r.serialize(), as: UTF8.self),
                       "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: 2\r\n\r\nok")
        XCTAssertFalse(r.closesConnection)
    }

    func testHeadOmitsTheBodyButKeepsTheLength() {
        let text = String(decoding: HTTPResponse.text(200, "hello").serialize(forHead: true), as: UTF8.self)
        XCTAssertTrue(text.contains("Content-Length: 5\r\n"))
        XCTAssertTrue(text.hasSuffix("\r\n\r\n"))
    }

    func testErrorsAlwaysCloseTheConnection() {
        for status in [400, 401, 403, 404, 405, 413, 421, 426, 429, 431, 500, 503] {
            let r = HTTPResponse.text(status, "x")
            XCTAssertTrue(r.closesConnection, "\(status)")
            XCTAssertTrue(String(decoding: r.serialize(), as: UTF8.self).contains("Connection: close\r\n"), "\(status)")
        }
        XCTAssertFalse(String(decoding: HTTPResponse.seeOther("/login").serialize(), as: UTF8.self).contains("Connection: close"))
    }

    func testRedirect() {
        let text = String(decoding: HTTPResponse.seeOther("/login").serialize(), as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("HTTP/1.1 303 See Other\r\nLocation: /login\r\nContent-Length: 0\r\n"))
    }

    func testHeaderInjectionIsNeutralised() {
        var r = HTTPResponse.text(200, "")
        r.add("X-Test", "a\r\nSet-Cookie: evil=1")
        r.add("Content-Length", "999")
        let text = String(decoding: r.serialize(), as: UTF8.self)
        XCTAssertFalse(text.contains("\r\nSet-Cookie:"))
        XCTAssertTrue(text.contains("X-Test: aSet-Cookie: evil=1\r\n"))
        XCTAssertFalse(text.contains("999"))
        XCTAssertEqual(text.components(separatedBy: "Content-Length").count, 2)
    }

    func testParseErrorResponses() {
        XCTAssertEqual(HTTPResponse.parseError(.headTooLarge).status, 431)
        XCTAssertEqual(HTTPResponse.parseError(.bodyTooLarge).status, 413)
        XCTAssertEqual(HTTPResponse.parseError(.badRequest(.bareLF)).status, 400)
        let notAllowed = HTTPResponse.parseError(.methodNotAllowed)
        XCTAssertEqual(notAllowed.status, 405)
        XCTAssertTrue(notAllowed.headers.contains(.init("Allow", "GET, HEAD, POST")))
        XCTAssertTrue(notAllowed.closesConnection)
    }

    func testReasonPhrases() {
        XCTAssertEqual(HTTPResponse.reason(421), "Misdirected Request")
        XCTAssertEqual(HTTPResponse.reason(426), "Upgrade Required")
        XCTAssertEqual(HTTPResponse.reason(431), "Request Header Fields Too Large")
    }

    func testSecurityHeaders() {
        let headers = SecurityHeaders.build(host: "keyhole.example.com", requestClass: .proxiedHTTPS)
        func value(_ name: String) -> String? { headers.first { $0.name == name }?.value }
        XCTAssertEqual(value("Cache-Control"), "no-store")
        XCTAssertEqual(value("Content-Security-Policy"),
                       "default-src 'self'; connect-src 'self' ws://keyhole.example.com wss://keyhole.example.com; img-src 'self'; object-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'")
        XCTAssertEqual(value("X-Content-Type-Options"), "nosniff")
        XCTAssertEqual(value("X-Frame-Options"), "DENY")
        XCTAssertEqual(value("Referrer-Policy"), "same-origin")
        XCTAssertEqual(value("Cross-Origin-Resource-Policy"), "same-origin")
        XCTAssertEqual(value("Permissions-Policy"), "camera=(), microphone=(), geolocation=()")
        XCTAssertEqual(value("Strict-Transport-Security"), "max-age=31536000")
    }

    func testHSTSOnlyForProxiedHTTPS() {
        for cls in [RequestClass.loopback, .cleartext] {
            let headers = SecurityHeaders.build(host: "127.0.0.1:8787", requestClass: cls)
            XCTAssertNil(headers.first { $0.name == "Strict-Transport-Security" })
            XCTAssertTrue(headers.first { $0.name == "Content-Security-Policy" }!.value.contains("ws://127.0.0.1:8787 wss://127.0.0.1:8787"))
        }
    }

    func testCSPNeverContainsARawHostHeader() {
        let hostile = SecurityHeaders.build(host: "evil.example; script-src *", requestClass: .loopback)
        let csp = hostile.first { $0.name == "Content-Security-Policy" }!.value
        XCTAssertFalse(csp.contains("evil"))
        XCTAssertTrue(csp.contains("connect-src 'self';"))
        let none = SecurityHeaders.build(host: nil, requestClass: .cleartext)
        XCTAssertTrue(none.first { $0.name == "Content-Security-Policy" }!.value.contains("connect-src 'self';"))
        XCTAssertFalse(csp.contains("unsafe-inline"))
    }
}
