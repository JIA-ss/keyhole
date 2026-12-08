import Foundation
import CoreGraphics
import KeyholeCore

/// Sleeps on the calling thread. Backends take one so that tests do not wait.
public typealias Sleeper = (TimeInterval) -> Void

/// Target-only key focus for the background path (design 9.4): before the first event of a burst
/// the focus record goes to the target window, so the target believes it is key while another app
/// stays frontmost. After 5 s without events the defocus record goes to the target's own window.
///
/// Never a record to the local user's app, never a front-process change. That includes the target
/// itself while it is the real front application: its key window is then the one the person at the
/// Mac types into, and a defocus record makes that window resign key, after which local typing is
/// dropped until the window is clicked again (recorded by the reference implementation; not
/// measured here). So while the window's owner is frontmost no record is posted in either
/// direction. Queue-confined (`input`).
public final class FocusSession {
    public static let idleSeconds: TimeInterval = 5
    /// yabai waits 40 ms between a defocus and the next focus record, because some applications
    /// are confused when both arrive at once.
    static let switchDelay: TimeInterval = 0.04

    private let poster: EventPoster
    private let clock: any KeyholeClock
    private let sleeper: Sleeper
    private let enabled: Bool
    /// Whether the process that owns this window is the real front application right now.
    private let ownerIsFront: (UInt32) -> Bool
    public private(set) var focusedWindow: UInt32?
    private var lastActivity: TimeInterval = 0

    public init(poster: EventPoster, clock: any KeyholeClock, enabled: Bool,
                ownerIsFront: @escaping (UInt32) -> Bool = { _ in false },
                sleeper: @escaping Sleeper = { Thread.sleep(forTimeInterval: $0) }) {
        self.poster = poster
        self.clock = clock
        self.enabled = enabled
        self.ownerIsFront = ownerIsFront
        self.sleeper = sleeper
    }

    /// Called before every key, text chunk and button down that goes to `windowId`.
    public func ensureFocus(windowId: UInt32) {
        lastActivity = clock.monotonic()
        guard enabled else { return }
        if ownerIsFront(windowId) {
            // Really frontmost: it has key focus by itself, and nothing that was faked before is
            // taken back from it.
            focusedWindow = nil
            return
        }
        guard focusedWindow != windowId else { return }
        if let previous = focusedWindow {
            poster.postRecord(EventFactory.focusRecord(windowId: previous, focus: false), toWindow: previous)
            sleeper(FocusSession.switchDelay)
        }
        if poster.postRecord(EventFactory.focusRecord(windowId: windowId, focus: true), toWindow: windowId) {
            focusedWindow = windowId
        } else {
            focusedWindow = nil
        }
    }

    /// Any delivered event keeps the burst alive.
    public func touch() {
        lastActivity = clock.monotonic()
    }

    /// Sends the defocus record once the burst has been over for 5 s, unless the target became the
    /// real front application meanwhile.
    public func idle() {
        guard let window = focusedWindow, clock.monotonic() - lastActivity >= FocusSession.idleSeconds else { return }
        if !ownerIsFront(window) {
            poster.postRecord(EventFactory.focusRecord(windowId: window, focus: false), toWindow: window)
        }
        focusedWindow = nil
    }

    /// Forgets the focus without posting anything (the target went away).
    public func reset() {
        focusedWindow = nil
    }
}
