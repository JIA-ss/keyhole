import AppKit

/// JSON-lines log of everything the fixture receives (design 3.3): every `NSEvent` that AppKit
/// dispatches to this process, every control action and every command. Input tests assert on it.
///
/// The fixture is a self-made test app; what it logs is its own synthetic content. Main thread only.
final class EventLog {
    private let handle: FileHandle?
    private let start = ProcessInfo.processInfo.systemUptime
    private(set) var count = 0

    init(path: String?) {
        if let path {
            FileManager.default.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600])
            handle = FileHandle(forWritingAtPath: path)
            handle?.seekToEndOfFile()
        } else {
            handle = nil
        }
    }

    /// Milliseconds since the fixture started.
    var nowMs: Double {
        ((ProcessInfo.processInfo.systemUptime - start) * 1000).rounded()
    }

    func write(_ type: String, _ fields: [String: Any] = [:]) {
        count += 1
        guard let handle else { return }
        var record = fields
        record["type"] = type
        record["t"] = nowMs
        record["n"] = count
        guard JSONSerialization.isValidJSONObject(record),
              var data = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]) else { return }
        data.append(0x0A)
        handle.write(data)
    }

    /// Records one AppKit event. Positions are window-relative points with the origin at the top-left
    /// of the content, the convention of the rest of the project.
    func record(_ event: NSEvent) {
        var fields: [String: Any] = [
            "window": event.windowNumber,
            "flags": Int(event.modifierFlags.intersection(.deviceIndependentFlagsMask).rawValue),
        ]
        let name: String
        switch event.type {
        case .leftMouseDown: name = "leftMouseDown"
        case .leftMouseUp: name = "leftMouseUp"
        case .rightMouseDown: name = "rightMouseDown"
        case .rightMouseUp: name = "rightMouseUp"
        case .otherMouseDown: name = "otherMouseDown"
        case .otherMouseUp: name = "otherMouseUp"
        case .mouseMoved: name = "mouseMoved"
        case .leftMouseDragged: name = "leftMouseDragged"
        case .rightMouseDragged: name = "rightMouseDragged"
        case .otherMouseDragged: name = "otherMouseDragged"
        case .mouseEntered: name = "mouseEntered"
        case .mouseExited: name = "mouseExited"
        case .scrollWheel: name = "scrollWheel"
        case .keyDown: name = "keyDown"
        case .keyUp: name = "keyUp"
        case .flagsChanged: name = "flagsChanged"
        case .appKitDefined: name = "appKitDefined"
        case .systemDefined: name = "systemDefined"
        case .applicationDefined: name = "applicationDefined"
        default: name = "other"
        }
        switch event.type {
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp,
             .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel:
            let location = event.locationInWindow
            let height = event.window?.contentView?.bounds.height ?? 0
            fields["x"] = Double(location.x)
            fields["y"] = Double(height - location.y)
            if event.type == .scrollWheel {
                fields["dx"] = Double(event.scrollingDeltaX)
                fields["dy"] = Double(event.scrollingDeltaY)
                fields["precise"] = event.hasPreciseScrollingDeltas
            } else {
                fields["button"] = event.buttonNumber
                if event.type != .mouseMoved { fields["clicks"] = event.clickCount }
            }
        case .keyDown, .keyUp:
            fields["keyCode"] = Int(event.keyCode)
            fields["chars"] = event.characters ?? ""
            fields["charsIgnoringMods"] = event.charactersIgnoringModifiers ?? ""
            fields["repeat"] = event.isARepeat
        case .flagsChanged:
            fields["keyCode"] = Int(event.keyCode)
        case .appKitDefined, .systemDefined, .applicationDefined:
            fields["subtype"] = Int(event.subtype.rawValue)
        default:
            fields["rawType"] = Int(event.type.rawValue)
        }
        write(name, fields)
    }
}
