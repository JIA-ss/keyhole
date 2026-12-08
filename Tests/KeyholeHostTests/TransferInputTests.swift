import XCTest
import KeyholeCore
@testable import KeyholeHost

/// A transfer feature that records what the input stage asks of it.
private final class FakeEngine: PasteEngine {
    private let lock = NSLock()
    private var stored: [String] = []
    var failure: NoteReason?
    var onPrepare: (() -> Void)?

    var events: [String] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    private func add(_ event: String) {
        lock.lock()
        stored.append(event)
        lock.unlock()
    }

    func willDeliverInput() { add("arm") }

    func preparePaste(_ request: PasteRequest) -> Refusable<PasteTicket> {
        add("prepare \(request.ids.count)")
        onPrepare?()
        if let failure { return .failure(failure) }
        return .success(PasteTicket(request: request, kind: .files, bytes: 1, saved: true, startedAt: 0))
    }

    func pasteDelivered(_ ticket: PasteTicket) { add("delivered") }
    func pasteRefused(_ ticket: PasteTicket, why: NoteReason) { add("refused \(why.rawValue)") }
}

/// The paste job in the real input router, over the recording backend (docs/transfer.md T6.2).
final class PasteJobTests: XCTestCase {
    private let request = PasteRequest(session: SessionID(token: "s"), logId: "s1", ids: [String(repeating: "A", count: 22)])

    private func make(_ arguments: [String] = ["--allow-upload"]) -> (RouterHarness, FakeEngine) {
        let h = RouterHarness(arguments)
        let engine = FakeEngine()
        h.router.transfer = engine
        objc_setAssociatedObject(h, "engine", engine, .OBJC_ASSOCIATION_RETAIN)
        return (h, engine)
    }

    /// Submits a paste and waits for its one answer: "ok" or the reason.
    private func paste(_ h: RouterHarness) -> String {
        let answers = Locked<[NoteReason?]>([])
        h.router.submitPaste(request) { why in answers.withLock { $0.append(why) } }
        h.router.waitUntilIdle()
        XCTAssertEqual(answers.value.count, 1, "exactly one answer")
        guard let answer = answers.value.first else { return "none" }
        return answer?.rawValue ?? "ok"
    }

    private func keys(_ h: RouterHarness) -> [String] {
        h.backend.calls.compactMap { call in
            if case .key(let vk, let down, let flags, _, _, _) = call {
                return "\(vk) \(down ? "down" : "up")\(flags & CGEventFlags.maskCommand.rawValue != 0 ? " cmd" : "")"
            }
            return nil
        }
    }

    func testThePasteIsOrderedWithTheKeysAroundIt() {
        let (h, engine) = make()
        // The input queue is held while three things arrive.
        let hold = DispatchSemaphore(value: 0)
        h.queue.async { hold.wait() }
        let answers = Locked<[NoteReason?]>([])
        XCTAssertNil(h.router.submit(.key(vk: 0, down: true, mods: [], isRepeat: false, ch: "a"), from: "t"))
        h.router.submitPaste(request) { why in answers.withLock { $0.append(why) } }
        XCTAssertNil(h.router.submit(.key(vk: 11, down: true, mods: [], isRepeat: false, ch: "b"), from: "t"))
        XCTAssertTrue(answers.value.isEmpty, "answered when the job was processed, not before")
        hold.signal()
        h.router.waitUntilIdle()

        XCTAssertEqual(answers.value.count, 1)
        XCTAssertNil(answers.value.first ?? .rate)
        XCTAssertEqual(keys(h), ["0 down", "9 down cmd", "9 up cmd", "11 down"])
        // The internal Cmd+V does not arm the clipboard watcher; the keys do.
        XCTAssertEqual(engine.events, ["arm", "prepare 1", "delivered", "arm"])
        // The menu-shortcut route, as for an allowed Command chord.
        let kinds = h.backend.calls.compactMap { call -> KeyRouteKind? in
            if case .key(9, _, _, let kind, _, _) = call { return kind }
            return nil
        }
        XCTAssertEqual(kinds, [.menuShortcut, .menuShortcut])
    }

    func testTheClientsOwnCmdVIsStillRefusedWithoutAllowPaste() {
        let (h, engine) = make()
        XCTAssertNotNil(h.key(9, down: true, mods: .command, ch: "v"), "--allow-paste is off")
        XCTAssertTrue(keys(h).isEmpty)
        XCTAssertEqual(paste(h), "ok", "only the policy check is bypassed, and only for the upload paste")
        XCTAssertEqual(keys(h), ["9 down cmd", "9 up cmd"])
        XCTAssertEqual(engine.events, ["prepare 1", "delivered"])
    }

    func testAJobOlderThanFiveSecondsIsAnsweredAndNotExecuted() {
        let (h, engine) = make()
        let hold = DispatchSemaphore(value: 0)
        h.queue.async { hold.wait() }
        let answers = Locked<[NoteReason?]>([])
        h.router.submitPaste(request) { why in answers.withLock { $0.append(why) } }
        h.clock.advance(by: WireLimits.pasteJobTTL + 0.1)
        hold.signal()
        h.router.waitUntilIdle()
        XCTAssertEqual(answers.value.count, 1)
        XCTAssertEqual(answers.value.first ?? nil, .inputOverflow)
        XCTAssertTrue(engine.events.isEmpty, "the pasteboard was never touched")
        XCTAssertTrue(keys(h).isEmpty)
    }

    func testRefusalReasons() {
        // Gate A at arrival.
        var (h, engine) = make()
        h.permitted = false
        XCTAssertEqual(paste(h), "no_permission")
        (h, engine) = make()
        h.environment.status.session = .locked
        XCTAssertEqual(paste(h), "locked")
        (h, engine) = make()
        h.environment.status.target = .hidden
        XCTAssertEqual(paste(h), "outside_target")
        XCTAssertTrue(engine.events.isEmpty)

        // The focus verdict: keys may not go to a file panel.
        (h, engine) = make()
        h.panelGuard.focus = (.filePanel, 7)
        XCTAssertEqual(paste(h), "blocked_window")
        XCTAssertTrue(engine.events.isEmpty, "refused before the pasteboard is taken")

        // The transfer feature refuses.
        for reason in [NoteReason.badUpload, .badImage, .pasteBusy] {
            (h, engine) = make()
            engine.failure = reason
            XCTAssertEqual(paste(h), reason.rawValue)
            XCTAssertEqual(engine.events, ["prepare 1"])
            XCTAssertTrue(keys(h).isEmpty)
        }

        // The key-down is refused: the pasteboard goes back at once.
        (h, engine) = make()
        h.backend.refusal = BackendRefusal(.noPermission, "refused by the test")
        XCTAssertEqual(paste(h), "no_permission")
        XCTAssertEqual(engine.events, ["prepare 1", "refused no_permission"])

        // The world changes while the pasteboard is being taken.
        (h, engine) = make()
        let harness = h
        engine.onPrepare = { harness.environment.status.session = .locked }
        XCTAssertEqual(paste(h), "locked")
        XCTAssertEqual(engine.events, ["prepare 1", "refused locked"])
        XCTAssertTrue(keys(h).isEmpty)

        // No transfer feature.
        h = RouterHarness(["--allow-upload"])
        XCTAssertEqual(paste(h), "view_only")
    }

    func testAQueuedPasteIsAnsweredWhenInputIsFlushed() {
        for (reason, expected) in [(InputFlushReason.controllerChanged, NoteReason.notController), (.controllerDisconnected, .notController),
                                   (.sessionEnded, .notController), (.hostLocked, .locked)] {
            let (h, engine) = make()
            let hold = DispatchSemaphore(value: 0)
            h.queue.async { hold.wait() }
            let answers = Locked<[NoteReason?]>([])
            h.router.submitPaste(request) { why in answers.withLock { $0.append(why) } }
            h.router.flush(reason)
            XCTAssertEqual(answers.value.count, 1, "answered at the flush")
            XCTAssertEqual(answers.value.first ?? nil, expected)
            hold.signal()
            h.router.waitUntilIdle()
            XCTAssertEqual(answers.value.count, 1)
            XCTAssertTrue(engine.events.isEmpty)
            XCTAssertTrue(keys(h).isEmpty)
        }
    }

    func testOnlyDownsAndTextArmTheWatcher() {
        let (h, engine) = make()
        _ = h.router.submit(.move(g: 1, x: 0.5, y: 0.5, buttons: 0, mods: []), from: "t")
        _ = h.router.submit(.wheel(g: 1, x: 0.5, y: 0.5, dx: 0, dy: -120, mods: []), from: "t")
        h.router.waitUntilIdle()
        XCTAssertTrue(engine.events.isEmpty)
        h.button(100, 100, down: true)
        XCTAssertEqual(engine.events, ["arm"])
        h.button(100, 100, down: false)
        XCTAssertEqual(engine.events, ["arm"])
        h.key(0, down: true, ch: "a")
        h.key(0, down: false, ch: "a")
        XCTAssertEqual(engine.events, ["arm", "arm"])
        _ = h.router.submit(.text("hi"), from: "t")
        h.router.waitUntilIdle()
        XCTAssertEqual(engine.events.count, 3)
        // An event that is refused arms nothing.
        h.environment.status.target = .hidden
        h.button(100, 100, down: true)
        XCTAssertEqual(engine.events.count, 3)
    }
}

/// The test hooks and `doctor` (docs/transfer.md T9, T10.2).
final class TransferHooksTests: XCTestCase {
    private func json(_ response: HTTPResponse?) -> [String: Any] {
        guard let response else { return [:] }
        return (try? JSONSerialization.jsonObject(with: response.body) as? [String: Any]) ?? [:]
    }

    func testThePasteboardHooksWriteAsAForeignWriterAndReportHashesOnly() {
        let h = TransferHarness(self)
        let hooks = TestHooks(clock: OffsetClock(), sink: h.sink)
        hooks.transfer = h.coordinator
        hooks.testClipDirectory = h.state + "/test-clip"
        h.coordinator?.opener.exemptDirectories = [h.state + "/test-clip"]
        let cookie = h.login()
        let (client, transport) = h.connect(cookie)
        func post(_ query: String) -> Int { hooks.handle(Fixtures.post("/api/test/pasteboard?\(query)", body: ""))?.status ?? 0 }
        func report() -> [String: Any] { json(hooks.handle(Fixtures.get("/api/test/pasteboard"))) }

        XCTAssertEqual(post("do=nonsense"), 400)
        XCTAssertEqual(post(""), 400)
        XCTAssertEqual(post("access=maybe"), 400)
        XCTAssertEqual(post("local-idle=-1"), 400)

        // Text, offered like any copy of the target.
        h.copy(from: client) { XCTAssertEqual(post("do=text"), 200) }
        XCTAssertEqual(transport.messages("clip").last?["s"] as? String, TestHooks.clipText)
        XCTAssertEqual(TestHooks.clipText.utf8.count, 31)
        var state = report()
        XCTAssertEqual(state["kinds"] as? [String], ["text"])
        XCTAssertEqual((state["text"] as? [String: Any])?["bytes"] as? Int, 31)
        XCTAssertEqual(((state["text"] as? [String: Any])?["sha256"] as? String)?.count, 64)
        XCTAssertEqual(state["pendingRestore"] as? Bool, false)
        XCTAssertEqual(state["markers"] as? [String], [])
        XCTAssertFalse("\(state)".contains("Keyhole fixture"), "no content in the report")

        // Files: four items, two offerable, from below the state directory (the test exemption).
        h.copy(from: client) { XCTAssertEqual(post("do=files"), 200) }
        let clip = transport.messages("clip").last
        XCTAssertEqual((clip?["files"] as? [[String: Any]])?.map { $0["name"] as? String }, ["fixture-clip.txt", "\u{62A5}\u{544A} 2.bin"])
        XCTAssertEqual((clip?["files"] as? [[String: Any]])?.map { $0["size"] as? Int }, [13, 256])
        XCTAssertEqual(clip?["skipped"] as? Int, 2)
        state = report()
        XCTAssertEqual(state["kinds"] as? [String], ["files"])
        XCTAssertEqual(state["items"] as? Int, 4)
        XCTAssertEqual((state["files"] as? [[String: Any]])?.count, 4)
        let transfer = json(hooks.handle(Fixtures.get("/api/test/transfer")))
        XCTAssertEqual(transfer["tokens"] as? Int, 2)
        XCTAssertEqual(transfer["openFiles"] as? Int, HeldFile.openCount)
        XCTAssertEqual(transfer["bytes"] as? Int, 0)

        // Markers.
        for (mode, marker) in [("concealed", PasteboardTypes.concealed), ("remote", PasteboardTypes.remoteClipboard)] {
            let notes = transport.messages("note").count
            h.copy(from: client) { XCTAssertEqual(post("do=\(mode)"), 200) }
            XCTAssertEqual(transport.messages("note").count, notes + 1, mode)
            XCTAssertEqual(transport.messages("note").last?["why"] as? String, "clip_concealed")
            XCTAssertEqual(report()["markers"] as? [String], [marker])
        }
        let clips = transport.messages("clip").count
        var notes = transport.messages("note").count
        h.copy(from: client) { XCTAssertEqual(post("do=source-other"), 200) }
        XCTAssertEqual(transport.messages("clip").count, clips, "silently dropped")
        XCTAssertEqual(transport.messages("note").count, notes)

        // The access override and the local idle time.
        XCTAssertEqual(post("access=ask"), 200)
        h.copy(from: client) { XCTAssertEqual(post("do=text"), 200) }
        XCTAssertEqual(transport.messages("note").last?["why"] as? String, "clip_denied")
        XCTAssertEqual(post("access=allow&local-idle=0"), 200)
        notes = transport.messages("note").count
        h.copy(from: client) { XCTAssertEqual(post("do=image"), 200) }
        XCTAssertEqual(transport.messages("clip").count, clips, "somebody is at the Mac")
        XCTAssertEqual(transport.messages("note").count, notes)
        XCTAssertEqual(post("local-idle=3600"), 200)
        h.copy(from: client) { XCTAssertEqual(post("do=image"), 200) }
        XCTAssertEqual(transport.messages("clip").last?["kind"] as? String, "image")
        XCTAssertEqual((report()["image"] as? [String: Any])?["tiff"] as? Bool, false)

        // An upload in the transfer report: sizes and states, no id and no name.
        let id = h.upload(cookie, name: "secret-name.txt")
        let uploads = json(hooks.handle(Fixtures.get("/api/test/transfer")))
        XCTAssertEqual((uploads["uploads"] as? [[String: Any]])?.count, 1)
        XCTAssertEqual(Set((uploads["uploads"] as? [[String: Any]])?.first?.keys.map { $0 } ?? []), ["size", "kind", "pasted", "complete"])
        XCTAssertEqual(uploads["bytes"] as? Int, 5)
        let text = String(decoding: hooks.handle(Fixtures.get("/api/test/transfer"))?.body ?? Data(), as: UTF8.self)
        XCTAssertFalse(text.contains(id))
        XCTAssertFalse(text.contains("secret-name"))
        XCTAssertEqual(post("do=clear"), 200)
        XCTAssertEqual(report()["items"] as? Int, 0)
        h.settle()
        h.leak.verify()
    }

    func testWithoutATestPasteboardNothingIsWritten() {
        let h = TransferHarness(self)
        let hooks = TestHooks(clock: OffsetClock(), sink: h.sink)
        hooks.transfer = h.coordinator
        let count = h.board.changeCount
        XCTAssertEqual(hooks.handle(Fixtures.post("/api/test/pasteboard?do=text", body: ""))?.status, 400)
        XCTAssertEqual(h.board.changeCount, count)
        // Without the transfer feature the routes do not exist.
        let bare = TestHooks(clock: OffsetClock(), sink: h.sink)
        XCTAssertNil(bare.handle(Fixtures.get("/api/test/pasteboard")))
        XCTAssertNil(bare.handle(Fixtures.get("/api/test/transfer")))
        XCTAssertEqual(bare.handle(Fixtures.post("/api/test/pasteboard?do=text", body: ""))?.status, 404)
    }
}

final class TransferDoctorTests: XCTestCase {
    private let granted = SystemState.Permissions(capture: true, accessibility: true, postEvents: true)

    private func report(_ arguments: [String] = ["--target", "dev.keyhole.fixture"], access: PasteboardAccessState, inBundle: Bool = true,
                        prepare: (StateDirectory) throws -> Void = { _ in }) throws -> DoctorCommand.Report {
        let path = Fixtures.temporaryDirectory(self)
        let directory = StateDirectory(path: path)
        try directory.writeAuth(Fixtures.storedAuth())
        try prepare(directory)
        let flags = try ArgParser.parse(["doctor"] + arguments).flags
        return DoctorCommand.report(flags: flags, environment: ["KEYHOLE_STATE_DIR": path], permissions: granted, selfResponsible: true,
                                    pasteboardAccess: access, insideAppBundle: inBundle)
    }

    private func check(_ report: DoctorCommand.Report, _ name: String) -> (level: String, detail: String)? {
        report.checks.first { $0.name == name }.map { ($0.level.rawValue, $0.detail) }
    }

    func testPasteboardAccess() throws {
        let both = ["--target", "dev.keyhole.fixture", "--allow-clipboard-out", "--allow-upload"]
        var r = try report(both, access: .allow)
        XCTAssertEqual(check(r, "pasteboard-access")?.level, "ok")
        XCTAssertEqual(check(r, "pasteboard-access")?.detail, "allowed")
        XCTAssertEqual(r.exitCode, 0)

        for access in [PasteboardAccessState.ask, .standard, .deny] {
            r = try report(both, access: access)
            XCTAssertEqual(check(r, "pasteboard-access")?.level, "warn", access.rawValue)
            let detail = check(r, "pasteboard-access")?.detail ?? ""
            XCTAssertTrue(detail.hasPrefix(access == .deny ? "denied" : "asks first"), detail)
            XCTAssertTrue(detail.contains("clipboard-out is inactive and the previous clipboard is not restored after a remote paste; "
                + "allow Keyhole under Privacy & Security > Paste from Other Apps"), detail)
            XCTAssertEqual(r.exitCode, 0, "a warning, not a failure")
            // Without a transfer flag it is information only.
            XCTAssertNotEqual(check(try report(access: access), "pasteboard-access")?.level, "warn")
            XCTAssertNotNil(check(try report(access: access), "pasteboard-access"), "shown always")
        }
        r = try report(both, access: .unavailable)
        XCTAssertEqual(check(r, "pasteboard-access")?.level, "ok")
        XCTAssertEqual(check(r, "pasteboard-access")?.detail, "not available on this macOS")

        r = try report(both, access: .allow, inBundle: false)
        XCTAssertTrue(check(r, "pasteboard-access")?.detail.contains("measured for this process; the installed app can differ") ?? false)
        r = try report(both, access: .unavailable, inBundle: false)
        XCTAssertEqual(check(r, "pasteboard-access")?.detail, "not available on this macOS")
    }

    func testTransferDirectory() throws {
        let both = ["--target", "dev.keyhole.fixture", "--allow-upload"]
        var r = try report(both, access: .allow)
        XCTAssertEqual(check(r, "transfer-dir")?.level, "ok")
        XCTAssertEqual(check(r, "transfer-dir")?.detail, "not created yet")

        r = try report(both, access: .allow) { directory in
            let store = TransferStore(root: directory.transferDirectory, quotaBytes: 1000)
            XCTAssertTrue(store.prepare())
            guard case .success(let reservation) = store.reserve(session: SessionID(token: "s"), kind: .file, name: "private-name.txt", size: 7, now: 0) else {
                return XCTFail("not reserved")
            }
            XCTAssertEqual(write(reservation.fd, "content", 7), 7)
            close(reservation.fd)
            XCTAssertTrue(store.complete(id: reservation.id, wallNow: 0))
        }
        XCTAssertEqual(check(r, "transfer-dir")?.level, "ok")
        XCTAssertEqual(check(r, "transfer-dir")?.detail, "private; 1 uploads, 7 bytes")
        XCTAssertFalse(r.json.serialized().contains("private-name"))
        XCTAssertFalse(r.json.serialized().contains("/transfer"), "no path in the report")
        XCTAssertEqual(r.exitCode, 0)

        // Anything else fails; with a transfer flag doctor's exit code says so.
        let wrong: (StateDirectory) throws -> Void = { directory in
            XCTAssertEqual(mkdir(directory.transferDirectory, 0o755), 0)
        }
        r = try report(both, access: .allow, prepare: wrong)
        XCTAssertEqual(check(r, "transfer-dir")?.level, "fail")
        XCTAssertEqual(r.exitCode, CLI.exitConfig)
        r = try report(access: .allow, prepare: wrong)
        XCTAssertEqual(check(r, "transfer-dir")?.level, "fail")
        XCTAssertEqual(r.exitCode, 0)
        r = try report(both, access: .allow) { directory in
            try Data().write(to: URL(fileURLWithPath: directory.transferDirectory))
        }
        XCTAssertEqual(check(r, "transfer-dir")?.level, "fail")
    }

    func testTheStateDirectoryNamesItsTransferPlaces() {
        let directory = StateDirectory(path: "/tmp/x")
        XCTAssertEqual(directory.transferDirectory, "/tmp/x/transfer")
        XCTAssertEqual(directory.testClipDirectory, "/tmp/x/test-clip")
    }
}
