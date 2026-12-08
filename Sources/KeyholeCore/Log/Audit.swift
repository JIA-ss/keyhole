import Foundation

/// Security-relevant events written to `audit.log`, one JSON object per line (design section 13).
///
/// Every payload is typed: there is no case that carries free client text.
public enum AuditEvent: Sendable, Equatable {
    case loginOK(client: ClientKey, requestClass: RequestClass, logId: String)
    case loginFail(client: ClientKey, requestClass: RequestClass)
    case loginLocked(client: ClientKey, requestClass: RequestClass, by: LoginLimiter.LockKind)
    case sessionStart(logId: String, requestClass: RequestClass)
    case sessionEnd(logId: String, reason: SessionEndReason)
    case wsOpen(logId: String, role: ClientRole, codec: VideoCodec)
    case wsClose(logId: String, code: UInt16)
    case controlTaken(by: String, from: String?)
    case modeChange(logId: String, mode: InputMode)
    /// Refused input events of one kind and reason, aggregated per 10 s.
    case blocked(kind: NoteKind, why: NoteReason, count: Int)
    case captureState(CaptureState)
    case permissionState(capture: Bool, input: Bool)
    case passwordChanged
    /// `bundle` comes from the Mac (the target app's Info.plist), not from the network.
    case fullAccessTarget(bundle: String, acknowledged: Bool)
    case cleartextBind(address: PeerAddress)
    case unsafeFlag(name: String)
    /// Requests refused by the Host allowlist, aggregated.
    case hostRejected(count: Int)
    // Transfer (docs/transfer.md T9). Kinds are fixed words; no name, path, id or token.
    case transferUpload(logId: String, kind: TransferKind, bytes: Int)
    case transferPaste(logId: String, kind: TransferKind, count: Int, bytes: Int)
    case clipOffer(logId: String, kind: TransferKind, count: Int, bytes: Int)
    case transferDownload(logId: String, kind: TransferKind, bytes: Int, complete: Bool)

    public enum TransferKind: String, Sendable, Equatable {
        case file, image, files, text
    }

    public enum SessionEndReason: String, Sendable, Equatable {
        case logout, expired, revoked, evicted, passwordChanged = "password_changed", shutdown
    }

    /// The event name as written to the log.
    public var name: String {
        switch self {
        case .loginOK: return "login_ok"
        case .loginFail: return "login_fail"
        case .loginLocked: return "login_locked"
        case .sessionStart: return "session_start"
        case .sessionEnd: return "session_end"
        case .wsOpen: return "ws_open"
        case .wsClose: return "ws_close"
        case .controlTaken: return "control_taken"
        case .modeChange: return "mode_change"
        case .blocked: return "blocked"
        case .captureState: return "capture_state"
        case .permissionState: return "permission_state"
        case .passwordChanged: return "password_changed"
        case .fullAccessTarget: return "full_access_target"
        case .cleartextBind: return "cleartext_bind"
        case .unsafeFlag: return "unsafe_flag"
        case .hostRejected: return "host_rejected"
        case .transferUpload: return "transfer_upload"
        case .transferPaste: return "transfer_paste"
        case .clipOffer: return "clip_offer"
        case .transferDownload: return "transfer_download"
        }
    }

    var members: [(String, JSONValue?)] {
        switch self {
        case .loginOK(let client, let cls, let logId):
            return [("client", .string(client.text)), ("class", .string(cls.rawValue)), ("session", .string(logId))]
        case .loginFail(let client, let cls):
            return [("client", .string(client.text)), ("class", .string(cls.rawValue))]
        case .loginLocked(let client, let cls, let by):
            return [("client", .string(client.text)), ("class", .string(cls.rawValue)), ("lane", .string(by.rawValue))]
        case .sessionStart(let logId, let cls):
            return [("session", .string(logId)), ("class", .string(cls.rawValue))]
        case .sessionEnd(let logId, let reason):
            return [("session", .string(logId)), ("reason", .string(reason.rawValue))]
        case .wsOpen(let logId, let role, let codec):
            return [("session", .string(logId)), ("role", .string(role.rawValue)), ("codec", .string(codec.rawValue))]
        case .wsClose(let logId, let code):
            return [("session", .string(logId)), ("code", .int(code))]
        case .controlTaken(let by, let from):
            return [("by", .string(by)), ("from", from.map { .string($0) })]
        case .modeChange(let logId, let mode):
            return [("session", .string(logId)), ("mode", .string(mode.rawValue))]
        case .blocked(let kind, let why, let count):
            return [("kind", .string(kind.rawValue)), ("why", .string(why.rawValue)), ("count", .int(count))]
        case .captureState(let state):
            return [("state", .string(state.rawValue))]
        case .permissionState(let capture, let input):
            return [("capture", .bool(capture)), ("input", .bool(input))]
        case .passwordChanged:
            return []
        case .fullAccessTarget(let bundle, let acknowledged):
            return [("bundle", .string(bundle)), ("acknowledged", .bool(acknowledged))]
        case .cleartextBind(let address):
            return [("address", .string(address.description))]
        case .unsafeFlag(let name):
            return [("name", .string(name))]
        case .hostRejected(let count):
            return [("count", .int(count))]
        case .transferUpload(let logId, let kind, let bytes):
            return [("session", .string(logId)), ("kind", .string(kind.rawValue)), ("bytes", .int(bytes))]
        case .transferPaste(let logId, let kind, let count, let bytes):
            return [("session", .string(logId)), ("kind", .string(kind.rawValue)), ("count", .int(count)), ("bytes", .int(bytes))]
        case .clipOffer(let logId, let kind, let count, let bytes):
            return [("session", .string(logId)), ("kind", .string(kind.rawValue)), ("count", .int(count)), ("bytes", .int(bytes))]
        case .transferDownload(let logId, let kind, let bytes, let complete):
            return [("session", .string(logId)), ("kind", .string(kind.rawValue)), ("bytes", .int(bytes)), ("complete", .bool(complete))]
        }
    }

    /// One audit line: `{"ts":"...","ev":"login_ok",...}`.
    public func line(wall: TimeInterval) -> String {
        var all: [JSONMember] = [JSONMember("ts", .string(Log.timestamp(wall))), JSONMember("ev", .string(name))]
        for (key, value) in members {
            if let value { all.append(JSONMember(key, value)) }
        }
        return JSONValue.object(all).serialized()
    }
}

/// Writes audit events to a sink.
public final class AuditLog: Sendable {
    private let sink: any LogSink
    private let clock: any KeyholeClock

    public init(sink: any LogSink, clock: any KeyholeClock = SystemClock()) {
        self.sink = sink
        self.clock = clock
    }

    public func record(_ event: AuditEvent) {
        sink.write(event.line(wall: clock.wall()))
    }
}

/// Folds refused events into `blocked(kind, why, count)` once per 10 s, and Host-allowlist
/// rejections into `host_rejected(count)`, so a flood cannot fill the audit log.
public struct AuditAggregator: Sendable {
    public static let interval: TimeInterval = 10

    private struct Key: Hashable {
        var kind: NoteKind
        var why: NoteReason
    }

    private var blocked: [Key: Int] = [:]
    private var hostRejected = 0
    private var windowStart: TimeInterval?

    public init() {}

    public mutating func addBlocked(kind: NoteKind, why: NoteReason, now: TimeInterval) {
        if windowStart == nil { windowStart = now }
        blocked[Key(kind: kind, why: why), default: 0] += 1
    }

    public mutating func addHostRejected(now: TimeInterval) {
        if windowStart == nil { windowStart = now }
        hostRejected += 1
    }

    /// When the current window ends, for arming a timer. `nil` when nothing is pending.
    public var nextFlush: TimeInterval? {
        windowStart.map { $0 + AuditAggregator.interval }
    }

    /// Returns the aggregated events when the 10 s window has passed (or `force` is set), in a
    /// stable order.
    public mutating func flush(now: TimeInterval, force: Bool = false) -> [AuditEvent] {
        guard let start = windowStart, force || now - start >= AuditAggregator.interval else { return [] }
        var events: [AuditEvent] = blocked
            .sorted { ($0.key.kind.rawValue, $0.key.why.rawValue) < ($1.key.kind.rawValue, $1.key.why.rawValue) }
            .map { .blocked(kind: $0.key.kind, why: $0.key.why, count: $0.value) }
        if hostRejected > 0 { events.append(.hostRejected(count: hostRejected)) }
        blocked.removeAll()
        hostRejected = 0
        windowStart = nil
        return events
    }
}
