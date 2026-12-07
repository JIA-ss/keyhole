import Foundation
import os

/// A value behind an unfair lock. The only way published state crosses queues (design section 4).
///
/// The box is a reference type so several queues can share one instance; the value itself must be
/// `Sendable`. Never call back into the same `Locked` from inside `withLock`.
public final class Locked<Value: Sendable>: Sendable {
    private let storage: OSAllocatedUnfairLock<Value>

    public init(_ value: Value) {
        storage = OSAllocatedUnfairLock(initialState: value)
    }

    /// A copy of the current value.
    public var value: Value {
        storage.withLockUnchecked { $0 }
    }

    public func set(_ newValue: Value) {
        storage.withLockUnchecked { $0 = newValue }
    }

    /// Runs `body` with exclusive access to the value.
    @discardableResult
    public func withLock<R>(_ body: (inout Value) throws -> R) rethrows -> R {
        try storage.withLockUnchecked { try body(&$0) }
    }

    /// Replaces the value and returns the previous one.
    @discardableResult
    public func exchange(_ newValue: Value) -> Value {
        storage.withLockUnchecked { old in
            let previous = old
            old = newValue
            return previous
        }
    }
}
