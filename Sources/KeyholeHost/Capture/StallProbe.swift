import Foundation
import CoreVideo
import ScreenCaptureKit
import KeyholeCore

/// Detects a stream that silently stopped delivering (design 6.4): one screenshot through the same
/// filter and configuration is compared with the last streamed frame by a 32x32 luma hash; a
/// difference means the stream is stale and has to be restarted.
///
/// Limits: single flight, at most one probe per 5 s, at most 3 probe-triggered restarts per
/// 10 minutes. The policy part is a value type so it can be tested without a screen.
public struct StallPolicy: Sendable, Equatable {
    public static let silence: TimeInterval = 10
    /// A stream that reports it runs delivers samples at the frame rate, idle ones included. One
    /// that delivered none after this long is restarted without a probe: there is nothing to
    /// compare a screenshot with. (Seen after `SCStreamError` -3805 during a start: the next
    /// stream starts without an error and stays silent.)
    public static let firstSampleTimeout: TimeInterval = 2
    public static let minInterval: TimeInterval = 5
    public static let maxRestarts = 3
    public static let restartWindow: TimeInterval = 600

    private var lastProbe: TimeInterval?
    private var restarts: [TimeInterval] = []
    public private(set) var inFlight = false

    public init() {}

    /// Whether to probe now: a client is watching, the stream claims to run, and no sample of any
    /// status arrived for 10 s.
    public mutating func shouldProbe(now: TimeInterval, watching: Bool, running: Bool, lastSampleAt: TimeInterval?,
                                     runningSince: TimeInterval?) -> Bool {
        guard watching, running, !inFlight else { return false }
        if let lastProbe, now - lastProbe < StallPolicy.minInterval { return false }
        let reference = max(lastSampleAt ?? 0, runningSince ?? 0)
        guard reference > 0, now - reference >= StallPolicy.silence else { return false }
        lastProbe = now
        inFlight = true
        return true
    }

    /// Whether a running stream never delivered anything.
    public func neverDelivered(now: TimeInterval, watching: Bool, running: Bool, lastSampleAt: TimeInterval?,
                               runningSince: TimeInterval?) -> Bool {
        guard watching, running, let runningSince, now - runningSince >= StallPolicy.firstSampleTimeout else { return false }
        return (lastSampleAt ?? -.infinity) < runningSince
    }

    public mutating func finished() {
        inFlight = false
    }

    /// Records a probe-triggered restart. Returns `false` when the budget of 3 per 10 minutes is
    /// spent: the caller then reports `capture: failed` instead of restarting again.
    public mutating func allowRestart(now: TimeInterval) -> Bool {
        restarts.removeAll { now - $0 > StallPolicy.restartWindow }
        guard restarts.count < StallPolicy.maxRestarts else { return false }
        restarts.append(now)
        return true
    }
}

public enum StallVerdict: Equatable {
    /// The screenshot shows what the stream last delivered.
    case same
    /// The picture changed and the stream did not say so.
    case stale
    /// No comparison was possible (no stored frame, masked frame, screenshot failed).
    case unknown
}

public final class StallProbe {
    private let shim: SCKShim

    public init(shim: SCKShim) {
        self.shim = shim
    }

    /// Takes the screenshot and compares it with `reference`, the luma hash of the stored frame.
    public func run(filter: SCContentFilter, configuration: SCStreamConfiguration, reference: [UInt8]?, queue: DispatchQueue,
                    completion: @escaping (StallVerdict) -> Void) {
        guard let reference else {
            queue.async { completion(.unknown) }
            return
        }
        shim.screenshot(filter: filter, configuration: configuration, queue: queue) { result in
            switch result {
            case .failure:
                completion(.unknown)
            case .success(let buffer):
                completion(FrameStore.hashesDiffer(FrameStore.lumaHash(buffer), reference) ? .stale : .same)
            }
        }
    }
}
