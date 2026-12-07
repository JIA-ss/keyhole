import XCTest
@testable import KeyholeCore

final class KeyCodesTests: XCTestCase {
    func testWellKnownCodes() {
        // Values of the Carbon kVK_ constants.
        XCTAssertEqual(VK.a, 0x00); XCTAssertEqual(VK.return, 0x24); XCTAssertEqual(VK.tab, 0x30)
        XCTAssertEqual(VK.space, 0x31); XCTAssertEqual(VK.backspace, 0x33); XCTAssertEqual(VK.escape, 0x35)
        XCTAssertEqual(VK.command, 0x37); XCTAssertEqual(VK.capsLock, 0x39); XCTAssertEqual(VK.function, 0x3F)
        XCTAssertEqual(VK.forwardDelete, 0x75); XCTAssertEqual(VK.home, 0x73); XCTAssertEqual(VK.end, 0x77)
        XCTAssertEqual(VK.pageUp, 0x74); XCTAssertEqual(VK.pageDown, 0x79)
        XCTAssertEqual(VK.left, 0x7B); XCTAssertEqual(VK.right, 0x7C); XCTAssertEqual(VK.down, 0x7D); XCTAssertEqual(VK.up, 0x7E)
        XCTAssertEqual(VK.f1, 0x7A); XCTAssertEqual(VK.f12, 0x6F); XCTAssertEqual(VK.f20, 0x5A)
        XCTAssertEqual(VK.keypadEnter, 0x4C); XCTAssertEqual(VK.keypadClear, 0x47); XCTAssertEqual(VK.help, 0x72)
        XCTAssertEqual(VK.isoSection, 0x0A); XCTAssertEqual(VK.jisEisu, 0x66); XCTAssertEqual(VK.jisKana, 0x68)
        XCTAssertEqual(VK.contextMenu, 0x6E); XCTAssertEqual(VK.mute, 0x4A)
    }

    func testSets() {
        XCTAssertEqual(VK.functionKeys.count, 20)
        XCTAssertEqual(VK.modifierKeys, 54...63)
        XCTAssertEqual(VK.arrows, [123, 124, 125, 126])
        for gap: UInt16 in [52, 66, 68, 70, 77, 108, 112, 127, 128, 255] { XCTAssertFalse(VK.known.contains(gap)) }
        XCTAssertTrue(VK.known.isSuperset(of: VK.neverAllowed))
        XCTAssertTrue(VK.known.isSuperset(of: VK.keypadKeys))
        for vk: UInt16 in [57, 63, 10, 71, 72, 73, 74, 102, 104, 110, 114] { XCTAssertTrue(VK.neverAllowed.contains(vk), "\(vk)") }
        XCTAssertTrue(VK.neverAllowed.isSuperset(of: VK.functionKeys))
        XCTAssertEqual(Set(VK.chordNames.map(\.name)).count, VK.chordNames.count)
        XCTAssertEqual(Set(VK.chordNames.map(\.vk)).count, VK.chordNames.count)
    }

    func testEventFlagValuesMatchCGEventFlags() {
        XCTAssertEqual(EventFlags.shift.rawValue, 0x20000)
        XCTAssertEqual(EventFlags.control.rawValue, 0x40000)
        XCTAssertEqual(EventFlags.option.rawValue, 0x80000)
        XCTAssertEqual(EventFlags.command.rawValue, 0x100000)
        XCTAssertEqual(EventFlags.numericPad.rawValue, 0x200000)
        XCTAssertEqual(EventFlags.secondaryFn.rawValue, 0x800000)
    }

    func testCGFlagsFromModsOnly() {
        XCTAssertEqual(cgFlags(mods: [], vk: VK.a), [])
        XCTAssertEqual(cgFlags(mods: [.shift, .command], vk: VK.a), [.shift, .command])
        XCTAssertEqual(cgFlags(mods: [.shift, .control, .option, .command], vk: VK.a), [.shift, .control, .option, .command])
    }

    func testSecondaryFnAndNumericPadComeFromTheKeyCodeAlone() {
        for arrow in VK.arrows {
            XCTAssertEqual(cgFlags(mods: [], vk: arrow), [.secondaryFn, .numericPad])
        }
        XCTAssertEqual(cgFlags(mods: .shift, vk: VK.left), [.shift, .secondaryFn, .numericPad])
        for vk in [VK.home, VK.end, VK.pageUp, VK.pageDown, VK.forwardDelete] {
            XCTAssertEqual(cgFlags(mods: [], vk: vk), [.secondaryFn], "\(vk)")
        }
        for vk in [VK.keypad0, VK.keypad9, VK.keypadEnter, VK.keypadPlus, VK.keypadDecimal] {
            XCTAssertEqual(cgFlags(mods: [], vk: vk), [.numericPad], "\(vk)")
        }
        for vk in [VK.return, VK.tab, VK.space, VK.backspace, VK.escape, VK.digit1] {
            XCTAssertEqual(cgFlags(mods: [], vk: vk), [], "\(vk)")
        }
    }

    func testWireModsCannotCarryFnCapsLockOrNumericPadBits() {
        // Only bits 1, 2, 4, 8 exist; every other wire bit is dropped before flags are built.
        for raw in 0...255 {
            let mods = Mods(wire: raw)
            XCTAssertEqual(mods.rawValue, UInt8(raw & 0x0F))
            let flags = cgFlags(mods: mods, vk: VK.a)
            XCTAssertTrue(flags.isSubset(of: [.shift, .control, .option, .command]), "\(raw)")
            XCTAssertEqual(flags.rawValue & 0x10000, 0, "alpha shift (CapsLock) bit")
            XCTAssertEqual(flags.rawValue & 0x800000, 0, "secondary Fn bit")
        }
    }

    func testUSLayout() {
        XCTAssertEqual(USLayout.character(for: VK.a), "a")
        XCTAssertEqual(USLayout.character(for: VK.a, shift: true), "A")
        XCTAssertEqual(USLayout.character(for: VK.digit3), "3")
        XCTAssertEqual(USLayout.character(for: VK.digit3, shift: true), "#")
        XCTAssertEqual(USLayout.character(for: VK.grave), "`")
        XCTAssertEqual(USLayout.character(for: VK.grave, shift: true), "~")
        XCTAssertEqual(USLayout.character(for: VK.space), " ")
        XCTAssertEqual(USLayout.character(for: VK.keypad7), "7")
        XCTAssertNil(USLayout.character(for: VK.return))
        XCTAssertNil(USLayout.character(for: VK.left))
        XCTAssertNil(USLayout.character(for: VK.f1))
        XCTAssertNil(USLayout.character(for: 200))
    }

    func testUSLayoutReverse() {
        XCTAssertEqual(USLayout.keyCode(for: "a")?.vk, VK.a)
        XCTAssertEqual(USLayout.keyCode(for: "a")?.shift, false)
        XCTAssertEqual(USLayout.keyCode(for: "A")?.vk, VK.a)
        XCTAssertEqual(USLayout.keyCode(for: "A")?.shift, true)
        XCTAssertEqual(USLayout.keyCode(for: "?")?.vk, VK.slash)
        XCTAssertEqual(USLayout.keyCode(for: "?")?.shift, true)
        XCTAssertEqual(USLayout.keyCode(for: "1")?.vk, VK.digit1, "the digit row, not the keypad")
        XCTAssertEqual(USLayout.keyCode(for: "+")?.vk, VK.equal)
        XCTAssertEqual(USLayout.keyCode(for: " ")?.vk, VK.space)
        XCTAssertNil(USLayout.keyCode(for: "\u{E9}"))
        XCTAssertNil(USLayout.keyCode(for: "\u{4E2D}"))
    }

    func testUSLayoutRoundTripsEveryPrintableASCIICharacter() {
        for scalar in (0x20...0x7E).compactMap(Unicode.Scalar.init) {
            let c = Character(scalar)
            guard let (vk, shift) = USLayout.keyCode(for: c) else { XCTFail("no key for \(c)"); continue }
            XCTAssertEqual(USLayout.character(for: vk, shift: shift), c)
        }
    }
}

final class ChordTests: XCTestCase {
    private func parse(_ text: String) -> Chord? { try? Chord(parsing: text) }
    private func parseError(_ text: String) -> Chord.ParseError? {
        do throws(Chord.ParseError) { _ = try Chord(parsing: text); return nil } catch { return error }
    }

    func testParsing() {
        XCTAssertEqual(parse("Cmd+K"), Chord(.command, char: "k"))
        XCTAssertEqual(parse("cmd+k"), Chord(.command, char: "k"))
        XCTAssertEqual(parse("Command+Shift+P"), Chord([.command, .shift], char: "p"))
        XCTAssertEqual(parse("Ctrl+Opt+Left"), Chord([.control, .option], vk: VK.left))
        XCTAssertEqual(parse("alt+enter"), Chord(.option, vk: VK.return))
        XCTAssertEqual(parse("Opt + Shift + ArrowDown"), Chord([.option, .shift], vk: VK.down))
        XCTAssertEqual(parse("Cmd+Plus"), Chord(.command, char: "+"))
        XCTAssertEqual(parse("Cmd+="), Chord(.command, char: "="))
        XCTAssertEqual(parse("Cmd+Space"), Chord(.command, char: " "))
        XCTAssertEqual(parse("Cmd+Esc"), Chord(.command, vk: VK.escape))
        XCTAssertEqual(parse("Cmd+Delete"), Chord(.command, vk: VK.forwardDelete))
        XCTAssertEqual(parse("Cmd+Backspace"), Chord(.command, vk: VK.backspace))
        XCTAssertEqual(parse("Cmd+F5"), Chord(.command, vk: VK.f5))
        XCTAssertEqual(parse("K"), Chord([], char: "k"))
        XCTAssertEqual(parse("Cmd+\u{E9}"), Chord(.command, char: "\u{E9}"))
    }

    func testParseErrors() {
        XCTAssertEqual(parseError(""), .empty)
        XCTAssertEqual(parseError("Cmd+"), .noKey)
        XCTAssertEqual(parseError("Hyper+K"), .unknownModifier)
        XCTAssertEqual(parseError("Cmd+Cmd+K"), .duplicateModifier)
        XCTAssertEqual(parseError("Cmd+Command+K"), .duplicateModifier)
        XCTAssertEqual(parseError("Cmd+Banana"), .unknownKey)
        XCTAssertEqual(parseError("Cmd+KK"), .unknownKey)
        XCTAssertEqual(parseError("K+Cmd"), .unknownModifier)
    }

    func testCanonicalDescription() {
        XCTAssertEqual(Chord([.shift, .option, .command, .control], char: "k").description, "Ctrl+Cmd+Opt+Shift+K")
        XCTAssertEqual(Chord(.command, vk: VK.left).description, "Cmd+Left")
        XCTAssertEqual(Chord(.command, char: " ").description, "Cmd+Space")
        XCTAssertEqual(Chord(.command, vk: VK.space).description, "Cmd+Space")
        XCTAssertEqual(Chord(.command, char: "+").description, "Cmd+Plus")
        XCTAssertEqual(Chord(.command, char: "=").description, "Cmd+=")
        XCTAssertEqual(Chord(.option, vk: VK.forwardDelete).description, "Opt+Delete")
    }

    func testDescriptionParsesBack() {
        for chord in KeyPolicy.defaultAllowlist + [Chord(.command, char: "+"), Chord([.control, .shift], vk: VK.keypadEnter), Chord(.command, char: " ")] {
            XCTAssertEqual(parse(chord.description), chord, chord.description)
        }
    }

    func testCharactersAreCaseInsensitive() {
        XCTAssertEqual(Chord(.command, char: "A"), Chord(.command, char: "a"))
        XCTAssertEqual(KeyIntent(key: .char("Z"), mods: .command), KeyIntent(key: .char("z"), mods: .command))
        XCTAssertEqual(KeyIntent(key: .named(VK.space), mods: []).key, .char(" "))
    }
}

final class KeyPolicyTests: XCTestCase {
    private let policy = KeyPolicy()

    private func decide(_ policy: KeyPolicy, _ mods: Mods, char: Character, focus: WindowClass = .standard) -> KeyDecision {
        let vk = USLayout.keyCode(for: char)?.vk ?? VK.a
        return policy.decide(intent: KeyIntent(key: .char(char), mods: mods), vk: vk, focus: focus)
    }

    private func decide(_ policy: KeyPolicy, _ mods: Mods, vk: UInt16, focus: WindowClass = .standard) -> KeyDecision {
        let key: KeyIntent.Key = USLayout.character(for: vk).map { .char($0) } ?? .named(vk)
        return policy.decide(intent: KeyIntent(key: key, mods: mods), vk: vk, focus: focus)
    }

    private func allModCombos() -> [Mods] { (0...15).map { Mods(rawValue: UInt8($0)) } }

    // MARK: Step 1

    func testNeverAllowedKeysAreDeniedWithEveryModifierCombination() {
        for vk in VK.neverAllowed.union(Set(VK.modifierKeys)) {
            for mods in allModCombos() {
                XCTAssertEqual(decide(policy, mods, vk: vk), .deny(.policyKey), "vk \(vk) mods \(mods.rawValue)")
            }
        }
    }

    func testUnknownKeyCodesAreDenied() {
        for vk: UInt16 in [52, 66, 68, 70, 77, 108, 112, 127, 128, 200, 1000, 65535] {
            XCTAssertEqual(policy.decide(intent: KeyIntent(key: .named(vk), mods: []), vk: vk, focus: .standard), .deny(.policyKey), "\(vk)")
            XCTAssertEqual(policy.decide(intent: KeyIntent(key: .char("a"), mods: []), vk: vk, focus: .standard), .deny(.policyKey), "\(vk)")
        }
    }

    func testIntentNamingANeverAllowedKeyIsDeniedEvenWithAnInnocentKeyCode() {
        XCTAssertEqual(policy.decide(intent: KeyIntent(key: .named(VK.f5), mods: []), vk: VK.a, focus: .standard), .deny(.policyKey))
        XCTAssertEqual(policy.decide(intent: KeyIntent(key: .named(VK.capsLock), mods: []), vk: VK.a, focus: .standard), .deny(.policyKey))
    }

    // MARK: Step 2

    func testPlainAndShiftedKeysAreTyped() {
        for vk in VK.known.subtracting(VK.neverAllowed).subtracting(Set(VK.modifierKeys)) {
            XCTAssertEqual(decide(policy, [], vk: vk), .allow(.typed), "\(vk)")
            XCTAssertEqual(decide(policy, .shift, vk: vk), .allow(.typed), "\(vk)")
        }
        XCTAssertEqual(decide(policy, [], char: "\u{E9}"), .allow(.typed))
        XCTAssertEqual(decide(policy, .shift, char: "\u{4E2D}"), .allow(.typed))
    }

    // MARK: Step 3

    func testHardDenyTable() {
        let cmd = Mods.command, ctrl = Mods.control, opt = Mods.option, shift = Mods.shift
        let chars: [(Mods, Character)] = [
            (cmd, " "), ([cmd, opt], " "), (ctrl, " "), ([ctrl, opt], " "), ([ctrl, cmd], " "),
            (cmd, "`"), ([cmd, shift], "`"),
            ([ctrl, cmd], "q"), ([cmd, shift], "q"), ([cmd, opt, shift], "q"),
            ([cmd, shift], "3"), ([cmd, shift], "4"), ([cmd, shift], "5"), ([cmd, shift], "6"),
            ([cmd, shift, ctrl], "3"), ([cmd, shift, ctrl], "4"), ([cmd, shift, ctrl], "5"), ([cmd, shift, ctrl], "6"),
            ([cmd, opt], "d"), ([ctrl, cmd], "f"),
        ]
        for (mods, c) in chars {
            XCTAssertTrue(KeyPolicy.isHardDenied(Chord(mods, char: c)), "\(Chord(mods, char: c))")
            XCTAssertEqual(decide(policy, mods, char: c), .deny(.policyChord), "\(Chord(mods, char: c))")
        }
        for digit in "0123456789" {
            XCTAssertEqual(decide(policy, ctrl, char: digit), .deny(.policyChord), "Ctrl+\(digit)")
            XCTAssertEqual(decide(policy, [ctrl, shift], char: digit), .deny(.policyChord))
            XCTAssertTrue(KeyPolicy.isHardDenied(Chord([ctrl, opt], char: digit)))
        }
        let named: [(Mods, UInt16)] = [
            (cmd, VK.tab), ([cmd, shift], VK.tab), ([cmd, opt], VK.escape),
            (ctrl, VK.left), (ctrl, VK.right), (ctrl, VK.up), (ctrl, VK.down), ([ctrl, shift], VK.left), ([ctrl, cmd], VK.up),
        ]
        for (mods, vk) in named {
            XCTAssertTrue(KeyPolicy.isHardDenied(Chord(mods, vk: vk)), "\(Chord(mods, vk: vk))")
            XCTAssertEqual(decide(policy, mods, vk: vk), .deny(.policyChord), "\(Chord(mods, vk: vk))")
        }
    }

    func testEveryChordContainingAnFKeyIsDenied() {
        for vk in VK.functionKeys {
            for mods in allModCombos() {
                XCTAssertTrue(KeyPolicy.isHardDenied(Chord(mods, vk: vk)), "F-key \(vk) mods \(mods.rawValue)")
                XCTAssertFalse(decide(policy, mods, vk: vk).isAllowed)
            }
        }
    }

    func testHardDenyCannotBeOverriddenByExtraChords() {
        let attempts = [Chord(.command, char: " "), Chord(.command, vk: VK.tab), Chord([.command, .option], vk: VK.escape),
                        Chord([.command, .shift], char: "4"), Chord(.control, vk: VK.left), Chord([.control, .command], char: "q"),
                        Chord(.command, vk: VK.f5), Chord(.control, char: "1")]
        let lax = KeyPolicy(options: KeyPolicyOptions(allowPaste: true, allowCopy: true, allowRightClick: true, extraChords: attempts))
        for chord in attempts {
            let vk: UInt16
            switch chord.key {
            case .char(let c): vk = USLayout.keyCode(for: c)!.vk
            case .named(let v): vk = v
            }
            XCTAssertFalse(lax.decide(intent: KeyIntent(key: chord.key, mods: chord.mods), vk: vk, focus: .standard).isAllowed, "\(chord)")
            XCTAssertFalse(lax.allowedChordStrings.contains(chord.description), "\(chord)")
            XCTAssertFalse(KeyPolicy.isAcceptableExtra(chord))
        }
    }

    func testHardDenyAlsoMatchesTheUSPositionOfTheKeyCode() {
        // The sender claims a harmless character, but the key code is the US Space / Q / 4 key.
        XCTAssertEqual(policy.decide(intent: KeyIntent(key: .char("a"), mods: .command), vk: VK.space, focus: .standard), .deny(.policyChord))
        XCTAssertEqual(policy.decide(intent: KeyIntent(key: .char("a"), mods: [.command, .control]), vk: VK.q, focus: .standard), .deny(.policyChord))
        XCTAssertEqual(policy.decide(intent: KeyIntent(key: .char("$"), mods: [.command, .shift]), vk: VK.digit4, focus: .standard), .deny(.policyChord))
        XCTAssertEqual(policy.decide(intent: KeyIntent(key: .char("a"), mods: .command), vk: VK.tab, focus: .standard), .deny(.policyChord))
        XCTAssertEqual(policy.decide(intent: KeyIntent(key: .char("z"), mods: .command), vk: VK.grave, focus: .standard), .deny(.policyChord))
    }

    func testHardDenyMatchesTheCharacterEvenOnAnotherKeyCode() {
        // AZERTY: "q" sits on the US "a" key. Ctrl+Cmd+Q is still Ctrl+Cmd+Q for macOS.
        XCTAssertEqual(policy.decide(intent: KeyIntent(key: .char("q"), mods: [.command, .control]), vk: VK.a, focus: .standard), .deny(.policyChord))
        // A layout where "4" needs another key: Cmd+Shift+4 by character.
        XCTAssertEqual(policy.decide(intent: KeyIntent(key: .char("4"), mods: [.command, .shift]), vk: VK.quote, focus: .standard), .deny(.policyChord))
        XCTAssertEqual(policy.decide(intent: KeyIntent(key: .char(" "), mods: .control), vk: VK.a, focus: .standard), .deny(.policyChord))
    }

    // MARK: Steps 4 and 5

    func testDefaultAllowlist() {
        let expected = ["Cmd+A", "Cmd+Z", "Cmd+Shift+Z", "Cmd+F", "Cmd+G", "Cmd+Return", "Opt+Return",
                        "Cmd+Left", "Cmd+Right", "Cmd+Up", "Cmd+Down", "Cmd+Shift+Left", "Cmd+Shift+Right", "Cmd+Shift+Up", "Cmd+Shift+Down",
                        "Opt+Left", "Opt+Right", "Opt+Up", "Opt+Down", "Opt+Shift+Left", "Opt+Shift+Right", "Opt+Shift+Up", "Opt+Shift+Down",
                        "Opt+Backspace", "Cmd+Backspace", "Opt+Delete", "Cmd+=", "Cmd+-", "Cmd+0"]
        XCTAssertEqual(Set(policy.allowedChordStrings), Set(expected))
        XCTAssertEqual(KeyPolicy.defaultAllowlist.count, expected.count)
        for chord in KeyPolicy.defaultAllowlist {
            XCTAssertFalse(KeyPolicy.isHardDenied(chord), "\(chord)")
            let expectedRoute: KeyRouteKind = chord.mods.contains(.command) ? .menuShortcut : .typed
            switch chord.key {
            case .char(let c): XCTAssertEqual(decide(policy, chord.mods, char: c), .allow(expectedRoute), "\(chord)")
            case .named(let vk): XCTAssertEqual(decide(policy, chord.mods, vk: vk), .allow(expectedRoute), "\(chord)")
            }
        }
    }

    func testDefaultDenySweep() {
        // Every chord (a chord has Command, Control or Option) over every usable key is denied
        // unless it is on the allowlist. Nothing outside the list slips through.
        let allowed = Set(KeyPolicy.defaultAllowlist)
        var allowedCount = 0
        for vk in VK.known.subtracting(VK.neverAllowed).subtracting(Set(VK.modifierKeys)) {
            for mods in allModCombos() where mods.hasChordModifier {
                let key: KeyIntent.Key = USLayout.character(for: vk).map { .char($0) } ?? .named(vk)
                let decision = policy.decide(intent: KeyIntent(key: key, mods: mods), vk: vk, focus: .standard)
                let listed = allowed.contains(Chord(mods, key))
                    || (mods.contains(.shift) && { if case .char(let c) = key { return !c.isCased && allowed.contains(Chord(mods.subtracting(.shift), key)) }; return false }())
                if listed {
                    XCTAssertTrue(decision.isAllowed, "\(Chord(mods, key)) vk \(vk)")
                    allowedCount += 1
                } else {
                    XCTAssertEqual(decision, .deny(.policyChord), "\(Chord(mods, key)) vk \(vk)")
                }
            }
        }
        XCTAssertGreaterThanOrEqual(allowedCount, KeyPolicy.defaultAllowlist.count)
    }

    func testCommonDangerousChordsAreDeniedByDefault() {
        for (mods, c) in [(Mods.command, Character("q")), (.command, "w"), (.command, "h"), (.command, "m"), (.command, "n"), (.command, "o"),
                          (.command, "s"), (.command, "p"), (.command, ","), (.command, "t"), (.command, "v"), (.command, "c"), (.command, "x"),
                          ([.command, .option], "v"), ([.command, .shift], "v"), (.control, "c"), (.control, "a"), (.option, "a")] {
            XCTAssertEqual(decide(policy, mods, char: c), .deny(.policyChord), "\(Chord(mods, char: c))")
        }
        XCTAssertEqual(decide(policy, .control, vk: VK.return), .deny(.policyChord))
        XCTAssertEqual(decide(policy, [.command, .option], vk: VK.left), .deny(.policyChord))
    }

    func testGatedChords() {
        XCTAssertEqual(decide(KeyPolicy(options: .init(allowPaste: true)), .command, char: "v"), .allow(.menuShortcut))
        XCTAssertEqual(decide(KeyPolicy(options: .init(allowPaste: true)), .command, char: "c"), .deny(.policyChord))
        XCTAssertEqual(decide(KeyPolicy(options: .init(allowPaste: true)), .command, char: "x"), .deny(.policyChord))
        XCTAssertEqual(decide(KeyPolicy(options: .init(allowCopy: true)), .command, char: "c"), .allow(.menuShortcut))
        XCTAssertEqual(decide(KeyPolicy(options: .init(allowCopy: true)), .command, char: "x"), .allow(.menuShortcut))
        XCTAssertEqual(decide(KeyPolicy(options: .init(allowCopy: true)), .command, char: "v"), .deny(.policyChord))
        XCTAssertEqual(decide(KeyPolicy(options: .init(allowRightClick: true)), .control, vk: VK.return), .allow(.typed))
        XCTAssertEqual(decide(KeyPolicy(options: .init(allowRightClick: true)), .command, char: "v"), .deny(.policyChord))
    }

    func testGatedChordsCannotBeOpenedThroughExtraChords() {
        let sneaky = KeyPolicy(options: .init(extraChords: [Chord(.command, char: "v"), Chord(.command, char: "c"),
                                                            Chord(.command, char: "x"), Chord(.control, vk: VK.return)]))
        XCTAssertEqual(decide(sneaky, .command, char: "v"), .deny(.policyChord))
        XCTAssertEqual(decide(sneaky, .command, char: "c"), .deny(.policyChord))
        XCTAssertEqual(decide(sneaky, .command, char: "x"), .deny(.policyChord))
        XCTAssertEqual(decide(sneaky, .control, vk: VK.return), .deny(.policyChord))
        XCTAssertEqual(Set(sneaky.allowedChordStrings), Set(policy.allowedChordStrings))
    }

    func testExtraChords() {
        let extended = KeyPolicy(options: .init(extraChords: [Chord(.command, char: "k"), Chord([.option, .shift], vk: VK.tab), Chord([], char: "j")]))
        XCTAssertEqual(decide(extended, .command, char: "k"), .allow(.menuShortcut))
        XCTAssertEqual(decide(extended, [.option, .shift], vk: VK.tab), .allow(.typed))
        XCTAssertEqual(decide(extended, [.command, .shift], char: "k"), .deny(.policyChord), "exact modifiers only")
        XCTAssertEqual(decide(extended, .command, char: "j"), .deny(.policyChord), "an entry without a chord modifier adds nothing")
        XCTAssertTrue(extended.allowedChordStrings.contains("Cmd+K"))
        XCTAssertEqual(extended.allowedChordStrings, extended.allowedChordStrings.sorted())
    }

    func testAllowlistMatchesTheCharacterNotThePosition() {
        // AZERTY: "a" is produced by the US "q" key. Cmd+A is select-all by character.
        XCTAssertEqual(policy.decide(intent: KeyIntent(key: .char("a"), mods: .command), vk: VK.q, focus: .standard), .allow(.menuShortcut))
        // AZERTY "z" on the US "w" key.
        XCTAssertEqual(policy.decide(intent: KeyIntent(key: .char("z"), mods: .command), vk: VK.w, focus: .standard), .allow(.menuShortcut))
        // The reverse: the US "a" position producing "q" is Cmd+Q, which is not allowed.
        XCTAssertEqual(policy.decide(intent: KeyIntent(key: .char("q"), mods: .command), vk: VK.a, focus: .standard), .deny(.policyChord))
    }

    func testShiftOnlyNeededToTypeACaselessCharacterStillMatches() {
        // A layout where "0" needs Shift: Cmd+0 arrives as Cmd+Shift with character "0".
        XCTAssertEqual(policy.decide(intent: KeyIntent(key: .char("0"), mods: [.command, .shift]), vk: VK.a, focus: .standard), .allow(.menuShortcut))
        XCTAssertEqual(policy.decide(intent: KeyIntent(key: .char("="), mods: [.command, .shift]), vk: VK.a, focus: .standard), .allow(.menuShortcut))
        // Letters have case: Cmd+Shift+A is a different chord from Cmd+A.
        XCTAssertEqual(decide(policy, [.command, .shift], char: "a"), .deny(.policyChord))
        XCTAssertEqual(decide(policy, [.command, .shift], char: "f"), .deny(.policyChord))
    }

    func testUppercaseCharacterIsTheSameChord() {
        XCTAssertEqual(decide(policy, .command, char: "A"), .allow(.menuShortcut))
        XCTAssertEqual(decide(policy, [.command, .shift], char: "Z"), .allow(.menuShortcut))
        XCTAssertEqual(decide(policy, [.command, .control], char: "Q"), .deny(.policyChord))
    }

    // MARK: Context rule

    func testBlockedFocusLetsOnlyEscapeThrough() {
        for focus in [WindowClass.filePanel, .overlay, .unknown, .foreign] {
            XCTAssertEqual(decide(policy, [], vk: VK.escape, focus: focus), .allow(.typed), "\(focus)")
            XCTAssertEqual(decide(policy, .shift, vk: VK.escape, focus: focus), .allow(.typed))
            XCTAssertEqual(decide(policy, [], char: "a", focus: focus), .deny(.blockedWindow))
            XCTAssertEqual(decide(policy, [], vk: VK.return, focus: focus), .deny(.blockedWindow))
            XCTAssertEqual(decide(policy, .command, char: "a", focus: focus), .deny(.blockedWindow))
            XCTAssertEqual(decide(policy, .command, vk: VK.escape, focus: focus), .deny(.blockedWindow))
            XCTAssertEqual(decide(policy, [.command, .shift], char: "g", focus: focus), .deny(.blockedWindow), "Go to Folder in a file panel")
            XCTAssertEqual(decide(policy, [], vk: VK.capsLock, focus: focus), .deny(.policyKey))
        }
        // An intent that merely claims to be Escape on another key code does not pass.
        XCTAssertEqual(policy.decide(intent: KeyIntent(key: .named(VK.escape), mods: []), vk: VK.return, focus: .filePanel), .deny(.blockedWindow))
    }

    func testStandardAndPopupFocusAllowKeys() {
        XCTAssertEqual(decide(policy, [], char: "a", focus: .standard), .allow(.typed))
        XCTAssertEqual(decide(policy, [], char: "a", focus: .popup), .allow(.typed))
        XCTAssertEqual(decide(policy, .command, char: "a", focus: .popup), .allow(.menuShortcut))
    }

    func testRouteKinds() {
        XCTAssertEqual(decide(policy, .option, vk: VK.left), .allow(.typed), "no Command: typed")
        XCTAssertEqual(decide(policy, [.option, .shift], vk: VK.left), .allow(.typed))
        XCTAssertEqual(decide(policy, .command, vk: VK.left), .allow(.menuShortcut))
        XCTAssertEqual(decide(policy, .option, vk: VK.return), .allow(.typed))
    }
}

final class PointerPolicyTests: XCTestCase {
    func testPointerFlagTable() {
        let all: Mods = [.shift, .control, .option, .command]
        let rows: [(PointerOptions, Mods)] = [
            (PointerOptions(), [.shift]),
            (PointerOptions(allowRightClick: true), [.shift, .control]),
            (PointerOptions(allowPointerMods: true), [.shift, .option, .command]),
            (PointerOptions(allowRightClick: true, allowPointerMods: true), all),
        ]
        for (options, kept) in rows {
            XCTAssertEqual(PointerPolicy.pointerFlags(wire: all, options: options), kept)
            XCTAssertEqual(PointerPolicy.pointerFlags(wire: [], options: options), [])
            for raw in 0...15 {
                let wire = Mods(rawValue: UInt8(raw))
                XCTAssertEqual(PointerPolicy.pointerFlags(wire: wire, options: options), wire.intersection(kept))
            }
        }
    }

    func testWheelFlagTable() {
        let all: Mods = [.shift, .control, .option, .command]
        XCTAssertEqual(PointerPolicy.wheelFlags(wire: all, options: PointerOptions()), [.shift])
        XCTAssertEqual(PointerPolicy.wheelFlags(wire: all, options: PointerOptions(allowRightClick: true)), [.shift])
        XCTAssertEqual(PointerPolicy.wheelFlags(wire: all, options: PointerOptions(allowPointerMods: true)), [.shift, .option, .command])
        // Control never reaches a wheel event (system screen zoom).
        for options in [PointerOptions(), PointerOptions(allowRightClick: true), PointerOptions(allowPointerMods: true),
                        PointerOptions(allowRightClick: true, allowPointerMods: true)] {
            for raw in 0...15 {
                XCTAssertFalse(PointerPolicy.wheelFlags(wire: Mods(rawValue: UInt8(raw)), options: options).contains(.control))
            }
        }
    }

    func testControlLeftClickIsStrippedByDefault() {
        // Control+left is a context click in AppKit.
        XCTAssertEqual(PointerPolicy.pointerFlags(wire: .control, options: PointerOptions()), [])
        XCTAssertEqual(PointerPolicy.pointerFlags(wire: .command, options: PointerOptions()), [])
        XCTAssertEqual(PointerPolicy.pointerFlags(wire: .option, options: PointerOptions()), [])
    }

    func testButtons() {
        XCTAssertEqual(PointerPolicy.button(0, options: PointerOptions()), .success(.left))
        XCTAssertEqual(PointerPolicy.button(2, options: PointerOptions()), .failure(.rightClickOff))
        XCTAssertEqual(PointerPolicy.button(2, options: PointerOptions(allowRightClick: true)), .success(.right))
        for other in [1, 3, 4, 5, -1, 100] {
            XCTAssertEqual(PointerPolicy.button(other, options: PointerOptions(allowRightClick: true, allowPointerMods: true)), .failure(.unknownButton),
                           "middle and side buttons do not exist")
        }
        XCTAssertEqual(PointerRefusal.rightClickOff.note, .rightClickOff)
    }

    func testClickCount() {
        XCTAssertEqual(PointerPolicy.clickCount(1), 1)
        XCTAssertEqual(PointerPolicy.clickCount(2), 2)
        XCTAssertEqual(PointerPolicy.clickCount(3), 3)
        XCTAssertEqual(PointerPolicy.clickCount(0), 1)
        XCTAssertEqual(PointerPolicy.clickCount(-7), 1)
        XCTAssertEqual(PointerPolicy.clickCount(99), 3)
    }
}
