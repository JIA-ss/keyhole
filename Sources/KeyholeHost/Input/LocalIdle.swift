import Foundation
import CoreGraphics
import KeyholeCore

/// How long the person at the Mac has left the keyboard and pointer alone, not counting Keyhole's
/// own posts (docs/transfer.md T5.2, condition 3).
///
/// The system's idle counter (`.hidSystemState`) may be reset by events Keyhole posts itself; for
/// HID-tap posts that is plausible, for pid-routed posts unverified. Both readings are covered the
/// way `TakeoverBackend` covers them: the counter is sampled right before every post, and when it
/// shows no input since Keyhole's last post, the idle period established before that post simply
/// continues. Otherwise the click on the target's Copy button in takeover mode would look like
/// local activity and no offer would ever be made.
public final class LocalIdle: @unchecked Sendable {
    private struct State {
        var lastOwnPost: TimeInterval?
        /// Since when the local keyboard and pointer are known to be untouched.
        var idleSince: TimeInterval?
    }

    private let hidIdle: () -> TimeInterval
    private let clock: any KeyholeClock
    private let state = Locked(State())

    public init(clock: any KeyholeClock, hidIdle: @escaping () -> TimeInterval = LocalIdle.systemHIDIdle) {
        self.clock = clock
        self.hidIdle = hidIdle
    }

    public static func systemHIDIdle() -> TimeInterval {
        // kCGAnyInputEventType
        guard let any = CGEventType(rawValue: ~0) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: any)
    }

    /// Keyhole is about to post an event: what the counter shows now is the person's own input.
    public func willPost() {
        let hid = hidIdle()
        let now = clock.monotonic()
        state.withLock { s in
            if let own = s.lastOwnPost, s.idleSince != nil,
               !TakeoverCheck.localActivity(hidIdleSeconds: hid, sinceOwnPost: now - own) { return }
            s.idleSince = now - hid
        }
    }

    /// Keyhole posted an event.
    public func didPost() {
        let now = clock.monotonic()
        state.withLock { $0.lastOwnPost = now }
    }

    /// Seconds since the last local hardware input.
    public func seconds() -> TimeInterval {
        let hid = hidIdle()
        let now = clock.monotonic()
        return state.withLock { s in
            if let own = s.lastOwnPost, let since = s.idleSince,
               !TakeoverCheck.localActivity(hidIdleSeconds: hid, sinceOwnPost: now - own) {
                return max(hid, now - since)
            }
            return hid
        }
    }
}

/// Tells `LocalIdle` about every event the wrapped poster sends.
public final class IdleTrackingPoster: EventPoster {
    private let inner: EventPoster
    private let idle: LocalIdle

    public init(_ inner: EventPoster, idle: LocalIdle) {
        self.inner = inner
        self.idle = idle
    }

    public var transport: BackendID { inner.transport }

    public func post(_ built: BuiltEvent, toPid pid: pid_t, authEnvelope: Bool) {
        idle.willPost()
        inner.post(built, toPid: pid, authEnvelope: authEnvelope)
        idle.didPost()
    }

    public func postHID(_ built: BuiltEvent) {
        idle.willPost()
        inner.postHID(built)
        idle.didPost()
    }

    @discardableResult
    public func postRecord(_ bytes: [UInt8], toWindow windowId: UInt32) -> Bool {
        idle.willPost()
        defer { idle.didPost() }
        return inner.postRecord(bytes, toWindow: windowId)
    }

    /// Whether a warp touches the idle counter is unverified; it is treated like a post.
    public func warpCursor(to point: CGPoint) {
        idle.willPost()
        inner.warpCursor(to: point)
        idle.didPost()
    }
}
