import XCTest
@testable import KeyholeCore

final class PeerAddressTests: XCTestCase {
    func testParsing() {
        XCTAssertEqual(PeerAddress("192.0.2.7")?.bytes, [192, 0, 2, 7])
        XCTAssertEqual(PeerAddress("192.0.2.7")?.description, "192.0.2.7")
        XCTAssertEqual(PeerAddress("2001:db8::1")?.description, "2001:db8::1")
        XCTAssertEqual(PeerAddress("[2001:db8::1]")?.description, "2001:db8::1")
        XCTAssertEqual(PeerAddress("2001:DB8:0:0:0:0:0:1")?.description, "2001:db8::1")
        XCTAssertEqual(PeerAddress("fe80::1%en0")?.description, "fe80::1")
        XCTAssertEqual(PeerAddress("[2001:db8::1]")?.hostText, "[2001:db8::1]")
        XCTAssertEqual(PeerAddress("192.0.2.7")?.hostText, "192.0.2.7")
    }

    func testIPv4MappedIPv6IsStoredAsIPv4() {
        XCTAssertEqual(PeerAddress("::ffff:192.0.2.7"), PeerAddress("192.0.2.7"))
        XCTAssertEqual(PeerAddress("::ffff:127.0.0.1")?.isLoopback, true)
    }

    func testRejections() {
        for bad in ["", "localhost", "192.0.2", "192.0.2.256", "192.0.2.1.5", "1.2.3.4:80", "example.com", "::g", "192.0.2.01", " 192.0.2.1"] {
            XCTAssertNil(PeerAddress(bad), bad)
        }
    }

    func testLoopbackAndUnspecified() {
        XCTAssertTrue(PeerAddress("127.0.0.1")!.isLoopback)
        XCTAssertTrue(PeerAddress("127.8.9.10")!.isLoopback)
        XCTAssertTrue(PeerAddress("::1")!.isLoopback)
        XCTAssertFalse(PeerAddress("192.0.2.1")!.isLoopback)
        XCTAssertFalse(PeerAddress("::2")!.isLoopback)
        XCTAssertTrue(PeerAddress("0.0.0.0")!.isUnspecified)
        XCTAssertTrue(PeerAddress("::")!.isUnspecified)
        XCTAssertFalse(PeerAddress("127.0.0.1")!.isUnspecified)
    }
}

final class HostPolicyTests: XCTestCase {
    private let loopback = PeerAddress("127.0.0.1")!
    private let lanPeer = PeerAddress("192.0.2.50")!

    private func headers(_ pairs: [(String, String)]) -> HTTPHeaders { HTTPHeaders(pairs) }

    func testDefaultAllowlist() {
        let policy = HostPolicy(port: 8787)
        XCTAssertEqual(policy.match("localhost:8787"), "localhost:8787")
        XCTAssertEqual(policy.match("127.0.0.1:8787"), "127.0.0.1:8787")
        XCTAssertEqual(policy.match("[::1]:8787"), "[::1]:8787")
        XCTAssertEqual(policy.match("LOCALHOST:8787"), "localhost:8787", "case-insensitive, canonical lower case")
        XCTAssertNil(policy.match("localhost"))
        XCTAssertNil(policy.match("localhost:8788"))
        XCTAssertNil(policy.match("127.0.0.1"))
        XCTAssertNil(policy.match("evil.example.com:8787"))
        XCTAssertNil(policy.match("192.0.2.10:8787"))
        XCTAssertNil(policy.match(nil))
        XCTAssertNil(policy.match(""))
    }

    func testDNSRebindingShapesAreRefused() {
        let policy = HostPolicy(port: 8787)
        for host in ["attacker.example:8787", "127.0.0.1.attacker.example:8787", "localhost.attacker.example:8787",
                     "localhost:8787.attacker.example", "localhost:8787@attacker.example", "localhost:8787/", "localhost.:8787",
                     "127.0.0.1:8787 ", "localhost:08787", "localhost:8787:8787", "[::1]", "[::1]:8787x", "*:8787"] {
            XCTAssertNil(policy.match(host), host)
        }
    }

    func testPortEightyAllowsTheBareName() {
        let policy = HostPolicy(port: 80)
        XCTAssertEqual(policy.match("localhost"), "localhost")
        XCTAssertEqual(policy.match("localhost:80"), "localhost:80")
        XCTAssertEqual(policy.match("127.0.0.1"), "127.0.0.1")
    }

    func testBindAddressesBecomeEntries() {
        var policy = HostPolicy(port: 8787, bindAddresses: [PeerAddress("192.0.2.10")!, PeerAddress("2001:db8::5")!, PeerAddress("0.0.0.0")!])
        XCTAssertEqual(policy.match("192.0.2.10:8787"), "192.0.2.10:8787")
        XCTAssertEqual(policy.match("[2001:db8::5]:8787"), "[2001:db8::5]:8787")
        XCTAssertEqual(policy.match("[2001:DB8:0::5]:8787"), "[2001:db8::5]:8787", "IPv6 literals are compared in canonical form")
        XCTAssertNil(policy.match("0.0.0.0:8787"), "the unspecified address is never an entry")
        policy.setBindAddresses([PeerAddress("192.0.2.11")!])
        XCTAssertNil(policy.match("192.0.2.10:8787"))
        XCTAssertEqual(policy.match("192.0.2.11:8787"), "192.0.2.11:8787")
        XCTAssertEqual(policy.match("localhost:8787"), "localhost:8787")
    }

    func testAllowedHosts() {
        let policy = HostPolicy(port: 8787, allowedHosts: ["Keyhole.Example.com", "mac.example.net:8443", "not a host"])
        XCTAssertEqual(policy.allowedHosts, ["keyhole.example.com", "mac.example.net:8443"])
        XCTAssertEqual(policy.match("keyhole.example.com"), "keyhole.example.com")
        XCTAssertNil(policy.match("keyhole.example.com:8787"), "an entry without a port matches only without a port")
        XCTAssertNil(policy.match("keyhole.example.com:443"))
        XCTAssertEqual(policy.match("mac.example.net:8443"), "mac.example.net:8443")
        XCTAssertNil(policy.match("mac.example.net"))
        XCTAssertNil(policy.match("sub.keyhole.example.com"))
    }

    func testCanonicalHostValidation() {
        XCTAssertEqual(HostPolicy.canonicalHost("Example.COM:8080"), "example.com:8080")
        XCTAssertEqual(HostPolicy.canonicalHost("[2001:DB8::1]:443"), "[2001:db8::1]:443")
        XCTAssertEqual(HostPolicy.canonicalHost("192.0.2.1"), "192.0.2.1")
        for bad in ["", "http://example.com", "example.com/path", "exa mple.com", "example.com:", "example.com:0", "example.com:65536",
                    "example.com:80a", "-bad.example.com", "bad-.example.com", "a..b", "*.example.com", "example.com.", "[::1", "[192.0.2.1]",
                    "exam_ple.com", "ex\u{E4}mple.com", "example.com;x"] {
            XCTAssertNil(HostPolicy.canonicalHost(bad), bad)
        }
        XCTAssertTrue(HostPolicy.isCanonicalHostText("[2001:db8::1]:443"))
        XCTAssertFalse(HostPolicy.isCanonicalHostText("a b"))
        XCTAssertFalse(HostPolicy.isCanonicalHostText("a;b"))
        XCTAssertFalse(HostPolicy.isCanonicalHostText(""))
    }

    func testRequestClasses() {
        let direct = HostPolicy(port: 8787)
        XCTAssertEqual(direct.classify(peer: loopback, headers: headers([])), .loopback)
        XCTAssertEqual(direct.classify(peer: PeerAddress("::1")!, headers: headers([])), .loopback)
        XCTAssertEqual(direct.classify(peer: lanPeer, headers: headers([])), .cleartext)
        // Without trusted proxies, forwarding headers mean nothing.
        XCTAssertEqual(direct.classify(peer: loopback, headers: headers([("X-Forwarded-Proto", "https"), ("X-Forwarded-For", "192.0.2.9")])), .loopback)
        XCTAssertEqual(direct.classify(peer: lanPeer, headers: headers([("X-Forwarded-Proto", "https")])), .cleartext)

        let proxied = HostPolicy(port: 8787, trustedProxies: [loopback, PeerAddress("::1")!])
        XCTAssertEqual(proxied.classify(peer: loopback, headers: headers([("X-Forwarded-Proto", "https"), ("X-Forwarded-For", "192.0.2.9")])), .proxiedHTTPS)
        XCTAssertEqual(proxied.classify(peer: loopback, headers: headers([("X-Forwarded-Proto", "HTTPS")])), .proxiedHTTPS)
        XCTAssertEqual(proxied.classify(peer: loopback, headers: headers([("X-Forwarded-Proto", "http"), ("X-Forwarded-For", "192.0.2.9")])), .cleartext,
                       "proxied without HTTPS is cleartext")
        XCTAssertEqual(proxied.classify(peer: loopback, headers: headers([("X-Forwarded-For", "192.0.2.9")])), .cleartext)
        XCTAssertEqual(proxied.classify(peer: loopback, headers: headers([("X-Forwarded-Proto", "https"), ("X-Forwarded-Proto", "http")])), .cleartext,
                       "conflicting values are not https")
        XCTAssertEqual(proxied.classify(peer: loopback, headers: headers([])), .loopback, "a direct local client adds no forwarding headers")
        XCTAssertEqual(proxied.classify(peer: lanPeer, headers: headers([("X-Forwarded-Proto", "https")])), .cleartext,
                       "an untrusted peer cannot claim HTTPS")
    }

    func testRequestHostUsesForwardedHostOnlyFromATrustedProxy() {
        let policy = HostPolicy(port: 8787, allowedHosts: ["keyhole.example.com"], trustedProxies: [loopback])
        let viaProxy = headers([("Host", "127.0.0.1:8787"), ("X-Forwarded-Host", "keyhole.example.com"), ("X-Forwarded-Proto", "https")])
        XCTAssertEqual(policy.requestHost(peer: loopback, headers: viaProxy), "keyhole.example.com")
        let foreign = headers([("Host", "127.0.0.1:8787"), ("X-Forwarded-Host", "attacker.example"), ("X-Forwarded-Proto", "https")])
        XCTAssertNil(policy.requestHost(peer: loopback, headers: foreign), "421")
        // Caddy passes Host through; without X-Forwarded-Host the Host header decides.
        let passthrough = headers([("Host", "keyhole.example.com"), ("X-Forwarded-For", "192.0.2.9"), ("X-Forwarded-Proto", "https")])
        XCTAssertEqual(policy.requestHost(peer: loopback, headers: passthrough), "keyhole.example.com")
        // An untrusted peer's X-Forwarded-Host is ignored.
        let spoof = headers([("Host", "attacker.example"), ("X-Forwarded-Host", "keyhole.example.com")])
        XCTAssertNil(policy.requestHost(peer: lanPeer, headers: spoof))
        XCTAssertNil(policy.requestHost(peer: loopback, headers: headers([])), "no Host at all")
        let two = headers([("Host", "127.0.0.1:8787"), ("X-Forwarded-Host", "keyhole.example.com"), ("X-Forwarded-Host", "attacker.example")])
        XCTAssertNil(policy.requestHost(peer: loopback, headers: two))
    }

    func testOriginRule() {
        let policy = HostPolicy(port: 8787, allowedHosts: ["keyhole.example.com"])
        XCTAssertTrue(policy.originAllowed(origin: "http://localhost:8787", secFetchSite: nil, requestClass: .loopback))
        XCTAssertTrue(policy.originAllowed(origin: "http://127.0.0.1:8787", secFetchSite: nil, requestClass: .cleartext))
        XCTAssertTrue(policy.originAllowed(origin: "https://keyhole.example.com", secFetchSite: nil, requestClass: .proxiedHTTPS))
        // Scheme must match the class.
        XCTAssertFalse(policy.originAllowed(origin: "http://keyhole.example.com", secFetchSite: nil, requestClass: .proxiedHTTPS))
        XCTAssertFalse(policy.originAllowed(origin: "https://localhost:8787", secFetchSite: nil, requestClass: .loopback))
        // Not on the list.
        XCTAssertFalse(policy.originAllowed(origin: "http://attacker.example", secFetchSite: nil, requestClass: .loopback))
        XCTAssertFalse(policy.originAllowed(origin: "http://localhost:9999", secFetchSite: nil, requestClass: .loopback))
        XCTAssertFalse(policy.originAllowed(origin: "http://localhost:8787.attacker.example", secFetchSite: nil, requestClass: .loopback))
        XCTAssertFalse(policy.originAllowed(origin: "http://localhost:8787/", secFetchSite: nil, requestClass: .loopback))
        XCTAssertFalse(policy.originAllowed(origin: "http://user@localhost:8787", secFetchSite: nil, requestClass: .loopback))
        XCTAssertFalse(policy.originAllowed(origin: "ws://localhost:8787", secFetchSite: nil, requestClass: .loopback))
        // Missing.
        XCTAssertFalse(policy.originAllowed(origin: nil, secFetchSite: "same-origin", requestClass: .loopback))
        XCTAssertFalse(policy.originAllowed(origin: "", secFetchSite: nil, requestClass: .loopback))
    }

    func testNullOriginNeedsSecFetchSiteSameOrigin() {
        let policy = HostPolicy(port: 8787)
        XCTAssertTrue(policy.originAllowed(origin: "null", secFetchSite: "same-origin", requestClass: .loopback))
        XCTAssertFalse(policy.originAllowed(origin: "null", secFetchSite: nil, requestClass: .loopback))
        XCTAssertFalse(policy.originAllowed(origin: "null", secFetchSite: "cross-site", requestClass: .loopback))
        XCTAssertFalse(policy.originAllowed(origin: "null", secFetchSite: "same-site", requestClass: .loopback))
        XCTAssertFalse(policy.originAllowed(origin: "null", secFetchSite: "none", requestClass: .loopback))
    }

    func testOriginFromHeaders() {
        let policy = HostPolicy(port: 8787)
        XCTAssertTrue(policy.originAllowed(headers: headers([("Origin", "http://localhost:8787")]), requestClass: .loopback))
        XCTAssertFalse(policy.originAllowed(headers: headers([]), requestClass: .loopback))
        XCTAssertFalse(policy.originAllowed(headers: headers([("Origin", "http://localhost:8787"), ("Origin", "http://attacker.example")]), requestClass: .loopback))
        XCTAssertTrue(policy.originAllowed(headers: headers([("Origin", "null"), ("Sec-Fetch-Site", "same-origin")]), requestClass: .loopback))
    }

    func testClassMappings() {
        XCTAssertEqual(RequestClass.proxiedHTTPS.connectionKind, .https)
        XCTAssertEqual(RequestClass.loopback.connectionKind, .loopback)
        XCTAssertEqual(RequestClass.cleartext.connectionKind, .cleartext)
        XCTAssertEqual(RequestClass.proxiedHTTPS.originScheme, "https")
        XCTAssertEqual(RequestClass.cleartext.originScheme, "http")
    }
}

final class RequestSecurityTests: XCTestCase {
    private let proxy = PeerAddress("127.0.0.1")!
    private let proxy6 = PeerAddress("::1")!

    func testClientKeyReducesIPv6ToSlash64() {
        XCTAssertEqual(ClientKey(PeerAddress("192.0.2.77")!).text, "192.0.2.77")
        XCTAssertEqual(ClientKey(PeerAddress("2001:db8:1:2:aaaa:bbbb:cccc:dddd")!).text, "2001:db8:1:2::/64")
        XCTAssertEqual(ClientKey(PeerAddress("2001:db8:1:2::1")!), ClientKey(PeerAddress("2001:db8:1:2:ffff:ffff:ffff:ffff")!))
        XCTAssertNotEqual(ClientKey(PeerAddress("2001:db8:1:2::1")!), ClientKey(PeerAddress("2001:db8:1:3::1")!))
        XCTAssertEqual(ClientKey(PeerAddress("::ffff:192.0.2.77")!).text, "192.0.2.77")
    }

    func testDirectPeerIgnoresForwardedFor() {
        let peer = PeerAddress("192.0.2.5")!
        XCTAssertEqual(RequestSecurity.clientKey(peer: peer, xff: ["198.51.100.1"], trusted: []).text, "192.0.2.5")
        XCTAssertEqual(RequestSecurity.clientKey(peer: peer, xff: ["198.51.100.1"], trusted: [proxy]).text, "192.0.2.5")
    }

    func testRightMostUntrustedEntryWins() {
        let trusted = [proxy, proxy6, PeerAddress("203.0.113.9")!]
        XCTAssertEqual(RequestSecurity.clientKey(peer: proxy, xff: ["198.51.100.7"], trusted: trusted).text, "198.51.100.7")
        // The client can prepend anything; only the right-most untrusted entry counts.
        XCTAssertEqual(RequestSecurity.clientKey(peer: proxy, xff: ["1.2.3.4, 198.51.100.7"], trusted: trusted).text, "198.51.100.7")
        XCTAssertEqual(RequestSecurity.clientKey(peer: proxy, xff: ["1.2.3.4", "198.51.100.7, 203.0.113.9"], trusted: trusted).text, "198.51.100.7")
        XCTAssertEqual(RequestSecurity.clientKey(peer: proxy, xff: ["198.51.100.7 , 203.0.113.9 ,127.0.0.1"], trusted: trusted).text, "198.51.100.7")
        XCTAssertEqual(RequestSecurity.clientKey(peer: proxy, xff: ["2001:db8:9:9::5"], trusted: trusted).text, "2001:db8:9:9::/64")
    }

    func testFallsBackToThePeer() {
        let trusted = [proxy]
        XCTAssertEqual(RequestSecurity.clientKey(peer: proxy, xff: [], trusted: trusted).text, "127.0.0.1")
        XCTAssertEqual(RequestSecurity.clientKey(peer: proxy, xff: ["127.0.0.1"], trusted: trusted).text, "127.0.0.1")
        XCTAssertEqual(RequestSecurity.clientKey(peer: proxy, xff: ["198.51.100.7, garbage"], trusted: trusted).text, "127.0.0.1")
        XCTAssertEqual(RequestSecurity.clientKey(peer: proxy, xff: ["198.51.100.7,"], trusted: trusted).text, "127.0.0.1")
    }

    func testCookieNamesPerClass() {
        XCTAssertEqual(RequestSecurity.sessionCookieName(.proxiedHTTPS), "__Host-kh")
        XCTAssertEqual(RequestSecurity.sessionCookieName(.loopback), "kh")
        XCTAssertEqual(RequestSecurity.sessionCookieName(.cleartext), "khl")
        XCTAssertEqual(RequestSecurity.deviceCookieName(.proxiedHTTPS), "__Host-khd")
        XCTAssertEqual(RequestSecurity.deviceCookieName(.loopback), "khd")
        XCTAssertEqual(RequestSecurity.deviceCookieName(.cleartext), "khd")
    }

    func testCookieParsing() {
        let headers = HTTPHeaders([("Cookie", "a=1; kh=abc ;  b=\"quoted\"; empty=; =novalue; junk"), ("Cookie", "c=3")])
        let pairs = RequestSecurity.cookiePairs(headers)
        XCTAssertEqual(pairs.map(\.name), ["a", "kh", "b", "empty", "c"])
        XCTAssertEqual(pairs.map(\.value), ["1", "abc", "quoted", "", "3"])
        XCTAssertEqual(RequestSecurity.cookieValues("kh", in: headers), ["abc"])
        XCTAssertEqual(RequestSecurity.cookieValues("KH", in: headers), [], "cookie names are case-sensitive")
        XCTAssertEqual(RequestSecurity.cookieValues("missing", in: headers), [])
    }

    func testSessionTokensAreReadOnlyFromTheCookieOfTheRequestClass() {
        let token = Base64URL.encode([UInt8](repeating: 7, count: 32))
        let other = Base64URL.encode([UInt8](repeating: 9, count: 32))
        XCTAssertEqual(token.count, 43)
        let headers = HTTPHeaders([("Cookie", "kh=\(token); __Host-kh=\(other); khl=short")])
        XCTAssertEqual(RequestSecurity.sessionTokens(headers, requestClass: .loopback), [token])
        XCTAssertEqual(RequestSecurity.sessionTokens(headers, requestClass: .proxiedHTTPS), [other])
        XCTAssertEqual(RequestSecurity.sessionTokens(headers, requestClass: .cleartext), [], "wrong shape is ignored")
    }

    func testDuplicateCookieNamesYieldEveryCandidate() {
        let a = Base64URL.encode([UInt8](repeating: 1, count: 32))
        let b = Base64URL.encode([UInt8](repeating: 2, count: 32))
        let headers = HTTPHeaders([("Cookie", "kh=\(a); kh=\(b); kh=\(a)")])
        XCTAssertEqual(RequestSecurity.sessionTokens(headers, requestClass: .loopback), [a, b])
    }

    func testSetCookieValues() {
        let token = Base64URL.encode([UInt8](repeating: 7, count: 32))
        XCTAssertEqual(RequestSecurity.sessionSetCookie(token: token, requestClass: .proxiedHTTPS),
                       "__Host-kh=\(token); Path=/; Secure; HttpOnly; SameSite=Strict")
        XCTAssertEqual(RequestSecurity.sessionSetCookie(token: token, requestClass: .loopback),
                       "kh=\(token); Path=/; HttpOnly; SameSite=Strict")
        XCTAssertEqual(RequestSecurity.sessionSetCookie(token: token, requestClass: .cleartext),
                       "khl=\(token); Path=/; HttpOnly; SameSite=Strict")
        // Session cookies carry no Max-Age and no Expires: they die with the browser.
        for cls in RequestClass.allCases {
            let value = RequestSecurity.sessionSetCookie(token: token, requestClass: cls)
            XCTAssertFalse(value.contains("Max-Age"))
            XCTAssertFalse(value.contains("Expires"))
            XCTAssertFalse(value.contains("Domain"))
        }
        XCTAssertEqual(RequestSecurity.sessionClearCookie(requestClass: .loopback), "kh=; Path=/; HttpOnly; SameSite=Strict; Max-Age=0")
        XCTAssertEqual(RequestSecurity.deviceSetCookie(value: "v1.abc.123.def", requestClass: .proxiedHTTPS),
                       "__Host-khd=v1.abc.123.def; Path=/; Secure; HttpOnly; SameSite=Strict; Max-Age=2592000")
        XCTAssertEqual(RequestSecurity.deviceSetCookie(value: "v1.abc.123.def", requestClass: .cleartext),
                       "khd=v1.abc.123.def; Path=/; HttpOnly; SameSite=Strict; Max-Age=2592000")
    }
}

final class ConnectionAdmissionTests: XCTestCase {
    private func key(_ n: Int) -> ClientKey { ClientKey(PeerAddress("192.0.2.\(n)")!) }

    func testPerClientCapAtAccept() {
        var admission = ConnectionAdmission()
        for i in 0..<8 {
            XCTAssertEqual(admission.accept(id: UInt64(i), clientKey: key(1), viaProxy: false, now: 0), .accept(evict: nil))
        }
        XCTAssertEqual(admission.accept(id: 99, clientKey: key(1), viaProxy: false, now: 0), .reject(.perClient))
        XCTAssertEqual(admission.accept(id: 100, clientKey: key(2), viaProxy: false, now: 0), .accept(evict: nil))
        XCTAssertEqual(admission.unprovenCount(for: key(1)), 8)
        XCTAssertEqual(admission.totalCount, 9)
    }

    func testProvenConnectionsDoNotCountAgainstTheCaps() {
        var admission = ConnectionAdmission()
        for i in 0..<8 {
            _ = admission.accept(id: UInt64(i), clientKey: key(1), viaProxy: false, now: 0)
            admission.markProven(id: UInt64(i))
        }
        XCTAssertEqual(admission.unprovenCount, 0)
        XCTAssertEqual(admission.accept(id: 50, clientKey: key(1), viaProxy: false, now: 0), .accept(evict: nil))
    }

    func testUnprovenPoolEvictsTheOldestThatIsNotMidResponse() {
        var admission = ConnectionAdmission()
        // 48 unproven connections from 48 different clients.
        for i in 0..<48 {
            XCTAssertEqual(admission.accept(id: UInt64(i), clientKey: key(i + 1), viaProxy: false, now: Double(i)), .accept(evict: nil))
        }
        XCTAssertEqual(admission.unprovenCount, 48)
        admission.setMidResponse(id: 0, true)
        // The oldest is mid-response, so the second oldest goes.
        XCTAssertEqual(admission.accept(id: 100, clientKey: key(100), viaProxy: false, now: 100), .accept(evict: 1))
        XCTAssertFalse(admission.contains(1))
        XCTAssertTrue(admission.contains(0))
        XCTAssertEqual(admission.unprovenCount, 48)
        admission.setMidResponse(id: 0, false)
        XCTAssertEqual(admission.accept(id: 101, clientKey: key(101), viaProxy: false, now: 101), .accept(evict: 0))
    }

    func testPoolFullOfBusyConnectionsRejects() {
        var limits = ConnectionAdmission.Limits()
        limits.unproven = 3
        var admission = ConnectionAdmission(limits: limits)
        for i in 0..<3 {
            _ = admission.accept(id: UInt64(i), clientKey: key(i + 1), viaProxy: false, now: 0)
            admission.setMidResponse(id: UInt64(i), true)
        }
        XCTAssertEqual(admission.accept(id: 9, clientKey: key(9), viaProxy: false, now: 0), .reject(.unprovenFull))
    }

    func testTotalCap() {
        var limits = ConnectionAdmission.Limits()
        limits.total = 4
        limits.unproven = 100
        var admission = ConnectionAdmission(limits: limits)
        for i in 0..<4 {
            _ = admission.accept(id: UInt64(i), clientKey: key(i + 1), viaProxy: false, now: 0)
            admission.markProven(id: UInt64(i))
        }
        // Everything is proven: nothing can be evicted.
        XCTAssertEqual(admission.accept(id: 9, clientKey: key(9), viaProxy: false, now: 0), .reject(.full))
        admission.remove(id: 0)
        XCTAssertEqual(admission.accept(id: 9, clientKey: key(9), viaProxy: false, now: 0), .accept(evict: nil))
        // An unproven one is evicted to make room.
        XCTAssertEqual(admission.accept(id: 10, clientKey: key(10), viaProxy: false, now: 0), .accept(evict: 9))
        XCTAssertEqual(admission.totalCount, 4)
    }

    func testDefaultTotalIs128() {
        XCTAssertEqual(ConnectionAdmission.Limits().total, 128)
        XCTAssertEqual(ConnectionAdmission.Limits().unproven, 48)
        XCTAssertEqual(ConnectionAdmission.Limits().perClientUnproven, 8)
        XCTAssertEqual(ConnectionAdmission.Limits().webSockets, 4)
    }

    func testProxyConnectionsAreExemptFromTheRawPerPeerCap() {
        var admission = ConnectionAdmission()
        let proxyKey = ClientKey(PeerAddress("127.0.0.1")!)
        for i in 0..<40 {
            XCTAssertEqual(admission.accept(id: UInt64(i), clientKey: proxyKey, viaProxy: true, now: 0), .accept(evict: nil))
        }
        XCTAssertEqual(admission.unprovenCount, 0, "idle pooled proxy connections do not count as unproven")
    }

    func testPerClientCapBehindAProxyIsAppliedAfterTheHead() {
        var admission = ConnectionAdmission()
        let proxyKey = ClientKey(PeerAddress("127.0.0.1")!)
        for i in 0..<10 { _ = admission.accept(id: UInt64(i), clientKey: proxyKey, viaProxy: true, now: 0) }
        for i in 0..<8 {
            let r = admission.requestBegan(id: UInt64(i), clientKey: key(7))
            XCTAssertTrue(r.allowed)
        }
        XCTAssertEqual(admission.unprovenCount(for: key(7)), 8)
        XCTAssertFalse(admission.requestBegan(id: 8, clientKey: key(7)).allowed, "429 + close")
        XCTAssertTrue(admission.requestBegan(id: 9, clientKey: key(8)).allowed, "another client is unaffected")
        // A valid session, or the end of the request, frees the slot.
        admission.markProven(id: 0)
        XCTAssertEqual(admission.unprovenCount(for: key(7)), 7)
        admission.requestEnded(id: 1)
        XCTAssertEqual(admission.unprovenCount(for: key(7)), 6)
        XCTAssertTrue(admission.requestBegan(id: 1, clientKey: key(7)).allowed)
    }

    func testProxyConnectionStartsUnprovenAgainForTheNextRequest() {
        var admission = ConnectionAdmission()
        _ = admission.accept(id: 1, clientKey: ClientKey(PeerAddress("127.0.0.1")!), viaProxy: true, now: 0)
        XCTAssertTrue(admission.requestBegan(id: 1, clientKey: key(1)).allowed)
        admission.markProven(id: 1)
        XCTAssertEqual(admission.unprovenCount, 0)
        admission.requestEnded(id: 1)
        XCTAssertTrue(admission.requestBegan(id: 1, clientKey: key(2)).allowed)
        XCTAssertEqual(admission.unprovenCount, 1, "the pooled connection now carries another client's request")
    }

    func testWebSocketLimit() {
        var admission = ConnectionAdmission()
        for i in 0..<5 {
            _ = admission.accept(id: UInt64(i), clientKey: key(i + 1), viaProxy: false, now: 0)
            admission.markProven(id: UInt64(i))
        }
        for i in 0..<4 { XCTAssertTrue(admission.upgradeToWebSocket(id: UInt64(i))) }
        XCTAssertFalse(admission.hasWebSocketCapacity)
        XCTAssertFalse(admission.upgradeToWebSocket(id: 4), "503")
        XCTAssertFalse(admission.upgradeToWebSocket(id: 0), "already upgraded")
        admission.remove(id: 2)
        XCTAssertTrue(admission.hasWebSocketCapacity)
        XCTAssertTrue(admission.upgradeToWebSocket(id: 4))
        XCTAssertEqual(admission.webSocketCount, 4)
    }

    func testDirectRequestBeganAlwaysPasses() {
        var admission = ConnectionAdmission()
        _ = admission.accept(id: 1, clientKey: key(1), viaProxy: false, now: 0)
        XCTAssertTrue(admission.requestBegan(id: 1, clientKey: key(1)).allowed)
        XCTAssertFalse(admission.requestBegan(id: 404, clientKey: key(1)).allowed, "unknown connection")
    }
}
