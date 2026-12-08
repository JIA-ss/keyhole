import Foundation
import KeyholeCore

/// One accepted input message, after policy (gate B), waiting for confinement and delivery.
public enum InputJob: Sendable, Equatable {
    case button(g: UInt32, x: Double, y: Double, button: Button, down: Bool, count: Int, flags: EventFlags)
    case move(g: UInt32, x: Double, y: Double, flags: EventFlags, mayHover: Bool)
    /// Deltas already in CoreGraphics sign convention.
    case wheel(g: UInt32, x: Double, y: Double, dx: Int32, dy: Int32, flags: EventFlags)
    /// `vk` is the key code to post (resolved under the Mac's layout); `intent` is what policy saw.
    case key(vk: UInt16, down: Bool, intent: KeyIntent, flags: EventFlags, isRepeat: Bool)
    case text(TextPlan)
    /// An upload paste (docs/transfer.md T6.2). The request and its completion wait in the router's
    /// ticket table under this number.
    case paste(ticket: UInt64)

    public var noteKind: NoteKind {
        switch self {
        case .button, .move, .wheel: return .pointer
        case .key: return .key
        case .text: return .text
        case .paste: return .paste
        }
    }

    var budgetKind: InputJobKind {
        switch self {
        case .text(let plan): return .text(units: plan.units.count)
        case .paste: return .paste
        default: return .event
        }
    }
}

/// The bounded job queue between the `net` queue (which accepts) and the `input` queue (which
/// delivers): 64 pending pointer/key jobs, 8192 pending text units, a TTL per job and an epoch that
/// a flush bumps (design 9.1). Thread-safe; the logic is Core's `InputJobQueue`.
public final class InputQueue: @unchecked Sendable {
    public typealias Job = InputJobQueue<InputJob>.Job

    private let lock = NSLock()
    private var queue = InputJobQueue<InputJob>()

    public init() {}

    public func enqueue(_ job: InputJob, now: TimeInterval) -> InputBudget.Admission {
        lock.lock()
        defer { lock.unlock() }
        return queue.enqueue(job, kind: job.budgetKind, now: now)
    }

    /// Queues a button up or key up; never refused (see `InputJobQueue.enqueueRelease`).
    public func enqueueRelease(_ job: InputJob, now: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        queue.enqueueRelease(job, now: now)
    }

    public func next(now: TimeInterval) -> InputJobQueue<InputJob>.Next {
        lock.lock()
        defer { lock.unlock() }
        return queue.next(now: now)
    }

    /// `true` while `job` belongs to the current epoch. Checked again immediately before every post
    /// and between text chunks.
    public func isCurrent(_ job: Job) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return queue.isCurrent(job)
    }

    /// Bumps the epoch and drops everything pending. Returns how many jobs were dropped.
    @discardableResult
    public func flush() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return queue.flush()
    }

    public var epoch: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return queue.epoch
    }

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return queue.count
    }

    public var overflowTotal: Int {
        lock.lock()
        defer { lock.unlock() }
        return queue.budget.overflowTotal
    }
}
