import Foundation

/// Pressed-key state machine (design 9.1): an up without an accepted down is dropped, and everything
/// held can be released at once.
public struct KeyState: Sendable, Equatable {
    public struct Pressed: Sendable, Equatable {
        public let vk: UInt16
        /// Event flags the down was posted with; the synthetic up uses the same.
        public let flags: EventFlags
        public let route: KeyRouteKind
    }

    public enum Down: Sendable, Equatable {
        /// First down of this key.
        case pressed
        /// The key is already down: deliver as an auto-repeat.
        case repeated
        /// Too many keys are held; the event is dropped.
        case refused
    }

    /// More simultaneously held keys than any keyboard reports reliably.
    public static let maxHeld = 16

    public private(set) var held: [Pressed] = []

    public init() {}

    public var isEmpty: Bool { held.isEmpty }

    public func isDown(_ vk: UInt16) -> Bool {
        held.contains { $0.vk == vk }
    }

    /// An accepted key down.
    public mutating func down(vk: UInt16, flags: EventFlags, route: KeyRouteKind) -> Down {
        if isDown(vk) { return .repeated }
        guard held.count < KeyState.maxHeld else { return .refused }
        held.append(Pressed(vk: vk, flags: flags, route: route))
        return .pressed
    }

    /// A key up. Returns the matching down, or `nil` when there was none (the up is dropped).
    public mutating func up(vk: UInt16) -> Pressed? {
        guard let i = held.firstIndex(where: { $0.vk == vk }) else { return nil }
        return held.remove(at: i)
    }

    /// Forgets every held key and returns them in press order, so the caller can post the ups.
    public mutating func releaseAll() -> [Pressed] {
        let all = held
        held.removeAll()
        return all
    }
}
