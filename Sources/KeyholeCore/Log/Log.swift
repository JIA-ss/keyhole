import Foundation

/// A value that may appear in a log line (design section 13).
///
/// `String` deliberately does **not** conform: a raw wire string (text input, a header value, a
/// window title, a cookie) passed to `Log` does not compile. Numbers, booleans, compile-time literals
/// (`StaticString`), protocol enums and a few purpose-made wrappers conform.
///
/// Never logged: passwords, cookie/token/device-cookie values, header values of
/// `Cookie`/`Set-Cookie`/`Authorization`, text input, key codes, pointer coordinates, window titles,
/// frame contents, clipboard contents, the `/login` body.
public protocol LogValue: Sendable {
    /// The text written to the log. Control characters are escaped by the logger.
    var logText: String { get }
}

extension Int: LogValue { public var logText: String { String(self) } }
extension Int32: LogValue { public var logText: String { String(self) } }
extension Int64: LogValue { public var logText: String { String(self) } }
extension UInt16: LogValue { public var logText: String { String(self) } }
extension UInt32: LogValue { public var logText: String { String(self) } }
extension UInt64: LogValue { public var logText: String { String(self) } }
extension Bool: LogValue { public var logText: String { self ? "true" : "false" } }
extension Double: LogValue {
    public var logText: String { isFinite ? String(format: "%.3f", self) : "nan" }
}
extension StaticString: LogValue { public var logText: String { "\(self)" } }

extension RequestClass: LogValue { public var logText: String { rawValue } }
extension NoteReason: LogValue { public var logText: String { rawValue } }
extension NoteKind: LogValue { public var logText: String { rawValue } }
extension TargetState: LogValue { public var logText: String { rawValue } }
extension HostSessionState: LogValue { public var logText: String { rawValue } }
extension CaptureState: LogValue { public var logText: String { rawValue } }
extension InputState: LogValue { public var logText: String { rawValue } }
extension InputMode: LogValue { public var logText: String { rawValue } }
extension VideoCodec: LogValue { public var logText: String { rawValue } }
extension ClientRole: LogValue { public var logText: String { rawValue } }
extension ByeReason: LogValue { public var logText: String { rawValue } }
extension WindowClass: LogValue { public var logText: String { rawValue } }
extension TargetKind: LogValue { public var logText: String { rawValue } }
extension BadRequestReason: LogValue { public var logText: String { rawValue } }
extension LoginLimiter.LockKind: LogValue { public var logText: String { rawValue } }
extension ClientKey: LogValue { public var logText: String { text } }
extension PeerAddress: LogValue { public var logText: String { description } }

/// Wraps a value so that it can be passed around and formatted without ever reaching a log:
/// its log text and its description are both `<redacted>`.
public struct Redacted<T: Sendable>: LogValue, CustomStringConvertible, CustomDebugStringConvertible, Sendable {
    /// The wrapped value. Reading it is an explicit act at the place that needs the secret.
    public let value: T

    public init(_ value: T) { self.value = value }

    public var logText: String { "<redacted>" }
    public var description: String { "<redacted>" }
    public var debugDescription: String { "<redacted>" }
}

/// Text that comes from the Mac owner or the operating system, not from the network: configuration
/// values, file paths, bundle identifiers, OS error descriptions, session log ids.
///
/// Constructing one is a statement by the author that the string is not client-controlled content.
public struct OwnerText: LogValue, Sendable, Equatable {
    public let text: String
    public init(_ text: String) { self.text = text }
    public var logText: String { text }
}

public enum LogLevel: String, Sendable, Equatable, CaseIterable, Comparable {
    case debug, info, warn, error

    private var rank: Int {
        switch self {
        case .debug: return 0
        case .info: return 1
        case .warn: return 2
        case .error: return 3
        }
    }

    public static func < (lhs: LogLevel, rhs: LogLevel) -> Bool { lhs.rank < rhs.rank }
}

/// Where finished log lines go. A line has no trailing newline.
public protocol LogSink: Sendable {
    func write(_ line: String)
}

/// Keeps lines in memory (tests, `doctor`).
public final class MemorySink: LogSink {
    private let storage = Locked<[String]>([])
    public init() {}
    public func write(_ line: String) { storage.withLock { $0.append(line) } }
    public var lines: [String] { storage.value }
    public func removeAll() { storage.set([]) }
}

/// Writes to standard error.
public struct StderrSink: LogSink {
    public init() {}
    public func write(_ line: String) {
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }
}

/// Appends to a file and rotates it: `name`, `name.1`, `name.2` (5 MB x 3 by default).
/// Files are created with mode 0600.
public final class RotatingFileSink: LogSink {
    private struct State: Sendable {
        var size: Int
        var failed = false
    }

    public let path: String
    public let maxBytes: Int
    public let keep: Int
    private let state: Locked<State>

    public init(path: String, maxBytes: Int = 5 * 1024 * 1024, keep: Int = 3) {
        self.path = path
        self.maxBytes = max(1024, maxBytes)
        self.keep = max(1, keep)
        let existing = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.intValue ?? 0
        state = Locked(State(size: existing))
    }

    public func write(_ line: String) {
        let data = Data((line + "\n").utf8)
        state.withLock { s in
            if s.size > 0, s.size + data.count > maxBytes {
                rotate()
                s.size = 0
            }
            if append(data) {
                s.size += data.count
                s.failed = false
            } else {
                s.failed = true
            }
        }
    }

    /// `true` when the last write failed (disk full, directory removed).
    public var lastWriteFailed: Bool { state.value.failed }

    private func rotate() {
        let fm = FileManager.default
        // name.(keep-1) is dropped; name.N -> name.N+1; name -> name.1
        if keep <= 1 {
            try? fm.removeItem(atPath: path)
            return
        }
        try? fm.removeItem(atPath: "\(path).\(keep - 1)")
        if keep > 2 {
            for index in stride(from: keep - 2, through: 1, by: -1) {
                try? fm.moveItem(atPath: "\(path).\(index)", toPath: "\(path).\(index + 1)")
            }
        }
        try? fm.moveItem(atPath: path, toPath: "\(path).1")
    }

    private func append(_ data: Data) -> Bool {
        let fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return data.withUnsafeBytes { raw -> Bool in
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
    }
}

/// Line-oriented logger: `2026-12-07T10:00:00.000Z info message key=value key=value`.
///
/// The message is a compile-time literal and every field value is a `LogValue`, so client-controlled
/// strings cannot be logged by accident.
public final class Log: Sendable {
    public typealias Fields = KeyValuePairs<StaticString, any LogValue>

    public let level: LogLevel
    private let sinks: [any LogSink]
    private let clock: any KeyholeClock

    public init(level: LogLevel = .info, sinks: [any LogSink], clock: any KeyholeClock = SystemClock()) {
        self.level = level
        self.sinks = sinks
        self.clock = clock
    }

    /// A logger that discards everything.
    public static let disabled = Log(level: .error, sinks: [])

    public func debug(_ message: StaticString, _ fields: Fields = [:]) { log(.debug, message, fields) }
    public func info(_ message: StaticString, _ fields: Fields = [:]) { log(.info, message, fields) }
    public func warn(_ message: StaticString, _ fields: Fields = [:]) { log(.warn, message, fields) }
    public func error(_ message: StaticString, _ fields: Fields = [:]) { log(.error, message, fields) }

    public func log(_ level: LogLevel, _ message: StaticString, _ fields: Fields = [:]) {
        guard level >= self.level, !sinks.isEmpty else { return }
        var line = "\(Log.timestamp(clock.wall())) \(level.rawValue) \(message)"
        for (key, value) in fields {
            line += " \(key)=\(Log.escape(value.logText))"
        }
        for sink in sinks { sink.write(line) }
    }

    /// Makes a value safe for a single log line: control characters and line separators are escaped,
    /// values containing spaces, quotes or `=` are quoted, and long values are cut.
    public static func escape(_ text: String) -> String {
        var out = ""
        var needsQuotes = text.isEmpty
        var count = 0
        for u in text.unicodeScalars {
            count += 1
            if count > 512 {
                out += "..."
                break
            }
            switch u.value {
            case 0x22: out += "\\\""; needsQuotes = true
            case 0x5C: out += "\\\\"
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            case 0x00...0x1F, 0x7F...0x9F, 0x2028, 0x2029:
                out += String(format: "\\u{%04x}", u.value)
            case 0x20, 0x3D:
                needsQuotes = true
                out.unicodeScalars.append(u)
            default:
                out.unicodeScalars.append(u)
            }
        }
        return needsQuotes ? "\"\(out)\"" : out
    }

    /// UTC, millisecond precision, fixed width.
    public static func timestamp(_ wall: TimeInterval) -> String {
        var seconds = time_t(wall.rounded(.down))
        let millis = min(999, max(0, Int(((wall - wall.rounded(.down)) * 1000).rounded(.down))))
        var tm = tm()
        gmtime_r(&seconds, &tm)
        return String(format: "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ", Int(tm.tm_year) + 1900, Int(tm.tm_mon) + 1,
                      Int(tm.tm_mday), Int(tm.tm_hour), Int(tm.tm_min), Int(tm.tm_sec), millis)
    }
}
