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

    /// Window ordering supplies candidates for a PSN match, never evidence of application focus.
    public func frontPid() -> pid_t? {
        Self.resolveFront(workspace: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                          front: skylight.capabilities.has(.frontRead) ? skylight.frontPSN() : nil,
                          owners: {
                              var list = self.candidates()
                              for w in WindowTracker.readWindowList() where w.layer == 0 && !list.contains(w.pid) {
                                  list.append(w.pid)
                              }
                              return list
                          }, psn: skylight.psn(ofPid:))
    }

    static func resolveFront(workspace: pid_t?, front: PSN?, owners: () -> [pid_t], psn: (pid_t) -> PSN?) -> pid_t? {
        guard let front else { return workspace }
        let workspacePSN = workspace.flatMap(psn)
        if workspacePSN == front { return workspace }
        if let matched = owners().prefix(64).first(where: { psn($0) == front }) { return matched }
        // A known mismatch between APIs is ambiguous. Refuse to use it to activate, restore or blame an app.
        return workspacePSN == nil ? workspace : nil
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
        // A local event during either state read must count as activity in the observation.
        let start = clock.monotonic()
        return SideEffectSample(cursor: probe.cursorPosition(), frontPid: probe.frontPid(), at: start)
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

    func reading() -> (sample: SideEffectSample, hidIdle: TimeInterval) {
        let cursor = probe.cursorPosition()
        let front = probe.frontPid()
        let idle = probe.hidIdleSeconds()
        // Idle is measured at the time of its read. Include that read in the required idle interval.
        let after = SideEffectSample(cursor: cursor, frontPid: front, at: clock.monotonic())
        return (after, idle)
    }

    /// Compares now with `before`.
    public func check(since before: SideEffectSample) -> [SideEffect] {
        let now = reading()
        return Self.evaluate(before: before, after: now.sample, hidIdleSeconds: now.hidIdle)
    }
}
