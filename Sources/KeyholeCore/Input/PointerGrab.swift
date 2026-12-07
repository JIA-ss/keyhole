import Foundation
import CoreGraphics

/// Pointer grab state machine (design 9.1).
///
/// An accepted down on window W starts a grab; while grabbed, moves and the up go to W with the point
/// clamped to W inset by 1 pt. An up without an accepted down is dropped. Moves without a grab are
/// forwarded only when the hover capability is on.
public struct PointerGrab: Sendable, Equatable {
    public struct Grab: Sendable, Equatable {
        public let windowId: UInt32
        public let button: PointerButton
        /// Last point delivered inside the window, global points. Used for a synthetic release.
        public var lastPoint: CGPoint
    }

    public enum MoveRoute: Sendable, Equatable {
        /// A button is held: deliver as a drag to the grabbed window.
        case drag(Grab)
        /// No button held and hover is on: deliver as a plain move.
        case hover
        /// No button held and hover is off: do not deliver.
        case drop
    }

    public private(set) var grab: Grab?

    public init() {}

    public var isActive: Bool { grab != nil }

    /// An accepted button down. Returns `false` (and changes nothing) when another grab is active:
    /// one button at a time.
    public mutating func down(windowId: UInt32, button: PointerButton, at point: CGPoint) -> Bool {
        guard grab == nil else { return false }
        grab = Grab(windowId: windowId, button: button, lastPoint: point)
        return true
    }

    /// Where a move goes.
    public func route(hoverEnabled: Bool) -> MoveRoute {
        if let grab { return .drag(grab) }
        return hoverEnabled ? .hover : .drop
    }

    /// Records the point a drag was delivered at.
    public mutating func moved(to point: CGPoint) {
        grab?.lastPoint = point
    }

    /// A button up. Returns the grab it ends, or `nil` when there was no accepted down for that
    /// button (the up is dropped).
    public mutating func up(button: PointerButton) -> Grab? {
        guard let g = grab, g.button == button else { return nil }
        grab = nil
        return g
    }

    /// Ends any grab and returns it, so the caller can post the matching up at `lastPoint`.
    public mutating func releaseAll() -> Grab? {
        let g = grab
        grab = nil
        return g
    }

    /// Clamps `point` into `window` inset by 1 pt on every side (or its centre when the window is
    /// smaller than 2 pt).
    public static func clamp(_ point: CGPoint, to window: CGRect, inset: CGFloat = 1) -> CGPoint {
        let r = window.standardized
        guard r.width > 2 * inset, r.height > 2 * inset else { return CGPoint(x: r.midX, y: r.midY) }
        return CGPoint(x: min(max(point.x, r.minX + inset), r.maxX - inset),
                       y: min(max(point.y, r.minY + inset), r.maxY - inset))
    }
}
