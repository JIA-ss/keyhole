import Foundation
import KeyholeCore

/// The system clock plus an offset that only ever grows. `--test-hooks` moves the offset, so tests
/// can cross the 15 s ping, 45 s silence, 10 min idle and 12 h lifetime limits without waiting.
public final class OffsetClock: KeyholeClock {
    private let base = SystemClock()
    private let offset = Locked<TimeInterval>(0)

    public init() {}

    public func monotonic() -> TimeInterval { base.monotonic() + offset.value }
    public func wall() -> TimeInterval { base.wall() + offset.value }

    public func advance(by seconds: TimeInterval) {
        guard seconds > 0, seconds.isFinite else { return }
        offset.withLock { $0 += seconds }
    }
}

/// The input sink of `--test-hooks`: accepts every event the Hub lets through and keeps it in memory
/// for `/api/test/input-log`. It posts nothing to any application.
public final class RecordingInputSink: InputSink {
    private struct State: Sendable {
        var entries: [JSONValue] = []
        var mode = InputMode.background
    }

    private let state = Locked(State())
    private let allowTakeover: Bool
    static let capacity = 4096

    public init(allowTakeover: Bool) {
        self.allowTakeover = allowTakeover
    }

    public var status: InputSinkStatus {
        InputSinkStatus(permitted: true, state: .on, mode: state.value.mode, hover: false, drag: true)
    }

    public var onStatusChange: (() -> Void)?
    public var onNote: ((NoteKind, NoteReason) -> Void)?

    private func append(_ entry: JSONValue) {
        state.withLock {
            $0.entries.append(entry)
            if $0.entries.count > RecordingInputSink.capacity {
                $0.entries.removeFirst($0.entries.count - RecordingInputSink.capacity)
            }
        }
    }

    public func submit(_ event: InputEvent, from logId: String) -> NoteReason? {
        switch event {
        case .move(let g, let x, let y, let buttons, let mods):
            append(.obj(("kind", .string("move")), ("g", .int(g)), ("x", .double(x)), ("y", .double(y)),
                        ("buttons", .int(buttons)), ("mods", .int(Int(mods.rawValue)))))
        case .button(let g, let x, let y, let button, let down, let count, let mods):
            append(.obj(("kind", .string("button")), ("g", .int(g)), ("x", .double(x)), ("y", .double(y)),
                        ("button", .int(button)), ("down", .bool(down)), ("count", .int(count)),
                        ("mods", .int(Int(mods.rawValue)))))
        case .wheel(let g, let x, let y, let dx, let dy, let mods):
            append(.obj(("kind", .string("wheel")), ("g", .int(g)), ("x", .double(x)), ("y", .double(y)),
                        ("dx", .int(dx)), ("dy", .int(dy)), ("mods", .int(Int(mods.rawValue)))))
        case .key(let vk, let down, let mods, let isRepeat, let ch):
            append(.obj(("kind", .string("key")), ("vk", .int(vk)), ("down", .bool(down)),
                        ("mods", .int(Int(mods.rawValue))), ("rep", .bool(isRepeat)),
                        ("ch", ch.map { .string(String($0)) })))
        case .text(let text):
            append(.obj(("kind", .string("text")), ("s", .string(text))))
        }
        return nil
    }

    public func flush(_ reason: InputFlushReason) {
        append(.obj(("kind", .string("flush")), ("why", .string(reason.rawValue))))
    }

    public func restore() -> NoteReason? {
        append(.obj(("kind", .string("restore"))))
        return nil
    }

    public func setMode(_ mode: InputMode) -> NoteReason? {
        if mode == .takeover, !allowTakeover { return .noPermission }
        state.withLock { $0.mode = mode }
        append(.obj(("kind", .string("mode")), ("mode", .string(mode.rawValue))))
        return nil
    }

    public var entries: [JSONValue] { state.value.entries }

    public func removeAll() {
        state.withLock { $0.entries.removeAll() }
    }
}

/// `--test-hooks` only (design 3.2): `/api/test/input-log`, the fake clock, and a few counters. The
/// routes exist only when the flag is given, and `serve` refuses the flag inside an app bundle and
/// under launchd.
///
/// | Route | Effect |
/// |---|---|
/// | `POST /api/test/clock?advance=<seconds>` | moves the server clock forward and runs the timers once |
/// | `GET /api/test/input-log` | events the recording sink accepted, oldest first |
/// | `POST /api/test/input-log?clear=1` | empties that log |
/// | `GET /api/test/posted` | with `--test-dry-input`: what the input stage would have posted |
/// | `POST /api/test/posted?clear=1` | empties that log |
/// | `GET /api/test/stats` | connections, WebSocket clients, sessions |
/// | `POST /api/test/source?do=<name>` | a command for the frame source (`mask-refresh`: take the picture of a mask refresh now) |
public final class TestHooks {
    private let clock: OffsetClock
    private let sink: RecordingInputSink?
    /// Runs the server's deadline checks; set by `serve`.
    public var afterClockChange: (() -> Void)?
    /// Counters for `/api/test/stats`; set by `serve`.
    public var stats: (() -> JSONValue)?
    /// The poster of `--test-dry-input`: what the input stage would have posted.
    public var poster: RecordingPoster?
    /// Commands for the frame source (`FrameSource.testCommand`); set by `serve`.
    public var sourceCommand: ((String) -> Bool)?

    public init(clock: OffsetClock, sink: RecordingInputSink?) {
        self.clock = clock
        self.sink = sink
    }

    static func queryValue(_ query: String, _ name: String) -> String? {
        for pair in query.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            if parts.count == 2, parts[0] == Substring(name) { return String(parts[1]) }
        }
        return nil
    }

    private var tickPending = false

    /// Called by the router once the answer to a test route has been handed to the connection. The
    /// timers run only now: the connection that asked is then in a fresh write phase and is not
    /// itself expired by the jump it requested.
    func afterResponse() {
        guard tickPending else { return }
        tickPending = false
        afterClockChange?()
    }

    /// The answer for a path under `/api/test/`, or `nil` for an unknown one.
    func handle(_ request: HTTPRequest) -> HTTPResponse? {
        switch (request.path, request.method) {
        case ("/api/test/clock", .post):
            guard let text = TestHooks.queryValue(request.query, "advance"), let seconds = Double(text),
                  seconds > 0, seconds <= 7 * 86400 else {
                return .text(400, "advance=<seconds> expected")
            }
            clock.advance(by: seconds)
            tickPending = true
            return .json(200, .obj(("now", .double(clock.monotonicMs()))))
        case ("/api/test/input-log", .get):
            return .json(200, .obj(("events", .array(sink?.entries ?? []))))
        case ("/api/test/input-log", .post):
            sink?.removeAll()
            return .json(200, .obj(("events", .array([]))))
        case ("/api/test/posted", .get):
            return .json(200, .obj(("events", .array(poster?.jsonEntries ?? []))))
        case ("/api/test/posted", .post):
            poster?.removeAll()
            return .json(200, .obj(("events", .array([]))))
        case ("/api/test/stats", .get):
            return .json(200, stats?() ?? .obj())
        case ("/api/test/source", .post):
            guard let name = TestHooks.queryValue(request.query, "do"), sourceCommand?(name) == true else {
                return .text(400, "do=<command of the frame source> expected")
            }
            return .json(200, .obj(("done", .string(name))))
        default:
            return nil
        }
    }
}
