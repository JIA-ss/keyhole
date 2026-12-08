import Foundation

/// Login throttling (design 10.3). Owned by the `net` queue; never touched from `auth`.
///
/// `now` is **wall-clock** seconds since 1970 in this type, because the daily lane is persisted in
/// `limiter.json` and must mean the same thing after a restart.
///
/// | Lane | Rule |
/// |---|---|
/// | Per client key (no valid device cookie) | 5 consecutive failures lock the key 30 s, doubling to 1 h; success resets |
/// | Global untrusted | more than 20 failures in 10 min lock all cookie-less logins for 5 min, doubling to 1 h |
/// | Daily untrusted | at most 200 failed cookie-less attempts per rolling 24 h |
/// | Device | own bucket (5 failures -> 30 s, doubling); immune to key, global and daily locks; 10 consecutive failures revoke the device id |
/// | Verification queue | at most 4 pending PBKDF2 jobs |
///
/// Once a key or device is past its 5th consecutive failure, every further failure locks it again for
/// twice as long; only a success resets the count. The rolling 24 h window is kept in hourly buckets,
/// so a failure stops counting between 23 and 24 hours after it happened.
public struct LoginLimiter: Sendable {
    public struct Limits: Sendable, Equatable {
        public var keyFailures = 5
        public var keyLockBase: TimeInterval = 30
        public var lockMax: TimeInterval = 3600
        public var globalFailures = 20
        public var globalWindow: TimeInterval = 600
        public var globalLockBase: TimeInterval = 300
        public var dailyFailures = 200
        public var deviceFailures = 5
        public var deviceRevokeFailures = 10
        /// New device ids one client key may be given per rolling 24 h. Each id is a limiter lane
        /// with its own failure budget, so the supply must be bounded.
        public var deviceIdsPerKeyPerDay = 16
        public var tableCapacity = 4096
        public var maxPendingVerifications = 4
        public init() {}
    }

    /// Which bucket a login attempt belongs to.
    public enum Lane: Sendable, Equatable {
        /// No valid device cookie: keyed by client address.
        case key(ClientKey)
        /// A valid device cookie with this device id.
        case device(String)
    }

    public enum LockKind: String, Sendable, Equatable {
        case key, global, daily, device
    }

    public enum Decision: Sendable, Equatable {
        case allow
        /// Refuse with `429` and `Retry-After: ceil(retryAfter)`.
        case locked(retryAfter: TimeInterval, by: LockKind)

        public var isAllowed: Bool { self == .allow }

        /// Whole seconds for the `Retry-After` header, at least 1.
        public var retryAfterSeconds: Int? {
            if case .locked(let t, _) = self { return max(1, Int(t.rounded(.up))) }
            return nil
        }
    }

    public struct FailureResult: Sendable, Equatable {
        /// A lock that this failure started.
        public var lock: LockKind?
        /// The device id was revoked by this failure; clear the device cookie.
        public var deviceRevoked = false
    }

    /// What survives a restart (`limiter.json`).
    public struct Persisted: Codable, Sendable, Equatable {
        public struct Bucket: Codable, Sendable, Equatable {
            /// Hours since 1970.
            public var h: Int
            public var n: Int
        }
        public var v = 1
        public var daily: [Bucket] = []
        public var denylist: [String] = []
        public init() {}
    }

    private struct Entry: Sendable {
        var failures = 0
        var level = 0
        var lockedUntil: TimeInterval = 0
        var lastSeen: TimeInterval = 0
    }

    public let limits: Limits
    private var keys: [ClientKey: Entry] = [:]
    private var devices: [String: Entry] = [:]
    private var globalFailures: [TimeInterval] = []
    private var globalLockedUntil: TimeInterval = 0
    private var globalLevel = 0
    private var daily: [Int: Int] = [:]
    /// Times at which each client key was given a new device id (rolling 24 h).
    private var deviceIssues: [ClientKey: [TimeInterval]] = [:]
    public private(set) var denylist = DeviceDenylist()
    public private(set) var pendingVerifications = 0

    public init(limits: Limits = Limits(), restoring persisted: Persisted? = nil) {
        self.limits = limits
        if let persisted, persisted.v == 1 {
            for b in persisted.daily.suffix(48) where b.n > 0 && b.h >= 0 {
                daily[b.h, default: 0] += min(b.n, 1_000_000)
            }
            for id in persisted.denylist.suffix(DeviceDenylist.capacity) { denylist.add(id) }
        }
    }

    /// The state to write to `limiter.json`.
    public var persisted: Persisted {
        var p = Persisted()
        p.daily = daily.keys.sorted().map { Persisted.Bucket(h: $0, n: daily[$0] ?? 0) }
        p.denylist = denylist.ids
        return p
    }

    // MARK: Decisions

    private static func hour(_ now: TimeInterval) -> Int { Int((now / 3600).rounded(.down)) }

    private mutating func pruneDaily(now: TimeInterval) {
        let current = LoginLimiter.hour(now)
        // A clock that stepped backwards must not leave buckets "in the future" that never expire.
        daily = daily.filter { $0.key > current - 24 && $0.key <= current }
    }

    private func dailyCount(now: TimeInterval) -> Int {
        let current = LoginLimiter.hour(now)
        return daily.reduce(0) { $0 + (($1.key > current - 24 && $1.key <= current) ? $1.value : 0) }
    }

    /// Failed cookie-less attempts counted in the current rolling day.
    public func dailyFailureCount(now: TimeInterval) -> Int { dailyCount(now: now) }

    /// Whether an attempt in `lane` may proceed to password verification. Locked requests are
    /// rejected without queuing a PBKDF2 job.
    public mutating func check(_ lane: Lane, now: TimeInterval) -> Decision {
        switch lane {
        case .device(let id):
            if let e = devices[id], e.lockedUntil > now {
                return .locked(retryAfter: e.lockedUntil - now, by: .device)
            }
            return .allow
        case .key(let key):
            pruneDaily(now: now)
            var best: (TimeInterval, LockKind)?
            func consider(_ t: TimeInterval, _ kind: LockKind) {
                if t > 0, best == nil || t > best!.0 { best = (t, kind) }
            }
            if dailyCount(now: now) >= limits.dailyFailures {
                let current = LoginLimiter.hour(now)
                let oldest = daily.keys.filter { $0 > current - 24 && $0 <= current }.min() ?? current
                consider(TimeInterval(oldest + 24) * 3600 - now, .daily)
            }
            consider(globalLockedUntil - now, .global)
            if let e = keys[key] { consider(e.lockedUntil - now, .key) }
            if let best { return .locked(retryAfter: best.0, by: best.1) }
            return .allow
        }
    }

    private func lockDuration(base: TimeInterval, level: Int) -> TimeInterval {
        min(limits.lockMax, base * pow(2, Double(min(level, 20))))
    }

    /// Records a wrong password.
    public mutating func recordFailure(_ lane: Lane, now: TimeInterval) -> FailureResult {
        var result = FailureResult()
        switch lane {
        case .device(let id):
            var e = devices[id] ?? Entry()
            e.failures += 1
            e.lastSeen = now
            if e.failures >= limits.deviceRevokeFailures {
                devices[id] = nil
                denylist.add(id)
                result.deviceRevoked = true
                result.lock = .device
                return result
            }
            if e.failures >= limits.deviceFailures {
                e.lockedUntil = now + lockDuration(base: limits.keyLockBase, level: e.level)
                e.level += 1
                result.lock = .device
            }
            store(&devices, id, e, now: now)
        case .key(let key):
            var e = keys[key] ?? Entry()
            e.failures += 1
            e.lastSeen = now
            if e.failures >= limits.keyFailures {
                e.lockedUntil = now + lockDuration(base: limits.keyLockBase, level: e.level)
                e.level += 1
                result.lock = .key
            }
            store(&keys, key, e, now: now)

            // Global lane.
            if globalLockedUntil > 0, now - globalLockedUntil > limits.lockMax { globalLevel = 0 }
            globalFailures.removeAll { now - $0 >= limits.globalWindow || $0 > now }
            globalFailures.append(now)
            if globalFailures.count > limits.globalFailures {
                globalLockedUntil = now + lockDuration(base: limits.globalLockBase, level: globalLevel)
                globalLevel += 1
                globalFailures.removeAll()
                result.lock = .global
            }

            // Daily lane.
            pruneDaily(now: now)
            daily[LoginLimiter.hour(now), default: 0] += 1
            if dailyCount(now: now) >= limits.dailyFailures { result.lock = .daily }
        }
        return result
    }

    /// Records a correct password: resets the lane's consecutive-failure count and backoff level.
    public mutating func recordSuccess(_ lane: Lane, now: TimeInterval) {
        switch lane {
        case .device(let id): devices[id] = nil
        case .key(let key): keys[key] = nil
        }
    }

    /// Whether a login from `key` that succeeded without a device marker may be given a new device
    /// id, and counts it. Past the daily cap the login still succeeds; it just gets no marker, so its
    /// next attempts stay in the client-key lane.
    public mutating func allowNewDevice(for key: ClientKey, now: TimeInterval) -> Bool {
        var times = (deviceIssues[key] ?? []).filter { now - $0 < 86400 && $0 <= now }
        guard times.count < limits.deviceIdsPerKeyPerDay else {
            deviceIssues[key] = times
            return false
        }
        if deviceIssues[key] == nil, deviceIssues.count >= limits.tableCapacity {
            // Bounded table: forget the key whose last issue is the oldest.
            if let victim = deviceIssues.min(by: { ($0.value.last ?? 0) < ($1.value.last ?? 0) })?.key {
                deviceIssues[victim] = nil
            }
        }
        times.append(now)
        deviceIssues[key] = times
        return true
    }

    /// Inserts with an LRU bound. Entries that are not locked are evicted first, so flooding the
    /// table with new keys does not release an existing lock early.
    private func store<K: Hashable>(_ table: inout [K: Entry], _ key: K, _ entry: Entry, now: TimeInterval) {
        if table[key] == nil, table.count >= limits.tableCapacity {
            let unlocked = table.filter { $0.value.lockedUntil <= now }
            let pool = unlocked.isEmpty ? table : unlocked
            if let victim = pool.min(by: { $0.value.lastSeen < $1.value.lastSeen })?.key {
                table[victim] = nil
            }
        }
        table[key] = entry
    }

    /// Clears every lock and counter (`keyhole unlock-logins`, the status item). The device denylist
    /// stays: a revoked marker is never trusted again.
    public mutating func unlockAll() {
        keys.removeAll()
        devices.removeAll()
        globalFailures.removeAll()
        globalLockedUntil = 0
        globalLevel = 0
        daily.removeAll()
        deviceIssues.removeAll()
    }

    /// Number of client keys currently tracked.
    public var trackedKeyCount: Int { keys.count }

    // MARK: Verification queue

    /// Reserves one of the 4 PBKDF2 slots. `false` means answer `429`.
    public mutating func beginVerification() -> Bool {
        guard pendingVerifications < limits.maxPendingVerifications else { return false }
        pendingVerifications += 1
        return true
    }

    public mutating func endVerification() {
        pendingVerifications = max(0, pendingVerifications - 1)
    }
}
