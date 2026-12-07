import Foundation

/// Why a cumulative ack was refused (`bad_msg`).
public enum AckError: Error, Sendable, Equatable {
    /// Acknowledges a frame that was never sent.
    case beyondLastSent
    /// Lower than an earlier ack.
    case backwards
    /// Nothing has been sent yet.
    case nothingSent
}

/// Validation of cumulative acks: `ack N` acknowledges every frame with seq <= N (modulo 2^32); it
/// must not exceed the last sent seq nor go backwards (design 5.4).
public struct AckWindow: Sendable, Equatable {
    /// Seq of the last frame sent; `nil` before the first.
    public private(set) var lastSent: UInt32?
    /// Highest seq acknowledged so far; before any ack, the seq just before the first frame sent.
    private var ackedThrough: UInt32 = 0
    public private(set) var hasAck = false

    public init() {}

    public mutating func sent(_ seq: UInt32) {
        if lastSent == nil { ackedThrough = seq &- 1 }
        lastSent = seq
    }

    /// Highest seq acknowledged so far, `nil` before the first ack.
    public var lastAcked: UInt32? { hasAck ? ackedThrough : nil }

    /// Frames sent and not yet acknowledged.
    public var unacked: Int {
        guard let lastSent else { return 0 }
        return max(0, SeqMath.distance(lastSent, ackedThrough))
    }

    /// Applies an ack. Returns how many frames it newly acknowledged (0 for a repeat).
    public mutating func ack(_ seq: UInt32) -> Result<Int, AckError> {
        guard let lastSent else { return .failure(.nothingSent) }
        guard SeqMath.distance(seq, lastSent) <= 0 else { return .failure(.beyondLastSent) }
        let delta = SeqMath.distance(seq, ackedThrough)
        // Before the first ack, `ackedThrough` names the seq before the first frame, which was never
        // sent and cannot be acknowledged.
        guard delta >= (hasAck ? 0 : 1) else { return .failure(.backwards) }
        ackedThrough = seq
        hasAck = true
        return .success(delta)
    }
}

/// JPEG delivery: at most 2 frames beyond the cumulative ack; otherwise the tick is skipped
/// (design 7.3).
public struct JPEGFlow: Sendable, Equatable {
    public let window: Int
    public private(set) var acks = AckWindow()

    public init(window: Int = WireLimits.jpegAckWindow) {
        self.window = max(1, window)
    }

    /// `true` when another frame may be sent now.
    public var canSend: Bool { acks.unacked < window }

    public mutating func sent(_ seq: UInt32) {
        acks.sent(seq)
    }

    public mutating func ack(_ seq: UInt32) -> Result<Int, AckError> {
        acks.ack(seq)
    }
}

/// H.264 delivery state of one client: ack-delay samples and the backstop (design 7.3).
///
/// Backstop: above 512 KiB pending or 45 unacked frames the client is stopped and marked `needKey`;
/// it resumes with an IDR, at most once per 2 s.
public struct H264Flow: Sendable {
    public enum Decision: Sendable, Equatable {
        /// Send the frame.
        case send
        /// Do not send; the client is stopped (or was just stopped) and needs a keyframe to resume.
        case hold
        /// The client may resume: request a keyframe and send nothing until one is available.
        case resumeWithKey
    }

    public let maxPendingBytes: Int
    public let maxUnacked: Int
    public let resumeInterval: TimeInterval

    public private(set) var acks = AckWindow()
    /// The next frame sent to this client must be a keyframe.
    public private(set) var needKey = true
    public private(set) var stopped = false
    private var lastResume: TimeInterval?
    private var sentAt: [TimeInterval]
    private var sentSeq: [UInt32?]

    public init(maxPendingBytes: Int = WireLimits.h264MaxPendingBytes, maxUnacked: Int = WireLimits.h264MaxUnackedFrames,
                resumeInterval: TimeInterval = WireLimits.flowResumeMinInterval, ring: Int = WireLimits.ackDelayRing) {
        self.maxPendingBytes = maxPendingBytes
        self.maxUnacked = maxUnacked
        self.resumeInterval = resumeInterval
        sentAt = [TimeInterval](repeating: 0, count: max(1, ring))
        sentSeq = [UInt32?](repeating: nil, count: max(1, ring))
    }

    public var unacked: Int { acks.unacked }

    /// Decides whether a frame may go to this client.
    /// - Parameters:
    ///   - isKey: the frame at hand is a keyframe.
    ///   - pendingBytes: bytes handed to the socket whose write has not completed.
    public mutating func decide(isKey: Bool, pendingBytes: Int, now: TimeInterval) -> Decision {
        let over = pendingBytes > maxPendingBytes || acks.unacked > maxUnacked
        if stopped {
            if over { return .hold }
            if let last = lastResume, now - last < resumeInterval { return .hold }
            stopped = false
            needKey = true
            lastResume = now
        } else if over {
            stopped = true
            needKey = true
            return .hold
        }
        if needKey, !isKey { return .resumeWithKey }
        return .send
    }

    /// Records that a frame was sent.
    public mutating func sent(seq: UInt32, isKey: Bool, now: TimeInterval) {
        acks.sent(seq)
        if isKey { needKey = false }
        let slot = Int(seq % UInt32(sentAt.count))
        sentAt[slot] = now
        sentSeq[slot] = seq
    }

    /// Marks that the client must get a keyframe next (join, `idr`, config change, resume from pause).
    public mutating func requireKey() {
        needKey = true
    }

    /// Applies a cumulative ack. On success returns the delay in milliseconds between sending frame
    /// `seq` and now, or `nil` when that send time is no longer in the ring.
    public mutating func ack(_ seq: UInt32, now: TimeInterval) -> Result<Double?, AckError> {
        switch acks.ack(seq) {
        case .failure(let e):
            return .failure(e)
        case .success:
            let slot = Int(seq % UInt32(sentAt.count))
            guard sentSeq[slot] == seq else { return .success(nil) }
            return .success(max(0, (now - sentAt[slot]) * 1000))
        }
    }
}
