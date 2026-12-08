import Foundation

/// Exponentially weighted ack delay: `ewma = 0.75 * ewma + 0.25 * d` (design 7.3), and the lowest
/// delay seen on this connection in the recent past.
///
/// An ack delay is the round trip of the path plus whatever was queued in front of the frame. Only
/// the second part says anything about congestion: a healthy path with a 240 ms round trip is not
/// congested, and one that is never below 150 ms must still be able to recover. `queueMs` is the
/// estimate with the path's own delay taken out, and it is what rate adaptation is run on.
public struct AckDelayEstimator: Sendable, Equatable {
    /// Milliseconds; `nil` before the first sample.
    public private(set) var ewmaMs: Double?
    /// Samples taken so far. A reader that remembers the count can tell whether the estimate is
    /// newer than the one it acted on.
    public private(set) var samples: UInt64 = 0

    /// How long one minimum is kept, and how many of them (the base is the lowest of these): a
    /// path that became longer (Wi-Fi to cellular on the same connection) is accepted as the new
    /// base after `baseBuckets * baseBucketSeconds`.
    public static let baseBucketSeconds: TimeInterval = 30
    public static let baseBuckets = 4
    private var minima: [Double] = []
    private var bucketStart: TimeInterval?

    public init() {}

    /// The lowest delay of the recent past: the path with nothing queued.
    public var baseMs: Double? { minima.min() }

    /// The estimate above the base, never negative; `nil` before the first sample.
    public var queueMs: Double? {
        guard let ewmaMs, let baseMs else { return nil }
        return max(0, ewmaMs - baseMs)
    }

    /// - Parameter now: monotonic seconds; without it the base is the lowest sample ever taken.
    public mutating func add(delayMs: Double, now: TimeInterval? = nil) {
        guard delayMs.isFinite, delayMs >= 0 else { return }
        samples &+= 1
        if let e = ewmaMs {
            ewmaMs = 0.75 * e + 0.25 * delayMs
        } else {
            ewmaMs = delayMs
        }
        if let now, let start = bucketStart, now - start >= AckDelayEstimator.baseBucketSeconds {
            bucketStart = now
            minima.append(delayMs)
            if minima.count > AckDelayEstimator.baseBuckets { minima.removeFirst(minima.count - AckDelayEstimator.baseBuckets) }
        } else if minima.isEmpty {
            bucketStart = now
            minima = [delayMs]
        } else {
            minima[minima.count - 1] = min(minima[minima.count - 1], delayMs)
        }
    }

    public mutating func reset() {
        ewmaMs = nil
        minima = []
        bucketStart = nil
    }
}

/// AIMD bitrate and frame-rate decisions, run every 500 ms on the controller's estimate
/// (design 7.3). The delay it is given is `AckDelayEstimator.queueMs`: the ack delay above the
/// path's own round trip, so the thresholds mean "queued", not "far away".
///
/// - delay > 300 ms or more than 20 unacked frames: bitrate x 0.7 (floor 300 kbps, or the lower owner ceiling); at the floor,
///   halve the delivered fps (minimum 5).
/// - delay < 150 ms for 3 s: restore fps first (doubling), then add 5% of the ceiling per step up to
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
        let c = Target(kbps: max(WireLimits.kbpsRange.lowerBound, ceilingKbps), fps: max(RateAdapt.minFps, fps))
        ceiling = c
        current = c
    }

    /// Changes the ceiling (owner limits or a controller `set`). The current target is clamped to it.
    public mutating func setCeiling(kbps: Int, fps: Int) {
        ceiling = Target(kbps: max(WireLimits.kbpsRange.lowerBound, kbps), fps: max(RateAdapt.minFps, fps))
        current.kbps = min(current.kbps, ceiling.kbps)
        current.fps = min(current.fps, ceiling.fps)
    }

    /// One 500 ms step. Returns the new target when it changed.
    /// - Parameters:
    ///   - ewmaMs: the queueing-delay estimate; `nil` when there is none, or none newer than the
    ///     one of the previous step (the delay then says nothing; only `unacked` can cut the rate).
    ///   - unacked: frames sent and not acknowledged.
    public mutating func step(ewmaMs: Double?, unacked: Int, now: TimeInterval) -> Target? {
        let before = current
        let congested = (ewmaMs ?? 0) > RateAdapt.congestedDelayMs || unacked > RateAdapt.congestedUnacked
        if congested {
            clearSince = nil
            let floor = min(RateAdapt.floorKbps, ceiling.kbps)
            if current.kbps > floor {
                current.kbps = max(floor, Int((Double(current.kbps) * 0.7).rounded()))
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
        } else if ewmaMs != nil {
            // Between the thresholds: hold, and restart the "clear" timer.
            clearSince = nil
        }
        // No estimate: hold. The "clear" timer is left alone, so a sparse stream (a frame every
        // 600 ms: every other step has no new sample) can still recover.
        return current == before ? nil : current
    }

    /// Default bitrate: `clamp(round(w*h*fps*0.045/1000), 800, 12000)` kbps, capped by `maxKbps`.
    public static func defaultKbps(width: Int, height: Int, fps: Int, maxKbps: Int) -> Int {
        let raw = (Double(width) * Double(height) * Double(fps) * 0.045 / 1000).rounded()
        let clamped = min(max(raw, 800), 12000)
        return min(Int(clamped), max(WireLimits.kbpsRange.lowerBound, maxKbps))
    }
}
