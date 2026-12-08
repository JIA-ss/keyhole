import Foundation

/// Video codec a client asks for (`hello.codec`, `set.codec`).
public enum VideoCodec: String, Sendable, Equatable, CaseIterable {
    case h264
    case jpeg
}

/// Role a client asks for. "view" is a UI choice, not a privilege boundary (design 9.1).
public enum ClientRole: String, Sendable, Equatable, CaseIterable {
    case control
    case view
}

/// Pointer delivery mode chosen by the controller (`set.mode`).
public enum InputMode: String, Sendable, Equatable, CaseIterable {
    case background
    case takeover
}

/// The controller can request a named quality preset. A host may also report "custom" for raw settings.
public enum QualityPreset: String, Sendable, Equatable, CaseIterable {
    case host
    case saver
    case detail
}

/// Sizes are Mac points, independent of the viewer's device-pixel ratio.
public enum WindowResizeRequest: Sendable, Equatable {
    case match(g: UInt32, width: Int, height: Int)
    /// A start binds a new receipt. An update can only change an existing follow receipt.
    case follow(g: UInt32, width: Int, height: Int, start: Bool)
    case restore

    public var action: String {
        switch self {
        case .match: return "match"
        case .follow(_, _, _, let start): return start ? "follow" : "update"
        case .restore: return "restore"
        }
    }

    public var geometryID: UInt32? {
        switch self {
        case .match(let g, _, _), .follow(let g, _, _, _): return g
        case .restore: return nil
        }
    }
}

/// `act.a`
public enum ActAction: String, Sendable, Equatable, CaseIterable {
    /// Release every held key and button.
    case release
    /// Unhide / un-minimise the target.
    case restore
    case windows
    case windowPointer
}

/// `ctl.a`
public enum ControlAction: String, Sendable, Equatable, CaseIterable {
    case take
    case release
}

/// Modifier bits as they travel on the wire: 1 Shift, 2 Control, 4 Option, 8 Command.
///
/// Bits 16 and 32 are reserved and ignored: CapsLock and Fn are never taken from the wire.
public struct Mods: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue & Mods.wireMask }

    public static let shift = Mods(rawValue: 1)
    public static let control = Mods(rawValue: 2)
    public static let option = Mods(rawValue: 4)
    public static let command = Mods(rawValue: 8)

    /// Only bits 0-3 exist.
    public static let wireMask: UInt8 = 0x0F

    /// Builds from a wire integer, dropping every bit above bit 3.
    public init(wire: Int) {
        self.init(rawValue: UInt8(truncatingIfNeeded: wire) & Mods.wireMask)
    }

    /// `true` when Command, Control or Option is present (a chord rather than plain typing).
    public var hasChordModifier: Bool {
        !isDisjoint(with: [.command, .control, .option])
    }
}

/// A message from the browser (design 5.4). Every value has passed its range check.
public enum ClientMessage: Sendable, Equatable {
    case hello(Hello)
    case set(SetParams)
    case idr
    case ack(seq: UInt32)
    case ping(c: Double)
    case ua
    case m(Move)
    case b(Button)
    case w(Wheel)
    case k(Key)
    case text(String)
    case act(ActAction)
    case ctl(ControlAction)
    /// `paste`: paste these uploads into the target (docs/transfer.md T4.2). `ids` holds 1 to 16
    /// distinct upload ids.
    case paste(n: UInt32, ids: [String])
    case resize(WindowResizeRequest)

    public struct Hello: Sendable, Equatable {
        /// Protocol version the client speaks. Anything but 1 is answered with close code 4004.
        public var v: Int
        public var codec: VideoCodec
        public var role: ClientRole
        /// Device pixel ratio.
        public var dpr: Double
        /// Viewport in CSS px.
        public var vw: Int
        public var vh: Int
        public var windowToken: String? = nil

        public init(v: Int, codec: VideoCodec, role: ClientRole, dpr: Double, vw: Int, vh: Int) {
            self.v = v; self.codec = codec; self.role = role; self.dpr = dpr; self.vw = vw; self.vh = vh
        }
    }

    /// `set`: every field optional. `fps`, `scale`, `kbps` and `mode` are controller-only.
    public struct SetParams: Sendable, Equatable {
        public var codec: VideoCodec?
        public var vw: Int?
        public var vh: Int?
        public var dpr: Double?
        public var paused: Bool?
        public var fps: Int?
        /// 0 auto, 1, 2.
        public var scale: Int?
        public var kbps: Int?
        public var mode: InputMode?
        public var quality: QualityPreset?

        public init(codec: VideoCodec? = nil, vw: Int? = nil, vh: Int? = nil, dpr: Double? = nil,
                    paused: Bool? = nil, fps: Int? = nil, scale: Int? = nil, kbps: Int? = nil,
                    mode: InputMode? = nil, quality: QualityPreset? = nil) {
            self.codec = codec; self.vw = vw; self.vh = vh; self.dpr = dpr; self.paused = paused
            self.fps = fps; self.scale = scale; self.kbps = kbps; self.mode = mode
            self.quality = quality
        }

        /// `true` when the message touches a controller-only setting.
        public var hasControllerFields: Bool {
            fps != nil || scale != nil || kbps != nil || mode != nil || quality != nil
        }
    }

    /// `m`: pointer move. Coordinates are normalised to the drawn frame, in [0, 1].
    public struct Move: Sendable, Equatable {
        public var g: UInt32
        public var x: Double
        public var y: Double
        /// DOM `buttons` bitmask (1 left, 2 right).
        public var buttons: Int
        public var mods: Mods

        public init(g: UInt32, x: Double, y: Double, buttons: Int, mods: Mods) {
            self.g = g; self.x = x; self.y = y; self.buttons = buttons; self.mods = mods
        }
    }

    /// `b`: button down or up.
    public struct Button: Sendable, Equatable {
        public var g: UInt32
        public var x: Double
        public var y: Double
        /// 0 left, 2 right. Nothing else exists in the protocol.
        public var btn: Int
        public var down: Bool
        /// Click count as sent; the server clamps it to 1-3 (`InputEvent`).
        public var n: Int
        public var mods: Mods

        public init(g: UInt32, x: Double, y: Double, btn: Int, down: Bool, n: Int, mods: Mods) {
            self.g = g; self.x = x; self.y = y; self.btn = btn; self.down = down; self.n = n; self.mods = mods
        }
    }

    /// `w`: wheel, pixel deltas.
    public struct Wheel: Sendable, Equatable {
        public var g: UInt32
        public var x: Double
        public var y: Double
        public var dx: Int
        public var dy: Int
        public var mods: Mods

        public init(g: UInt32, x: Double, y: Double, dx: Int, dy: Int, mods: Mods) {
            self.g = g; self.x = x; self.y = y; self.dx = dx; self.dy = dy; self.mods = mods
        }
    }

    /// `k`: key down or up.
    public struct Key: Sendable, Equatable {
        /// macOS virtual key code, 0-127. Authoritative only when `ch` is absent.
        public var vk: UInt16
        public var down: Bool
        public var mods: Mods
        public var rep: Bool
        /// One Unicode scalar, lower case, when the browser's `event.key` was a single character.
        public var ch: Character?

        public init(vk: UInt16, down: Bool, mods: Mods, rep: Bool, ch: Character?) {
            self.vk = vk; self.down = down; self.mods = mods; self.rep = rep; self.ch = ch
        }
    }

    /// The wire name of the message (`t`). Safe to log.
    public var typeName: StaticString {
        switch self {
        case .hello: return "hello"
        case .set: return "set"
        case .idr: return "idr"
        case .ack: return "ack"
        case .ping: return "ping"
        case .ua: return "ua"
        case .m: return "m"
        case .b: return "b"
        case .w: return "w"
        case .k: return "k"
        case .text: return "text"
        case .act: return "act"
        case .ctl: return "ctl"
        case .paste: return "paste"
        case .resize: return "resize"
        }
    }

    /// `true` for messages that count as "a human did something" for the idle timer (design 10.4):
    /// `m`, `b`, `w`, `k`, `text`, `ctl`, `act`, `ua`. Not `ping`, `ack`, `set`, `idr`, `hello`.
    public var isUserActivity: Bool {
        switch self {
        case .m, .b, .w, .k, .text, .ctl, .act, .ua, .paste, .resize: return true
        case .hello, .set, .idr, .ack, .ping: return false
        }
    }
}

// MARK: - Parsing

extension ClientMessage {
    /// Parses one text message. Unknown fields are ignored; unknown `t` throws `.unknownType`;
    /// anything else that is wrong throws `.invalidJSON` or `.badField`.
    ///
    /// Optional fields and their defaults: `mods` 0, `m.b` 0, `b.n` 1, `k.rep` false, `k.ch` absent.
    public static func parse(_ text: String) throws(WireError) -> ClientMessage {
        try parse(Data(text.utf8))
    }

    public static func parse(_ data: Data) throws(WireError) -> ClientMessage {
        guard data.count <= WireLimits.maxClientMessage else { throw .invalidJSON }
        // JSONSerialization parses recursively and overflows the stack of the calling queue on a few
        // hundred nested containers, which is a crash, not a thrown error. No message of this protocol
        // nests at all, so anything deeper than a small constant is refused before it is parsed.
        guard JSONNesting.isWithin(data, limit: WireLimits.maxClientMessageNesting) else { throw .invalidJSON }
        let any: Any
        do {
            any = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw .invalidJSON
        }
        guard let dict = any as? [String: Any] else { throw .invalidJSON }
        let f = Fields(dict)
        guard let t = dict["t"] as? String else { throw .unknownType }

        switch t {
        case "hello":
            let v = try f.int("v", in: 0...1_000_000)
            let codec: VideoCodec = try f.choice("codec")
            let role: ClientRole = try f.choice("role")
            var hello = Hello(v: v, codec: codec, role: role,
                                dpr: try f.number("dpr", in: WireLimits.dprRange),
                                vw: try f.roundedInt("vw", in: WireLimits.viewportRange),
                                vh: try f.roundedInt("vh", in: WireLimits.viewportRange))
            if dict["windowToken"] != nil {
                guard let token = dict["windowToken"] as? String, token.utf8.count == 32,
                      token.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                    throw .badField("windowToken")
                }
                hello.windowToken = token
            }
            return .hello(hello)
        case "set":
            var p = SetParams()
            if f.has("codec") { p.codec = try f.choice("codec") as VideoCodec }
            if f.has("vw") { p.vw = try f.roundedInt("vw", in: WireLimits.viewportRange) }
            if f.has("vh") { p.vh = try f.roundedInt("vh", in: WireLimits.viewportRange) }
            if f.has("dpr") { p.dpr = try f.number("dpr", in: WireLimits.dprRange) }
            if f.has("paused") { p.paused = try f.bool("paused") }
            if f.has("fps") { p.fps = try f.int("fps", in: WireLimits.fpsRange) }
            if f.has("scale") { p.scale = try f.int("scale", in: 0...2) }
            if f.has("kbps") { p.kbps = try f.int("kbps", in: WireLimits.kbpsRange) }
            if f.has("mode") { p.mode = try f.choice("mode") as InputMode }
            if f.has("quality") {
                guard p.fps == nil, p.kbps == nil, p.scale == nil else { throw .badField("quality") }
                p.quality = try f.choice("quality") as QualityPreset
            }
            return .set(p)
        case "idr":
            return .idr
        case "ack":
            return .ack(seq: UInt32(try f.int("seq", in: 0...Int(UInt32.max))))
        case "ping":
            return .ping(c: try f.number("c", in: -1e15...1e15))
        case "ua":
            return .ua
        case "m":
            return .m(Move(g: try f.geomId(), x: try f.unit("x"), y: try f.unit("y"),
                           buttons: try f.optionalInt("b", in: WireLimits.buttonsMaskRange) ?? 0,
                           mods: try f.mods()))
        case "b":
            let btn = try f.int("btn", in: 0...2)
            guard btn == 0 || btn == 2 else { throw .badField("btn") }
            return .b(Button(g: try f.geomId(), x: try f.unit("x"), y: try f.unit("y"), btn: btn,
                             down: try f.bool("down"),
                             n: try f.optionalInt("n", in: 0...1000) ?? 1,
                             mods: try f.mods()))
        case "w":
            let range = -WireLimits.maxWheelDelta...WireLimits.maxWheelDelta
            return .w(Wheel(g: try f.geomId(), x: try f.unit("x"), y: try f.unit("y"),
                            dx: try f.int("dx", in: range), dy: try f.int("dy", in: range),
                            mods: try f.mods()))
        case "k":
            return .k(Key(vk: UInt16(try f.int("vk", in: 0...WireLimits.maxVirtualKey)),
                          down: try f.bool("down"), mods: try f.mods(),
                          rep: try f.optionalBool("rep") ?? false,
                          ch: try f.keyCharacter()))
        case "text":
            guard let s = dict["s"] as? String else { throw .badField("s") }
            let units = s.utf16.count
            guard units >= 1, units <= WireLimits.maxTextUnits else { throw .badField("s") }
            return .text(s)
        case "act":
            return .act(try f.choice("a"))
        case "resize":
            if dict["a"] as? String == "restore" { return .resize(.restore) }
            guard let action = dict["a"] as? String, ["match", "follow", "update"].contains(action) else { throw .badField("a") }
            let g = try f.geomId(), w = try f.int("w", in: 320...3840), h = try f.int("h", in: 180...2160)
            return action == "match" ? .resize(.match(g: g, width: w, height: h)) :
                .resize(.follow(g: g, width: w, height: h, start: action == "follow"))
        case "ctl":
            return .ctl(try f.choice("a"))
        case "paste":
            let n = UInt32(try f.int("n", in: 0...Int(UInt32.max)))
            guard let raw = dict["ids"] as? [Any], (1...WireLimits.maxPasteIds).contains(raw.count) else {
                throw .badField("ids")
            }
            var ids: [String] = []
            for item in raw {
                guard let id = item as? String, TransferName.isUploadId(id), !ids.contains(id) else {
                    throw .badField("ids")
                }
                ids.append(id)
            }
            return .paste(n: n, ids: ids)
        default:
            throw .unknownType
        }
    }
}

/// A byte scan that bounds how deeply the containers of a JSON text are nested, without parsing it.
public enum JSONNesting {
    /// True when no `[` or `{` outside a string is opened more than `limit` levels deep. The scan is
    /// iterative and reads each byte once. It does not validate the text: a text that is not JSON is
    /// left for the parser to refuse, and the only promise is that the parser is never handed more
    /// than `limit` nested containers.
    public static func isWithin(_ data: Data, limit: Int) -> Bool {
        var depth = 0
        var inString = false
        var escaped = false
        for byte in data {
            if inString {
                if escaped {
                    escaped = false
                } else if byte == 0x5C {          // backslash
                    escaped = true
                } else if byte == 0x22 {          // closing quote
                    inString = false
                }
                continue
            }
            switch byte {
            case 0x22: inString = true
            case 0x5B, 0x7B:                      // [ {
                depth += 1
                if depth > limit { return false }
            case 0x5D, 0x7D:                      // ] }
                // An unbalanced close is invalid JSON; never let it buy extra depth.
                if depth > 0 { depth -= 1 }
            default: break
            }
        }
        return true
    }
}

/// Typed, range-checked access to the members of a parsed JSON object.
private struct Fields {
    let dict: [String: Any]
    init(_ dict: [String: Any]) { self.dict = dict }

    func has(_ key: String) -> Bool {
        guard let v = dict[key] else { return false }
        return !(v is NSNull)
    }

    /// A JSON number that is not a boolean, finite.
    private func rawNumber(_ key: StaticString) throws(WireError) -> Double {
        guard let n = dict["\(key)"] as? NSNumber, !Fields.isBoolean(n) else { throw .badField(key) }
        let d = n.doubleValue
        guard d.isFinite else { throw .badField(key) }
        return d
    }

    static func isBoolean(_ n: NSNumber) -> Bool {
        CFGetTypeID(n) == CFBooleanGetTypeID()
    }

    func number(_ key: StaticString, in range: ClosedRange<Double>) throws(WireError) -> Double {
        let d = try rawNumber(key)
        guard range.contains(d) else { throw .badField(key) }
        return d
    }

    /// An integral JSON number within `range`. `1.0` is accepted, `1.5` is not.
    func int(_ key: StaticString, in range: ClosedRange<Int>) throws(WireError) -> Int {
        let d = try rawNumber(key)
        guard d == d.rounded(), abs(d) <= 9_007_199_254_740_992 else { throw .badField(key) }
        let i = Int(d)
        guard range.contains(i) else { throw .badField(key) }
        return i
    }

    func optionalInt(_ key: StaticString, in range: ClosedRange<Int>) throws(WireError) -> Int? {
        guard has("\(key)") else { return nil }
        return try int(key, in: range)
    }

    /// A number rounded to the nearest integer (browsers report fractional viewport sizes when zoomed).
    func roundedInt(_ key: StaticString, in range: ClosedRange<Int>) throws(WireError) -> Int {
        let d = try rawNumber(key)
        guard abs(d) <= 1e9 else { throw .badField(key) }
        let i = Int(d.rounded())
        guard range.contains(i) else { throw .badField(key) }
        return max(i, 1)
    }

    func bool(_ key: StaticString) throws(WireError) -> Bool {
        guard let n = dict["\(key)"] as? NSNumber, Fields.isBoolean(n) else { throw .badField(key) }
        return n.boolValue
    }

    func optionalBool(_ key: StaticString) throws(WireError) -> Bool? {
        guard has("\(key)") else { return nil }
        return try bool(key)
    }

    func choice<T: RawRepresentable>(_ key: StaticString) throws(WireError) -> T where T.RawValue == String {
        guard let s = dict["\(key)"] as? String, let v = T(rawValue: s) else { throw .badField(key) }
        return v
    }

    /// A normalised coordinate in [0, 1].
    func unit(_ key: StaticString) throws(WireError) -> Double {
        try number(key, in: 0...1)
    }

    func geomId() throws(WireError) -> UInt32 {
        UInt32(try int("g", in: 0...Int(UInt32.max)))
    }

    func mods() throws(WireError) -> Mods {
        Mods(wire: try optionalInt("mods", in: WireLimits.modsRange) ?? 0)
    }

    /// `k.ch`: exactly one Unicode scalar that is a printable character. Returned lower-cased when the
    /// lower-case form is still a single scalar.
    func keyCharacter() throws(WireError) -> Character? {
        guard has("ch") else { return nil }
        guard let s = dict["ch"] as? String else { throw .badField("ch") }
        let scalars = Array(s.unicodeScalars)
        guard scalars.count == 1, let u = scalars.first else { throw .badField("ch") }
        guard KeyCharacterRules.isAcceptable(u) else { throw .badField("ch") }
        let lower = String(u).lowercased().unicodeScalars
        if lower.count == 1, let l = lower.first { return Character(l) }
        return Character(u)
    }
}

/// Which scalars may travel as `k.ch`.
public enum KeyCharacterRules {
    /// Rejects controls, line and paragraph separators, AppKit's function-key code points
    /// (U+F700-U+F8FF), interlinear annotation marks, non-characters and the replacement character.
    public static func isAcceptable(_ u: Unicode.Scalar) -> Bool {
        switch u.value {
        case 0x00...0x1F, 0x7F...0x9F: return false
        case 0x2028, 0x2029: return false
        case 0xF700...0xF8FF: return false
        case 0xFFF9...0xFFFB, 0xFFFD, 0xFFFE, 0xFFFF: return false
        case 0xFDD0...0xFDEF: return false
        default: return u.value & 0xFFFE != 0xFFFE
        }
    }
}
