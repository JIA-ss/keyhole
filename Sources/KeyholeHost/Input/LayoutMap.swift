import Foundation
import Carbon.HIToolbox
import KeyholeCore

/// Character <-> key code under the Mac's current keyboard layout (design 9.2), with the US table
/// as the fallback. macOS matches key equivalents by character under its own layout, so the key
/// code that is posted is the one that produces the character here, wherever the key sits on the
/// remote keyboard.
///
/// The table is built with `UCKeyTranslate` over the unshifted and shifted planes. Building touches
/// the text input sources and therefore happens on the main thread; lookups are thread-safe.
public final class LayoutMap: @unchecked Sendable {
    public struct Entry: Sendable, Equatable {
        public var vk: UInt16
        public var shift: Bool

        public init(vk: UInt16, shift: Bool) {
            self.vk = vk
            self.shift = shift
        }
    }

    public struct Tables: Sendable, Equatable {
        public var plain: [UInt16: Character] = [:]
        public var shifted: [UInt16: Character] = [:]
        public var reverse: [Character: Entry] = [:]

        public init() {}
    }

    /// Key codes that can produce a character: everything known except modifiers and the keys that
    /// are named rather than typed.
    public static let candidateKeys: [UInt16] = VK.known.subtracting(Set(VK.modifierKeys)).subtracting(VK.functionKeys)
        .subtracting(VK.arrows).subtracting([VK.return, VK.tab, VK.backspace, VK.escape, VK.forwardDelete, VK.home, VK.end,
                                             VK.pageUp, VK.pageDown, VK.help, VK.keypadEnter, VK.keypadClear])
        .sorted()

    /// `UCKeyTranslate` options: dead keys off, so a dead key reports the character it stands for
    /// instead of an empty string. The constant in the headers is the bit **number** (0); the
    /// option is the mask.
    static let noDeadKeys = OptionBits(1 << kUCKeyTranslateNoDeadKeysBit)

    private let tables: Locked<Tables>

    /// - Parameter tables: fixed tables (tests); `nil` reads the current layout now.
    public init(tables: Tables? = nil) {
        self.tables = Locked(tables ?? LayoutMap.currentTables() ?? LayoutMap.usTables())
    }

    /// Re-reads the current layout. Main thread.
    public func reload() {
        tables.set(LayoutMap.currentTables() ?? LayoutMap.usTables())
    }

    /// The key that types `character` here and whether it needs Shift; the US position when the
    /// current layout cannot type it; `nil` when neither can.
    public func keyCode(for character: Character) -> Entry? {
        if let entry = tables.value.reverse[character] { return entry }
        return USLayout.keyCode(for: character).map { Entry(vk: $0.vk, shift: $0.shift) }
    }

    /// The printable character the key at `vk` types here, or `nil` for a key that types none.
    public func character(for vk: UInt16, shift: Bool = false) -> Character? {
        let t = tables.value
        return shift ? t.shifted[vk] : t.plain[vk]
    }

    // MARK: Building

    /// Builds the tables from a translation function (key code, shift) -> character. Pure.
    public static func build(keys: [UInt16] = candidateKeys, translate: (UInt16, Bool) -> Character?) -> Tables {
        var tables = Tables()
        // Main block before the keypad, unshifted before shifted, so "1" is the digit row without Shift.
        let ordered = keys.filter { !VK.keypadKeys.contains($0) } + keys.filter { VK.keypadKeys.contains($0) }
        for vk in ordered {
            if let c = translate(vk, false), isPrintable(c) {
                tables.plain[vk] = c
                if tables.reverse[c] == nil { tables.reverse[c] = Entry(vk: vk, shift: false) }
            }
        }
        for vk in ordered {
            if let c = translate(vk, true), isPrintable(c) {
                tables.shifted[vk] = c
                if tables.reverse[c] == nil { tables.reverse[c] = Entry(vk: vk, shift: true) }
            }
        }
        return tables
    }

    static func isPrintable(_ c: Character) -> Bool {
        guard let scalar = c.unicodeScalars.first, c.unicodeScalars.count == 1 else { return false }
        if scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value) { return false }
        // AppKit's function-key code points.
        if (0xF700...0xF8FF).contains(scalar.value) { return false }
        return true
    }

    public static func usTables() -> Tables {
        build { vk, shift in USLayout.character(for: vk, shift: shift) }
    }

    /// The tables of the current keyboard layout, or `nil` when it has no Unicode layout data.
    static func currentTables() -> Tables? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        guard !data.isEmpty else { return nil }
        let keyboardType = UInt32(LMGetKbdType())
        return data.withUnsafeBytes { bytes -> Tables? in
            guard let layout = bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return nil }
            return build { vk, shift in
                var deadKeys: UInt32 = 0
                var length = 0
                var units = [UniChar](repeating: 0, count: 4)
                let modifiers: UInt32 = shift ? UInt32(shiftKey >> 8) & 0xFF : 0
                let status = UCKeyTranslate(layout, vk, UInt16(kUCKeyActionDown), modifiers, keyboardType,
                                            LayoutMap.noDeadKeys, &deadKeys, units.count, &length, &units)
                guard status == noErr, length > 0 else { return nil }
                let text = String(decoding: units.prefix(length), as: UTF16.self)
                return text.count == 1 ? text.first : nil
            }
        }
    }
}
