import XCTest
@testable import KeyholeCore

private final class ReviewFixBox: @unchecked Sendable {
    var value = 0
}

/// Regression tests for the Core-level findings of the review.
final class ReviewFixWireTests: XCTestCase {
    private func isBad(_ text: String) -> Bool {
        do {
            _ = try ClientMessage.parse(text)
            return false
        } catch {
            return error == .invalidJSON
        }
    }

    func testNestingScanCountsContainersOutsideStringsOnly() {
        func ok(_ s: String, _ limit: Int) -> Bool { JSONNesting.isWithin(Data(s.utf8), limit: limit) }
        XCTAssertTrue(ok("", 0))
        XCTAssertTrue(ok(#"{"t":"idr"}"#, 1))
        XCTAssertFalse(ok(#"{"t":"idr"}"#, 0))
        XCTAssertTrue(ok(#"{"a":[1,[2]]}"#, 3))
        XCTAssertFalse(ok(#"{"a":[1,[2]]}"#, 2))
        // Brackets inside strings do not count, and an escaped quote does not end the string.
        XCTAssertTrue(ok(#"{"s":"[[[[{{{{\"[[[["}"#, 1))
        XCTAssertTrue(ok(#"{"s":"\\","u":[1]}"#, 2))
        XCTAssertFalse(ok(#"{"s":"\\","u":[[1]]}"#, 2))
        // Siblings do not add up; unbalanced closes do not buy depth.
        XCTAssertTrue(ok("[[],[],[],[]]", 2))
        XCTAssertFalse(ok("]]]]" + String(repeating: "[", count: 3), 2))
    }

    /// A few hundred nested containers overflow the stack inside JSONSerialization (a crash, not an
    /// error). They are refused before the parser sees them, for objects and arrays alike, on a
    /// thread with a small stack as well.
    func testDeeplyNestedMessagesAreRefusedWithoutReachingTheParser() {
        let shapes = [String(repeating: #"{"a":"#, count: 1000),
                      String(repeating: "[", count: 3000),
                      #"{"t":"idr","x":"# + String(repeating: "[", count: 600) + String(repeating: "]", count: 600) + "}",
                      String(repeating: #"[{"a":"#, count: 500)]
        for shape in shapes {
            XCTAssertLessThanOrEqual(shape.utf8.count, WireLimits.maxClientMessage)
            XCTAssertTrue(isBad(shape))
        }
        // The same on a small stack: nothing in the parser may recurse on what the client sent.
        let done = expectation(description: "parsed on a small stack")
        let refused = ReviewFixBox()
        let thread = Thread {
            refused.value = shapes.filter { (try? ClientMessage.parse($0)) == nil }.count
            done.fulfill()
        }
        thread.stackSize = 64 * 1024
        thread.start()
        wait(for: [done], timeout: 10)
        XCTAssertEqual(refused.value, shapes.count)
    }

    func testNestingWithinTheLimitStillParsesAndUnknownFieldsAreTolerated() throws {
        let inner = String(repeating: "[", count: WireLimits.maxClientMessageNesting - 1)
            + String(repeating: "]", count: WireLimits.maxClientMessageNesting - 1)
        XCTAssertEqual(try ClientMessage.parse(#"{"t":"idr","future":\#(inner)}"#), .idr)
        XCTAssertTrue(isBad(#"{"t":"idr","future":[\#(inner)]}"#))
    }
}

final class ReviewFixAuthTests: XCTestCase {
    private let key = [UInt8](repeating: 0x21, count: 32)
    private let wall: TimeInterval = 1_800_000_000
    private let client = ClientKey(PeerAddress("192.0.2.10")!)

    /// A marker earned on one request class (that is, with that class's password) selects no lane on
    /// another, even when it is presented under the other class's cookie name.
    func testADeviceMarkerIsValidOnlyOnTheClassItWasIssuedFor() {
        for issued in RequestClass.allCases {
            let cookie = DeviceCookie.issue(key: key, wallNow: wall, requestClass: issued)
            for presented in RequestClass.allCases {
                let id = DeviceCookie.verify(cookie, key: key, wallNow: wall, requestClass: presented)
                if issued == presented { XCTAssertNotNil(id) } else { XCTAssertNil(id, "\(issued) on \(presented)") }
            }
        }
    }

    func testTheScopeIsCoveredByTheMAC() {
        let cookie = DeviceCookie.issue(key: key, wallNow: wall, requestClass: .cleartext)
        XCTAssertTrue(cookie.contains(".c."))
        let forged = cookie.replacingOccurrences(of: ".c.", with: ".h.")
        XCTAssertNil(DeviceCookie.verify(forged, key: key, wallNow: wall, requestClass: .proxiedHTTPS))
        XCTAssertNil(DeviceCookie.verify(forged, key: key, wallNow: wall, requestClass: .cleartext))
    }

    func testNewDeviceIdsPerClientKeyAreCappedPerDay() {
        var limiter = LoginLimiter()
        let cap = limiter.limits.deviceIdsPerKeyPerDay
        for _ in 0..<cap { XCTAssertTrue(limiter.allowNewDevice(for: client, now: wall)) }
        XCTAssertFalse(limiter.allowNewDevice(for: client, now: wall + 10))
        XCTAssertTrue(limiter.allowNewDevice(for: ClientKey(PeerAddress("192.0.2.11")!), now: wall + 10), "another key has its own budget")
        XCTAssertFalse(limiter.allowNewDevice(for: client, now: wall + 86399))
        XCTAssertTrue(limiter.allowNewDevice(for: client, now: wall + 86400), "the window rolls")
        limiter.unlockAll()
        XCTAssertTrue(limiter.allowNewDevice(for: client, now: wall + 86401))
    }

    /// Cleartext sessions (LAN password) and main-password sessions have separate quotas: filling
    /// one never evicts a session of the other.
    func testCleartextLoginsNeverEvictAMainPasswordSession() {
        var store = SessionStore(maxSessions: 3, absoluteLifetime: 10_000, idleTimeout: 10_000)
        let owner = store.create(requestClass: .proxiedHTTPS, clientKey: client, now: 0)
        var evicted: [RequestClass] = []
        for i in 1...9 {
            evicted += store.create(requestClass: .cleartext, clientKey: client, now: Double(i)).ended.map(\.session.requestClass)
        }
        XCTAssertEqual(evicted, Array(repeating: .cleartext, count: 6))
        XCTAssertNotNil(store.lookup(token: owner.token, requestClass: .proxiedHTTPS, now: 10))
        XCTAssertEqual(store.count, 4)

        // The other direction holds too, and loopback shares the main-password quota with HTTPS.
        let lan = store.all.filter { $0.requestClass == .cleartext }.map(\.id)
        var ended: [SessionStore.Ended] = []
        for i in 11...15 { ended += store.create(requestClass: .loopback, clientKey: client, now: Double(i)).ended }
        XCTAssertEqual(ended.count, 3)
        XCTAssertTrue(ended.allSatisfy { $0.session.requestClass != .cleartext && $0.reason == .evicted })
        XCTAssertEqual(ended.first?.session.id, owner.session.id)
        for id in lan { XCTAssertTrue(store.isLive(id: id, now: 16)) }
    }
}

final class ReviewFixKeyCharacterTests: XCTestCase {
    /// The same vector as in e2e/proto.test.mjs ('k.ch: the page and the server agree ...'): the
    /// page must never offer a `ch` the server answers with `bad_msg`.
    func testKeyCharacterVectorSharedWithTheWebClient() {
        let accepted: [UInt32] = [0x20, 0x61, 0x7e, 0xa0, 0xe9, 0x3b1, 0x2027, 0x202a, 0xf6ff, 0xf900, 0xfdcf, 0xfdf0, 0xfff8, 0xfffc,
                                  0x10000, 0x1f600, 0x10fffd]
        let refused: [UInt32] = [0x00, 0x09, 0x1f, 0x7f, 0x9f, 0x2028, 0x2029, 0xf700, 0xf8ff, 0xfdd0, 0xfdef, 0xfff9, 0xfffb, 0xfffd,
                                 0xfffe, 0xffff, 0x1fffe, 0x1ffff, 0x10fffe, 0x10ffff]
        for value in accepted {
            XCTAssertTrue(KeyCharacterRules.isAcceptable(Unicode.Scalar(value)!), String(value, radix: 16))
        }
        for value in refused {
            XCTAssertFalse(KeyCharacterRules.isAcceptable(Unicode.Scalar(value)!), String(value, radix: 16))
        }
    }
}

final class ReviewFixRateTests: XCTestCase {
    /// Review finding 16: a healthy path with a long round trip is not congestion. The estimate
    /// that rate adaptation runs on is the delay above the lowest delay of the connection.
    func testAConstantRoundTripIsNotQueueing() {
        var e = AckDelayEstimator()
        XCTAssertNil(e.queueMs)
        for i in 0..<40 { e.add(delayMs: 340 + Double(i % 3), now: Double(i) * 0.6) }
        XCTAssertEqual(e.baseMs, 340)
        XCTAssertLessThan(e.queueMs ?? .infinity, 5)
        XCTAssertEqual(e.samples, 40)
        var rate = RateAdapt(ceilingKbps: 1161, fps: 30)
        for i in 0..<40 { XCTAssertNil(rate.step(ewmaMs: e.queueMs, unacked: 1, now: Double(i) * 0.5)) }
    }

    func testDelayAboveTheBaseIsQueueingAndThePathMayRecover() {
        var e = AckDelayEstimator()
        e.add(delayMs: 240, now: 0)
        for i in 1...8 { e.add(delayMs: 900, now: Double(i) * 0.1) }
        XCTAssertGreaterThan(e.queueMs ?? 0, RateAdapt.congestedDelayMs)
        // Back to the round trip of the path: "clear", although 240 ms is above the 150 ms threshold.
        for i in 9...40 { e.add(delayMs: 240, now: Double(i) * 0.1) }
        XCTAssertLessThan(e.queueMs ?? .infinity, RateAdapt.clearDelayMs)
    }

    func testALongerPathBecomesTheNewBaseAfterTheWindow() {
        var e = AckDelayEstimator()
        e.add(delayMs: 20, now: 0)
        let window = AckDelayEstimator.baseBucketSeconds * Double(AckDelayEstimator.baseBuckets)
        var t = 1.0
        while t <= window + AckDelayEstimator.baseBucketSeconds { e.add(delayMs: 400, now: t); t += 1 }
        XCTAssertEqual(e.baseMs, 400, "the 20 ms minimum is older than the window")
        XCTAssertEqual(e.queueMs ?? -1, 0, accuracy: 1e-6)
        e.reset()
        XCTAssertNil(e.baseMs)
        XCTAssertNil(e.queueMs)
    }

    /// Review (minor): steps without a new sample must not stop a sparse stream from recovering.
    func testStepsWithoutAnEstimateDoNotRestartTheClearTimer() {
        var rate = RateAdapt(ceilingKbps: 4000, fps: 30)
        _ = rate.step(ewmaMs: 900, unacked: 0, now: 0)
        XCTAssertEqual(rate.current.kbps, 2800)
        var raised = false
        for i in 1...12 {
            let now = Double(i) * 0.5
            if rate.step(ewmaMs: i % 2 == 0 ? 20 : nil, unacked: 0, now: now) != nil { raised = true }
        }
        XCTAssertTrue(raised, "a sample every other step, all clear, for 6 s")
        XCTAssertGreaterThan(rate.current.kbps, 2800)
    }
}
