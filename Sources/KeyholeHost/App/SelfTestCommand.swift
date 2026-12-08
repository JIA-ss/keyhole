import Foundation
import AppKit
import ApplicationServices
import CoreGraphics
import KeyholeCore

/// `keyhole selftest` (design 9.5 and section 16, tier 3): runs the delivery matrix against the
/// repository's own KeyholeFixture and prints a capability report.
///
/// The only application this command starts, captures or sends events to is KeyholeFixture: the
/// executable must carry that name, the input stage is confined to the pid of the process started
/// here, and every event passes the same router as in `serve`. Without the Accessibility permission
/// nothing is started and nothing is posted: the command prints
/// `SKIPPED: Accessibility not granted` and exits with code 77.
///
/// Permissions are requested (the system prompts) only inside the app bundle or with
/// `--request-permissions`; otherwise they are only read.
public enum SelfTestCommand {
    public static let skipCode: Int32 = 77
    public static let skipAccessibility = "SKIPPED: Accessibility not granted"
    public static let skipPostEvents = "SKIPPED: event posting not granted"
    public static let fixtureName = "KeyholeFixture"

    public struct Options: Sendable, Equatable {
        public var capture = false
        public var input = false
        public var takeover = false
        public var report: String?
        public var requestPermissions = false
        public var fixture: String?

        public init() {}
    }

    /// One row of the matrix.
    public struct Row: Sendable, Equatable {
        public var action: String
        public var transport: String
        public var delivered: Bool
        public var cursorMoved: Bool
        public var frontChanged: Bool
        public var detail: String

        public var json: JSONValue {
            .obj(("action", .string(action)), ("transport", .string(transport)), ("delivered", .bool(delivered)),
                 ("cursor_moved", .bool(cursorMoved)), ("front_changed", .bool(frontChanged)), ("detail", .string(detail)))
        }

        public var line: String {
            let mark = delivered ? "ok  " : "FAIL"
            var extras: [String] = []
            if cursorMoved { extras.append("real cursor moved") }
            if frontChanged { extras.append("frontmost app changed") }
            if !detail.isEmpty { extras.append(detail) }
            let name = action.padding(toLength: 14, withPad: " ", startingAt: 0)
            let path = transport.padding(toLength: 12, withPad: " ", startingAt: 0)
            return "[\(mark)] \(name) \(path) \(extras.joined(separator: "; "))"
        }
    }

    /// The fixture executable: `--fixture`, or the one next to this executable. Anything that is
    /// not named KeyholeFixture is refused.
    public static func fixturePath(option: String?, executable: String?) -> Result<String, ServeCommand.Failure> {
        let path: String
        if let option {
            path = (option as NSString).expandingTildeInPath
        } else if let executable {
            path = ((executable as NSString).deletingLastPathComponent as NSString).appendingPathComponent(fixtureName)
        } else {
            return .failure(.init(message: "cannot find \(fixtureName): pass --fixture <path>", code: CLI.exitConfig))
        }
        guard (path as NSString).lastPathComponent == fixtureName else {
            return .failure(.init(message: "selftest only runs against \(fixtureName); '\((path as NSString).lastPathComponent)' is refused",
                                  code: CLI.exitConfig))
        }
        guard FileManager.default.isExecutableFile(atPath: path) else {
            return .failure(.init(message: "\(fixtureName) not found at \(path): run 'swift build' or pass --fixture", code: CLI.exitConfig))
        }
        return .success(path)
    }

    /// Whether this run may show permission prompts.
    public static func mayRequest(option: Bool, insideAppBundle: Bool) -> Bool {
        option || insideAppBundle
    }

    /// Asks the system for the two input permissions. Shows prompts.
    public static func requestInputPermissions() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        _ = CGRequestPostEventAccess()
    }

    public static func run(options: Options, environment: [String: String]) -> Int32 {
        var options = options
        if !options.capture && !options.input && !options.takeover { options.input = true }
        let out: (String) -> Void = { print($0) }

        let caps = SkyLight.shared.capabilities
        out("keyhole selftest (fixture only)")
        out("OS build: \(HostProfile.currentBuild())")
        out("Capabilities:")
        for line in caps.lines { out("  " + line) }

        var permissions = SystemState.preflightPermissions()
        if (options.input || options.takeover), !permissions.input,
           mayRequest(option: options.requestPermissions, insideAppBundle: SystemState.runsInsideAppBundle()) {
            requestInputPermissions()
            permissions = SystemState.preflightPermissions()
        }
        out("Permissions: screen recording \(permissions.capture ? "granted" : "missing"), "
            + "accessibility \(permissions.accessibility ? "granted" : "missing"), "
            + "post events \(permissions.postEvents ? "granted" : "missing")")

        var document: [(String, JSONValue)] = [
            ("build", .string(HostProfile.currentBuild())), ("capabilities", caps.json),
            ("permissions", .obj(("capture", .bool(permissions.capture)), ("accessibility", .bool(permissions.accessibility)),
                                 ("post_events", .bool(permissions.postEvents)))),
        ]
        func finish(_ code: Int32, skipped: String? = nil, rows: [Row] = []) -> Int32 {
            if let skipped { document.append(("skipped", .string(skipped))) }
            document.append(("rows", .array(rows.map(\.json))))
            if let path = options.report {
                let text = JSONValue.object(document.map { JSONMember($0.0, $0.1) }).serialized() + "\n"
                do {
                    try text.write(toFile: (path as NSString).expandingTildeInPath, atomically: true, encoding: .utf8)
                } catch {
                    CLI.error("cannot write the report: \(error.localizedDescription)")
                }
            }
            return code
        }

        if options.input || options.takeover {
            // Nothing is started and nothing is posted without the permissions.
            guard permissions.accessibility else {
                out(skipAccessibility)
                return finish(skipCode, skipped: skipAccessibility)
            }
            guard permissions.postEvents else {
                out(skipPostEvents)
                return finish(skipCode, skipped: skipPostEvents)
            }
        }
        if options.capture, !permissions.capture {
            out("SKIPPED: Screen Recording not granted")
            return finish(skipCode, skipped: "SKIPPED: Screen Recording not granted")
        }

        let path: String
        switch fixturePath(option: options.fixture, executable: Bundle.main.executablePath) {
        case .failure(let failure):
            CLI.error(failure.message)
            return finish(failure.code)
        case .success(let value): path = value
        }

        let run = SelfTestRun(fixturePath: path, options: options, environment: environment, out: out)
        // The matrix sleeps and waits; the main run loop keeps serving the fixture's replies and the
        // layout tables in the meantime.
        var code: Int32 = CLI.exitFailure
        var rows: [Row] = []
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            (code, rows) = run.execute()
            done.signal()
        }
        while done.wait(timeout: .now()) == .timedOut {
            CFRunLoopRunInMode(.defaultMode, 0.05, true)
        }
        for (key, value) in run.extraDocument { document.append((key, value)) }
        return finish(code, rows: rows)
    }
}

/// A KeyholeFixture process started by the self-test, spoken to over its standard input and output.
final class SelfTestFixture {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var buffer = Data()
    let logPath: String

    init(path: String, frame: CGRect, logPath: String) throws {
        self.logPath = logPath
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["--role", "main", "--frame",
                             "\(Int(frame.minX)),\(Int(frame.minY)),\(Int(frame.width)),\(Int(frame.height))",
                             "--lifetime", "180", "--log", logPath]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    var pid: pid_t { process.processIdentifier }

    /// The next JSON line the fixture prints, or `nil` after `timeout`.
    func nextReply(timeout: TimeInterval = 5) -> [String: Any]? {
        let deadline = Date().addingTimeInterval(timeout)
        let fd = output.fileHandleForReading.fileDescriptor
        while true {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer.subdata(in: buffer.startIndex..<newline)
                buffer.removeSubrange(buffer.startIndex...newline)
                if let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] { return object }
                continue
            }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0, process.isRunning else { return nil }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&descriptor, 1, Int32(min(remaining, 0.25) * 1000)) > 0 else { continue }
            var chunk = [UInt8](repeating: 0, count: 65536)
            let count = read(fd, &chunk, chunk.count)
            guard count > 0 else { return nil }
            buffer.append(contentsOf: chunk[0..<count])
        }
    }

    /// Sends one command and returns the fixture's state after it.
    @discardableResult
    func command(_ text: String) -> [String: Any]? {
        input.fileHandleForWriting.write(Data((text + "\n").utf8))
        return nextReply()
    }

    /// Events of one type in the fixture's own event log.
    func logged(_ type: String) -> [[String: Any]] {
        guard let text = try? String(contentsOfFile: logPath, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
        }.filter { ($0["type"] as? String) == type }
    }

    func stop() {
        if process.isRunning {
            input.fileHandleForWriting.write(Data("quit\n".utf8))
            try? input.fileHandleForWriting.close()
            let deadline = Date().addingTimeInterval(2)
            while process.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
            if process.isRunning { process.terminate() }
        }
        try? FileManager.default.removeItem(atPath: logPath)
    }
}

/// What the input stage sees during the self-test: the window list restricted to the fixture
/// process, and a geometry made from it on demand.
final class SelfTestEnvironment: InputEnvironment {
    let tracker: WindowTracker
    let group: TargetGroup
    private let geometries = Locked<[UInt32: StageGeometry]>([:])
    private let nextId = Locked<UInt32>(1)

    init(pid: pid_t, classifier: WindowClassifying, clock: any KeyholeClock) {
        tracker = WindowTracker(clock: clock, classifier: classifier)
        tracker.setGroup([pid])
        group = TargetGroup(mainPid: pid, pids: [pid], name: SelfTestCommand.fixtureName, bundleId: nil, kind: .appkit, hidden: false)
    }

    /// A geometry of the fixture's windows as they are now, under a new id.
    func currentGeometry() -> (id: UInt32, geometry: StageGeometry)? {
        let windows = tracker.snapshotNow().target
        guard !windows.isEmpty else { return nil }
        let stage = windows.reduce(CGRect.null) { $0.union($1.rect) }
        let geometry = StageGeometry(stage: stage, k: 1, windows: windows)
        let id = nextId.withLock { value -> UInt32 in
            defer { value += 1 }
            return value
        }
        geometries.withLock { $0[id] = geometry }
        return (id, geometry)
    }

    func geometry(for id: UInt32) -> StageGeometry? { geometries.value[id] }
    func snapshotNow() -> WindowSnapshot { tracker.snapshotNow() }
    var latestSnapshot: WindowSnapshot { tracker.snapshotNow() }
    var targetGroup: TargetGroup? { group }
    var sourceStatus: SourceStatus {
        SourceStatus(target: .visible, session: .ok, capturePermitted: true, capture: .paused)
    }
    func forceRefresh() {}
}

/// One run of the matrix.
final class SelfTestRun {
    typealias Row = SelfTestCommand.Row

    private let fixturePath: String
    private let options: SelfTestCommand.Options
    private let environment: [String: String]
    private let out: (String) -> Void
    private let clock = SystemClock()
    private let probe = LiveSystemProbe()
    var extraDocument: [(String, JSONValue)] = []

    init(fixturePath: String, options: SelfTestCommand.Options, environment: [String: String], out: @escaping (String) -> Void) {
        self.fixturePath = fixturePath
        self.options = options
        self.environment = environment
        self.out = out
    }

    private func wait(_ timeout: TimeInterval = 1.5, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return condition()
    }

    func execute() -> (Int32, [Row]) {
        let frame = CGRect(x: 560, y: 120, width: 640, height: 480)
        let logPath = NSTemporaryDirectory() + "keyhole-selftest-\(ProcessInfo.processInfo.processIdentifier).jsonl"
        let fixture: SelfTestFixture
        do {
            fixture = try SelfTestFixture(path: fixturePath, frame: frame, logPath: logPath)
        } catch {
            CLI.error("cannot start \(SelfTestCommand.fixtureName): \(error.localizedDescription)")
            return (CLI.exitFailure, [])
        }
        defer { fixture.stop() }
        guard let ready = fixture.nextReply(timeout: 10), ready["ready"] != nil else {
            CLI.error("\(SelfTestCommand.fixtureName) did not start")
            return (CLI.exitFailure, [])
        }

        var rows: [Row] = []
        if options.capture { rows.append(captureRow(fixture)) }
        if options.input {
            let caps = SkyLight.shared.capabilities
            var transports: [(String, Bool)] = []
            if caps.has(.bgPost) { transports.append((BackendID.bgSkyLight.rawValue, false)) }
            transports.append((BackendID.bgPublic.rawValue, true))
            for (name, forcePublic) in transports {
                rows += inputRows(fixture, transport: name, forcePublic: forcePublic)
            }
            storeProfile(rows)
        }
        if options.takeover { rows += takeoverRows(fixture) }

        out("")
        out("Results:")
        for row in rows { out("  " + row.line) }
        let required = ["click", "key", "text-ascii"]
        let ok = !options.input || required.allSatisfy { action in rows.contains { $0.action == action && $0.delivered } }
        let captureOK = rows.filter { $0.action == "capture" }.allSatisfy(\.delivered)
        let cursor = rows.contains(where: \.cursorMoved)
        let front = rows.contains(where: \.frontChanged)
        out("")
        out("Real cursor moved: \(cursor ? "yes" : "no")")
        out("Frontmost app changed: \(front ? "yes" : "no")")
        return (ok && captureOK ? CLI.exitOK : CLI.exitFailure, rows)
    }

    // MARK: Capture

    /// The fixture's window must be visible to the window list and capturable. Only the fixture's
    /// own window is looked for; no picture is taken here (pixels are tier 2's subject).
    private func captureRow(_ fixture: SelfTestFixture) -> Row {
        let tracker = WindowTracker(clock: clock, classifier: UnguardedClassifier())
        tracker.setGroup([fixture.pid])
        let seen = wait(3) { !tracker.snapshotNow().target.isEmpty }
        return Row(action: "capture", transport: "window-list", delivered: seen && SCKShim.permitted, cursorMoved: false,
                   frontChanged: false, detail: seen ? "fixture window listed" : "fixture window not listed")
    }

    // MARK: Background input

    private func makeStack(_ fixture: SelfTestFixture, forcePublic: Bool, takeover: Bool) -> (InputStack, SelfTestEnvironment, PanelGuard) {
        var config = Config(target: "pid:\(fixture.pid)")
        config.allowTakeover = takeover
        config.allowRightClick = true
        config.allowChords = [Chord([.command, .shift], char: "p")]
        let panelGuard = PanelGuard(clock: clock)
        panelGuard.setGroup([fixture.pid])
        let env = SelfTestEnvironment(pid: fixture.pid, classifier: panelGuard, clock: clock)
        let stack = InputStack(InputStack.Parameters(
            config: config, environment: env, panelGuard: panelGuard, poster: LivePoster(forcePublic: forcePublic),
            permissions: { SystemState.preflightPermissions().input }, clock: clock, monitorSideEffects: false))
        stack.start()
        return (stack, env, panelGuard)
    }

    /// Runs `body`, then reports whether the real cursor moved or the front application changed
    /// while nobody touched the Mac.
    private func observed(_ body: () -> Bool) -> (delivered: Bool, cursor: Bool, front: Bool) {
        let monitor = SideEffectMonitor(probe: probe, clock: clock)
        let before = monitor.sample()
        let delivered = body()
        Thread.sleep(forTimeInterval: 0.25)
        let effects = monitor.check(since: before)
        var cursor = false
        var front = false
        for effect in effects {
            switch effect {
            case .cursorMoved: cursor = true
            case .frontChanged: front = true
            }
        }
        return (delivered, cursor, front)
    }

    private func point(_ env: SelfTestEnvironment, _ fixture: SelfTestFixture, control: String) -> (g: UInt32, x: Double, y: Double)? {
        guard let state = fixture.command("state"), let controls = state["controls"] as? [String: Any],
              let rect = controls[control] as? [Double], rect.count == 4, let window = state["window"] as? Int,
              let current = env.currentGeometry(),
              let frame = current.geometry.windows.first(where: { Int($0.id) == window })?.rect else { return nil }
        let global = CGPoint(x: frame.minX + rect[0] + rect[2] / 2, y: frame.minY + rect[1] + rect[3] / 2)
        let stage = current.geometry.stage
        return (current.id, Double((global.x - stage.minX) / stage.width), Double((global.y - stage.minY) / stage.height))
    }

    private func inputRows(_ fixture: SelfTestFixture, transport: String, forcePublic: Bool) -> [Row] {
        let (stack, env, _) = makeStack(fixture, forcePublic: forcePublic, takeover: false)
        defer { stack.stop() }
        let router = stack.router
        // The window list needs a moment to show the fixture.
        _ = wait(3) { env.currentGeometry() != nil }
        var rows: [Row] = []
        func add(_ action: String, _ detail: String = "", _ body: () -> Bool) {
            let result = observed(body)
            rows.append(Row(action: action, transport: transport, delivered: result.delivered, cursorMoved: result.cursor,
                            frontChanged: result.front, detail: detail))
        }
        func click(_ control: String, count: Int) -> Bool {
            guard let p = point(env, fixture, control: control) else { return false }
            for n in 1...count {
                guard router.submit(.button(g: p.g, x: p.x, y: p.y, button: 0, down: true, count: n, mods: []), from: "selftest") == nil,
                      router.submit(.button(g: p.g, x: p.x, y: p.y, button: 0, down: false, count: n, mods: []), from: "selftest") == nil
                else { return false }
                router.waitUntilIdle()
                Thread.sleep(forTimeInterval: 0.06)
            }
            return true
        }
        func clicks() -> Int { (fixture.command("state")?["buttonClicks"] as? Int) ?? 0 }
        func text() -> String { (fixture.command("state")?["text"] as? String) ?? "" }

        add("click") {
            let before = clicks()
            guard click("button", count: 1) else { return false }
            return wait { clicks() == before + 1 }
        }
        add("double-click") {
            let before = fixture.logged("leftMouseDown").filter { ($0["clicks"] as? Int) == 2 }.count
            guard click("scroll", count: 2) else { return false }
            return wait { fixture.logged("leftMouseDown").filter { ($0["clicks"] as? Int) == 2 }.count > before }
        }
        add("scroll") {
            guard let p = point(env, fixture, control: "scroll") else { return false }
            let before = fixture.logged("scrollWheel").count
            guard router.submit(.wheel(g: p.g, x: p.x, y: p.y, dx: 0, dy: 30, mods: []), from: "selftest") == nil else { return false }
            return wait { fixture.logged("scrollWheel").count > before }
        }
        add("key") {
            fixture.command("clear")
            fixture.command("focus text")
            guard router.submit(.key(vk: VK.a, down: true, mods: [], isRepeat: false, ch: "a"), from: "selftest") == nil,
                  router.submit(.key(vk: VK.a, down: false, mods: [], isRepeat: false, ch: "a"), from: "selftest") == nil else { return false }
            return wait { text() == "a" }
        }
        add("chord", "Cmd+Shift+P") {
            let before = fixture.logged("menuItem").count
            let mods: Mods = [.command, .shift]
            guard router.submit(.key(vk: 35, down: true, mods: mods, isRepeat: false, ch: "p"), from: "selftest") == nil,
                  router.submit(.key(vk: 35, down: false, mods: mods, isRepeat: false, ch: "p"), from: "selftest") == nil else { return false }
            return wait { fixture.logged("menuItem").count > before }
        }
        for (name, sample) in [("text-ascii", "Hello, Keyhole"), ("text-chinese", "你好，世界"), ("text-emoji", "👍🏽🎉"),
                               ("text-chunks", SelfTestRun.chunkedTextSample)] {
            add(name) {
                fixture.command("clear")
                fixture.command("focus text")
                guard router.submit(.text(sample), from: "selftest") == nil else { return false }
                return wait(2) { text() == sample }
            }
        }
        router.flush(.released)
        router.waitUntilIdle()
        return rows
    }

    // MARK: Takeover

    private func takeoverRows(_ fixture: SelfTestFixture) -> [Row] {
        let (stack, env, _) = makeStack(fixture, forcePublic: false, takeover: true)
        defer { stack.stop() }
        let router = stack.router
        _ = wait(3) { env.currentGeometry() != nil }
        guard router.setMode(.takeover) == nil, let p = point(env, fixture, control: "button") else {
            return [Row(action: "takeover-click", transport: BackendID.takeover.rawValue, delivered: false, cursorMoved: false,
                        frontChanged: false, detail: "takeover unavailable")]
        }
        let cursorBefore = probe.cursorPosition()
        let frontBefore = probe.frontPid()
        let before = (fixture.command("state")?["buttonClicks"] as? Int) ?? 0
        var notes: [NoteReason] = []
        let lock = NSLock()
        router.onNote = { _, why in
            lock.lock()
            notes.append(why)
            lock.unlock()
        }
        _ = router.submit(.button(g: p.g, x: p.x, y: p.y, button: 0, down: true, count: 1, mods: []), from: "selftest")
        _ = router.submit(.button(g: p.g, x: p.x, y: p.y, button: 0, down: false, count: 1, mods: []), from: "selftest")
        router.waitUntilIdle()
        let delivered = wait { ((fixture.command("state")?["buttonClicks"] as? Int) ?? 0) == before + 1 }
        // The burst ends after 2 s without remote input: the cursor and the previous application
        // come back.
        Thread.sleep(forTimeInterval: 2.6)
        router.waitUntilIdle()
        let cursorAfter = probe.cursorPosition()
        let frontAfter = probe.frontPid()
        var cursorRestored = true
        if let a = cursorBefore, let b = cursorAfter { cursorRestored = abs(a.x - b.x) <= 2 && abs(a.y - b.y) <= 2 }
        lock.lock()
        let why = notes.map(\.rawValue).joined(separator: ",")
        lock.unlock()
        return [
            Row(action: "takeover-click", transport: BackendID.takeover.rawValue, delivered: delivered, cursorMoved: false,
                frontChanged: false, detail: why.isEmpty ? "" : "notes: \(why)"),
            Row(action: "takeover-restore", transport: BackendID.takeover.rawValue, delivered: cursorRestored && frontBefore == frontAfter,
                cursorMoved: !cursorRestored, frontChanged: frontBefore != frontAfter, detail: "cursor and previous application after the burst"),
        ]
    }

    /// A text sample for the delivery matrix that is longer than two chunks of
    /// `WireLimits.textChunkUnits` and has a surrogate pair across the first chunk boundary (units
    /// 15 and 16), so that chunk order and the "never split a pair" rule are checked on a real target.
    static let chunkedTextSample = "0123456789abcde🙂 chunk two, 你好 🎉 and the third chunk."

    // MARK: Profile

    /// Writes what the matrix showed to `host-profile.json` (design 9.5).
    private func storeProfile(_ rows: [Row]) {
        let directory = StateDirectory.resolve(environment: environment)
        var profile = HostProfile.load(directory: directory)
        let skylight = rows.filter { $0.transport == BackendID.bgSkyLight.rawValue }
        if let click = skylight.first(where: { $0.action == "click" }) { profile.primerMoveLeaksCursor = click.cursorMoved }
        // The key row runs with the envelope only. When it arrives, the envelope is known to be
        // harmless. When it does not, nothing is known: the focus record, the stamps or the route
        // itself may be the reason, and switching the envelope off for good on that evidence would
        // be a guess. The stored value is then left as it was.
        if SkyLight.shared.capabilities.has(.bgAuthEnvelope), let key = skylight.first(where: { $0.action == "key" }), key.delivered {
            profile.authEnvelopeOK = true
        }
        // "Chunks of 16 units are accepted" is only recorded by the sample that is longer than one
        // chunk and arrived complete and in order.
        if rows.contains(where: { $0.action == "text-chunks" && $0.delivered }) { profile.unicodeUnits = WireLimits.textChunkUnits }
        do throws(StateDirectory.IOError) {
            try directory.ensure()
            try profile.save(directory: directory)
            out("Host profile written to \(HostProfile.path(in: directory))")
        } catch {
            CLI.error("cannot store the host profile: \(error.message)")
        }
        extraDocument.append(("os_idle_seconds", .double(probe.hidIdleSeconds())))
    }
}
