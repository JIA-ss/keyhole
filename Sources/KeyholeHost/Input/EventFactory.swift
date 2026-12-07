import Foundation
import CoreGraphics
import KeyholeCore

/// What an event built by `EventFactory` is meant to be, as plain values. The recording poster and
/// the tests look at this; a live poster only uses `event`.
public struct EventInfo: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        case mouseMoved, mouseDown, mouseUp, mouseDragged, scroll, keyDown, keyUp, text
    }

    public var kind: Kind
    public var pid: pid_t
    public var windowId: UInt32?
    /// Global points.
    public var global: CGPoint?
    /// Window-local points.
    public var local: CGPoint?
    public var flags: UInt64 = 0
    public var button: Int?
    public var clickState: Int?
    /// `kCGMouseEventSubtype` (3 in the Chromium recipe).
    public var subtype: Int?
    public var keyCode: UInt16?
    public var isRepeat = false
    /// UTF-16 units of a text chunk.
    public var units: [UInt16]?
    public var dx: Int32?
    public var dy: Int32?

    public init(kind: Kind, pid: pid_t) {
        self.kind = kind
        self.pid = pid
    }
}

/// A `CGEvent` that has been built and stamped but not posted, with its description.
public struct BuiltEvent {
    public let event: CGEvent
    public var info: EventInfo
}

/// Builds and stamps events and focus records (design 9.4). Nothing here posts anything.
public struct EventFactory {
    /// "KEYH" in `kCGEventSourceUserData`, so an event tap can recognise Keyhole's events.
    public static let marker: Int64 = 0x4B45_5948
    public static let recordLength = 0xF8

    // Private CGEvent fields: the window number AppKit reads, and the click group.
    static let fieldWindowNumber: UInt32 = 51
    static let fieldClickGroup: UInt32 = 58

    let skylight: SkyLight?

    public init(skylight: SkyLight? = .shared) {
        self.skylight = skylight
    }

    private func field(_ raw: UInt32) -> CGEventField? {
        CGEventField(rawValue: raw)
    }

    private func source() -> CGEventSource? {
        CGEventSource(stateID: .hidSystemState)
    }

    /// A new click group id: clicks of one multi-click sequence share it.
    public static func newClickGroup() -> Int64 {
        Int64(DispatchTime.now().uptimeNanoseconds & 0x3FFF_FFFF)
    }

    // MARK: Pid-routed mouse events

    /// A stamped mouse event for the background path: explicit flags, click state, button, target
    /// pid, marker, window number, click group, both window-under-pointer fields, the global
    /// location and (when the symbol exists) the window-local location.
    public func mouse(_ kind: EventInfo.Kind, at p: ResolvedPointer, button: Button, clickState: Int, flags: CGEventFlags,
                      clickGroup: Int64, subtype: Int? = nil) -> BuiltEvent? {
        let type: CGEventType
        switch (kind, button) {
        case (.mouseMoved, _): type = .mouseMoved
        case (.mouseDown, .left): type = .leftMouseDown
        case (.mouseDown, .right): type = .rightMouseDown
        case (.mouseUp, .left): type = .leftMouseUp
        case (.mouseUp, .right): type = .rightMouseUp
        case (.mouseDragged, .left): type = .leftMouseDragged
        case (.mouseDragged, .right): type = .rightMouseDragged
        default: return nil
        }
        let cgButton: CGMouseButton = button == .right ? .right : .left
        guard let event = CGEvent(mouseEventSource: source(), mouseType: type, mouseCursorPosition: p.global, mouseButton: cgButton) else {
            return nil
        }
        // Never inherit the physical modifier state.
        event.flags = flags
        let buttonNumber = kind == .mouseMoved ? 0 : (button == .right ? 1 : 0)
        event.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
        event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(buttonNumber))
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(p.pid))
        event.setIntegerValueField(.eventSourceUserData, value: EventFactory.marker)
        if let f = field(EventFactory.fieldWindowNumber) { event.setIntegerValueField(f, value: Int64(p.windowId)) }
        if let f = field(EventFactory.fieldClickGroup) { event.setIntegerValueField(f, value: clickGroup) }
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(p.windowId))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(p.windowId))
        if let subtype { event.setIntegerValueField(.mouseEventSubtype, value: Int64(subtype)) }
        event.location = p.global
        _ = skylight?.setWindowLocation(event, p.local)

        var info = EventInfo(kind: kind, pid: p.pid)
        info.windowId = p.windowId
        info.global = p.global
        info.local = p.local
        info.flags = flags.rawValue
        info.button = buttonNumber
        info.clickState = clickState
        info.subtype = subtype
        return BuiltEvent(event: event, info: info)
    }

    /// A pixel scroll event with an explicit location (a new scroll event otherwise carries the real
    /// cursor position) and the window stamps.
    public func scroll(at p: ResolvedPointer, dx: Int32, dy: Int32, flags: CGEventFlags) -> BuiltEvent? {
        guard let event = CGEvent(scrollWheelEvent2Source: source(), units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) else {
            return nil
        }
        event.location = p.global
        event.flags = flags
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(p.pid))
        event.setIntegerValueField(.eventSourceUserData, value: EventFactory.marker)
        if let f = field(EventFactory.fieldWindowNumber) { event.setIntegerValueField(f, value: Int64(p.windowId)) }
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(p.windowId))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(p.windowId))
        _ = skylight?.setWindowLocation(event, p.local)

        var info = EventInfo(kind: .scroll, pid: p.pid)
        info.windowId = p.windowId
        info.global = p.global
        info.local = p.local
        info.flags = flags.rawValue
        info.dx = dx
        info.dy = dy
        return BuiltEvent(event: event, info: info)
    }

    // MARK: Keys and text

    /// A key event with explicit flags; modifiers travel in the flags only.
    public func key(vk: UInt16, down: Bool, flags: CGEventFlags, isRepeat: Bool, pid: pid_t) -> BuiltEvent? {
        guard let event = CGEvent(keyboardEventSource: source(), virtualKey: vk, keyDown: down) else { return nil }
        event.flags = flags
        event.setIntegerValueField(.keyboardEventAutorepeat, value: isRepeat && down ? 1 : 0)
        event.setIntegerValueField(.eventSourceUserData, value: EventFactory.marker)
        var info = EventInfo(kind: down ? .keyDown : .keyUp, pid: pid)
        info.keyCode = vk
        info.flags = flags.rawValue
        info.isRepeat = isRepeat && down
        return BuiltEvent(event: event, info: info)
    }

    /// One half of a text chunk: key code 0, the Unicode string, flags cleared.
    public func text(chunk: [UInt16], down: Bool, pid: pid_t) -> BuiltEvent? {
        guard !chunk.isEmpty, let event = CGEvent(keyboardEventSource: source(), virtualKey: 0, keyDown: down) else { return nil }
        event.flags = []
        chunk.withUnsafeBufferPointer { event.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress) }
        event.setIntegerValueField(.eventSourceUserData, value: EventFactory.marker)
        var info = EventInfo(kind: .text, pid: pid)
        info.keyCode = 0
        info.units = chunk
        return BuiltEvent(event: event, info: info)
    }

    // MARK: HID-level pointer events (takeover)

    /// A plain mouse event for the HID tap: no pid, no window stamps; WindowServer routes it.
    public func hidMouse(_ kind: EventInfo.Kind, at point: CGPoint, button: Button, clickState: Int, flags: CGEventFlags) -> BuiltEvent? {
        let type: CGEventType
        switch (kind, button) {
        case (.mouseMoved, _): type = .mouseMoved
        case (.mouseDown, .left): type = .leftMouseDown
        case (.mouseDown, .right): type = .rightMouseDown
        case (.mouseUp, .left): type = .leftMouseUp
        case (.mouseUp, .right): type = .rightMouseUp
        case (.mouseDragged, .left): type = .leftMouseDragged
        case (.mouseDragged, .right): type = .rightMouseDragged
        default: return nil
        }
        let source = source()
        // Without this the local mouse is frozen for 0.25 s after a warp or a synthetic post.
        source?.localEventsSuppressionInterval = 0
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point,
                                  mouseButton: button == .right ? .right : .left) else { return nil }
        event.flags = flags
        event.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
        event.setIntegerValueField(.eventSourceUserData, value: EventFactory.marker)
        var info = EventInfo(kind: kind, pid: 0)
        info.global = point
        info.flags = flags.rawValue
        info.button = button == .right ? 1 : 0
        info.clickState = clickState
        return BuiltEvent(event: event, info: info)
    }

    public func hidScroll(at point: CGPoint, dx: Int32, dy: Int32, flags: CGEventFlags) -> BuiltEvent? {
        guard let event = CGEvent(scrollWheelEvent2Source: source(), units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) else {
            return nil
        }
        event.location = point
        event.flags = flags
        event.setIntegerValueField(.eventSourceUserData, value: EventFactory.marker)
        var info = EventInfo(kind: .scroll, pid: 0)
        info.global = point
        info.flags = flags.rawValue
        info.dx = dx
        info.dy = dy
        return BuiltEvent(event: event, info: info)
    }

    // MARK: Event records

    /// The focus record of the background path (yabai `window_manager.c:1303-1322`): 0xF8 bytes,
    /// `[0x04] = 0xF8`, `[0x08] = 0x0D`, `[0x8A] = 1` (focus) or `2` (defocus), window id at 0x3C.
    public static func focusRecord(windowId: UInt32, focus: Bool) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: recordLength)
        bytes[0x04] = 0xF8
        bytes[0x08] = 0x0D
        bytes[0x8A] = focus ? 0x01 : 0x02
        withUnsafeBytes(of: windowId.littleEndian) { raw in
            for i in 0..<4 { bytes[0x3C + i] = raw[i] }
        }
        return bytes
    }

    /// The two make-key records that follow `_SLPSSetFrontProcessWithOptions` (yabai
    /// `window_manager.c:1271-1296`): `[0x08] = 1` then `2`, `[0x3A] = 0x10`.
    public static func makeKeyRecords(windowId: UInt32) -> [[UInt8]] {
        var bytes = [UInt8](repeating: 0, count: recordLength)
        bytes[0x04] = 0xF8
        bytes[0x3A] = 0x10
        withUnsafeBytes(of: windowId.littleEndian) { raw in
            for i in 0..<4 { bytes[0x3C + i] = raw[i] }
        }
        for offset in [0x14, 0x1C, 0x24, 0x2C] {
            bytes[offset] = 0x80
            bytes[offset + 1] = 0x84
            bytes[offset + 2] = 0x2E
            bytes[offset + 3] = 0xC1
        }
        var first = bytes
        first[0x08] = 0x01
        var second = bytes
        second[0x08] = 0x02
        return [first, second]
    }
}
