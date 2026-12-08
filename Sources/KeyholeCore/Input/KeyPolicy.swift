import Foundation

/// What a key event means: a character or a named key, plus modifiers (design 9.2).
///
/// Policy is evaluated on character semantics, because macOS matches key equivalents by character
/// under the Mac's layout.
public struct KeyIntent: Sendable, Hashable {
    public enum Key: Sendable, Hashable {
        /// A printable character, lower case.
        case char(Character)
        /// A non-character key, by virtual key code.
        case named(UInt16)

        /// Folds equivalent spellings: lower-cases characters and treats the space bar as `" "`.
        public var normalized: Key {
            switch self {
            case .char(let c):
                let lower = String(c).lowercased()
                return .char(lower.count == 1 ? Character(lower) : c)
            case .named(let vk):
                return vk == VK.space ? .char(" ") : .named(vk)
            }
        }
    }

    public var key: Key
    public var mods: Mods

    public init(key: Key, mods: Mods) {
        self.key = key.normalized
        self.mods = mods
    }
}

/// How an allowed key event is delivered.
public enum KeyRouteKind: String, Sendable, Equatable {
    /// Ordinary typing and navigation.
    case typed
    /// A chord containing Command.
    case menuShortcut
}

public enum KeyDecision: Sendable, Equatable {
    case allow(KeyRouteKind)
    /// `policy_key`, `policy_chord` or `blocked_window`.
    case deny(NoteReason)

    public var isAllowed: Bool {
        if case .allow = self { return true }
        return false
    }
}

/// A modifier combination plus a key, as written in `--allow-chord` and sent in `hello.chords`.
///
/// Canonical spelling: modifiers in the order `Ctrl+Cmd+Opt+Shift`, then the key; letters upper case
/// (`Cmd+Shift+Z`, `Opt+Left`, `Cmd+=`).
public struct Chord: Sendable, Hashable, CustomStringConvertible {
    public let mods: Mods
    public let key: KeyIntent.Key

    public init(_ mods: Mods, _ key: KeyIntent.Key) {
        self.mods = mods
        self.key = key.normalized
    }

    public init(_ mods: Mods, char: Character) {
        self.init(mods, .char(char))
    }

    public init(_ mods: Mods, vk: UInt16) {
        self.init(mods, .named(vk))
    }

    public enum ParseError: Error, Sendable, Equatable {
        case empty
        case unknownModifier
        case unknownKey
        case noKey
        case duplicateModifier
    }

    /// Parses `Cmd+Shift+Z`, `ctrl+return`, `Opt+Left`, `Cmd+=`. Case-insensitive; `+` as a key is
    /// written `Plus`.
    public init(parsing text: String) throws(ParseError) {
        let parts = text.split(separator: "+", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard !text.isEmpty, let keyText = parts.last, !parts.isEmpty else { throw .empty }
        guard !keyText.isEmpty else { throw .noKey }
        var mods: Mods = []
        for m in parts.dropLast() {
            let mod: Mods
            switch m.lowercased() {
            case "cmd", "command", "meta", "super", "win": mod = .command
            case "ctrl", "control": mod = .control
            case "opt", "option", "alt": mod = .option
            case "shift": mod = .shift
            default: throw .unknownModifier
            }
            guard !mods.contains(mod) else { throw .duplicateModifier }
            mods.insert(mod)
        }
        let lower = keyText.lowercased()
        let aliases: [String: String] = [
            "enter": "return", "escape": "esc", "del": "delete", "forwarddelete": "delete",
            "arrowleft": "left", "arrowright": "right", "arrowup": "up", "arrowdown": "down",
            "pgup": "pageup", "pgdn": "pagedown", "bksp": "backspace",
        ]
        let name = aliases[lower] ?? lower
        if name == "plus" {
            self.init(mods, .char("+"))
        } else if let named = VK.chordNames.first(where: { $0.name.lowercased() == name }) {
            self.init(mods, .named(named.vk))
        } else if keyText.unicodeScalars.count == 1, let u = keyText.unicodeScalars.first, KeyCharacterRules.isAcceptable(u) {
            self.init(mods, .char(Character(u)))
        } else {
            throw .unknownKey
        }
    }

    public var description: String {
        var parts: [String] = []
        if mods.contains(.control) { parts.append("Ctrl") }
        if mods.contains(.command) { parts.append("Cmd") }
        if mods.contains(.option) { parts.append("Opt") }
        if mods.contains(.shift) { parts.append("Shift") }
        switch key {
        case .char(" "): parts.append("Space")
        case .char("+"): parts.append("Plus")
        case .char(let c): parts.append(String(c).uppercased())
        case .named(let vk):
            parts.append(VK.chordNames.first(where: { $0.vk == vk })?.name ?? "VK\(vk)")
        }
        return parts.joined(separator: "+")
    }
}

/// Owner switches that change the chord policy.
public struct KeyPolicyOptions: Sendable, Equatable {
    /// `--allow-paste`: Cmd+V.
    public var allowPaste = false
    /// `--allow-copy`: Cmd+C, Cmd+X.
    public var allowCopy = false
    /// `--allow-right-click`: Ctrl+Return.
    public var allowRightClick = false
    /// `--allow-chord` entries. Hard-denied chords are ignored even when listed.
    public var extraChords: [Chord] = []

    public init(allowPaste: Bool = false, allowCopy: Bool = false, allowRightClick: Bool = false,
                extraChords: [Chord] = []) {
        self.allowPaste = allowPaste
        self.allowCopy = allowCopy
        self.allowRightClick = allowRightClick
        self.extraChords = extraChords
    }
}

/// Default-deny chord policy with a non-overridable hard-deny list (design 9.2).
public struct KeyPolicy: Sendable {
    public let options: KeyPolicyOptions
    private let allowed: Set<Chord>

    /// The default allowlist: Cmd+A, Cmd+Z, Cmd+Shift+Z, Cmd+F, Cmd+G, Cmd+Return, Opt+Return,
    /// Cmd+arrows, Cmd+Shift+arrows, Opt+arrows, Opt+Shift+arrows, Opt+Backspace, Cmd+Backspace,
    /// Opt+Delete, Cmd+=, Cmd+-, Cmd+0.
    public static let defaultAllowlist: [Chord] = {
        var list: [Chord] = [
            Chord(.command, char: "a"), Chord(.command, char: "z"), Chord([.command, .shift], char: "z"),
            Chord(.command, char: "f"), Chord(.command, char: "g"),
            Chord(.command, vk: VK.return), Chord(.option, vk: VK.return),
        ]
        for arrow in [VK.left, VK.right, VK.up, VK.down] {
            list.append(Chord(.command, vk: arrow))
            list.append(Chord([.command, .shift], vk: arrow))
            list.append(Chord(.option, vk: arrow))
            list.append(Chord([.option, .shift], vk: arrow))
        }
        list.append(contentsOf: [
            Chord(.option, vk: VK.backspace), Chord(.command, vk: VK.backspace),
            Chord(.option, vk: VK.forwardDelete),
            Chord(.command, char: "="), Chord(.command, char: "-"), Chord(.command, char: "0"),
        ])
        return list
    }()

    public init(options: KeyPolicyOptions = KeyPolicyOptions()) {
        self.options = options
        var set = Set(KeyPolicy.defaultAllowlist)
        // `--allow-chord` cannot switch on a hard-denied chord, and it cannot open a gated chord
        // either: those have their own, explicitly named options.
        for chord in options.extraChords where KeyPolicy.isAcceptableExtra(chord) {
            set.insert(chord)
        }
        if options.allowPaste { set.insert(Chord(.command, char: "v")) }
        if options.allowCopy {
            set.insert(Chord(.command, char: "c"))
            set.insert(Chord(.command, char: "x"))
        }
        if options.allowRightClick { set.insert(Chord(.control, vk: VK.return)) }
        allowed = set
    }

    /// Allowed chords in canonical spelling, sorted, for `hello.chords`.
    /// The chords that only their own option can enable (design 9.2 step 5).
    public static let gatedChords: Set<Chord> = [
        Chord(.command, char: "v"), Chord(.command, char: "c"), Chord(.command, char: "x"),
        Chord(.control, vk: VK.return),
    ]

    /// Whether `--allow-chord` may add this chord.
    public static func isAcceptableExtra(_ chord: Chord) -> Bool {
        guard chord.mods.hasChordModifier, !isHardDenied(chord.mods, chord.key), !gatedChords.contains(chord) else { return false }
        if case .named(let vk) = chord.key {
            return VK.known.contains(vk) && !VK.modifierKeys.contains(vk) && !VK.neverAllowed.contains(vk)
        }
        return true
    }

    public var allowedChordStrings: [String] {
        allowed.map(\.description).sorted()
    }

    /// `true` when `chord` can never be allowed, whatever the owner configures.
    public static func isHardDenied(_ chord: Chord) -> Bool {
        isHardDenied(chord.mods, chord.key)
    }

    /// The non-overridable list (design 9.2, step 3):
    /// Space with Command or Control (input source, Spotlight, emoji picker; a superset of the five
    /// listed combinations); Cmd+Tab and Cmd+` with or without Shift; Cmd+Opt+Esc; Ctrl+Cmd+Q,
    /// Cmd+Shift+Q, Cmd+Opt+Shift+Q; Cmd+Shift+3/4/5/6 and their Ctrl variants; Ctrl+arrows;
    /// Ctrl+digits; Cmd+Opt+D; Ctrl+Cmd+F; every chord containing an F-key.
    static func isHardDenied(_ mods: Mods, _ rawKey: KeyIntent.Key) -> Bool {
        let key = rawKey.normalized
        let cmd = mods.contains(.command), ctrl = mods.contains(.control)
        let opt = mods.contains(.option), shift = mods.contains(.shift)

        switch key {
        case .named(let vk):
            if VK.functionKeys.contains(vk) { return true }
            if VK.arrows.contains(vk), ctrl { return true }
            if vk == VK.tab, cmd, !ctrl, !opt { return true }
            if vk == VK.escape, cmd, opt { return true }
            return false
        case .char(let c):
            if c == " " { return cmd || ctrl }
            if c == "`" || c == "~" { return cmd && !ctrl && !opt }
            if c == "q" {
                if ctrl && cmd { return true }
                if cmd && shift { return true }
            }
            if "3456".contains(c), cmd, shift, !opt { return true }
            if c.isASCII, c.isNumber, ctrl { return true }
            if c == "d", cmd, opt, !ctrl, !shift { return true }
            if c == "f", cmd, ctrl, !opt, !shift { return true }
            return false
        }
    }

    /// Decides one key event.
    ///
    /// - Parameters:
    ///   - intent: character or named key plus the **wire** modifiers (what the user held). Shift that
    ///     the Mac layout needs to produce the character is added to the event flags by the caller
    ///     after this decision, not to the intent.
    ///   - vk: the key code that will be posted (resolved from the character under the Mac layout, or
    ///     the wire `vk` for named keys).
    ///   - focus: class of the focused window (the worst of the window, its sheets and the window of
    ///     the focused element). `filePanel`, `overlay`, `unknown` and `foreign` let only Escape pass.
    ///   - eventMods: the modifiers of the event that will be posted, when they differ from the wire
    ///     modifiers (Shift added because the Mac layout needs it for the character). The hard-deny
    ///     list is about the chord that reaches the Mac, so it is checked with these as well.
    public func decide(intent: KeyIntent, vk: UInt16, focus: WindowClass, eventMods: Mods? = nil) -> KeyDecision {
        // 1. Unknown key codes, modifier keys and never-allowed keys.
        guard vk <= UInt16(WireLimits.maxVirtualKey), VK.known.contains(vk),
              !VK.modifierKeys.contains(vk), !VK.neverAllowed.contains(vk) else {
            return .deny(.policyKey)
        }
        if case .named(let named) = intent.key {
            guard VK.known.contains(named), !VK.modifierKeys.contains(named), !VK.neverAllowed.contains(named) else {
                return .deny(.policyKey)
            }
        }

        let mods = intent.mods
        // Context rule: a blocked focus lets only a plain Escape through.
        if !focus.allowsKeys {
            let isEscape = intent.key == .named(VK.escape) && vk == VK.escape
            return isEscape && !mods.hasChordModifier ? .allow(.typed) : .deny(.blockedWindow)
        }

        // 2. No Command, Control or Option: plain typing.
        if !mods.hasChordModifier { return .allow(.typed) }

        // 3. Hard-deny on the intent and on the US-position reading of the key code.
        if KeyPolicy.isHardDenied(mods, intent.key) { return .deny(.policyChord) }
        if let usChar = USLayout.character(for: vk) {
            if KeyPolicy.isHardDenied(mods, .char(usChar)) { return .deny(.policyChord) }
        } else if KeyPolicy.isHardDenied(mods, .named(vk)) {
            return .deny(.policyChord)
        }
        // The same two readings with the modifiers the posted event carries: `Cmd+#` allowed by the
        // owner is Command+Shift+3 on a US layout, the screenshot chord.
        if let eventMods, eventMods != mods {
            if KeyPolicy.isHardDenied(eventMods, intent.key) { return .deny(.policyChord) }
            if let usChar = USLayout.character(for: vk) {
                if KeyPolicy.isHardDenied(eventMods, .char(usChar)) { return .deny(.policyChord) }
            } else if KeyPolicy.isHardDenied(eventMods, .named(vk)) {
                return .deny(.policyChord)
            }
        }

        // 4 and 5. Allowlist, including the gated chords the owner switched on.
        // For a character without case (digits, punctuation) Shift is only the means of typing it on
        // some layouts, so `Cmd+0` also matches when the sender had to hold Shift to produce "0".
        var matches = allowed.contains(Chord(mods, intent.key))
        if !matches, mods.contains(.shift), case .char(let c) = intent.key, !c.isCased {
            matches = allowed.contains(Chord(mods.subtracting(.shift), intent.key))
        }
        if matches {
            return .allow(mods.contains(.command) ? .menuShortcut : .typed)
        }

        // 6. Everything else.
        return .deny(.policyChord)
    }
}
