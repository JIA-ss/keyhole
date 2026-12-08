import Foundation
import CryptoKit

/// SHA-256 of a session token, hex. The server never keeps the token itself.
public struct SessionID: Sendable, Hashable {
    public let hex: String

    public init(token: String) {
        hex = Hex.encode(SHA256.hash(data: Data(token.utf8)))
    }
}

/// One login (design 10.4).
public struct Session: Sendable, Equatable {
    public let id: SessionID
    /// Short random label for logs and for `note.by`. Not derived from the token.
    public let logId: String
    /// The class the session was created in; it is valid for requests of that class only.
    public let requestClass: RequestClass
    public let clientKey: ClientKey
    public let created: TimeInterval
    public var lastUserActivity: TimeInterval
    /// Last accepted `ctl take`, for the one-per-10-s rule.
    public var lastTakeControl: TimeInterval?
}

/// In-memory session table, owned by the `net` queue.
///
/// Lifetime is enforced here, not by the cookie: absolute 12 h, idle 10 min. The idle timer is
/// refreshed only by `userActivity` (user-originated messages and page loads).
public struct SessionStore: Sendable {
    public enum EndReason: Sendable, Equatable {
        case expiredAbsolute
        case expiredIdle
        case revoked
        /// Removed to make room for a new login.
        case evicted
    }

    public struct Ended: Sendable, Equatable {
        public let session: Session
        public let reason: EndReason
    }

    public let maxSessions: Int
    public let absoluteLifetime: TimeInterval
    public let idleTimeout: TimeInterval

    private var sessions: [SessionID: Session] = [:]

    public init(maxSessions: Int = WireLimits.maxSessions,
                absoluteLifetime: TimeInterval = WireLimits.sessionAbsoluteLifetime,
                idleTimeout: TimeInterval = WireLimits.sessionIdleTimeout) {
        self.maxSessions = max(1, maxSessions)
        self.absoluteLifetime = absoluteLifetime
        self.idleTimeout = idleTimeout
    }

    public var count: Int { sessions.count }
    public var all: [Session] { sessions.values.sorted { $0.created < $1.created } }

    /// Sessions of one quota group share a cap of `maxSessions` and evict only each other.
    ///
    /// Cleartext sessions are earned with the LAN password, which is the weaker credential and gives
    /// view-only access; if they shared the table with the others, somebody who knows only that
    /// password could sign the owner out by logging in repeatedly.
    private static func quotaGroup(_ requestClass: RequestClass) -> Int {
        requestClass == .cleartext ? 1 : 0
    }

    /// Creates a session and returns the cookie token (32 random bytes, base64url, 43 characters).
    ///
    /// Expired sessions are swept first. When the quota group of `requestClass` is still full, its
    /// session that has been idle the longest is evicted so that the owner can always log in; it is
    /// returned in `ended` and its WebSockets must be closed with 4001. A session of the other group
    /// (main-password classes versus cleartext) is never evicted.
    public mutating func create(requestClass: RequestClass, clientKey: ClientKey, now: TimeInterval,
                                tokenBytes: [UInt8]? = nil) -> (token: String, session: Session, ended: [Ended]) {
        var ended = sweep(now: now)
        let group = SessionStore.quotaGroup(requestClass)
        while true {
            let peers = sessions.values.filter { SessionStore.quotaGroup($0.requestClass) == group }
            guard peers.count >= maxSessions,
                  let victim = peers.min(by: { ($0.lastUserActivity, $0.created) < ($1.lastUserActivity, $1.created) }) else { break }
            sessions[victim.id] = nil
            ended.append(Ended(session: victim, reason: .evicted))
        }
        let raw = tokenBytes ?? SecureRandom.bytes(32)
        precondition(raw.count == 32)
        let token = Base64URL.encode(raw)
        let session = Session(id: SessionID(token: token),
                              logId: "s-" + Hex.encode(SecureRandom.bytes(4)),
                              requestClass: requestClass, clientKey: clientKey,
                              created: now, lastUserActivity: now, lastTakeControl: nil)
        sessions[session.id] = session
        return (token, session, ended)
    }

    private func endReason(_ s: Session, now: TimeInterval) -> EndReason? {
        if now - s.created >= absoluteLifetime { return .expiredAbsolute }
        if now - s.lastUserActivity >= idleTimeout { return .expiredIdle }
        return nil
    }

    /// The live session for a cookie token presented on a request of `requestClass`.
    /// A token of another class, an unknown token and an expired session all return `nil`.
    public mutating func lookup(token: String, requestClass: RequestClass, now: TimeInterval) -> Session? {
        lookup(id: SessionID(token: token), requestClass: requestClass, now: now)
    }

    public mutating func lookup(id: SessionID, requestClass: RequestClass, now: TimeInterval) -> Session? {
        guard let s = sessions[id] else { return nil }
        if endReason(s, now: now) != nil {
            sessions[id] = nil
            return nil
        }
        guard s.requestClass == requestClass else { return nil }
        return s
    }

    /// `true` while the session exists and has not expired. Does not check the class; used for
    /// WebSockets, whose class was checked at the upgrade.
    public func isLive(id: SessionID, now: TimeInterval) -> Bool {
        guard let s = sessions[id] else { return false }
        return endReason(s, now: now) == nil
    }

    /// Refreshes the idle timer: a user-originated message (`m`, `b`, `w`, `k`, `text`, `ctl`,
    /// `act`, `ua`) or a page load. Never call it for `ping`, `ack` or status polls.
    public mutating func userActivity(id: SessionID, now: TimeInterval) {
        guard var s = sessions[id], endReason(s, now: now) == nil else { return }
        s.lastUserActivity = max(s.lastUserActivity, now)
        sessions[id] = s
    }

    /// Applies the one-`take`-per-10-s rule. Returns `true` and records the time when allowed.
    public mutating func allowTakeControl(id: SessionID, now: TimeInterval) -> Bool {
        guard var s = sessions[id], endReason(s, now: now) == nil else { return false }
        if let last = s.lastTakeControl, now - last < WireLimits.takeControlMinInterval { return false }
        s.lastTakeControl = now
        sessions[id] = s
        return true
    }

    @discardableResult
    public mutating func revoke(id: SessionID) -> Session? {
        sessions.removeValue(forKey: id)
    }

    @discardableResult
    public mutating func revoke(token: String) -> Session? {
        revoke(id: SessionID(token: token))
    }

    /// Removes every session (password change, "Disconnect all").
    @discardableResult
    public mutating func revokeAll() -> [Session] {
        let all = Array(sessions.values)
        sessions.removeAll()
        return all
    }

    /// Removes expired sessions and returns them, so their WebSockets can be closed with 4001.
    @discardableResult
    public mutating func sweep(now: TimeInterval) -> [Ended] {
        var ended: [Ended] = []
        for s in sessions.values {
            if let reason = endReason(s, now: now) {
                ended.append(Ended(session: s, reason: reason))
            }
        }
        for e in ended { sessions[e.session.id] = nil }
        return ended.sorted { $0.session.created < $1.session.created }
    }

    /// The earliest moment at which some session expires, for arming a timer.
    public func nextExpiry() -> TimeInterval? {
        sessions.values.map { min($0.created + absoluteLifetime, $0.lastUserActivity + idleTimeout) }.min()
    }
}
