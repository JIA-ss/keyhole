import Foundation

/// The two buttons that exist in the protocol.
public enum PointerButton: Int, Sendable, Equatable, Hashable {
    case left = 0
    case right = 2
}

/// Owner switches for pointer events.
public struct PointerOptions: Sendable, Equatable {
    /// `--allow-right-click`: `btn: 2`, and Control on pointer events (Control+left is a context
    /// click in AppKit).
    public var allowRightClick = false
    /// `--allow-pointer-mods`: Command and Option on pointer and wheel events.
    public var allowPointerMods = false

    public init(allowRightClick: Bool = false, allowPointerMods: Bool = false) {
        self.allowRightClick = allowRightClick
        self.allowPointerMods = allowPointerMods
    }
}

/// Server-side rebuild of pointer and wheel modifier flags (design 9.1).
///
/// The wire `mods` on `m`/`b`/`w` are advisory. The flags placed on the event are:
///
/// | Event | Kept by default | Opt-in |
/// |---|---|---|
/// | pointer (`m`, `b`) | Shift | Control with `allowRightClick`; Command and Option with `allowPointerMods` |
/// | wheel (`w`) | Shift | Command and Option with `allowPointerMods`; Control never (system screen zoom) |
public enum PointerPolicy {
    public static func pointerFlags(wire: Mods, options: PointerOptions) -> Mods {
        var keep: Mods = [.shift]
        if options.allowRightClick { keep.insert(.control) }
        if options.allowPointerMods { keep.formUnion([.command, .option]) }
        return wire.intersection(keep)
    }

    public static func wheelFlags(wire: Mods, options: PointerOptions) -> Mods {
        var keep: Mods = [.shift]
        if options.allowPointerMods { keep.formUnion([.command, .option]) }
        return wire.intersection(keep)
    }

    /// Button policy: `btn: 2` is refused unless right click is allowed. Middle and side buttons do
    /// not exist in the protocol. Returns the reason for a refusal.
    public static func button(_ wireButton: Int, options: PointerOptions) -> Result<PointerButton, PointerRefusal> {
        guard let button = PointerButton(rawValue: wireButton) else { return .failure(.unknownButton) }
        if button == .right, !options.allowRightClick { return .failure(.rightClickOff) }
        return .success(button)
    }

    /// Click count clamped to 1-3.
    public static func clickCount(_ n: Int) -> Int {
        min(max(n, WireLimits.clickCountRange.lowerBound), WireLimits.clickCountRange.upperBound)
    }
}

public enum PointerRefusal: Error, Sendable, Equatable {
    case rightClickOff
    case unknownButton

    public var note: NoteReason {
        switch self {
        case .rightClickOff: return .rightClickOff
        case .unknownButton: return .policyKey
        }
    }
}
