import Foundation

/// Settle refreshes (design 7.1): after the last real frame (slot empty for 200 ms) and after every
/// forced keyframe, the stored frame is re-encoded 5 more times at 5 Hz with `REFRESH`, so the rate
/// controller can spend bits on a still picture. A real frame cancels the remaining refreshes.
public struct SettlePlan: Sendable, Equatable {
    public static let quietDelay: TimeInterval = 0.2
    public static let interval: TimeInterval = 0.2
    public static let refreshCount = 5

    public private(set) var remaining = 0
    private var nextAt: TimeInterval?

    public init() {}

    /// A real (content) frame was encoded: cancel what is left and start over 200 ms from now.
    public mutating func realFrame(now: TimeInterval) {
        remaining = SettlePlan.refreshCount
        nextAt = now + SettlePlan.quietDelay
    }

    /// A forced keyframe was encoded (join, `idr`, resume): schedule a full run after it.
    public mutating func forcedKeyframe(now: TimeInterval) {
        remaining = SettlePlan.refreshCount
        nextAt = now + SettlePlan.interval
    }

    /// Stops the run (capture stopped, no clients).
    public mutating func cancel() {
        remaining = 0
        nextAt = nil
    }

    /// When the next refresh is due, for arming a timer. `nil` when the run is over.
    public var nextDeadline: TimeInterval? {
        remaining > 0 ? nextAt : nil
    }

    /// Returns `true` when a refresh should be encoded now, and schedules the following one.
    /// Call from the pipeline timer; at most one refresh per call.
    public mutating func takeDue(now: TimeInterval) -> Bool {
        guard remaining > 0, let at = nextAt, now >= at else { return false }
        remaining -= 1
        if remaining > 0 {
            // Keep the 5 Hz cadence when the caller polls a little late; after a long stall start
            // a fresh interval instead of catching up in a burst.
            let onCadence = at + SettlePlan.interval
            nextAt = onCadence > now ? onCadence : now + SettlePlan.interval
        } else {
            nextAt = nil
        }
        return true
    }
}
