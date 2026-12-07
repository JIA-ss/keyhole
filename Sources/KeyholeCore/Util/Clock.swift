import Foundation

/// Injectable time source.
///
/// Conventions used across KeyholeCore:
/// - `now: TimeInterval` parameters are **monotonic seconds** unless a doc comment says "wall".
/// - Values with an `Ms` suffix are milliseconds.
/// - Only `LoginLimiter`, `DeviceCookie`, `Log` and `Audit` use wall-clock time, because their state or
///   output outlives the process.
///
/// Stateful value types take `now` as an argument instead of holding a clock, so they stay pure and can
/// be tested without one. The clock is read once per event by the queue that owns the state.
public protocol KeyholeClock: Sendable {
    /// Monotonic seconds since an arbitrary origin. Never goes backwards.
    func monotonic() -> TimeInterval
    /// Seconds since 1970-01-01T00:00:00Z.
    func wall() -> TimeInterval
}

extension KeyholeClock {
    /// Monotonic milliseconds; the unit of `captureTsMs` and `pong.s`.
    public func monotonicMs() -> Double { monotonic() * 1000 }
}

/// The real clock: `CLOCK_UPTIME_RAW` (does not advance during sleep) and the system wall clock.
public struct SystemClock: KeyholeClock {
    public init() {}

    public func monotonic() -> TimeInterval {
        TimeInterval(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000
    }

    public func wall() -> TimeInterval {
        Date().timeIntervalSince1970
    }
}

/// A clock that only moves when told to. Used by unit tests and by `--test-hooks` (fake clock advance).
public final class ManualClock: KeyholeClock {
    private struct State: Sendable {
        var monotonic: TimeInterval
        var wall: TimeInterval
    }

    private let state: Locked<State>

    public init(monotonic: TimeInterval = 1000, wall: TimeInterval = 1_800_000_000) {
        state = Locked(State(monotonic: monotonic, wall: wall))
    }

    public func monotonic() -> TimeInterval { state.value.monotonic }
    public func wall() -> TimeInterval { state.value.wall }

    /// Moves both clocks forward. Negative values are ignored: the monotonic clock never goes back.
    public func advance(by seconds: TimeInterval) {
        guard seconds > 0, seconds.isFinite else { return }
        state.withLock {
            $0.monotonic += seconds
            $0.wall += seconds
        }
    }

    /// Moves only the wall clock (an NTP step, a manual date change). May be negative.
    public func stepWall(by seconds: TimeInterval) {
        guard seconds.isFinite else { return }
        state.withLock { $0.wall += seconds }
    }
}

/// Cryptographically secure random bytes (`SecRandomCopyBytes`).
public enum SecureRandom {
    public static func bytes(_ count: Int) -> [UInt8] {
        precondition(count >= 0)
        guard count > 0 else { return [] }
        var out = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &out)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed")
        return out
    }
}

/// Version constants shared by the server, the CLI and the wire protocol.
public enum KeyholeVersion {
    /// Release version of this source tree.
    public static let string = "0.1.0"
    /// Wire protocol version (design section 5).
    public static let protocolVersion = 1
}
