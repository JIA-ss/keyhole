import Foundation
import CoreGraphics
import KeyholeCore

/// The only place where an event leaves the process. Backends build events with `EventFactory` and
/// hand them to a poster; the live poster posts, the recording poster only remembers (tests, the
/// dry-run mode of `--test-dry-input`).
public protocol EventPoster: AnyObject {
    /// The pid-routed transport this poster uses: `.bgSkyLight` or `.bgPublic`.
    var transport: BackendID { get }
    /// Posts to a process. `authEnvelope` asks for the authentication message on a key event; it is
    /// attached only when the capability is available.
    func post(_ built: BuiltEvent, toPid pid: pid_t, authEnvelope: Bool)
    /// Posts at the HID event tap (takeover).
    func postHID(_ built: BuiltEvent)
    /// Posts a 0xF8-byte event record to the process that owns the window. `false` when impossible.
    @discardableResult func postRecord(_ bytes: [UInt8], toWindow windowId: UInt32) -> Bool
    /// Moves the real cursor without generating events.
    func warpCursor(to point: CGPoint)
}

/// Posts for real. Needs the Accessibility / event-posting permission; without it the system drops
/// what is posted.
public final class LivePoster: EventPoster {
    private let skylight: SkyLight
    private let forcePublic: Bool

    /// - Parameter forcePublic: use `CGEvent.postToPid` although `SLEventPostToPid` is available
    ///   (the self-test tries both paths).
    public init(skylight: SkyLight = .shared, forcePublic: Bool = false) {
        self.skylight = skylight
        self.forcePublic = forcePublic
    }

    public var transport: BackendID {
        !forcePublic && skylight.capabilities.has(.bgPost) ? .bgSkyLight : .bgPublic
    }

    public func post(_ built: BuiltEvent, toPid pid: pid_t, authEnvelope: Bool) {
        if authEnvelope { _ = skylight.attachAuthEnvelope(built.event, pid: pid) }
        if !forcePublic, skylight.postToPid(pid, built.event) { return }
        built.event.postToPid(pid)
    }

    public func postHID(_ built: BuiltEvent) {
        built.event.post(tap: .cghidEventTap)
    }

    @discardableResult
    public func postRecord(_ bytes: [UInt8], toWindow windowId: UInt32) -> Bool {
        skylight.postRecord(bytes, toWindow: windowId)
    }

    public func warpCursor(to point: CGPoint) {
        CGWarpMouseCursorPosition(point)
    }
}

/// Remembers what would have been posted and posts nothing.
public final class RecordingPoster: EventPoster, @unchecked Sendable {
    public enum Entry: Sendable, Equatable {
        case pid(EventInfo, auth: Bool)
        case hid(EventInfo)
        /// A focus (`true`) or defocus record, or `nil` for any other record, to a window.
        case record(focus: Bool?, windowId: UInt32)
        case warp(CGPoint)
    }

    private let state = Locked<[Entry]>([])
    public let transport: BackendID
    static let capacity = 4096

    public init(transport: BackendID = .bgSkyLight) {
        self.transport = transport
    }

    private func append(_ entry: Entry) {
        state.withLock {
            $0.append(entry)
            if $0.count > RecordingPoster.capacity { $0.removeFirst($0.count - RecordingPoster.capacity) }
        }
    }

    public func post(_ built: BuiltEvent, toPid pid: pid_t, authEnvelope: Bool) {
        var info = built.info
        info.pid = pid
        append(.pid(info, auth: authEnvelope))
    }

    public func postHID(_ built: BuiltEvent) {
        append(.hid(built.info))
    }

    @discardableResult
    public func postRecord(_ bytes: [UInt8], toWindow windowId: UInt32) -> Bool {
        var focus: Bool?
        if bytes.count == EventFactory.recordLength, bytes[0x08] == 0x0D { focus = bytes[0x8A] == 0x01 }
        append(.record(focus: focus, windowId: windowId))
        return true
    }

    public func warpCursor(to point: CGPoint) {
        append(.warp(point))
    }

    public var entries: [Entry] { state.value }

    /// Only the events (no records, no warps), in order.
    public var events: [EventInfo] {
        entries.compactMap { entry in
            switch entry {
            case .pid(let info, _), .hid(let info): return info
            default: return nil
            }
        }
    }

    public func removeAll() {
        state.set([])
    }

    private static func json(_ info: EventInfo) -> [(String, JSONValue?)] {
        [("kind", .string(info.kind.rawValue)), ("pid", .int(Int(info.pid))),
         ("window", info.windowId.map { .int($0) }),
         ("gx", info.global.map { .double(Double($0.x)) }), ("gy", info.global.map { .double(Double($0.y)) }),
         ("lx", info.local.map { .double(Double($0.x)) }), ("ly", info.local.map { .double(Double($0.y)) }),
         ("flags", .int(Int(info.flags))), ("button", info.button.map { .int($0) }),
         ("clicks", info.clickState.map { .int($0) }), ("subtype", info.subtype.map { .int($0) }),
         ("vk", info.keyCode.map { .int($0) }), ("rep", .bool(info.isRepeat)),
         ("text", info.units.map { .string(String(decoding: $0, as: UTF16.self)) }),
         ("dx", info.dx.map { .int(Int($0)) }), ("dy", info.dy.map { .int(Int($0)) })]
    }

    private static func object(_ members: [(String, JSONValue?)]) -> JSONValue {
        .object(members.compactMap { pair in pair.1.map { JSONMember(pair.0, $0) } })
    }

    /// The log for `/api/test/posted`. The content is the test's own synthetic input.
    public var jsonEntries: [JSONValue] {
        entries.map { entry in
            switch entry {
            case .pid(let info, let auth):
                return RecordingPoster.object([("path", .string("pid")), ("auth", .bool(auth))] + RecordingPoster.json(info))
            case .hid(let info):
                return RecordingPoster.object([("path", .string("hid"))] + RecordingPoster.json(info))
            case .record(let focus, let windowId):
                return RecordingPoster.object([("path", .string("record")), ("focus", focus.map { .bool($0) }),
                                               ("window", .int(windowId))])
            case .warp(let point):
                return RecordingPoster.object([("path", .string("warp")), ("gx", .double(Double(point.x))),
                                               ("gy", .double(Double(point.y)))])
            }
        }
    }
}
