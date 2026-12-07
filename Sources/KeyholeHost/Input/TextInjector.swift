import Foundation
import KeyholeCore

/// Delivers one sanitised text chunk (design 9.4): as Unicode key events through the backend, or,
/// for targets whose profile says so, by setting the selected text of the focused element through
/// Accessibility. The pasteboard fallback of the design is not implemented.
public struct TextInjector {
    public enum Path: String, Sendable, Equatable, Codable {
        /// Key code 0 with the Unicode string, down and up per chunk.
        case unicode
        /// `kAXSelectedTextAttribute` on the target's focused element.
        case accessibility
    }

    public var path: Path
    /// The Accessibility insertion, performed by the panel guard on its queue. Returns the reason
    /// when it refuses.
    public var accessibilityInsert: ((_ text: String, _ pid: pid_t) -> NoteReason?)?

    public init(path: Path = .unicode, accessibilityInsert: ((String, pid_t) -> NoteReason?)? = nil) {
        self.path = path
        self.accessibilityInsert = accessibilityInsert
    }

    public func deliver(chunk: [UInt16], route: KeyRoute, backend: InputBackend) throws {
        switch path {
        case .unicode:
            try backend.text(chunk: chunk, route: route)
        case .accessibility:
            guard let accessibilityInsert else { throw BackendRefusal(.noPermission, "no Accessibility text path") }
            if let why = accessibilityInsert(String(decoding: chunk, as: UTF16.self), route.pid) {
                throw BackendRefusal(why, "Accessibility text refused")
            }
        }
    }
}
