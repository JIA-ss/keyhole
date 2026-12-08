import CoreGraphics
import Foundation
import ImageIO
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
    /// The transfer feature (docs/transfer.md): armed when an event is accepted, and asked to put
    /// uploads on the pasteboard although nothing is posted.
    public weak var transfer: PasteEngine?
    private let pasteQueue = DispatchQueue(label: "dev.keyhole.test.paste")

    public init(allowTakeover: Bool) {
        self.allowTakeover = allowTakeover
    }

    public var status: InputSinkStatus {
        let mode = state.value.mode
        return InputSinkStatus(permitted: true, state: .on, mode: mode, hover: mode == .takeover, drag: true)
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

    public func submitPaste(_ request: PasteRequest, completion: @escaping (NoteReason?) -> Void) {
        guard let transfer else {
            completion(.viewOnly)
            return
        }
        // Taking the pasteboard may wait for its lock; the `net` queue must not.
        pasteQueue.async { [weak self] in
            switch transfer.preparePaste(request) {
            case .failure(let why):
                completion(why)
            case .success(let ticket):
                self?.append(.obj(("kind", .string("paste")), ("ids", .int(request.ids.count))))
                transfer.pasteDelivered(ticket)
                completion(nil)
            }
        }
    }

    public func submit(_ event: InputEvent, from logId: String) -> NoteReason? {
        switch event {
        case .button(_, _, _, _, true, _, _), .key(_, true, _, _, _), .text:
            transfer?.willDeliverInput()
        default:
            break
        }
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
/// | `POST /api/test/pasteboard?do=<mode>` | with `--test-pasteboard`: writes known content to the named pasteboard as a foreign writer would |
/// | `POST /api/test/pasteboard?access=<allow\|default\|ask\|deny>` | overrides the cached pasteboard access behaviour |
/// | `POST /api/test/pasteboard?local-idle=<seconds>` | overrides the local idle time |
/// | `GET /api/test/pasteboard` | what the pasteboard of this run holds (sizes and hashes) |
/// | `GET /api/test/transfer` | stored uploads, tokens and open files (no ids, names or tokens) |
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
    /// The transfer feature (docs/transfer.md T10.2); set by `serve`.
    public var transfer: TransferCoordinator?
    /// Where the files of `pasteboard?do=file|files` are created; `nil` without `--test-pasteboard`,
    /// and then nothing is ever written to a pasteboard from here.
    public var testClipDirectory: String?

    /// The known text of the fixture and of `pasteboard?do=text` (31 UTF-8 bytes).
    public static let clipText = "Keyhole fixture text \u{2713} <tag>&"

    /// A 2 x 2 PNG.
    static func clipImage() -> Data? {
        let space = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let colors: [(CGFloat, CGFloat, CGFloat)] = [(1, 0, 0), (0, 1, 0), (0, 0, 1), (1, 1, 0)]
        for (i, c) in colors.enumerated() {
            context.setFillColor(red: c.0, green: c.1, blue: c.2, alpha: 1)
            context.fill(CGRect(x: i % 2, y: i / 2, width: 1, height: 1))
        }
        guard let image = context.makeImage() else { return nil }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return out as Data
    }

    private static func fileEntry(_ path: String) -> [PasteboardEntry] {
        [PasteboardEntry(PasteboardTypes.fileURL, Data(URL(fileURLWithPath: path).absoluteString.utf8))]
    }

    /// Writes known content to the named pasteboard as another application would: no marker of
    /// Keyhole's own, and the watcher's baseline is left alone.
    private func writePasteboard(_ mode: String) -> Bool {
        guard let transfer, let directory = testClipDirectory else { return false }
        let text = PasteboardEntry(PasteboardTypes.utf8Text, Data(TestHooks.clipText.utf8))
        var items: [[PasteboardEntry]]
        switch mode {
        case "text":
            items = [[text]]
        case "concealed":
            items = [[text, PasteboardEntry(PasteboardTypes.concealed)]]
        case "remote":
            items = [[text, PasteboardEntry(PasteboardTypes.remoteClipboard)]]
        case "source-other":
            items = [[text, PasteboardEntry(PasteboardTypes.source, Data("com.example.other-writer".utf8))]]
        case "image":
            guard let png = TestHooks.clipImage() else { return false }
            items = [[PasteboardEntry(PasteboardTypes.png, png)]]
        case "file", "files":
            let manager = FileManager.default
            try? manager.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let first = directory + "/fixture-clip.txt"
            guard manager.createFile(atPath: first, contents: Data("fixture file\n".utf8)) else { return false }
            items = [TestHooks.fileEntry(first)]
            if mode == "files" {
                let second = directory + "/\u{62A5}\u{544A} 2.bin"
                let folder = directory + "/folder"
                let link = directory + "/link.txt"
                guard manager.createFile(atPath: second, contents: Data((0...255).map { UInt8($0) })) else { return false }
                try? manager.createDirectory(atPath: folder, withIntermediateDirectories: true)
                try? manager.removeItem(atPath: link)
                guard (try? manager.createSymbolicLink(atPath: link, withDestinationPath: first)) != nil else { return false }
                items += [TestHooks.fileEntry(second), TestHooks.fileEntry(folder), TestHooks.fileEntry(link)]
            }
        case "clear":
            items = []
        default:
            return false
        }
        guard transfer.gate.lock(timeout: 2) else { return false }
        defer { transfer.gate.unlock() }
        if items.isEmpty {
            _ = transfer.pasteboard.clear()
        } else {
            _ = transfer.pasteboard.write(items, currentHostOnly: false)
        }
        return true
    }

    private func pasteboardCommand(_ request: HTTPRequest) -> HTTPResponse {
        guard let transfer else { return .text(404, "not found") }
        var done = false
        if let mode = TestHooks.queryValue(request.query, "do") {
            guard writePasteboard(mode) else { return .text(400, "do=<mode> needs --test-pasteboard and a known mode") }
            done = true
        }
        if let value = TestHooks.queryValue(request.query, "access") {
            let state: PasteboardAccessState
            switch value {
            case "allow": state = .allow
            case "default": state = .standard
            case "ask": state = .ask
            case "deny": state = .deny
            default: return .text(400, "access=<allow|default|ask|deny> expected")
            }
            transfer.access.setOverride(state)
            done = true
        }
        if let value = TestHooks.queryValue(request.query, "local-idle") {
            guard let seconds = Double(value), seconds >= 0, seconds.isFinite else { return .text(400, "local-idle=<seconds> expected") }
            transfer.idleOverride.set(seconds)
            done = true
        }
        return done ? .json(200, .obj(("done", .bool(true)))) : .text(400, "do, access or local-idle expected")
    }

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
        case ("/api/test/pasteboard", .get):
            guard let transfer else { return nil }
            return .json(200, transfer.pasteboardReport())
        case ("/api/test/pasteboard", .post):
            return pasteboardCommand(request)
        case ("/api/test/transfer", .get):
            guard let transfer else { return nil }
            return .json(200, transfer.transferReport())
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
