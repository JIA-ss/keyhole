import Foundation

/// What a queued input job costs.
public enum InputJobKind: Sendable, Equatable {
    /// A pointer, wheel or key event: one of 64 slots.
    case event
    /// Text of this many UTF-16 units: counted against 8192 pending units.
    case text(units: Int)
    /// One upload paste (docs/transfer.md T6.2): one of the 64 slots, with the age limit of text.
    case paste
}

/// Bounded pending counts, staleness and overflow accounting of the input queue (design 5.6, 9.1).
///
/// Limits: 64 pending pointer/key jobs, 8192 pending text units; a job older than 1.5 s (text 5 s) at
/// dequeue is dropped; three overflows in 10 s close the connection with 1008.
public struct InputBudget: Sendable {
    public enum Admission: Sendable, Equatable {
        case accepted
        /// Refused: send `note input_overflow`. `close` is `true` on the third overflow in 10 s.
        case overflow(close: Bool)
    }

    public let maxJobs: Int
    public let maxTextUnits: Int

    public private(set) var pendingJobs = 0
    public private(set) var pendingTextUnits = 0
    public private(set) var overflowTotal = 0
    private var overflowTimes: [TimeInterval] = []

    public init(maxJobs: Int = WireLimits.maxPendingInputJobs, maxTextUnits: Int = WireLimits.maxPendingTextUnits) {
        self.maxJobs = maxJobs
        self.maxTextUnits = maxTextUnits
    }

    /// Reserves room for a job, or reports an overflow.
    public mutating func admit(_ kind: InputJobKind, now: TimeInterval) -> Admission {
        let fits: Bool
        switch kind {
        case .event, .paste: fits = pendingJobs < maxJobs
        case .text(let units): fits = units >= 0 && pendingTextUnits + units <= maxTextUnits
        }
        guard fits else {
            overflowTotal += 1
            overflowTimes.removeAll { now - $0 >= WireLimits.inputOverflowWindow || $0 > now }
            overflowTimes.append(now)
            return .overflow(close: overflowTimes.count >= WireLimits.inputOverflowLimit)
        }
        switch kind {
        case .event, .paste: pendingJobs += 1
        case .text(let units): pendingTextUnits += units
        }
        return .accepted
    }

    /// Returns the room of a job that left the queue (posted, dropped or flushed).
    public mutating func release(_ kind: InputJobKind) {
        switch kind {
        case .event, .paste: pendingJobs = max(0, pendingJobs - 1)
        case .text(let units): pendingTextUnits = max(0, pendingTextUnits - units)
        }
    }

    /// Forgets every pending job (queue flush). Overflow history is kept.
    public mutating func reset() {
        pendingJobs = 0
        pendingTextUnits = 0
    }

    /// `true` when a job enqueued at `enqueuedAt` is too old to deliver at `now`.
    public static func isStale(_ kind: InputJobKind, enqueuedAt: TimeInterval, now: TimeInterval) -> Bool {
        switch kind {
        case .event: return now - enqueuedAt > WireLimits.inputJobTTL
        case .text: return now - enqueuedAt > WireLimits.textJobTTL
        case .paste: return now - enqueuedAt > WireLimits.pasteJobTTL
        }
    }
}

/// The bounded FIFO behind the Host's `InputQueue`: jobs carry the input epoch they were accepted
/// under and are dropped at dequeue when the epoch moved on or the job went stale.
///
/// `Hub` bumps the epoch and flushes on pause, controller change, WebSocket close, session
/// revoke/expiry, "Disconnect all", password change and lock. A flush is followed by `releaseAll()`
/// on the grab and key state.
public struct InputJobQueue<Payload: Sendable>: Sendable {
    public struct Job: Sendable {
        public let epoch: UInt64
        public let kind: InputJobKind
        public let enqueuedAt: TimeInterval
        public let payload: Payload
        /// A release (button up, key up) of something an earlier job pressed: it took no slot of the
        /// budget and never goes stale. A flush still discards it, because a flush releases
        /// everything that is held by itself.
        public let isRelease: Bool
    }

    public enum DropReason: Sendable, Equatable {
        case staleEpoch
        case tooOld
    }

    public enum Next: Sendable {
        /// Deliver this job. Gate A is still re-checked by the caller immediately before the post.
        case job(Job)
        /// The job was discarded without delivery.
        case dropped(Job, DropReason)
        case empty
    }

    public private(set) var budget: InputBudget
    public private(set) var epoch: UInt64 = 0
    private var jobs: [Job] = []
    private var head = 0

    public init(budget: InputBudget = InputBudget()) {
        self.budget = budget
    }

    public var count: Int { jobs.count - head }
    public var isEmpty: Bool { count == 0 }

    /// Queues a job under the current epoch.
    public mutating func enqueue(_ payload: Payload, kind: InputJobKind, now: TimeInterval) -> InputBudget.Admission {
        let admission = budget.admit(kind, now: now)
        if admission == .accepted {
            jobs.append(Job(epoch: epoch, kind: kind, enqueuedAt: now, payload: payload, isRelease: false))
        }
        return admission
    }

    /// Queues the release of something that is pressed. It is always accepted: a full queue or an
    /// old job must not leave a key or a button held in the target (design 9.1). The caller queues a
    /// release only for a down it accepted before, so releases are bounded by the downs.
    public mutating func enqueueRelease(_ payload: Payload, now: TimeInterval) {
        jobs.append(Job(epoch: epoch, kind: .event, enqueuedAt: now, payload: payload, isRelease: true))
    }

    /// Takes the oldest job, deciding whether it may still be delivered.
    public mutating func next(now: TimeInterval) -> Next {
        guard head < jobs.count else { return .empty }
        let job = jobs[head]
        head += 1
        if head > 32, head * 2 > jobs.count {
            jobs.removeFirst(head)
            head = 0
        }
        if !job.isRelease { budget.release(job.kind) }
        if job.epoch != epoch { return .dropped(job, .staleEpoch) }
        if !job.isRelease, InputBudget.isStale(job.kind, enqueuedAt: job.enqueuedAt, now: now) { return .dropped(job, .tooOld) }
        return .job(job)
    }

    /// `true` when `job` was accepted under the epoch that is current now. The router calls this
    /// immediately before every post and between text chunks.
    public func isCurrent(_ job: Job) -> Bool {
        job.epoch == epoch
    }

    /// Bumps the epoch and discards everything pending. Returns how many jobs were discarded.
    @discardableResult
    public mutating func flush() -> Int {
        let discarded = count
        jobs.removeAll()
        head = 0
        budget.reset()
        epoch &+= 1
        return discarded
    }
}
