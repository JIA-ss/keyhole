import Foundation
import AppKit
import CoreGraphics
import Carbon.HIToolbox
import KeyholeCore

/// Reads the facts the input stage needs from the system: where the real cursor is, which process
/// is frontmost, how long the local keyboard and mouse have been idle. Nothing here posts an event.
public protocol SystemProbe: AnyObject {
    func cursorPosition() -> CGPoint?
    func frontPid() -> pid_t?
    /// Seconds since the last hardware input event of any kind.
    func hidIdleSeconds() -> TimeInterval
    func secureInputEnabled() -> Bool
}

/// Secure Input (a password field has keyboard focus somewhere, or an application asked for it).
public enum SecureInput {
    public static var isEnabled: Bool { IsSecureEventInputEnabled() }
}

/// The probe over the real system.
public final class LiveSystemProbe: SystemProbe {
    private let skylight: SkyLight
    /// Pids worth comparing with the front process first (the target group).
    public var candidates: () -> [pid_t] = { [] }

    public init(skylight: SkyLight = .shared) {
        self.skylight = skylight
    }

    public func cursorPosition() -> CGPoint? {
        CGEvent(source: nil)?.location
    }

    /// The front process as WindowServer sees it (design 9.5): `_SLPSGetFrontProcess` matched against
    /// the owners of on-screen windows; else the owner of the first layer-0 window; `NSWorkspace`
    /// only as the last resort.
    public func frontPid() -> pid_t? {
        let windows = WindowTracker.readWindowList()
        var owners: [pid_t] = candidates()
        for window in windows where window.layer == 0 && !owners.contains(window.pid) { owners.append(window.pid) }
        if skylight.capabilities.has(.frontRead), let front = skylight.frontPSN() {
            for pid in owners.prefix(64) where skylight.psn(ofPid: pid) == front { return pid }
            // The front process owns no on-screen window: fall through to the workspace.
            if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier, skylight.psn(ofPid: pid) == front { return pid }
        }
        if let first = windows.first(where: { $0.layer == 0 }) { return first.pid }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier
    }

    public func hidIdleSeconds() -> TimeInterval {
        // kCGAnyInputEventType
        guard let any = CGEventType(rawValue: ~0) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: any)
    }

    public func secureInputEnabled() -> Bool {
        IsSecureEventInputEnabled()
    }
}

/// The cursor and the front process at one moment.
public struct SideEffectSample: Sendable, Equatable {
    public var cursor: CGPoint?
    public var frontPid: pid_t?
    /// Monotonic seconds.
    public var at: TimeInterval

    public init(cursor: CGPoint?, frontPid: pid_t?, at: TimeInterval) {
        self.cursor = cursor
        self.frontPid = frontPid
        self.at = at
    }
}

public enum SideEffect: Sendable, Equatable {
    /// The real cursor moved by more than 1 pt while the local user was idle.
    case cursorMoved(from: CGPoint, to: CGPoint)
    /// Another process became frontmost while the local user was idle.
    case frontChanged(from: pid_t, to: pid_t)
}

/// Watches for what the background path must never cause (design 9.5): a moved cursor and a changed
/// front process. Sampled before each action and again 50 ms and 200 ms after it.
public final class SideEffectMonitor {
    public static let cursorTolerance: CGFloat = 1
    public static let checkDelays: [TimeInterval] = [0.05, 0.2]

    private let probe: SystemProbe
    private let clock: any KeyholeClock

    public init(probe: SystemProbe, clock: any KeyholeClock) {
        self.probe = probe
        self.clock = clock
    }

    public func sample() -> SideEffectSample {
        SideEffectSample(cursor: probe.cursorPosition(), frontPid: probe.frontPid(), at: clock.monotonic())
    }

    /// What changed between two samples and can be attributed to Keyhole: only when the local
    /// keyboard and mouse were idle for the whole interval.
    public static func evaluate(before: SideEffectSample, after: SideEffectSample, hidIdleSeconds: TimeInterval) -> [SideEffect] {
        let elapsed = after.at - before.at
        guard elapsed >= 0, hidIdleSeconds >= elapsed else { return [] }
        var out: [SideEffect] = []
        if let a = before.cursor, let b = after.cursor,
           abs(a.x - b.x) > cursorTolerance || abs(a.y - b.y) > cursorTolerance {
            out.append(.cursorMoved(from: a, to: b))
        }
        if let a = before.frontPid, let b = after.frontPid, a != b {
            out.append(.frontChanged(from: a, to: b))
        }
        return out
    }

    /// Compares now with `before`.
    public func check(since before: SideEffectSample) -> [SideEffect] {
        SideEffectMonitor.evaluate(before: before, after: sample(), hidIdleSeconds: probe.hidIdleSeconds())
    }
}
