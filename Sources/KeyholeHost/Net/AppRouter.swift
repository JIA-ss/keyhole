import Foundation
import KeyholeCore

/// Host check, routes, login/logout, the WebSocket upgrade and the status document (design 3.2, 5.1).
///
/// Runs on the `net` queue. The only work done elsewhere is PBKDF2 on the `auth` queue.
public final class AppRouter: HTTPWSServerDelegate {
    /// What a request is answered with.
    public enum Reply {
        case response(HTTPResponse)
        /// The handshake is valid and a client slot is reserved: write the `101` and attach to the Hub.
        case upgrade(accept: String, session: Session, requestClass: RequestClass, host: String)
    }

    /// The Host allowlist; with `--bind-all` its bind addresses are replaced when interfaces change.
    public var policy: HostPolicy
    private let config: Config
    private let assets: WebAssets
    private let targetIcon: Data?
    private let auth: AuthState
    private let hub: Hub
    private let queue: DispatchQueue
    private let clock: any KeyholeClock
    private let log: Log
    private let audit: AuditLog
    /// Set with `--test-hooks` only.
    public var hooks: TestHooks?

    public init(config: Config, policy: HostPolicy, assets: WebAssets, auth: AuthState, hub: Hub, queue: DispatchQueue,
                clock: any KeyholeClock, log: Log, audit: AuditLog, targetIcon: Data? = nil) {
        self.config = config
        self.policy = policy
        self.assets = assets
        self.targetIcon = targetIcon
        self.auth = auth
        self.hub = hub
        self.queue = queue
        self.clock = clock
        self.log = log
        self.audit = audit
    }

    // MARK: HTTPWSServerDelegate

    public func server(_ server: HTTPWSServer, peer: Peer, didReceive request: HTTPRequest) {
        handle(request, peer: peer.address, connection: peer.connectionID, gate: server) { [weak self, weak peer] reply in
            guard let self, let peer else { return }
            switch reply {
            case .response(let response):
                peer.respond(response)
            case .upgrade(let accept, let session, let requestClass, let host):
                let hub = self.hub
                let client = hub.attach(transport: peer, session: session, requestClass: requestClass, host: host)
                peer.upgrade(accept: accept,
                             onText: { [weak hub] text in hub?.received(text: text, from: client) },
                             onClose: { [weak hub] code in hub?.detached(client, code: code) })
            }
        }
    }

    public func serverTick(_ server: HTTPWSServer, now: TimeInterval) {
        tick(now: now)
    }

    /// Expires sessions and runs the Hub's timers.
    public func tick(now: TimeInterval) {
        let ended = auth.sessions.sweep(now: now)
        if !ended.isEmpty {
            for end in ended {
                audit.record(.sessionEnd(logId: end.session.logId, reason: .expired))
            }
            hub.endSessions(Set(ended.map(\.session.id)), why: .expired)
        }
        hub.tick(now: now)
    }

    // MARK: Password changes and owner controls

    /// `auth.json` changed on disk: takes effect at once (design 10.1). Every session is revoked and
    /// every WebSocket closed with 4001 / `bye password_changed`.
    public func passwordFileChanged(_ load: StateDirectory.AuthLoad) {
        switch load {
        case .loaded(let file):
            guard file != auth.auth else { return }
            auth.auth = file
        case .missing, .invalid:
            guard auth.auth != nil else { return }
            auth.auth = nil
            log.error("auth.json is missing or invalid; logins are refused until a password is set")
        }
        let revoked = auth.sessions.revokeAll()
        for session in revoked {
            audit.record(.sessionEnd(logId: session.logId, reason: .passwordChanged))
        }
        hub.endSessions(Set(revoked.map(\.id)), why: .passwordChanged)
        audit.record(.passwordChanged)
        log.info("password changed; sessions revoked", ["sessions": revoked.count])
    }

    /// `keyhole unlock-logins`: clears every limiter lock and counter.
    public func unlockLogins() {
        auth.limiter.unlockAll()
        auth.persistLimiterIfNeeded()
        log.info("login locks cleared by the owner")
    }

    // MARK: Routing

    private func finish(_ response: HTTPResponse, host: String?, requestClass: RequestClass) -> HTTPResponse {
        var response = response
        response.add(contentsOf: SecurityHeaders.build(host: host, requestClass: requestClass))
        return response
    }

    private func methodNotAllowed(_ allow: String) -> HTTPResponse {
        var response = HTTPResponse.text(405, "method not allowed", close: true)
        response.add("Allow", allow)
        return response
    }

    private func loginPage(_ status: Int, _ variant: WebAssets.LoginVariant, requestClass: RequestClass) -> HTTPResponse {
        var variant = variant
        if requestClass == .cleartext {
            variant.insert(.cleartext)
            if auth.auth?.lan == nil { variant.insert(.noLAN) }
        }
        guard let page = assets.loginPage(variant) else { return .text(500, "sign-in page unavailable") }
        return .html(status, page)
    }

    private func clearDeviceCookie(_ requestClass: RequestClass) -> String {
        let secure = requestClass == .proxiedHTTPS ? "Secure; " : ""
        return "\(RequestSecurity.deviceCookieName(requestClass))=; Path=/; \(secure)HttpOnly; SameSite=Strict; Max-Age=0"
    }

    /// Answers one request. `reply` is called exactly once, on the `net` queue: before this returns
    /// for everything except a login whose password is being verified.
    public func handle(_ request: HTTPRequest, peer address: PeerAddress, connection id: ConnectionID, gate: AdmissionGate,
                       reply: @escaping (Reply) -> Void) {
        let now = clock.monotonic()
        let requestClass = policy.classify(peer: address, headers: request.headers)

        // Host check, before routing (design 5.1).
        guard let host = policy.requestHost(peer: address, headers: request.headers) else {
            hub.noteHostRejected()
            reply(.response(finish(.text(421, "misdirected request", close: true), host: nil, requestClass: requestClass)))
            return
        }
        func respond(_ response: HTTPResponse) {
            reply(.response(finish(response, host: host, requestClass: requestClass)))
        }

        // Per-client cap on the derived client key; evicts the oldest unproven connection when the
        // pool is full.
        let clientKey = RequestSecurity.clientKey(peer: address, xff: request.headers.all("x-forwarded-for"),
                                                  trusted: policy.trustedProxies)
        let began = gate.admission.requestBegan(id: id, clientKey: clientKey)
        if let evict = began.evict { gate.evict(evict) }
        guard began.allowed else {
            var response = HTTPResponse.text(429, "too many connections", close: true)
            response.add("Retry-After", "5")
            respond(response)
            return
        }

        let current = auth.session(for: request.headers, requestClass: requestClass, now: now)
        if current != nil { gate.admission.markProven(id: id) }
        let isRead = request.method == .get || request.method == .head

        switch request.path {
        case "/healthz":
            respond(isRead ? .text(200, "ok") : methodNotAllowed("GET, HEAD"))

        case "/login":
            if isRead {
                respond(loginPage(200, [], requestClass: requestClass))
            } else {
                login(request, requestClass: requestClass, clientKey: clientKey, host: host, reply: reply)
            }

        case "/logout":
            guard request.method == .post else {
                respond(methodNotAllowed("POST"))
                return
            }
            guard policy.originAllowed(headers: request.headers, requestClass: requestClass) else {
                respond(.text(403, "origin not allowed"))
                return
            }
            if let current {
                auth.sessions.revoke(id: current.session.id)
                audit.record(.sessionEnd(logId: current.session.logId, reason: .logout))
                hub.endSessions([current.session.id], why: .logout)
            }
            var response = HTTPResponse.seeOther("/login")
            response.add("Set-Cookie", RequestSecurity.sessionClearCookie(requestClass: requestClass))
            respond(response)

        case "/":
            guard isRead else {
                respond(methodNotAllowed("GET, HEAD"))
                return
            }
            guard let current else {
                respond(.seeOther("/login"))
                return
            }
            // A page load counts as user activity (design 10.4).
            auth.sessions.userActivity(id: current.session.id, now: now)
            guard let page = assets.appPage() else {
                respond(.text(500, "app page unavailable"))
                return
            }
            respond(.html(200, page))

        case "/api/app-icon.png":
            guard isRead else {
                respond(methodNotAllowed("GET, HEAD"))
                return
            }
            guard current != nil else {
                respond(.text(401, "sign in first"))
                return
            }
            guard let targetIcon else {
                respond(.text(404, "app icon unavailable"))
                return
            }
            respond(HTTPResponse(status: 200, headers: [.init("Content-Type", "image/png")], body: targetIcon))

        case "/api/status":
            guard isRead else {
                respond(methodNotAllowed("GET, HEAD"))
                return
            }
            guard let current else {
                respond(.json(401, .obj(("error", .string("unauthorized")))))
                return
            }
            guard gate.admission.hasWebSocketCapacity else {
                respond(.json(503, .obj(("error", .string("too_many_clients")))))
                return
            }
            respond(.json(200, hub.statusDocument(for: current.session)))

        case "/ws":
            guard request.method == .get else {
                respond(methodNotAllowed("GET"))
                return
            }
            guard let current else {
                respond(.text(401, "sign in first"))
                return
            }
            guard policy.originAllowed(headers: request.headers, requestClass: requestClass) else {
                respond(.text(403, "origin not allowed"))
                return
            }
            let accept: String
            switch WSHandshake.validate(request) {
            case .failure:
                respond(WSHandshake.upgradeRequiredResponse())
                return
            case .success(let value):
                accept = value
            }
            guard gate.admission.upgradeToWebSocket(id: id) else {
                respond(.text(503, "too many clients"))
                return
            }
            reply(.upgrade(accept: accept, session: current.session, requestClass: requestClass, host: host))

        default:
            if let hooks, request.path.hasPrefix("/api/test/") {
                respond(hooks.handle(request) ?? .text(404, "not found"))
                hooks.afterResponse()
            } else if let asset = assets.staticAsset(path: request.path) {
                if isRead {
                    respond(HTTPResponse(status: 200, headers: [.init("Content-Type", asset.contentType)], body: asset.data))
                } else {
                    respond(methodNotAllowed("GET, HEAD"))
                }
            } else {
                respond(.text(404, "not found"))
            }
        }
    }

    // MARK: Login

    private func login(_ request: HTTPRequest, requestClass: RequestClass, clientKey: ClientKey, host: String,
                       reply: @escaping (Reply) -> Void) {
        func respond(_ response: HTTPResponse) {
            reply(.response(finish(response, host: host, requestClass: requestClass)))
        }
        guard policy.originAllowed(headers: request.headers, requestClass: requestClass) else {
            respond(.text(403, "origin not allowed"))
            return
        }
        guard let form = URLEncodedForm.parse(request.body), let password = form["password"], !password.isEmpty,
              password.utf8.count <= WireLimits.maxPasswordBytes else {
            respond(.text(400, "password expected"))
            return
        }
        guard let file = auth.auth else {
            respond(.text(503, "no password is set on the Mac"))
            return
        }
        // Cleartext logins need the separate LAN password; without one they are refused with a page
        // that says so (design 10.2).
        guard let record = file.record(for: requestClass) else {
            respond(loginPage(403, [], requestClass: requestClass))
            return
        }

        let wallNow = clock.wall()
        let lane = auth.lane(for: request.headers, requestClass: requestClass, clientKey: clientKey, wallNow: wallNow)
        // Locked requests are rejected without queuing a verification (design section 4).
        let decision = auth.limiter.check(lane, now: wallNow)
        if case .locked(_, let by) = decision {
            audit.record(.loginLocked(client: clientKey, requestClass: requestClass, by: by))
            var response = loginPage(429, .limited, requestClass: requestClass)
            response.add("Retry-After", String(decision.retryAfterSeconds ?? 1))
            respond(response)
            return
        }
        guard auth.limiter.beginVerification() else {
            var response = loginPage(429, .limited, requestClass: requestClass)
            response.add("Retry-After", "1")
            respond(response)
            return
        }

        let netQueue = queue
        auth.verifyQueue.async { [weak self] in
            let ok = PasswordHash.verify(password: password, record: record)
            netQueue.async {
                guard let self else { return }
                self.finishLogin(ok: ok, lane: lane, usedRecord: record, requestClass: requestClass, clientKey: clientKey,
                                 host: host, reply: reply)
            }
        }
    }

    private func finishLogin(ok: Bool, lane: LoginLimiter.Lane, usedRecord: PasswordRecord, requestClass: RequestClass,
                             clientKey: ClientKey, host: String, reply: @escaping (Reply) -> Void) {
        func respond(_ response: HTTPResponse) {
            reply(.response(finish(response, host: host, requestClass: requestClass)))
        }
        auth.limiter.endVerification()
        let wallNow = clock.wall()
        // A password that was replaced while this attempt was being verified opens nothing.
        let stillCurrent = auth.auth?.record(for: requestClass) == usedRecord

        guard ok, stillCurrent else {
            let result = auth.limiter.recordFailure(lane, now: wallNow)
            auth.persistLimiterIfNeeded()
            audit.record(.loginFail(client: clientKey, requestClass: requestClass))
            if let lock = result.lock {
                audit.record(.loginLocked(client: clientKey, requestClass: requestClass, by: lock))
            }
            log.info("login failed", ["client": clientKey, "class": requestClass])
            var response = loginPage(401, .wrong, requestClass: requestClass)
            if result.deviceRevoked { response.add("Set-Cookie", clearDeviceCookie(requestClass)) }
            respond(response)
            return
        }

        auth.limiter.recordSuccess(lane, now: wallNow)
        let created = auth.sessions.create(requestClass: requestClass, clientKey: clientKey, now: clock.monotonic())
        if !created.ended.isEmpty {
            for end in created.ended {
                audit.record(.sessionEnd(logId: end.session.logId, reason: end.reason == .evicted ? .evicted : .expired))
            }
            hub.endSessions(Set(created.ended.map(\.session.id)), why: .expired)
        }
        audit.record(.loginOK(client: clientKey, requestClass: requestClass, logId: created.session.logId))
        audit.record(.sessionStart(logId: created.session.logId, requestClass: requestClass))
        log.info("login ok", ["client": clientKey, "class": requestClass, "session": OwnerText(created.session.logId)])

        // The device marker selects a limiter lane next time; it authenticates nothing (design 10.3).
        // It is bound to this request class, and a client key gets a bounded number of new device ids
        // per day, so successful logins cannot be turned into an unlimited supply of fresh lanes.
        var device: String?
        if case .device(let id) = lane {
            device = DeviceCookie.issue(deviceId: id, key: auth.deviceKey, wallNow: wallNow, requestClass: requestClass)
        } else if auth.limiter.allowNewDevice(for: clientKey, now: wallNow) {
            device = DeviceCookie.issue(key: auth.deviceKey, wallNow: wallNow, requestClass: requestClass)
        }

        var response = HTTPResponse.seeOther("/")
        response.add("Set-Cookie", RequestSecurity.sessionSetCookie(token: created.token, requestClass: requestClass))
        if let device {
            response.add("Set-Cookie", RequestSecurity.deviceSetCookie(value: device, requestClass: requestClass))
        }
        respond(response)
    }
}
