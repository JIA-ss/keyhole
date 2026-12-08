import Foundation

/// How the request reached the server, as told to the client (`hello.conn`).
public enum ConnectionKind: String, Sendable, Equatable, CaseIterable {
    case https
    case loopback
    case cleartext
}

/// `state.target`
public enum TargetState: String, Sendable, Equatable, CaseIterable {
    case visible
    case hidden
    case noWindow = "no_window"
    case notRunning = "not_running"
}

/// `state.session`. With `--hide-presence` only `ok` and `unavailable` are sent.
public enum HostSessionState: String, Sendable, Equatable, CaseIterable {
    case ok
    case locked
    case offConsole = "off_console"
    case displayAsleep = "display_asleep"
    case unavailable

    /// The value a client may see when the owner hides presence information.
    public func hidingPresence(_ hide: Bool) -> HostSessionState {
        guard hide else { return self }
        return self == .ok ? .ok : .unavailable
    }
}

/// `state.capture`
public enum CaptureState: String, Sendable, Equatable, CaseIterable {
    case running
    case starting
    case failed
    case paused
}

/// `state.input`
public enum InputState: String, Sendable, Equatable, CaseIterable {
    case on
    case viewOnly = "view_only"
    case paused
    case noPermission = "no_permission"
    case noPanelGuard = "no_panel_guard"
    case cleartextViewOnly = "cleartext_view_only"
}

/// Who holds control, from the receiving client's point of view.
///
/// The design lists `state.controller` without a type. On the wire it is a JSON boolean that is
/// true when the receiving connection is the controller, which is what the web client reads
/// (see docs/deviations.md). The three-way value is kept for the Host's own bookkeeping.
public enum ControllerStatus: String, Sendable, Equatable, CaseIterable {
    /// This connection is the controller.
    case you
    /// Another connection is the controller.
    case other
    /// Nobody controls.
    case none
}

/// `note.kind`
public enum NoteKind: String, Sendable, Equatable, CaseIterable {
    case key
    case pointer
    case wheel
    case text
    case mode
    case control
    /// A clipboard offer that was not made (docs/transfer.md T4.3).
    case clip
    /// Refused `paste` messages in the audit `blocked` aggregation. Never sent as a `note`.
    case paste
}

/// `note.why`. Also the vocabulary of gate failures inside the server.
public enum NoteReason: String, Sendable, Equatable, Hashable, CaseIterable {
    case policyChord = "policy_chord"
    case policyKey = "policy_key"
    case outsideTarget = "outside_target"
    case blockedWindow = "blocked_window"
    case rightClickOff = "right_click_off"
    case notController = "not_controller"
    case viewOnly = "view_only"
    case locked
    case noPermission = "no_permission"
    case staleGeom = "stale_geom"
    case windowSizeUnavailable = "window_size_unavailable"
    case localUserActive = "local_user_active"
    case newlineRemoved = "newline_removed"
    case textRejected = "text_rejected"
    case dragUnsupported = "drag_unsupported"
    case sideEffect = "side_effect"
    case backgroundProfileOff = "background_profile_off"
    case backgroundFocusChanged = "background_focus_changed"
    case takeoverNotFront = "takeover_not_front"
    case takeoverRestoreFailed = "takeover_restore_failed"
    case rate
    case inputOverflow = "input_overflow"
    case secureInput = "secure_input"
    case controlTaken = "control_taken"
    /// Replacement for `local_user_active` and `locked` under `--hide-presence`.
    case busy
    // Transfer (docs/transfer.md T4.3)
    case clipConcealed = "clip_concealed"
    case clipDenied = "clip_denied"
    case clipTooLarge = "clip_too_large"
    case clipUnreadable = "clip_unreadable"
    case clipRefused = "clip_refused"
    case clipUnsupported = "clip_unsupported"
    case badUpload = "bad_upload"
    case badImage = "bad_image"
    case pasteBusy = "paste_busy"

    /// The value a client may see when the owner hides presence information.
    public func hidingPresence(_ hide: Bool) -> NoteReason {
        guard hide else { return self }
        switch self {
        case .localUserActive, .locked: return .busy
        default: return self
        }
    }
}

/// `bye.why`
public enum ByeReason: String, Sendable, Equatable, CaseIterable {
    case logout
    case expired
    case shutdown
    case passwordChanged = "password_changed"
}

/// A message from the server (design 5.5). `json()` is deterministic: fixed member order, no whitespace.
public enum ServerMessage: Sendable, Equatable {
    case hello(Hello)
    case config(Config)
    case geom(Geom)
    case state(State)
    case pong(c: Double, s: Double)
    case note(Note)
    case attention
    case resizeResult(action: String, why: NoteReason?)
    case windows([WindowOffer])

    public struct WindowOffer: Sendable, Equatable {
        public var token: String
        public var w: Int
        public var h: Int
        public init(token: String, w: Int, h: Int) {
            self.token = token; self.w = w; self.h = h
        }
    }
    case bye(ByeReason)
    case err(code: String, msg: String)
    /// The answer to a client `paste` (docs/transfer.md T4.3). `why` is sent only when `ok` is false.
    case paste(n: UInt32, ok: Bool, why: NoteReason?)
    /// A clipboard offer, to the controller only.
    case clip(Clip)

    /// One offered file or image.
    public struct ClipFile: Sendable, Equatable {
        public var name: String
        public var size: Int
        public var tok: String
        public init(name: String, size: Int, tok: String) { self.name = name; self.size = size; self.tok = tok }
    }

    public struct Clip: Sendable, Equatable {
        public enum Content: Sendable, Equatable {
            case text(String)
            case image(size: Int, tok: String)
            case files([ClipFile], skipped: Int)
        }

        /// Increasing per server run.
        public var id: UInt32
        public var content: Content

        public init(id: UInt32, content: Content) { self.id = id; self.content = content }

        public var kindName: StaticString {
            switch content {
            case .text: return "text"
            case .image: return "image"
            case .files: return "files"
            }
        }
    }

    public struct Target: Sendable, Equatable {
        public var name: String
        public var bundle: String
        public init(name: String, bundle: String) { self.name = name; self.bundle = bundle }
    }

    /// What this client may do, for the UI. Not a privilege statement; the server checks every event.
    public struct Caps: Sendable, Equatable {
        public var input: Bool
        public var rightClick: Bool
        public var hover: Bool
        public var takeover: Bool
        public var drag: Bool
        public var pointerMods: Bool
        public var paste: Bool
        public var copy: Bool
        /// `--allow-clipboard-out` and the session may send input (docs/transfer.md T3).
        public var clipOut: Bool
        /// `--allow-upload` and the session may send input.
        public var upload: Bool
        public var windows = false
        public var windowPreview = false
        public var previewPointer = false

        public init(input: Bool = false, rightClick: Bool = false, hover: Bool = false, takeover: Bool = false,
                    drag: Bool = false, pointerMods: Bool = false, paste: Bool = false, copy: Bool = false,
                    clipOut: Bool = false, upload: Bool = false) {
            self.input = input; self.rightClick = rightClick; self.hover = hover; self.takeover = takeover
            self.drag = drag; self.pointerMods = pointerMods; self.paste = paste; self.copy = copy
            self.clipOut = clipOut; self.upload = upload
        }
    }

    /// Owner ceilings, so the UI can clamp its controls.
    public struct Limits: Sendable, Equatable {
        public var maxText: Int
        public var maxFps: Int
        public var maxKbps: Int
        public var maxScale: Int
        /// Largest transferred file, bytes (`--transfer-max-mb`).
        public var maxTransfer: Int

        public init(maxText: Int = WireLimits.maxTextUnits, maxFps: Int, maxKbps: Int, maxScale: Int,
                    maxTransfer: Int = WireLimits.transferMaxMBDefault * 1024 * 1024) {
            self.maxText = maxText; self.maxFps = maxFps; self.maxKbps = maxKbps; self.maxScale = maxScale
            self.maxTransfer = maxTransfer
        }
    }

    public struct Hello: Sendable, Equatable {
        public var v: Int
        /// Server version string.
        public var server: String
        /// The role granted to this connection.
        public var role: ClientRole
        public var target: Target
        public var conn: ConnectionKind
        public var caps: Caps
        public var limits: Limits
        /// Allowed chords in canonical spelling (`Chord.description`), for the client's hint text.
        public var chords: [String]

        public init(v: Int = KeyholeVersion.protocolVersion, server: String = KeyholeVersion.string,
                    role: ClientRole, target: Target, conn: ConnectionKind, caps: Caps, limits: Limits,
                    chords: [String]) {
            self.v = v; self.server = server; self.role = role; self.target = target; self.conn = conn
            self.caps = caps; self.limits = limits; self.chords = chords
        }
    }

    public struct Config: Sendable, Equatable {
        public var epoch: UInt16
        /// `avc1.XXXXXX` or `jpeg`.
        public var codec: String
        /// Coded picture size in pixels.
        public var w: Int
        public var h: Int
        /// avcC bytes (H.264 only); sent base64-encoded as `desc`.
        public var desc: Data?

        public init(epoch: UInt16, codec: String, w: Int, h: Int, desc: Data? = nil) {
            self.epoch = epoch; self.codec = codec; self.w = w; self.h = h; self.desc = desc
        }
    }

    public struct Geom: Sendable, Equatable {
        public var g: UInt32
        /// Stage size in points.
        public var w: Double
        public var h: Double
        /// Output pixels per point.
        public var k: Double
        /// Stage origin minus the origin of the first stage of this connection, in points.
        public var ox: Double
        public var oy: Double

        public init(g: UInt32, w: Double, h: Double, k: Double, ox: Double, oy: Double) {
            self.g = g; self.w = w; self.h = h; self.k = k; self.ox = ox; self.oy = oy
        }
    }

    public struct Permissions: Sendable, Equatable {
        public var capture: Bool
        public var input: Bool
        public init(capture: Bool, input: Bool) { self.capture = capture; self.input = input }
    }

    public struct State: Sendable, Equatable {
        public var target: TargetState
        public var session: HostSessionState
        public var perm: Permissions
        public var capture: CaptureState
        public var input: InputState
        public var mode: InputMode
        /// Whether unpressed pointer moves are accepted in the current mode.
        public var hover: Bool
        public var controller: ControllerStatus
        /// Connected clients that are not the controller.
        public var viewers: Int
        /// A nil preset represents controller-supplied fps, kbps or scale on the wire as "custom".
        public var quality: QualityPreset?
        /// Absent unless the owner enabled matching and an AX window backend is available.
        public var windowMatched: Bool?
        public var windowFollowing: Bool?
        public var backgroundInputOff: [String: NoteReason] = [:]
        public var takeoverOff: NoteReason?
        public var cursor: TargetCursor? = nil
        public var previewPointer: Bool?

        public init(target: TargetState, session: HostSessionState, perm: Permissions, capture: CaptureState,
                    input: InputState, mode: InputMode, controller: ControllerStatus, viewers: Int, hover: Bool = false,
                    quality: QualityPreset? = .host, windowMatched: Bool? = nil, windowFollowing: Bool? = nil) {
            self.target = target; self.session = session; self.perm = perm; self.capture = capture
            self.input = input; self.mode = mode; self.controller = controller; self.viewers = viewers
            self.hover = hover
            self.quality = quality
            self.windowMatched = windowMatched
            self.windowFollowing = windowFollowing
        }
    }

    public struct Note: Sendable, Equatable {
        public var kind: NoteKind
        public var why: NoteReason
        /// How many events this note stands for (notes are rate-limited to 2/s and aggregated).
        public var n: Int
        /// `logId` of the session that caused it (`control_taken`).
        public var by: String?

        public init(kind: NoteKind, why: NoteReason, n: Int = 1, by: String? = nil) {
            self.kind = kind; self.why = why; self.n = n; self.by = by
        }
    }

    /// The wire name of the message (`t`).
    public var typeName: StaticString {
        switch self {
        case .hello: return "hello"
        case .config: return "config"
        case .geom: return "geom"
        case .state: return "state"
        case .pong: return "pong"
        case .note: return "note"
        case .attention: return "attention"
        case .resizeResult: return "resizeResult"
        case .windows: return "windows"
        case .bye: return "bye"
        case .err: return "err"
        case .paste: return "paste"
        case .clip: return "clip"
        }
    }

    /// The message as a JSON tree with a fixed member order.
    public var jsonValue: JSONValue {
        switch self {
        case .hello(let h):
            return .obj(
                ("t", .string("hello")),
                ("v", .int(h.v)),
                ("server", .string(h.server)),
                ("role", .string(h.role.rawValue)),
                ("target", .obj(("name", .string(h.target.name)), ("bundle", .string(h.target.bundle)))),
                ("conn", .string(h.conn.rawValue)),
                ("caps", .obj(
                    ("input", .bool(h.caps.input)),
                    ("rightClick", .bool(h.caps.rightClick)),
                    ("hover", .bool(h.caps.hover)),
                    ("takeover", .bool(h.caps.takeover)),
                    ("drag", .bool(h.caps.drag)),
                    ("pointerMods", .bool(h.caps.pointerMods)),
                    ("paste", .bool(h.caps.paste)),
                    ("copy", .bool(h.caps.copy)),
                    ("clipOut", .bool(h.caps.clipOut)),
                    ("upload", .bool(h.caps.upload)),
                    ("windows", h.caps.windows ? .bool(true) : nil),
                    ("windowPreview", h.caps.windowPreview ? .bool(true) : nil),
                    ("previewPointer", h.caps.previewPointer ? .bool(true) : nil))),
                ("limits", .obj(
                    ("maxText", .int(h.limits.maxText)),
                    ("maxFps", .int(h.limits.maxFps)),
                    ("maxKbps", .int(h.limits.maxKbps)),
                    ("maxScale", .int(h.limits.maxScale)),
                    ("maxTransfer", .int(h.limits.maxTransfer)))),
                ("chords", .array(h.chords.map { .string($0) })))
        case .config(let c):
            return .obj(
                ("t", .string("config")),
                ("epoch", .int(c.epoch)),
                ("codec", .string(c.codec)),
                ("w", .int(c.w)),
                ("h", .int(c.h)),
                ("desc", c.desc.map { .string($0.base64EncodedString()) }))
        case .geom(let g):
            return .obj(
                ("t", .string("geom")),
                ("g", .int(g.g)),
                ("w", .double(g.w)),
                ("h", .double(g.h)),
                ("k", .double(g.k)),
                ("ox", .double(g.ox)),
                ("oy", .double(g.oy)))
        case .state(let s):
            let backgroundOff = s.backgroundInputOff.sorted { $0.key < $1.key }.map { JSONMember($0.key, .string($0.value.rawValue)) }
            return .obj(
                ("t", .string("state")),
                ("target", .string(s.target.rawValue)),
                ("session", .string(s.session.rawValue)),
                ("perm", .obj(("capture", .bool(s.perm.capture)), ("input", .bool(s.perm.input)))),
                ("capture", .string(s.capture.rawValue)),
                ("input", .string(s.input.rawValue)),
                ("mode", .string(s.mode.rawValue)),
                ("hover", .bool(s.hover)),
                ("controller", .bool(s.controller == .you)),
                ("viewers", .int(s.viewers)),
                ("quality", .string(s.quality?.rawValue ?? "custom")),
                ("windowMatched", s.windowMatched.map { .bool($0) }),
                ("windowFollowing", s.windowFollowing.map { .bool($0) }),
                ("backgroundInputOff", backgroundOff.isEmpty ? nil : .object(backgroundOff)),
                ("takeoverOff", s.takeoverOff.map { .string($0.rawValue) }),
                ("cursor", s.cursor.map { .string($0.rawValue) }),
                ("previewPointer", s.previewPointer.map { .bool($0) }))
        case .pong(let c, let s):
            return .obj(("t", .string("pong")), ("c", .double(c)), ("s", .double(s)))
        case .note(let n):
            return .obj(
                ("t", .string("note")),
                ("kind", .string(n.kind.rawValue)),
                ("why", .string(n.why.rawValue)),
                ("n", .int(n.n)),
                ("by", n.by.map { .string($0) }))
        case .bye(let why):
            return .obj(("t", .string("bye")), ("why", .string(why.rawValue)))
        case .attention:
            return .obj(("t", .string("attention")))
        case .resizeResult(let action, let why):
            return .obj(("t", .string("resizeResult")), ("a", .string(action)), ("why", why.map { .string($0.rawValue) }))
        case .windows(let offers):
            return .obj(("t", .string("windows")), ("items", .array(offers.map {
                .obj(("token", .string($0.token)), ("w", .int($0.w)), ("h", .int($0.h)))
            })))
        case .err(let code, let msg):
            return .obj(("t", .string("err")), ("code", .string(code)), ("msg", .string(msg)))
        case .paste(let n, let ok, let why):
            return .obj(
                ("t", .string("paste")),
                ("n", .int(n)),
                ("ok", .bool(ok)),
                ("why", ok ? nil : why.map { .string($0.rawValue) }))
        case .clip(let c):
            switch c.content {
            case .text(let s):
                return .obj(("t", .string("clip")), ("id", .int(c.id)), ("kind", .string("text")), ("s", .string(s)))
            case .image(let size, let tok):
                return .obj(("t", .string("clip")), ("id", .int(c.id)), ("kind", .string("image")),
                            ("size", .int(size)), ("tok", .string(tok)))
            case .files(let files, let skipped):
                return .obj(
                    ("t", .string("clip")), ("id", .int(c.id)), ("kind", .string("files")),
                    ("files", .array(files.map { .obj(("name", .string($0.name)), ("size", .int($0.size)), ("tok", .string($0.tok))) })),
                    ("skipped", .int(skipped)))
            }
        }
    }

    /// The text of one WebSocket message.
    public func json() -> String {
        jsonValue.serialized()
    }

    /// The `err` message for a parse failure. Carries no client data.
    public static func err(_ error: WireError) -> ServerMessage {
        .err(code: error.code, msg: error.message)
    }
}

/// Rate limit for `note` messages to one client: at most 2 per second, with identical notes folded
/// into one whose `n` is the number of events (design 5.5).
public struct NoteThrottle: Sendable {
    private struct Key: Hashable { var kind: NoteKind; var why: NoteReason; var by: String? }

    private var sentAt: [TimeInterval] = []
    private var pending: [Key: Int] = [:]
    private var order: [Key] = []
    private let perSecond: Int
    private let maxPendingKinds = 16

    public init(perSecond: Int = WireLimits.maxNotesPerSecond) {
        self.perSecond = max(1, perSecond)
    }

    /// Records one event and returns the notes that may be sent right now (possibly none).
    public mutating func add(kind: NoteKind, why: NoteReason, by: String? = nil, now: TimeInterval) -> [ServerMessage.Note] {
        let key = Key(kind: kind, why: why, by: by)
        if let n = pending[key] {
            pending[key] = n + 1
        } else if order.count < maxPendingKinds {
            pending[key] = 1
            order.append(key)
        }
        return drain(now: now)
    }

    /// Returns pending notes that the rate allows at `now`. Call from a timer so the last note of a
    /// burst is not lost.
    public mutating func drain(now: TimeInterval) -> [ServerMessage.Note] {
        sentAt.removeAll { now - $0 >= 1 }
        var out: [ServerMessage.Note] = []
        while !order.isEmpty, sentAt.count < perSecond {
            let key = order.removeFirst()
            let n = pending.removeValue(forKey: key) ?? 1
            out.append(ServerMessage.Note(kind: key.kind, why: key.why, n: n, by: key.by))
            sentAt.append(now)
        }
        return out
    }

    /// `true` when notes are waiting for the rate to allow them.
    public var hasPending: Bool { !order.isEmpty }
}
