import XCTest
@testable import KeyholeCore

/// A per-test scratch directory under the temporary directory, removed afterwards.
private final class ScratchDirectory {
    let url: URL

    init() throws {
        let base = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory
        url = base.appendingPathComponent("keyhole-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func path(_ name: String) -> String { url.appendingPathComponent(name).path }

    deinit { try? FileManager.default.removeItem(at: url) }
}

final class LogValueTests: XCTestCase {
    func testStringIsNotALogValue() {
        // The canary: free-form text cannot be handed to the logger, so a password, a cookie, typed
        // text or a window title cannot end up in a log line by accident. If someone adds
        // `extension String: LogValue`, this fails.
        XCTAssertFalse(("secret" as Any) is any LogValue)
        XCTAssertFalse((Substring("secret") as Any) is any LogValue)
        XCTAssertFalse((Data([1, 2, 3]) as Any) is any LogValue)
        XCTAssertFalse((["a"] as Any) is any LogValue)
        XCTAssertFalse((Character("a") as Any) is any LogValue)
        XCTAssertFalse((Optional("secret") as Any) is any LogValue)
    }

    func testValuesThatMayBeLogged() {
        XCTAssertEqual(42.logText, "42")
        XCTAssertEqual(UInt32(7).logText, "7")
        XCTAssertEqual(true.logText, "true")
        XCTAssertEqual(1.5.logText, "1.500")
        XCTAssertEqual(Double.nan.logText, "nan")
        XCTAssertEqual(RequestClass.cleartext.logText, "cleartext")
        XCTAssertEqual(NoteReason.policyChord.logText, "policy_chord")
        XCTAssertEqual(ClientKey(PeerAddress("192.0.2.9")!).logText, "192.0.2.9")
        XCTAssertEqual(PeerAddress("2001:db8::1")!.logText, "2001:db8::1")
        XCTAssertEqual(WindowClass.filePanel.logText, "filePanel")
        XCTAssertEqual(("static" as StaticString).logText, "static")
    }

    func testRedactedNeverPrintsItsValue() {
        let secret = Redacted("hunter2-hunter2")
        XCTAssertEqual(secret.logText, "<redacted>")
        XCTAssertEqual("\(secret)", "<redacted>")
        XCTAssertEqual(String(describing: secret), "<redacted>")
        XCTAssertEqual(String(reflecting: secret), "<redacted>")
        XCTAssertEqual("\([secret])", "[<redacted>]")
        XCTAssertEqual(secret.value, "hunter2-hunter2", "the value itself stays usable")
        var dumped = ""
        print(secret, to: &dumped)
        debugPrint(secret, to: &dumped)
        XCTAssertFalse(dumped.contains("hunter2"))
    }

    func testRedactedInALogLine() {
        let sink = MemorySink()
        let log = Log(level: .debug, sinks: [sink], clock: ManualClock())
        log.info("login attempt", ["password": Redacted("hunter2-hunter2"), "cookie": Redacted([UInt8](repeating: 7, count: 32))])
        XCTAssertEqual(sink.lines.count, 1)
        XCTAssertFalse(sink.lines[0].contains("hunter2"))
        XCTAssertTrue(sink.lines[0].hasSuffix("info login attempt password=<redacted> cookie=<redacted>"))
    }
}

final class LogTests: XCTestCase {
    func testLineFormat() {
        let sink = MemorySink()
        let clock = ManualClock(wall: 1_800_000_000.25)
        let log = Log(level: .info, sinks: [sink], clock: clock)
        log.info("client connected", ["class": RequestClass.loopback, "clients": 2, "ok": true])
        XCTAssertEqual(sink.lines, ["2027-01-15T08:00:00.250Z info client connected class=loopback clients=2 ok=true"])
    }

    func testLevels() {
        let sink = MemorySink()
        let log = Log(level: .warn, sinks: [sink], clock: ManualClock())
        log.debug("d")
        log.info("i")
        log.warn("w")
        log.error("e")
        XCTAssertEqual(sink.lines.count, 2)
        XCTAssertTrue(sink.lines[0].contains(" warn w"))
        XCTAssertTrue(sink.lines[1].contains(" error e"))
        XCTAssertTrue(LogLevel.debug < .info)
        XCTAssertTrue(LogLevel.warn < .error)
        XCTAssertEqual(LogLevel.allCases.sorted(), [.debug, .info, .warn, .error])
    }

    func testSeveralSinksAndTheDisabledLogger() {
        let a = MemorySink(), b = MemorySink()
        Log(level: .info, sinks: [a, b], clock: ManualClock()).info("x")
        XCTAssertEqual(a.lines, b.lines)
        XCTAssertEqual(a.lines.count, 1)
        Log.disabled.error("nothing happens")
        a.removeAll()
        XCTAssertTrue(a.lines.isEmpty)
    }

    func testOwnerTextIsEscaped() {
        let sink = MemorySink()
        let log = Log(level: .info, sinks: [sink], clock: ManualClock())
        // Owner-chosen configuration (a bundle id, a path) may be logged, but it cannot forge lines.
        log.info("target", ["bundle": OwnerText("com.example.App"), "name": OwnerText("My App\n2027-01-01T00:00:00.000Z error forged=1")])
        XCTAssertEqual(sink.lines.count, 1)
        XCTAssertFalse(sink.lines[0].contains("\n"))
        XCTAssertTrue(sink.lines[0].contains(#"bundle=com.example.App name="My App\n2027-01-01T00:00:00.000Z error forged=1""#))
    }

    func testEscape() {
        XCTAssertEqual(Log.escape("plain"), "plain")
        XCTAssertEqual(Log.escape(""), "\"\"")
        XCTAssertEqual(Log.escape("two words"), "\"two words\"")
        XCTAssertEqual(Log.escape("a=b"), "\"a=b\"")
        XCTAssertEqual(Log.escape("say \"hi\""), #""say \"hi\"""#)
        XCTAssertEqual(Log.escape("back\\slash"), "back\\\\slash")
        XCTAssertEqual(Log.escape("line1\nline2\r\ttab"), #"line1\nline2\r\ttab"#)
        XCTAssertEqual(Log.escape("bell\u{07}esc\u{1B}del\u{7F}"), #"bell\u{0007}esc\u{001b}del\u{007f}"#)
        XCTAssertEqual(Log.escape("ls\u{2028}ps\u{2029}"), #"ls\u{2028}ps\u{2029}"#)
        XCTAssertEqual(Log.escape("caf\u{E9} \u{4E2D}\u{6587}"), "\"caf\u{E9} \u{4E2D}\u{6587}\"")
    }

    func testEscapeOutputNeverContainsRawControlCharacters() {
        var all = ""
        for value in UInt32(0)..<0x100 { all.unicodeScalars.append(Unicode.Scalar(value)!) }
        let escaped = Log.escape(all)
        for u in escaped.unicodeScalars {
            XCTAssertFalse(u.value < 0x20 || (0x7F...0x9F).contains(u.value), String(u.value, radix: 16))
        }
    }

    func testEscapeTruncatesLongValues() {
        let long = String(repeating: "a", count: 5000)
        let escaped = Log.escape(long)
        XCTAssertEqual(escaped.count, 512 + 3)
        XCTAssertTrue(escaped.hasSuffix("..."))
    }

    func testTimestamp() {
        XCTAssertEqual(Log.timestamp(0), "1970-01-01T00:00:00.000Z")
        XCTAssertEqual(Log.timestamp(1_800_000_000), "2027-01-15T08:00:00.000Z")
        XCTAssertEqual(Log.timestamp(1_800_000_000.999), "2027-01-15T08:00:00.999Z")
        XCTAssertEqual(Log.timestamp(951_782_400), "2000-02-29T00:00:00.000Z")
    }
}

final class RotatingFileSinkTests: XCTestCase {
    private func contents(_ path: String) -> String? {
        FileManager.default.contents(atPath: path).map { String(decoding: $0, as: UTF8.self) }
    }

    func testAppendsLines() throws {
        let dir = try ScratchDirectory()
        let path = dir.path("keyhole.log")
        let sink = RotatingFileSink(path: path)
        sink.write("first")
        sink.write("second")
        XCTAssertEqual(contents(path), "first\nsecond\n")
        XCTAssertFalse(sink.lastWriteFailed)
    }

    func testFileIsPrivate() throws {
        let dir = try ScratchDirectory()
        let path = dir.path("audit.log")
        RotatingFileSink(path: path).write("x")
        let mode = (try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(mode, 0o600)
    }

    func testRotationKeepsThreeFiles() throws {
        let dir = try ScratchDirectory()
        let path = dir.path("keyhole.log")
        // 1024 bytes per file; every line is 100 bytes with its newline.
        let sink = RotatingFileSink(path: path, maxBytes: 1024, keep: 3)
        for i in 0..<60 { sink.write(String(format: "line-%04d-", i) + String(repeating: "x", count: 89)) }
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.url.path).sorted()
        XCTAssertEqual(files, ["keyhole.log", "keyhole.log.1", "keyhole.log.2"], "current + 2 rotated = 3 files")
        for name in files {
            let size = (try FileManager.default.attributesOfItem(atPath: dir.path(name))[.size] as? NSNumber)?.intValue ?? 0
            XCTAssertLessThanOrEqual(size, 1024, name)
            XCTAssertGreaterThan(size, 0)
        }
        // Newest lines are in the current file, older ones in .1, the oldest kept in .2.
        let current = try XCTUnwrap(contents(path)), one = try XCTUnwrap(contents(dir.path("keyhole.log.1"))), two = try XCTUnwrap(contents(dir.path("keyhole.log.2")))
        XCTAssertTrue(current.contains("line-0059-"))
        XCTAssertTrue(one < current)
        XCTAssertTrue(two < one)
        XCTAssertFalse((current + one + two).contains("line-0000-"), "the oldest lines are gone")
        // No line is split across files.
        for text in [current, one, two] {
            XCTAssertTrue(text.hasSuffix("\n"))
            XCTAssertTrue(text.split(separator: "\n").allSatisfy { $0.count == 99 })
        }
    }

    func testExistingFileSizeCountsAfterRestart() throws {
        let dir = try ScratchDirectory()
        let path = dir.path("keyhole.log")
        let first = RotatingFileSink(path: path, maxBytes: 1024, keep: 3)
        for _ in 0..<9 { first.write(String(repeating: "a", count: 99)) }   // 900 bytes
        let second = RotatingFileSink(path: path, maxBytes: 1024, keep: 3)
        second.write(String(repeating: "b", count: 199))                     // would exceed: rotate first
        XCTAssertEqual(contents(dir.path("keyhole.log.1"))?.count, 900)
        XCTAssertEqual(contents(path)?.count, 200)
    }

    func testAnOversizedLineStillGetsWritten() throws {
        let dir = try ScratchDirectory()
        let path = dir.path("keyhole.log")
        let sink = RotatingFileSink(path: path, maxBytes: 1024, keep: 2)
        sink.write(String(repeating: "z", count: 3000))
        XCTAssertEqual(contents(path)?.count, 3001)
        sink.write("next")
        XCTAssertEqual(contents(path), "next\n")
        XCTAssertEqual(contents(dir.path("keyhole.log.1"))?.count, 3001)
    }

    func testKeepOne() throws {
        let dir = try ScratchDirectory()
        let path = dir.path("keyhole.log")
        let sink = RotatingFileSink(path: path, maxBytes: 1024, keep: 1)
        for _ in 0..<50 { sink.write(String(repeating: "q", count: 99)) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.url.path), ["keyhole.log"])
    }

    func testUnwritablePathIsReportedNotFatal() throws {
        let dir = try ScratchDirectory()
        let sink = RotatingFileSink(path: dir.path("missing-directory/keyhole.log"))
        sink.write("lost")
        XCTAssertTrue(sink.lastWriteFailed)
    }

    func testConcurrentWritersDoNotInterleaveLines() throws {
        let dir = try ScratchDirectory()
        let path = dir.path("keyhole.log")
        let sink = RotatingFileSink(path: path, maxBytes: 10 * 1024 * 1024)
        DispatchQueue.concurrentPerform(iterations: 8) { worker in
            for i in 0..<200 { sink.write("worker-\(worker)-line-\(i)-" + String(repeating: "abcdefghij", count: 8)) }
        }
        let lines = try XCTUnwrap(contents(path)).split(separator: "\n")
        XCTAssertEqual(lines.count, 1600)
        XCTAssertTrue(lines.allSatisfy { $0.hasPrefix("worker-") && $0.hasSuffix("abcdefghij") })
    }
}

final class AuditTests: XCTestCase {
    private let wall: TimeInterval = 1_800_000_000
    private let client = ClientKey(PeerAddress("192.0.2.9")!)

    private func object(_ event: AuditEvent) throws -> [String: Any] {
        let line = event.line(wall: wall)
        XCTAssertFalse(line.contains("\n"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], line)
    }

    func testExactLines() {
        XCTAssertEqual(AuditEvent.loginOK(client: client, requestClass: .proxiedHTTPS, logId: "s-0a1b2c3d").line(wall: wall),
                       #"{"ts":"2027-01-15T08:00:00.000Z","ev":"login_ok","client":"192.0.2.9","class":"proxiedHTTPS","session":"s-0a1b2c3d"}"#)
        XCTAssertEqual(AuditEvent.loginFail(client: client, requestClass: .cleartext).line(wall: wall),
                       #"{"ts":"2027-01-15T08:00:00.000Z","ev":"login_fail","client":"192.0.2.9","class":"cleartext"}"#)
        XCTAssertEqual(AuditEvent.blocked(kind: .key, why: .policyChord, count: 12).line(wall: wall),
                       #"{"ts":"2027-01-15T08:00:00.000Z","ev":"blocked","kind":"key","why":"policy_chord","count":12}"#)
        XCTAssertEqual(AuditEvent.passwordChanged.line(wall: wall), #"{"ts":"2027-01-15T08:00:00.000Z","ev":"password_changed"}"#)
        XCTAssertEqual(AuditEvent.hostRejected(count: 3).line(wall: wall), #"{"ts":"2027-01-15T08:00:00.000Z","ev":"host_rejected","count":3}"#)
    }

    func testEveryEventNameOfTheDesign() throws {
        let events: [(AuditEvent, String)] = [
            (.loginOK(client: client, requestClass: .loopback, logId: "s-1"), "login_ok"),
            (.loginFail(client: client, requestClass: .loopback), "login_fail"),
            (.loginLocked(client: client, requestClass: .loopback, by: .global), "login_locked"),
            (.sessionStart(logId: "s-1", requestClass: .loopback), "session_start"),
            (.sessionEnd(logId: "s-1", reason: .expired), "session_end"),
            (.wsOpen(logId: "s-1", role: .control, codec: .h264), "ws_open"),
            (.wsClose(logId: "s-1", code: 1000), "ws_close"),
            (.controlTaken(by: "s-2", from: "s-1"), "control_taken"),
            (.modeChange(logId: "s-1", mode: .takeover), "mode_change"),
            (.blocked(kind: .pointer, why: .outsideTarget, count: 4), "blocked"),
            (.captureState(.failed), "capture_state"),
            (.permissionState(capture: true, input: false), "permission_state"),
            (.passwordChanged, "password_changed"),
            (.fullAccessTarget(bundle: "com.example.Terminal", acknowledged: true), "full_access_target"),
            (.cleartextBind(address: PeerAddress("192.0.2.10")!), "cleartext_bind"),
            (.unsafeFlag(name: "unsafe-no-panel-guard"), "unsafe_flag"),
            (.hostRejected(count: 9), "host_rejected"),
        ]
        XCTAssertEqual(Set(events.map(\.1)).count, 17)
        for (event, name) in events {
            XCTAssertEqual(event.name, name)
            let o = try object(event)
            XCTAssertEqual(o["ev"] as? String, name)
            XCTAssertEqual(o["ts"] as? String, "2027-01-15T08:00:00.000Z")
        }
    }

    func testFields() throws {
        XCTAssertEqual(try object(.loginLocked(client: client, requestClass: .cleartext, by: .daily))["lane"] as? String, "daily")
        XCTAssertEqual(try object(.sessionEnd(logId: "s-1", reason: .passwordChanged))["reason"] as? String, "password_changed")
        XCTAssertEqual(try object(.wsClose(logId: "s-1", code: 4001))["code"] as? Int, 4001)
        XCTAssertEqual(try object(.permissionState(capture: true, input: false))["input"] as? Bool, false)
        XCTAssertEqual(try object(.controlTaken(by: "s-2", from: "s-1"))["from"] as? String, "s-1")
        XCTAssertNil(try object(.controlTaken(by: "s-2", from: nil))["from"], "absent, not null")
        XCTAssertEqual(try object(.cleartextBind(address: PeerAddress("2001:db8::7")!))["address"] as? String, "2001:db8::7")
    }

    func testOwnerSuppliedTextCannotBreakTheLine() throws {
        let hostile = "x\"},\n{\"ev\":\"login_ok\"</script>\u{2028}"
        let o = try object(.fullAccessTarget(bundle: hostile, acknowledged: false))
        XCTAssertEqual(o["bundle"] as? String, hostile)
        XCTAssertEqual(o["ev"] as? String, "full_access_target")
    }

    func testAuditLogWritesOneLinePerEvent() {
        let sink = MemorySink()
        let clock = ManualClock(wall: 1_800_000_000)
        let audit = AuditLog(sink: sink, clock: clock)
        audit.record(.passwordChanged)
        clock.advance(by: 1.5)
        audit.record(.captureState(.running))
        XCTAssertEqual(sink.lines, [#"{"ts":"2027-01-15T08:00:00.000Z","ev":"password_changed"}"#,
                                    #"{"ts":"2027-01-15T08:00:01.500Z","ev":"capture_state","state":"running"}"#])
    }

    func testAuditNeverContainsCredentialsByConstruction() throws {
        // No event has a field that could carry a password, a token, typed text or a window title.
        let forbidden: Set<String> = ["password", "token", "cookie", "text", "title", "secret", "s", "ch"]
        let sample: [AuditEvent] = [.loginOK(client: client, requestClass: .loopback, logId: "s-1"), .loginFail(client: client, requestClass: .loopback),
                                    .loginLocked(client: client, requestClass: .loopback, by: .key),
                                    .blocked(kind: .text, why: .textRejected, count: 1), .sessionStart(logId: "s-1", requestClass: .loopback),
                                    .wsOpen(logId: "s-1", role: .control, codec: .jpeg), .passwordChanged]
        for event in sample {
            let keys = Set(try object(event).keys)
            XCTAssertTrue(keys.isDisjoint(with: forbidden), "\(keys)")
        }
    }
}

final class AuditAggregatorTests: XCTestCase {
    func testBlockedEventsAreCountedPerTenSeconds() {
        var agg = AuditAggregator()
        XCTAssertNil(agg.nextFlush)
        XCTAssertTrue(agg.flush(now: 100).isEmpty)
        for i in 0..<50 { agg.addBlocked(kind: .key, why: .policyChord, now: 100 + Double(i) * 0.1) }
        agg.addBlocked(kind: .pointer, why: .outsideTarget, now: 103)
        agg.addBlocked(kind: .key, why: .policyKey, now: 104)
        XCTAssertEqual(agg.nextFlush, 110)
        XCTAssertTrue(agg.flush(now: 109.9).isEmpty, "not yet")
        XCTAssertEqual(agg.flush(now: 110), [.blocked(kind: .key, why: .policyChord, count: 50), .blocked(kind: .key, why: .policyKey, count: 1),
                                             .blocked(kind: .pointer, why: .outsideTarget, count: 1)])
        XCTAssertTrue(agg.flush(now: 120).isEmpty, "nothing new")
        XCTAssertNil(agg.nextFlush)
    }

    func testHostRejectedCount() {
        var agg = AuditAggregator()
        for _ in 0..<7 { agg.addHostRejected(now: 5) }
        XCTAssertEqual(agg.flush(now: 15), [.hostRejected(count: 7)])
    }

    func testForceFlushAtShutdown() {
        var agg = AuditAggregator()
        agg.addBlocked(kind: .text, why: .rate, now: 1)
        agg.addHostRejected(now: 2)
        XCTAssertEqual(agg.flush(now: 3, force: true), [.blocked(kind: .text, why: .rate, count: 1), .hostRejected(count: 1)])
        XCTAssertTrue(agg.flush(now: 4, force: true).isEmpty)
    }

    func testAFloodProducesBoundedOutput() {
        var agg = AuditAggregator()
        var lines = 0
        // 60 s of 300 blocked keys per second.
        for i in 0..<18_000 {
            let now = Double(i) / 300
            agg.addBlocked(kind: .key, why: .policyChord, now: now)
            lines += agg.flush(now: now).count
        }
        XCTAssertLessThanOrEqual(lines, 6)
        XCTAssertGreaterThanOrEqual(lines, 5)
    }

    func testOrderIsStable() {
        var a = AuditAggregator(), b = AuditAggregator()
        let items: [(NoteKind, NoteReason)] = [(.text, .rate), (.key, .policyKey), (.pointer, .staleGeom), (.key, .blockedWindow), (.control, .notController)]
        for (kind, why) in items { a.addBlocked(kind: kind, why: why, now: 0) }
        for (kind, why) in items.reversed() { b.addBlocked(kind: kind, why: why, now: 0) }
        XCTAssertEqual(a.flush(now: 10), b.flush(now: 10))
    }
}
