import Foundation
import KeyholeCore

/// What an input sink can do right now; becomes `state.input`, `perm.input` and part of `hello.caps`.
public struct InputSinkStatus: Sendable, Equatable {
    /// `perm.input`: the permissions that delivery needs are granted.
    public var permitted: Bool
    /// `.on`, `.paused`, `.noPermission` or `.noPanelGuard`. The Hub replaces it with `.viewOnly` or
    /// `.cleartextViewOnly` where the server or the connection class refuses input altogether.
    public var state: InputState
    public var mode: InputMode
    /// `caps.hover` and `caps.drag`.
    public var hover: Bool
    public var drag: Bool
    public var windowMatched: Bool?
    public var windowFollowing: Bool
    public var backgroundInputOff: [String: NoteReason] = [:]
    public var takeoverOff: NoteReason?

    public init(permitted: Bool, state: InputState, mode: InputMode = .background, hover: Bool = false, drag: Bool = false,
                windowMatched: Bool? = nil, windowFollowing: Bool = false) {
        self.permitted = permitted
        self.state = state
        self.mode = mode
        self.hover = hover
        self.drag = drag
        self.windowMatched = windowMatched
        self.windowFollowing = windowFollowing
    }
}

/// Why the Hub tells the sink to drop what is queued and release what is held (design 9.1).
public enum InputFlushReason: String, Sendable, Equatable {
    case controllerChanged = "controller_changed"
    case controllerDisconnected = "controller_disconnected"
    case sessionEnded = "session_ended"
    case controllerSilent = "controller_silent"
    case released
    /// The Mac session left `ok` (locked, switched away, screen saver).
    case hostLocked = "host_locked"
    case shutdown
}

/// Where validated input goes: `InputRouter` in a normal run, `UnavailableInputSink` (refuses
/// everything) where no router can be built and, behind `--test-hooks`, a recording sink.
///
/// The Hub calls a sink only for events that passed gate A at arrival: the sender is the controller,
/// the server is not view-only, the session's class may send input, the Mac session is `ok` and the
/// sink's own state is `.on`. Everything after that (policy, confinement, the backends, re-checking
/// gate A before every post) is the sink's business.
///
/// Every method is called on the `net` queue and must return quickly.
public protocol InputSink: AnyObject {
    /// Thread-safe.
    var status: InputSinkStatus { get }
    /// Called when `status` changed, on any queue; the Hub then broadcasts `state`.
    var onStatusChange: (() -> Void)? { get set }
    /// A refusal decided after `submit` returned (confinement, focus, a backend), on any queue; the
    /// Hub turns it into a `note` to the controller.
    var onNote: ((NoteKind, NoteReason) -> Void)? { get set }
    /// Accepts or refuses one event. A returned reason becomes a `note` to the sender.
    func submit(_ event: InputEvent, from logId: String) -> NoteReason?
    /// Bumps the input epoch, drops queued jobs and releases held keys and buttons.
    func flush(_ reason: InputFlushReason)
    /// `act restore`: unhide / un-minimise the target without activating it.
    func restore() -> NoteReason?
    /// `set.mode`. Returns the reason when the mode is refused.
    func setMode(_ mode: InputMode) -> NoteReason?
    func resizeWindow(_ request: WindowResizeRequest, completion: @escaping (NoteReason?) -> Void)
    func readTargetCursor(_ completion: @escaping (TargetCursor?) -> Void)
    /// A `paste` message that passed gate A (docs/transfer.md T6.2). `completion` is called exactly
    /// once, on any queue: `nil` when the uploads were on the pasteboard and both events of the
    /// Cmd+V were delivered, the reason otherwise.
    func submitPaste(_ request: PasteRequest, completion: @escaping (NoteReason?) -> Void)
}

/// Notes emitted after dispatch carry the originating input generation across the input and net queues.
public protocol ScopedInputNotes: AnyObject {
    var inputEpoch: UInt64 { get }
    var onScopedNote: ((UInt64, NoteKind, NoteReason) -> Void)? { get set }
}

extension InputSink {
    public func readTargetCursor(_ completion: @escaping (TargetCursor?) -> Void) { completion(nil) }
    public func resizeWindow(_ request: WindowResizeRequest, completion: @escaping (NoteReason?) -> Void) {
        completion(.windowSizeUnavailable)
    }

    public func submitPaste(_ request: PasteRequest, completion: @escaping (NoteReason?) -> Void) {
        completion(.noPermission)
    }
}

/// The sink of a build or a run without input delivery.
public final class UnavailableInputSink: InputSink {
    private let permitted: Bool

    public init(permitted: Bool) {
        self.permitted = permitted
    }

    public var status: InputSinkStatus { InputSinkStatus(permitted: permitted, state: .noPermission) }
    public var onStatusChange: (() -> Void)?
    public var onNote: ((NoteKind, NoteReason) -> Void)?
    public func submit(_ event: InputEvent, from logId: String) -> NoteReason? { .noPermission }
    public func flush(_ reason: InputFlushReason) {}
    public func restore() -> NoteReason? { .noPermission }
    public func setMode(_ mode: InputMode) -> NoteReason? { .noPermission }
}
