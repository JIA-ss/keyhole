import Foundation

/// macOS virtual key codes (`kVK_*` from Carbon's `Events.h`), 0-127.
public enum VK {
    // Letters (ANSI positions)
    public static let a: UInt16 = 0, s: UInt16 = 1, d: UInt16 = 2, f: UInt16 = 3, h: UInt16 = 4
    public static let g: UInt16 = 5, z: UInt16 = 6, x: UInt16 = 7, c: UInt16 = 8, v: UInt16 = 9
    /// ISO section key (the extra key left of Z / next to 1 on ISO keyboards).
    public static let isoSection: UInt16 = 10
    public static let b: UInt16 = 11, q: UInt16 = 12, w: UInt16 = 13, e: UInt16 = 14, r: UInt16 = 15
    public static let y: UInt16 = 16, t: UInt16 = 17
    public static let digit1: UInt16 = 18, digit2: UInt16 = 19, digit3: UInt16 = 20, digit4: UInt16 = 21
    public static let digit6: UInt16 = 22, digit5: UInt16 = 23
    public static let equal: UInt16 = 24
    public static let digit9: UInt16 = 25, digit7: UInt16 = 26
    public static let minus: UInt16 = 27
    public static let digit8: UInt16 = 28, digit0: UInt16 = 29
    public static let rightBracket: UInt16 = 30
    public static let o: UInt16 = 31, u: UInt16 = 32
    public static let leftBracket: UInt16 = 33
    public static let i: UInt16 = 34, p: UInt16 = 35
    public static let `return`: UInt16 = 36
    public static let l: UInt16 = 37, j: UInt16 = 38
    public static let quote: UInt16 = 39
    public static let k: UInt16 = 40
    public static let semicolon: UInt16 = 41, backslash: UInt16 = 42, comma: UInt16 = 43, slash: UInt16 = 44
    public static let n: UInt16 = 45, m: UInt16 = 46
    public static let period: UInt16 = 47
    public static let tab: UInt16 = 48, space: UInt16 = 49, grave: UInt16 = 50
    /// Backspace ("delete" on Apple keyboards).
    public static let backspace: UInt16 = 51
    public static let escape: UInt16 = 53
    // Modifier keys (never sent as key events; modifiers travel in the flags only)
    public static let rightCommand: UInt16 = 54, command: UInt16 = 55, shift: UInt16 = 56
    public static let capsLock: UInt16 = 57, option: UInt16 = 58, control: UInt16 = 59
    public static let rightShift: UInt16 = 60, rightOption: UInt16 = 61, rightControl: UInt16 = 62
    public static let function: UInt16 = 63
    public static let f17: UInt16 = 64
    // Keypad
    public static let keypadDecimal: UInt16 = 65, keypadMultiply: UInt16 = 67, keypadPlus: UInt16 = 69
    public static let keypadClear: UInt16 = 71
    public static let volumeUp: UInt16 = 72, volumeDown: UInt16 = 73, mute: UInt16 = 74
    public static let keypadDivide: UInt16 = 75, keypadEnter: UInt16 = 76, keypadMinus: UInt16 = 78
    public static let f18: UInt16 = 79, f19: UInt16 = 80
    public static let keypadEquals: UInt16 = 81
    public static let keypad0: UInt16 = 82, keypad1: UInt16 = 83, keypad2: UInt16 = 84, keypad3: UInt16 = 85
    public static let keypad4: UInt16 = 86, keypad5: UInt16 = 87, keypad6: UInt16 = 88, keypad7: UInt16 = 89
    public static let f20: UInt16 = 90
    public static let keypad8: UInt16 = 91, keypad9: UInt16 = 92
    // JIS
    public static let jisYen: UInt16 = 93, jisUnderscore: UInt16 = 94, jisKeypadComma: UInt16 = 95
    public static let f5: UInt16 = 96, f6: UInt16 = 97, f7: UInt16 = 98, f3: UInt16 = 99, f8: UInt16 = 100
    public static let f9: UInt16 = 101
    public static let jisEisu: UInt16 = 102
    public static let f11: UInt16 = 103
    public static let jisKana: UInt16 = 104
    public static let f13: UInt16 = 105, f16: UInt16 = 106, f14: UInt16 = 107, f10: UInt16 = 109
    public static let contextMenu: UInt16 = 110
    public static let f12: UInt16 = 111, f15: UInt16 = 113
    /// Help on Apple keyboards, Insert on PC keyboards.
    public static let help: UInt16 = 114
    public static let home: UInt16 = 115, pageUp: UInt16 = 116
    /// Forward delete.
    public static let forwardDelete: UInt16 = 117
    public static let f4: UInt16 = 118
    public static let end: UInt16 = 119
    public static let f2: UInt16 = 120
    public static let pageDown: UInt16 = 121
    public static let f1: UInt16 = 122
    public static let left: UInt16 = 123, right: UInt16 = 124, down: UInt16 = 125, up: UInt16 = 126

    /// F1-F20.
    public static let functionKeys: Set<UInt16> = [
        f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12, f13, f14, f15, f16, f17, f18, f19, f20,
    ]

    public static let arrows: Set<UInt16> = [left, right, up, down]

    /// Key codes of modifier keys, 54-63.
    public static let modifierKeys: ClosedRange<UInt16> = 54...63

    public static let keypadKeys: Set<UInt16> = [
        keypadDecimal, keypadMultiply, keypadPlus, keypadClear, keypadDivide, keypadEnter, keypadMinus,
        keypadEquals, keypad0, keypad1, keypad2, keypad3, keypad4, keypad5, keypad6, keypad7, keypad8,
        keypad9, jisKeypadComma,
    ]

    /// Keys that real hardware reports with the SecondaryFn flag.
    public static let secondaryFnKeys: Set<UInt16> = functionKeys.union(arrows).union([
        home, end, pageUp, pageDown, forwardDelete, help,
    ])

    /// Every key code that names a physical key. Codes outside this set are "unknown".
    public static let known: Set<UInt16> = {
        var set = Set<UInt16>(0...126)
        // Unassigned codes.
        for gap: UInt16 in [52, 66, 68, 70, 77, 108, 112] { set.remove(gap) }
        return set
    }()

    /// Never allowed, whatever the modifiers (design 9.2, step 1): CapsLock, Fn/Globe, ISO section,
    /// keypad Clear, volume keys, JIS Eisu and Kana, ContextMenu, Help/Insert, F1-F20.
    public static let neverAllowed: Set<UInt16> = functionKeys.union([
        capsLock, function, isoSection, keypadClear, volumeUp, volumeDown, mute, jisEisu, jisKana,
        contextMenu, help,
    ])

    /// Names used in chord strings (`Cmd+Left`), canonical spelling.
    public static let chordNames: [(name: String, vk: UInt16)] = [
        ("Return", `return`), ("Tab", tab), ("Space", space), ("Backspace", backspace), ("Esc", escape),
        ("Delete", forwardDelete), ("Home", home), ("End", end), ("PageUp", pageUp), ("PageDown", pageDown),
        ("Left", left), ("Right", right), ("Up", up), ("Down", down), ("KeypadEnter", keypadEnter),
        ("F1", f1), ("F2", f2), ("F3", f3), ("F4", f4), ("F5", f5), ("F6", f6), ("F7", f7), ("F8", f8),
        ("F9", f9), ("F10", f10), ("F11", f11), ("F12", f12), ("F13", f13), ("F14", f14), ("F15", f15),
        ("F16", f16), ("F17", f17), ("F18", f18), ("F19", f19), ("F20", f20),
    ]
}

/// Event flag bits with the same raw values as `CGEventFlags`, so the Host converts with
/// `CGEventFlags(rawValue: flags.rawValue)`. Core does not import CoreGraphics event types.
public struct EventFlags: OptionSet, Sendable, Hashable {
    public let rawValue: UInt64
    public init(rawValue: UInt64) { self.rawValue = rawValue }

    public static let shift = EventFlags(rawValue: 0x0002_0000)
    public static let control = EventFlags(rawValue: 0x0004_0000)
    public static let option = EventFlags(rawValue: 0x0008_0000)
    public static let command = EventFlags(rawValue: 0x0010_0000)
    public static let numericPad = EventFlags(rawValue: 0x0020_0000)
    public static let secondaryFn = EventFlags(rawValue: 0x0080_0000)

    /// The four modifier bits a client can influence. CapsLock (0x10000) is never set.
    public init(mods: Mods) {
        var f: EventFlags = []
        if mods.contains(.shift) { f.insert(.shift) }
        if mods.contains(.control) { f.insert(.control) }
        if mods.contains(.option) { f.insert(.option) }
        if mods.contains(.command) { f.insert(.command) }
        self = f
    }

    /// The four client-controlled modifiers these flags carry.
    public var mods: Mods {
        var m: Mods = []
        if contains(.shift) { m.insert(.shift) }
        if contains(.control) { m.insert(.control) }
        if contains(.option) { m.insert(.option) }
        if contains(.command) { m.insert(.command) }
        return m
    }
}

/// Flags for a key event: the wire modifiers plus SecondaryFn/NumericPad derived from the key code
/// alone (arrows, navigation keys, F-keys, keypad). Fn and CapsLock are never taken from the wire.
public func cgFlags(mods: Mods, vk: UInt16) -> EventFlags {
    var flags = EventFlags(mods: mods)
    if VK.secondaryFnKeys.contains(vk) { flags.insert(.secondaryFn) }
    if VK.keypadKeys.contains(vk) || VK.arrows.contains(vk) { flags.insert(.numericPad) }
    return flags
}

/// The US (ANSI) layout: what each key position types. Used for the "US-position reading" of a key
/// code in `KeyPolicy` and as the fallback of the Host's `LayoutMap`.
public enum USLayout {
    private static let table: [(vk: UInt16, plain: Character, shifted: Character)] = [
        (VK.a, "a", "A"), (VK.s, "s", "S"), (VK.d, "d", "D"), (VK.f, "f", "F"), (VK.h, "h", "H"),
        (VK.g, "g", "G"), (VK.z, "z", "Z"), (VK.x, "x", "X"), (VK.c, "c", "C"), (VK.v, "v", "V"),
        (VK.b, "b", "B"), (VK.q, "q", "Q"), (VK.w, "w", "W"), (VK.e, "e", "E"), (VK.r, "r", "R"),
        (VK.y, "y", "Y"), (VK.t, "t", "T"),
        (VK.digit1, "1", "!"), (VK.digit2, "2", "@"), (VK.digit3, "3", "#"), (VK.digit4, "4", "$"),
        (VK.digit6, "6", "^"), (VK.digit5, "5", "%"), (VK.equal, "=", "+"), (VK.digit9, "9", "("),
        (VK.digit7, "7", "&"), (VK.minus, "-", "_"), (VK.digit8, "8", "*"), (VK.digit0, "0", ")"),
        (VK.rightBracket, "]", "}"), (VK.o, "o", "O"), (VK.u, "u", "U"), (VK.leftBracket, "[", "{"),
        (VK.i, "i", "I"), (VK.p, "p", "P"), (VK.l, "l", "L"), (VK.j, "j", "J"), (VK.quote, "'", "\""),
        (VK.k, "k", "K"), (VK.semicolon, ";", ":"), (VK.backslash, "\\", "|"), (VK.comma, ",", "<"),
        (VK.slash, "/", "?"), (VK.n, "n", "N"), (VK.m, "m", "M"), (VK.period, ".", ">"),
        (VK.space, " ", " "), (VK.grave, "`", "~"),
        (VK.keypadDecimal, ".", "."), (VK.keypadMultiply, "*", "*"), (VK.keypadPlus, "+", "+"),
        (VK.keypadDivide, "/", "/"), (VK.keypadMinus, "-", "-"), (VK.keypadEquals, "=", "="),
        (VK.keypad0, "0", "0"), (VK.keypad1, "1", "1"), (VK.keypad2, "2", "2"), (VK.keypad3, "3", "3"),
        (VK.keypad4, "4", "4"), (VK.keypad5, "5", "5"), (VK.keypad6, "6", "6"), (VK.keypad7, "7", "7"),
        (VK.keypad8, "8", "8"), (VK.keypad9, "9", "9"),
    ]

    private static let byVK: [UInt16: (plain: Character, shifted: Character)] = {
        var map: [UInt16: (plain: Character, shifted: Character)] = [:]
        for row in table { map[row.vk] = (row.plain, row.shifted) }
        return map
    }()

    private static let byCharacter: [Character: (vk: UInt16, shift: Bool)] = {
        var map: [Character: (vk: UInt16, shift: Bool)] = [:]
        // Main block first, so "1" maps to the digit row, not the keypad.
        for row in table where !VK.keypadKeys.contains(row.vk) {
            if map[row.plain] == nil { map[row.plain] = (row.vk, false) }
            if map[row.shifted] == nil { map[row.shifted] = (row.vk, true) }
        }
        return map
    }()

    /// The character the key at `vk` types on a US layout, or `nil` for non-character keys.
    public static func character(for vk: UInt16, shift: Bool = false) -> Character? {
        guard let row = byVK[vk] else { return nil }
        return shift ? row.shifted : row.plain
    }

    /// The key that types `character` on a US layout and whether it needs Shift.
    public static func keyCode(for character: Character) -> (vk: UInt16, shift: Bool)? {
        byCharacter[character]
    }
}
