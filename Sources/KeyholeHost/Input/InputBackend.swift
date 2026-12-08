import Foundation
import CoreGraphics
import KeyholeCore

/// Which delivery path a backend uses (design 9.4).
public enum BackendID: String, Sendable, Equatable, Codable {
    /// Pid-routed events through `SLEventPostToPid`.
    case bgSkyLight = "bg.skylight"
    /// Pid-routed events through the public `CGEvent.postToPid`.
    case bgPublic = "bg.public"
    /// `NSEvent`-built events with activation events around them (layer 2; not in this build).
    case bgAppKit = "bg.appkit"
    /// Visible fallback: the target is activated and pointer events go through the HID tap.
    case takeover
}

/// The two buttons of the protocol.
public typealias Button = PointerButton

/// A pointer position that passed gate C: a point inside an admitted window of the target group,
/// resolved against a live window list (design 6.5).
public struct ResolvedPointer: Sendable, Equatable {
    /// Owner of the window.
    public var pid: pid_t
    /// CGWindowID.
    public var windowId: UInt32
    /// The class established by the router's live hit test.
    public var windowClass: WindowClass
    /// The window's frame now, global points.
    public var windowRect: CGRect
    /// Global points, origin at the top-left of the main display.
    public var global: CGPoint
    /// Relative to the window's top-left corner, points.
    public var local: CGPoint

    public init(pid: pid_t, windowId: UInt32, windowRect: CGRect, global: CGPoint, local: CGPoint,
                windowClass: WindowClass = .standard) {
        self.pid = pid
        self.windowId = windowId
        self.windowClass = windowClass
        self.windowRect = windowRect
        self.global = global
        self.local = local
    }

    public init(_ point: ResolvedPoint) {
        self.init(pid: point.window.pid, windowId: point.window.id, windowRect: point.window.rect,
                  global: point.global, local: point.local, windowClass: point.window.cls)
    }
}

/// Where a key event or a text chunk goes.
public struct KeyRoute: Sendable, Equatable {
    /// The target's main process.
    public var pid: pid_t
    /// The window that should have key focus inside the target, when one is known. The focus
    /// record of the background path is addressed to it.
    public var windowId: UInt32?
    /// `typed` (with the authentication message when available) or `menuShortcut` (without).
    public var kind: KeyRouteKind

    public init(pid: pid_t, windowId: UInt32?, kind: KeyRouteKind) {
        self.pid = pid
        self.windowId = windowId
        self.kind = kind
    }
}

/// A backend could not, or would not, deliver. `reason` becomes the `note` for the controller.
public struct BackendRefusal: Error, Sendable, Equatable {
    public var reason: NoteReason
    /// For the log; never contains input content.
    public var detail: String

    public init(_ reason: NoteReason, _ detail: String = "") {
        self.reason = reason
        self.detail = detail
    }
}

/// One delivery layer (design 9.4). Every method is called on the `input` queue; backends may sleep
/// between the events of one call (15-100 ms). The router re-checks gate A before every call.
///
/// Deviation from the design's signature: `text` also takes the route, because a backend object
/// outlives a target process and must be told where the chunk goes.
public protocol InputBackend: AnyObject {
    var id: BackendID { get }
    /// One button transition. `count` is the click count (1-3) the event carries.
    func press(_ p: ResolvedPointer, button: Button, down: Bool, count: Int, flags: CGEventFlags) throws
    /// A move with the button held.
    func drag(_ p: ResolvedPointer, button: Button, flags: CGEventFlags) throws
    /// Pixel deltas in CoreGraphics sign convention (positive `dy` scrolls the content down the
    /// screen, i.e. towards the top of the document).
    func scroll(_ p: ResolvedPointer, dx: Int32, dy: Int32, flags: CGEventFlags) throws
    func key(vk: UInt16, down: Bool, flags: CGEventFlags, route: KeyRoute, repeat isRepeat: Bool) throws
    /// One chunk of at most 16 UTF-16 units; the router re-checks the gates between chunks.
    func text(chunk: [UInt16], route: KeyRoute) throws
    /// Called a few times per second while nothing is being delivered: defocus after idle, end of a
    /// takeover burst.
    func idle()
    /// Whether moves with a button held can be delivered at all.
    var supportsDrag: Bool { get }
}

extension CGEventFlags {
    /// The Core flag set and `CGEventFlags` share their raw values.
    public init(_ flags: EventFlags) {
        self.init(rawValue: flags.rawValue)
    }
}
