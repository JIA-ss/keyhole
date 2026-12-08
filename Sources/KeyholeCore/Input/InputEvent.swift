import Foundation

/// A client input message that passed wire validation, in the shape the router works with.
public enum InputEvent: Sendable, Equatable {
    case move(g: UInt32, x: Double, y: Double, buttons: Int, mods: Mods)
    /// `button` is the wire value (0 or 2); `PointerPolicy.button` decides whether it is allowed.
    case button(g: UInt32, x: Double, y: Double, button: Int, down: Bool, count: Int, mods: Mods)
    case wheel(g: UInt32, x: Double, y: Double, dx: Int, dy: Int, mods: Mods)
    case key(vk: UInt16, down: Bool, mods: Mods, isRepeat: Bool, ch: Character?)
    case text(String)

    /// Converts the input-carrying client messages; `nil` for everything else.
    /// The click count is clamped to 1-3 here.
    public init?(_ message: ClientMessage) {
        switch message {
        case .m(let m):
            self = .move(g: m.g, x: m.x, y: m.y, buttons: m.buttons, mods: m.mods)
        case .b(let b):
            self = .button(g: b.g, x: b.x, y: b.y, button: b.btn, down: b.down,
                           count: PointerPolicy.clickCount(b.n), mods: b.mods)
        case .w(let w):
            self = .wheel(g: w.g, x: w.x, y: w.y, dx: w.dx, dy: w.dy, mods: w.mods)
        case .k(let k):
            self = .key(vk: k.vk, down: k.down, mods: k.mods, isRepeat: k.rep, ch: k.ch)
        case .text(let s):
            self = .text(s)
        default:
            return nil
        }
    }

    public var kind: MessageKind {
        switch self {
        case .move: return .move
        case .button: return .button
        case .wheel: return .wheel
        case .key: return .key
        case .text: return .text
        }
    }

    /// A button up or a key up. Design 9.1 promises that an accepted down always gets its up, so a
    /// release is never held back by the rules that judge new input (rate lanes, target visibility,
    /// chord policy, queue capacity, job age); only the sender's right to control is checked.
    public var isRelease: Bool {
        switch self {
        case .button(_, _, _, _, let down, _, _): return !down
        case .key(_, let down, _, _, _): return !down
        case .move, .wheel, .text: return false
        }
    }

    /// The `note.kind` used when this event is refused.
    public var noteKind: NoteKind {
        switch self {
        case .move, .button, .wheel: return .pointer
        case .key: return .key
        case .text: return .text
        }
    }
}

/// Rate lanes of client messages (design 5.6).
public enum MessageKind: Sendable, Equatable, Hashable, CaseIterable {
    case move, wheel, button, key, text, ack, idr, other

    public init(_ message: ClientMessage) {
        switch message {
        case .m: self = .move
        case .w: self = .wheel
        case .b: self = .button
        case .k: self = .key
        case .text: self = .text
        case .ack: self = .ack
        case .idr: self = .idr
        case .hello, .set, .ping, .ua, .act, .ctl, .paste, .resize: self = .other
        }
    }

    /// Messages per second allowed in this lane.
    public var perSecond: Int {
        switch self {
        case .move: return WireLimits.rateMove
        case .wheel: return WireLimits.rateWheel
        case .button: return WireLimits.rateButton
        case .key: return WireLimits.rateKey
        case .text: return WireLimits.rateTextMessages
        case .ack: return WireLimits.rateAck
        case .idr: return 1
        case .other: return WireLimits.rateOther
        }
    }
}

/// Exact sliding-window counter: at most `limit` events in any `window` seconds.
public struct SlidingWindowRate: Sendable {
    public let limit: Int
    public let window: TimeInterval
    private var times: [TimeInterval] = []
    private var head = 0

    public init(limit: Int, window: TimeInterval = 1) {
        self.limit = max(1, limit)
        self.window = window
    }

    /// Records an event at `now` when the limit allows it and returns whether it did.
    public mutating func allow(now: TimeInterval) -> Bool {
        while head < times.count, now - times[head] >= window || times[head] > now { head += 1 }
        if head > 64, head * 2 > times.count {
            times.removeFirst(head)
            head = 0
        }
        guard times.count - head < limit else { return false }
        times.append(now)
        return true
    }

    public var count: Int { times.count - head }
}

/// Per-connection message rates, the overall flood limit and the `bad_msg` counter
/// (design 5.2, 5.4, 5.6). Owned by the connection's `ClientSession`.
public struct InputValidator: Sendable {
    public enum Verdict: Sendable, Equatable {
        /// Process the message.
        case accept
        /// Drop it. `notify` is `false` for `m` (dropped silently) and `true` otherwise (`note rate`).
        case drop(notify: Bool)
        /// Close the WebSocket with 1008.
        case close
    }

    private var lanes: [MessageKind: SlidingWindowRate] = [:]
    private var all = SlidingWindowRate(limit: WireLimits.maxMessagesPerSecond)
    private var textBudget = Double(WireLimits.rateTextUnits)
    private var textBudgetAt: TimeInterval?
    private var badMessages = SlidingWindowRate(limit: WireLimits.badMessageLimit - 1, window: WireLimits.badMessageWindow)

    public init() {
        for kind in MessageKind.allCases {
            lanes[kind] = SlidingWindowRate(limit: kind.perSecond)
        }
    }

    /// Checks one parsed message against the flood limit and its lane.
    public mutating func check(_ message: ClientMessage, now: TimeInterval) -> Verdict {
        var units = 0
        if case .text(let s) = message { units = s.utf16.count }
        var release = false
        switch message {
        case .b(let b): release = !b.down
        case .k(let k): release = !k.down
        default: break
        }
        return check(kind: MessageKind(message), textUnits: units, isRelease: release, now: now)
    }

    /// - Parameter isRelease: a button up or key up. It is counted in its lane and against the flood
    ///   limit like any message, but a full lane does not drop it: the down it belongs to may already
    ///   have been delivered, and a dropped up would leave the key or button held in the target.
    public mutating func check(kind: MessageKind, textUnits units: Int = 0, isRelease: Bool = false, now: TimeInterval) -> Verdict {
        // More than 300 messages of any kind in one second closes.
        guard all.allow(now: now) else { return .close }
        guard lanes[kind]?.allow(now: now) ?? false || isRelease else {
            return .drop(notify: kind != .move)
        }
        if kind == .text {
            // Token bucket that may go into debt: one message can be as long as the 4096-unit cap,
            // and the average still stays at 2000 units per second.
            let rate = Double(WireLimits.rateTextUnits)
            if let last = textBudgetAt, now > last {
                textBudget = min(rate, textBudget + (now - last) * rate)
            }
            textBudgetAt = max(textBudgetAt ?? now, now)
            guard textBudget > 0 else { return .drop(notify: true) }
            textBudget -= Double(units)
        }
        return .accept
    }

    /// Counts a message that failed to parse (also counted against the flood limit).
    /// Returns `.close` on the third within ten seconds, or when the flood limit is hit.
    public mutating func badMessage(now: TimeInterval) -> Verdict {
        guard all.allow(now: now) else { return .close }
        return badMessages.allow(now: now) ? .accept : .close
    }
}
