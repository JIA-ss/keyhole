import Foundation

/// Identifies one accepted TCP connection inside `ConnectionAdmission`.
public typealias ConnectionID = UInt64

/// Connection pools, per-client caps and the eviction choice (design 5.1).
///
/// A connection is *unproven* until a request on it carried a valid session cookie. Direct peers stay
/// proven for the life of the connection. A trusted-proxy connection is shared by many clients, so it
/// counts as unproven only while it carries a request that has not shown a valid session; an idle
/// pooled proxy connection counts as nothing but one of the 128.
public struct ConnectionAdmission: Sendable {
    public struct Limits: Sendable, Equatable {
        public var total = WireLimits.maxConnections
        public var unproven = WireLimits.maxUnprovenConnections
        public var perClientUnproven = WireLimits.maxUnprovenPerClient
        public var webSockets = WireLimits.maxWSClients
        public init() {}
    }

    public enum AcceptDecision: Sendable, Equatable {
        /// Keep the connection. When `evict` is set, close that older unproven connection first.
        case accept(evict: ConnectionID?)
        /// Close the new connection at once.
        case reject(RejectReason)
    }

    public enum RejectReason: Sendable, Equatable {
        /// 128 connections and nothing can be evicted.
        case full
        /// The unproven pool is full and every member is mid-response.
        case unprovenFull
        /// This client key already holds 8 unproven connections.
        case perClient
    }

    private struct Entry: Sendable {
        var clientKey: ClientKey?
        var viaProxy: Bool
        var proven = false
        var requestActive = false
        var midResponse = false
        var isWebSocket = false
        var acceptedAt: TimeInterval
        var order: UInt64

        /// Counts against the unproven pool right now.
        var countsUnproven: Bool {
            if proven || isWebSocket { return false }
            return viaProxy ? requestActive : true
        }
    }

    public let limits: Limits
    private var entries: [ConnectionID: Entry] = [:]
    private var nextOrder: UInt64 = 0

    public init(limits: Limits = Limits()) {
        self.limits = limits
    }

    public var totalCount: Int { entries.count }
    public var unprovenCount: Int { entries.values.reduce(0) { $0 + ($1.countsUnproven ? 1 : 0) } }
    public var webSocketCount: Int { entries.values.reduce(0) { $0 + ($1.isWebSocket ? 1 : 0) } }

    public func unprovenCount(for key: ClientKey) -> Int {
        entries.values.reduce(0) { $0 + ($1.countsUnproven && $1.clientKey == key ? 1 : 0) }
    }

    /// The oldest unproven connection that is not in the middle of writing a response.
    private func evictionCandidate() -> ConnectionID? {
        entries.filter { $0.value.countsUnproven && !$0.value.midResponse }
            .min { $0.value.order < $1.value.order }?.key
    }

    /// Decides about a newly accepted connection.
    /// - Parameters:
    ///   - clientKey: the peer's key for a direct peer.
    ///   - viaProxy: the peer is a trusted proxy; the raw per-peer cap does not apply to it.
    public mutating func accept(id: ConnectionID, clientKey: ClientKey, viaProxy: Bool, now: TimeInterval) -> AcceptDecision {
        if !viaProxy, unprovenCount(for: clientKey) >= limits.perClientUnproven {
            return .reject(.perClient)
        }
        var evict: ConnectionID?
        let poolFull = !viaProxy && unprovenCount >= limits.unproven
        if entries.count >= limits.total || poolFull {
            guard let victim = evictionCandidate() else {
                return .reject(entries.count >= limits.total ? .full : .unprovenFull)
            }
            evict = victim
            entries[victim] = nil
        }
        nextOrder += 1
        entries[id] = Entry(clientKey: viaProxy ? nil : clientKey, viaProxy: viaProxy, acceptedAt: now, order: nextOrder)
        return .accept(evict: evict)
    }

    /// A request head was parsed on a trusted-proxy connection and its client key derived.
    /// Returns `false` when that client already holds its share of unproven connections
    /// (answer `429` and close), or when the unproven pool is full and nothing can be evicted.
    /// For direct connections this only marks the request active and returns `true`.
    public mutating func requestBegan(id: ConnectionID, clientKey: ClientKey) -> (allowed: Bool, evict: ConnectionID?) {
        guard var e = entries[id] else { return (false, nil) }
        guard e.viaProxy else {
            e.requestActive = true
            entries[id] = e
            return (true, nil)
        }
        if e.proven {
            // A new request on a pooled connection may belong to another client: start unproven again.
            e.proven = false
        }
        if unprovenCount(for: clientKey) >= limits.perClientUnproven { return (false, nil) }
        var evict: ConnectionID?
        if unprovenCount >= limits.unproven {
            let candidate = entries.filter { $0.key != id && $0.value.countsUnproven && !$0.value.midResponse }
                .min { $0.value.order < $1.value.order }?.key
            guard let victim = candidate else { return (false, nil) }
            evict = victim
            entries[victim] = nil
        }
        e.clientKey = clientKey
        e.requestActive = true
        entries[id] = e
        return (true, evict)
    }

    /// The current request carried a valid session cookie.
    public mutating func markProven(id: ConnectionID) {
        entries[id]?.proven = true
    }

    /// A response is being written (the connection must not be evicted) or has been flushed.
    public mutating func setMidResponse(id: ConnectionID, _ active: Bool) {
        entries[id]?.midResponse = active
    }

    /// The response was flushed and the connection is idle again.
    public mutating func requestEnded(id: ConnectionID) {
        guard var e = entries[id] else { return }
        e.requestActive = false
        e.midResponse = false
        if e.viaProxy {
            e.proven = false
            e.clientKey = nil
        }
        entries[id] = e
    }

    /// Tries to turn the connection into a WebSocket client. `false` when the client limit is
    /// reached (answer `503`).
    public mutating func upgradeToWebSocket(id: ConnectionID) -> Bool {
        guard var e = entries[id], !e.isWebSocket else { return false }
        guard webSocketCount < limits.webSockets else { return false }
        e.isWebSocket = true
        e.midResponse = false
        entries[id] = e
        return true
    }

    /// `true` when another WebSocket client could be admitted right now (`/api/status` answers `503`
    /// otherwise).
    public var hasWebSocketCapacity: Bool { webSocketCount < limits.webSockets }

    public mutating func remove(id: ConnectionID) {
        entries[id] = nil
    }

    public func contains(_ id: ConnectionID) -> Bool { entries[id] != nil }
}

/// Absolute deadlines of one HTTP connection (design 5.1). Pure arithmetic; the owner arms the timers.
public struct ConnectionDeadlines: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        /// Between requests.
        case idle(since: TimeInterval)
        /// First byte of a head arrived at `since`.
        case head(since: TimeInterval)
        /// Head completed at `since`; waiting for the body.
        case body(since: TimeInterval)
        /// Writing a response; `lastProgress` is when bytes were last accepted by the socket.
        case writing(lastProgress: TimeInterval)
    }

    public let viaProxy: Bool

    public init(viaProxy: Bool) {
        self.viaProxy = viaProxy
    }

    /// The moment at which the connection must be closed if the phase has not changed.
    public func deadline(for phase: Phase) -> TimeInterval {
        switch phase {
        case .idle(let since):
            return since + (viaProxy ? WireLimits.idleKeepAliveProxy : WireLimits.idleKeepAliveDirect)
        case .head(let since):
            return since + WireLimits.headDeadline
        case .body(let since):
            return since + WireLimits.bodyDeadline
        case .writing(let lastProgress):
            return lastProgress + WireLimits.writeStallDeadline
        }
    }

    public func isExpired(_ phase: Phase, now: TimeInterval) -> Bool {
        now >= deadline(for: phase)
    }
}
