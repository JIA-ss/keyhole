import Foundation

/// Exponentially weighted ack delay: `ewma = 0.75 * ewma + 0.25 * d` (design 7.3).
public struct AckDelayEstimator: Sendable, Equatable {
    /// Milliseconds; `nil` before the first sample.
    public private(set) var ewmaMs: Double?

    public init() {}

    public mutating func add(delayMs: Double) {
        guard delayMs.isFinite, delayMs >= 0 else { return }
        if let e = ewmaMs {
            ewmaMs = 0.75 * e + 0.25 * delayMs
        } else {
            ewmaMs = delayMs
        }
    }

    public mutating func reset() {
        ewmaMs = nil
    }
}

/// AIMD bitrate and frame-rate decisions, run every 500 ms on the controller's estimate
/// (design 7.3). Thresholds are unverified until the throttled-proxy test.
///
/// - `ewma > 300 ms` or more than 20 unacked frames: bitrate x 0.7 (floor 300 kbps); at the floor,
///   halve the delivered fps (minimum 5).
/// - `ewma < 150 ms` for 3 s: restore fps first (doubling), then add 5% of the ceiling per step up to
///   the configured bitrate.
public struct RateAdapt: Sendable, Equatable {
    public struct Target: Sendable, Equatable {
        public var kbps: Int
        public var fps: Int
    }

    public static let stepInterval: TimeInterval = 0.5
    public static let congestedDelayMs = 300.0
    public static let congestedUnacked = 20
    public static let clearDelayMs = 150.0
    public static let clearHold: TimeInterval = 3
    public static let floorKbps = 300
    public static let minFps = 5

    /// The configured or `set` bitrate and frame rate: where recovery ends.
    public private(set) var ceiling: Target
    public private(set) var current: Target
    private var clearSince: TimeInterval?

    public init(ceilingKbps: Int, fps: Int) {
        let c = Target(kbps: max(RateAdapt.floorKbps, ceilingKbps), fps: max(RateAdapt.minFps, fps))
        ceiling = c
        current = c
    }

    /// Changes the ceiling (owner limits or a controller `set`). The current target is clamped to it.
    public mutating func setCeiling(kbps: Int, fps: Int) {
        ceiling = Target(kbps: max(RateAdapt.floorKbps, kbps), fps: max(RateAdapt.minFps, fps))
        current.kbps = min(current.kbps, ceiling.kbps)
        current.fps = min(current.fps, ceiling.fps)
    }

    /// One 500 ms step. Returns the new target when it changed.
    /// - Parameters:
    ///   - ewmaMs: the ack-delay estimate, `nil` when there is none yet (no change is made).
    ///   - unacked: frames sent and not acknowledged.
    public mutating func step(ewmaMs: Double?, unacked: Int, now: TimeInterval) -> Target? {
        let before = current
        let congested = (ewmaMs ?? 0) > RateAdapt.congestedDelayMs || unacked > RateAdapt.congestedUnacked
        if congested {
            clearSince = nil
            if current.kbps > RateAdapt.floorKbps {
                current.kbps = max(RateAdapt.floorKbps, Int((Double(current.kbps) * 0.7).rounded()))
            } else if current.fps > RateAdapt.minFps {
                current.fps = max(RateAdapt.minFps, current.fps / 2)
            }
        } else if let ewmaMs, ewmaMs < RateAdapt.clearDelayMs {
            if clearSince == nil { clearSince = now }
            if let since = clearSince, now - since >= RateAdapt.clearHold {
                if current.fps < ceiling.fps {
                    current.fps = min(ceiling.fps, current.fps * 2)
                } else if current.kbps < ceiling.kbps {
                    let stepKbps = max(1, Int((Double(ceiling.kbps) * 0.05).rounded()))
                    current.kbps = min(ceiling.kbps, current.kbps + stepKbps)
                }
            }
        } else {
            // Between the thresholds, or no estimate: hold, and restart the "clear" timer.
            clearSince = nil
        }
        return current == before ? nil : current
    }

    /// Default bitrate: `clamp(round(w*h*fps*0.045/1000), 800, 12000)` kbps, capped by `maxKbps`.
    public static func defaultKbps(width: Int, height: Int, fps: Int, maxKbps: Int) -> Int {
        let raw = (Double(width) * Double(height) * Double(fps) * 0.045 / 1000).rounded()
        let clamped = min(max(raw, 800), 12000)
        return min(Int(clamped), max(RateAdapt.floorKbps, maxKbps))
    }
}
