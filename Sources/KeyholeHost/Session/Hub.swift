import Foundation
import CoreGraphics
import KeyholeCore

/// Clients, controller arbitration, frame fan-out, state broadcasts and session expiry (design 3.2).
///
/// Everything here runs on the `net` queue. The frame source and the input sink live on their own
/// queues and are reached through their protocols.
public final class Hub: FrameSourceDelegate {
    private let config: Config
    private let queue: DispatchQueue
    private let clock: any KeyholeClock
    private let auth: AuthState
    private let source: FrameSource
    /// `nil` on a view-only server: no input object exists at all (design 9.1).
    private let sink: InputSink?
    private let log: Log
    private let audit: AuditLog
    private let target: ServerMessage.Target
    private let chords: [String]

    private var clients: [ConnectionID: ClientSession] = [:]
    /// The transfer feature (docs/transfer.md); `nil` when both of its options are off. Set before
    /// `start`.
    public var transfer: TransferCoordinator?
    /// Counts the changes of `controller`, so that work started for one controller is never
    /// finished for the next.
    private var controlEpoch: UInt64 = 0
    private var cursorInFlight = false
    private var cursorShape: TargetCursor?
    private var windowTickets: [String: (window: PreviewWindow, owner: ControllerRef, expires: TimeInterval)] = [:]
    private var controller: ConnectionID? {
        didSet {
            guard controller != oldValue else { return }
            cursorShape = nil
            // Takeover moves the Mac's real pointer even on hover. A new controller must opt in.
            if oldValue != nil, sink?.status.mode == .takeover {
                _ = sink?.setMode(.background)
            }
            controlEpoch &+= 1
            bindLegacySinkNotes()
            windowTickets.removeAll()
            for preview in Array(clients.values) where preview.preview != nil {
                close(preview, code: WSCloseCode.policyViolation, reason: "preview ended")
            }
            transfer?.controllerChanged(controllerRef)
        }
    }

    private var controllerRef: ControllerRef? {
        guard let controller, let client = clients[controller] else { return nil }
        return ControllerRef(connection: controller, session: client.session.id, logId: client.session.logId, epoch: controlEpoch)
    }

    /// `true` when the controlling connection belongs to `session` (`POST /transfer/put`).
    public func isController(session: SessionID) -> Bool {
        guard let controller, let client = clients[controller] else { return false }
        return client.session.id == session && client.isActive
    }
    private var lastDemand: FrameDemand?
    private var aggregator = AuditAggregator()
    private var lastKeyRequest: [VideoCodec: TimeInterval] = [:]
    private var shuttingDown = false
    private var sessionWasOK = true
    /// Input could be delivered at the last look: the Mac session is `ok` and the sink is on.
    private var transferInputWasAvailable = true
    private var lastFlowFeedback: TimeInterval = 0
    /// At most this often a JPEG client that fell behind is sent the newest picture again.
    static let staleRequestInterval: TimeInterval = 0.08

    // Controller settings, already clamped to the owner's ceilings.
    private var fps: Int
    private var kbps: Int?
    private var scale: ScaleMode
    private var quality: QualityPreset? = .host

    public init(config: Config, queue: DispatchQueue, clock: any KeyholeClock, auth: AuthState, source: FrameSource,
                sink: InputSink?, log: Log, audit: AuditLog, target: ServerMessage.Target) {
        self.config = config
        self.queue = queue
        self.clock = clock
        self.auth = auth
        self.source = source
        self.sink = config.viewOnly ? nil : sink
        self.log = log
        self.audit = audit
        self.target = target
        self.chords = KeyPolicy(options: config.keyPolicyOptions).allowedChordStrings
        self.fps = config.effectiveFps
        self.kbps = config.kbps
        self.scale = config.scale
    }

    /// Connects the source and the sink. Call once, on the `net` queue.
    public func start() {
        source.start(delegate: self)
        sink?.onStatusChange = { [weak self] in
            guard let self else { return }
            self.queue.async {
                self.reviewTransferInput()
                self.broadcastState()
            }
        }
        if let scoped = sink as? ScopedInputNotes {
            scoped.onScopedNote = { [weak self, weak scoped] epoch, kind, why in
                guard let self else { return }
                self.queue.async {
                    guard scoped?.inputEpoch == epoch, let owner = self.controllerRef,
                          let client = self.clients[owner.connection], client.isActive else { return }
                    self.note(client, kind: kind, why: why, now: self.clock.monotonic())
                }
            }
        } else { bindLegacySinkNotes() }
        sessionWasOK = source.status.session == .ok
        transferInputWasAvailable = transferInputAvailable
        // Offers and their notes go to the connection that controlled when the clipboard changed,
        // and only while it still does.
        transfer?.sendToController = { [weak self] ref, message in
            guard let self, self.controllerRef == ref, let client = self.clients[ref.connection], client.isActive else { return false }
            client.send(message)
            return true
        }
        transfer?.noteToController = { [weak self] ref, why in
            guard let self, self.controllerRef == ref, let client = self.clients[ref.connection], client.isActive else { return }
            self.note(client, kind: .clip, why: why, now: self.clock.monotonic())
        }
    }

    // MARK: Facts for the router

    /// A custom sink using the original callback can capture this handler before dispatching its work.
    private func bindLegacySinkNotes() {
        guard let sink, !(sink is ScopedInputNotes) else { return }
        let owner = controllerRef
        sink.onNote = { [weak self] kind, why in
            guard let self, let owner else { return }
            self.queue.async {
                guard self.controllerRef == owner, let client = self.clients[owner.connection], client.isActive else { return }
                self.note(client, kind: kind, why: why, now: self.clock.monotonic())
            }
        }
    }

    public var clientCount: Int { clients.count }

    /// A generic activity hint. Pause applies to video, while expiry, lock and the target's
    /// permission gates still apply to these messages. A newly authenticated connection cannot
    /// receive events sampled before its own hello.
    func notifyAttention(observedAt: TimeInterval) {
        guard config.notifyBadges, !shuttingDown else { return }
        let status = source.status
        guard status.capturePermitted, status.target != .notRunning,
              status.session == .ok || status.session == .displayAsleep else { return }
        if let capture = source as? CaptureSource, !capture.sessionAllowsAttention() { return }
        let now = clock.monotonic()
        for client in clients.values where client.isActive {
            if client.preview != nil { continue }
            guard let helloAt = client.helloAt, helloAt <= observedAt,
                  auth.sessions.isLive(id: client.session.id, now: now) else { continue }
            client.send(.attention)
        }
    }

    /// `true` when the server refuses input from this connection class altogether.
    private func inputRefused(for requestClass: RequestClass) -> InputState? {
        if config.viewOnly || sink == nil { return .viewOnly }
        if !config.inputAllowed(for: requestClass) { return .cleartextViewOnly }
        return nil
    }

    private func stateMessage(requestClass: RequestClass, controller status: ControllerStatus) -> ServerMessage.State {
        let s = source.status
        let sinkStatus = sink?.status
        let input = inputRefused(for: requestClass) ?? sinkStatus?.state ?? .viewOnly
        let active = clients.values.reduce(0) { $0 + ($1.isActive ? 1 : 0) }
        let controlling = controller.flatMap { clients[$0] }.map { $0.isActive ? 1 : 0 } ?? 0
        return ServerMessage.State(
            target: s.target,
            session: s.session.hidingPresence(config.hidePresence),
            perm: ServerMessage.Permissions(capture: s.capturePermitted, input: sinkStatus?.permitted ?? false),
            capture: s.capture,
            input: input,
            mode: sinkStatus?.mode ?? .background,
            controller: status,
            viewers: max(0, active - controlling),
            hover: input == .on && (sinkStatus?.hover ?? false), quality: quality,
            windowMatched: config.allowWindowResize && input == .on ? sinkStatus?.windowMatched : nil,
            windowFollowing: config.allowWindowResize && input == .on && sinkStatus?.windowMatched != nil ? sinkStatus?.windowFollowing : nil)
    }

    private func controllerStatus(for client: ClientSession) -> ControllerStatus {
        guard let controller else { return .none }
        return controller == client.id ? .you : .other
    }

    /// The document of `GET /api/status` for a session: the state as that session's class sees it
    /// and the number of connected clients.
    public func statusDocument(for session: Session) -> JSONValue {
        let mine = clients.values.contains { $0.session.id == session.id && $0.id == controller }
        let state = stateMessage(requestClass: session.requestClass, controller: mine ? .you : (controller == nil ? .none : .other))
        var members: [JSONMember] = []
        if case .object(let all) = ServerMessage.state(state).jsonValue {
            members = all.filter { $0.key != "t" }
        }
        return .obj(("state", .object(members)), ("clients", .int(clients.count)))
    }

    // MARK: Connection lifecycle

    /// A connection completed the WebSocket handshake.
    public func attach(transport: ClientTransport, session: Session, requestClass: RequestClass, host: String) -> ClientSession {
        let client = ClientSession(transport: transport, session: session, requestClass: requestClass, host: host,
                                   now: clock.monotonic())
        clients[client.id] = client
        return client
    }

    /// The connection is gone (peer close, error, or our own close has completed).
    public func detached(_ client: ClientSession, code: UInt16) {
        guard clients[client.id] === client else { return }
        clients[client.id] = nil
        client.previewPermit?.set(false)
        client.closing = true
        if client.hello != nil {
            audit.record(.wsClose(logId: client.session.logId, code: code))
        }
        log.debug("ws closed", ["code": code, "clients": clients.count])
        if controller == client.id {
            controller = nil
            sink?.flush(.controllerDisconnected)
            if !shuttingDown { inheritControl(from: client) }
        }
        if !shuttingDown {
            updateDemand()
            broadcastState()
        }
    }

    /// The controller's connection is gone. A page that lost its path without a close reconnects
    /// while the server still holds the dead socket (the page gives up after 20 s of silence, the
    /// server after 45 s), so its new connection may have been told "viewer". Control goes to the
    /// newest live connection of the same session that asked for it; connections of other sessions
    /// never inherit, they take control with `ctl take` as before.
    private func inheritControl(from gone: ClientSession) {
        let heirs = clients.values.filter {
            $0.isActive && $0.wantsControl && $0.session.id == gone.session.id && inputRefused(for: $0.requestClass) == nil
        }
        guard let heir = heirs.max(by: { $0.openedAt < $1.openedAt }) else { return }
        controller = heir.id
        audit.record(.controlTaken(by: heir.session.logId, from: gone.session.logId))
        log.debug("control passed to another connection of the same session")
    }

    /// Sends a close frame and forgets the client at once, so control and the client slot are free
    /// without waiting for the peer.
    private func close(_ client: ClientSession, code: UInt16, reason: String = "") {
        guard clients[client.id] === client else { return }
        let transport = client.transport
        detached(client, code: code)
        transport?.closeWebSocket(code: code, reason: reason)
    }

    /// Ends every WebSocket that belongs to one of `sessions`: `bye`, then close 4001.
    public func endSessions(_ sessions: Set<SessionID>, why: ByeReason, closeReason: String? = nil) {
        guard !sessions.isEmpty else { return }
        transfer?.sessionsEnded(sessions)
        for client in Array(clients.values) where sessions.contains(client.session.id) {
            client.send(.bye(why))
            close(client, code: WSCloseCode.sessionEnded, reason: closeReason ?? why.rawValue)
        }
    }

    /// Server shutdown: `bye shutdown`, close 4003, stop the source.
    public func shutdown() {
        shuttingDown = true
        for client in Array(clients.values) {
            client.send(.bye(.shutdown))
            close(client, code: WSCloseCode.shutdown, reason: ByeReason.shutdown.rawValue)
        }
        sink?.flush(.shutdown)
        transfer?.shutdown()
        source.stop()
        for event in aggregator.flush(now: clock.monotonic(), force: true) { audit.record(event) }
    }

    // MARK: Timers

    /// Called a few times per second by the server's tick.
    public func tick(now: TimeInterval) {
        for client in Array(clients.values) {
            if client.hello == nil {
                if now - client.openedAt >= WireLimits.helloDeadline {
                    close(client, code: WSCloseCode.policyViolation, reason: "hello expected")
                }
                continue
            }
            if !auth.sessions.isLive(id: client.session.id, now: now) {
                client.send(.bye(.expired))
                close(client, code: WSCloseCode.sessionEnded, reason: ByeReason.expired.rawValue)
                continue
            }
            if client.preview != nil { updatePreview(client, now: now) }
            for note in client.notes.drain(now: now) { client.send(.note(note)) }
        }
        // Held keys and buttons are released after 10 s without any message from the controller.
        if let controller, let client = clients[controller] {
            if now - client.lastMessageAt >= WireLimits.controllerSilenceRelease {
                if !client.silenceReleased {
                    client.silenceReleased = true
                    sink?.flush(.controllerSilent)
                }
            }
        }
        for event in aggregator.flush(now: now) { audit.record(event) }
        transfer?.tick(now: now)
        pollCursor()
        stepRateAdaptation(now: now)
    }

    /// Every 500 ms the source hears how the lead H.264 client is doing: the controller, or the
    /// client with the lowest ack delay when nobody controls (design 7.3).
    private func stepRateAdaptation(now: TimeInterval) {
        guard now - lastFlowFeedback >= RateAdapt.stepInterval else { return }
        lastFlowFeedback = now
        let watching = clients.values.filter { $0.isActive && !$0.paused && $0.codec == .h264 }
        guard !watching.isEmpty else { return }
        let lead = controller.flatMap { id in watching.first { $0.id == id } }
            ?? watching.min { ($0.ackDelay.ewmaMs ?? .infinity) < ($1.ackDelay.ewmaMs ?? .infinity) }
        guard let lead else { return }
        // The estimate only moves when an ack arrives. Without a new sample since the last step
        // and with nothing outstanding it is history (one large frame, then a still screen), and
        // cutting the rate on it every 500 ms would leave the next burst at the floor.
        let fresh = lead.ackDelay.samples != lead.ackSamplesFed
        lead.ackSamplesFed = lead.ackDelay.samples
        let delay = fresh || lead.h264.unacked > 0 ? lead.ackDelay.queueMs : nil
        source.flowFeedback(ewmaMs: delay, unacked: lead.h264.unacked)
    }

    /// A client whose last frame was skipped by flow control gets the newest picture as soon as it
    /// can take one; otherwise a still screen would leave it on an old picture.
    private func recoverStale(_ client: ClientSession, now: TimeInterval) {
        guard client.stale, client.isActive, !client.paused else { return }
        switch client.codec {
        case .jpeg:
            guard client.acks.unacked < WireLimits.jpegAckWindow, now - client.lastStaleRequest >= Hub.staleRequestInterval else { return }
            client.lastStaleRequest = now
            source.requestKeyframe(codec: .jpeg)
        case .h264:
            requestKeyframe(codec: .h264, now: now, force: false)
        }
    }

    /// A request was refused by the Host allowlist (aggregated into `host_rejected`).
    public func noteHostRejected() {
        aggregator.addHostRejected(now: clock.monotonic())
    }

    // MARK: Messages from a client

    public func received(text: String, from client: ClientSession) {
        guard clients[client.id] === client, !client.closing else { return }
        let now = clock.monotonic()
        client.lastMessageAt = now
        client.silenceReleased = false

        let message: ClientMessage
        do throws(WireError) {
            message = try ClientMessage.parse(text)
        } catch {
            handleUnparsed(error, from: client, now: now)
            return
        }

        switch client.validator.check(message, now: now) {
        case .close:
            close(client, code: WSCloseCode.policyViolation, reason: "message rate")
            return
        case .drop(let notify):
            if case .paste(let n, _) = message, client.hello != nil {
                // A `paste` is always answered, also when the message lane refuses it.
                answerPaste(n, .rate, to: client, now: now)
            } else if notify {
                note(client, kind: Hub.noteKind(of: message), why: .rate, now: now)
            }
            return
        case .accept:
            break
        }

        guard client.hello != nil else {
            guard case .hello(let hello) = message else {
                close(client, code: WSCloseCode.policyViolation, reason: "hello expected")
                return
            }
            handleHello(hello, from: client, now: now)
            return
        }

        if client.preview != nil {
            receivePreview(message, from: client, now: now)
            return
        }
        if message.isUserActivity {
            if case .ua = message {
                // At most one per 30 s refreshes the idle timer; more are ignored without a note.
                if let last = client.lastUserActivityMark, now - last < WireLimits.userActivityMinInterval {
                    return
                }
                client.lastUserActivityMark = now
            }
            auth.sessions.userActivity(id: client.session.id, now: now)
        }

        switch message {
        case .hello:
            // A second hello is a protocol error, answered like any other bad message.
            handleUnparsed(.badField("t"), from: client, now: now)
        case .set(let params):
            handleSet(params, from: client, now: now)
        case .idr:
            requestKeyframe(codec: client.codec, now: now, force: true)
        case .ack(let seq):
            switch client.acks.ack(seq) {
            case .failure:
                handleUnparsed(.badField("seq"), from: client, now: now)
            case .success:
                if case .success(let delay?) = client.h264.ack(seq, now: now), client.codec == .h264 {
                    client.ackDelay.add(delayMs: delay, now: now)
                }
                recoverStale(client, now: now)
            }
        case .ping(let c):
            client.send(.pong(c: c, s: clock.monotonicMs()))
        case .ua:
            break
        case .m, .b, .w, .k, .text:
            if let event = InputEvent(message) { handleInput(event, from: client, now: now) }
        case .act(let action):
            handleAct(action, from: client, now: now)
        case .resize(let request):
            handleResize(request, from: client, now: now)
        case .ctl(let action):
            handleControl(action, from: client, now: now)
        case .paste(let n, let ids):
            handlePaste(n: n, ids: ids, from: client, now: now)
        }
    }

    private static func noteKind(of message: ClientMessage) -> NoteKind {
        switch message {
        case .m, .b, .w: return .pointer
        case .k: return .key
        case .text: return .text
        case .set: return .mode
        default: return .control
        }
    }

    /// A message that failed to parse or failed a protocol rule: `err`, and on the third within ten
    /// seconds (or before `hello`) close 1008.
    private func handleUnparsed(_ error: WireError, from client: ClientSession, now: TimeInterval) {
        if error == .unknownType {
            // Not a "bad message" for the three-strikes rule, but still subject to the rates.
            switch client.validator.check(kind: .other, now: now) {
            case .close:
                close(client, code: WSCloseCode.policyViolation, reason: "message rate")
            case .drop:
                break
            case .accept:
                if client.hello == nil {
                    close(client, code: WSCloseCode.policyViolation, reason: "hello expected")
                } else {
                    client.send(.err(error))
                }
            }
            return
        }
        if client.validator.badMessage(now: now) == .close || client.hello == nil {
            if client.hello != nil { client.send(.err(error)) }
            close(client, code: WSCloseCode.policyViolation, reason: "bad messages")
            return
        }
        client.send(.err(error))
    }

    private func effectiveCodec(_ requested: VideoCodec) -> VideoCodec {
        let available = source.codecs
        return available.contains(requested) ? requested : (available.first ?? .jpeg)
    }

    /// The codecs the source offers changed (its H.264 encoder keeps failing, or works again):
    /// every client is moved to the codec it would be given if it said hello now. The frames of the
    /// new codec start a new `config` epoch, which is all a page needs to follow.
    private func reviewCodecs() {
        let now = clock.monotonic()
        var moved: [VideoCodec] = []
        for client in clients.values where client.isActive {
            if client.preview != nil { continue }
            let effective = effectiveCodec(client.requestedCodec)
            guard effective != client.codec else { continue }
            client.codec = effective
            client.h264.requireKey()
            moved.append(effective)
        }
        guard !moved.isEmpty else { return }
        log.info("clients moved to another codec", ["clients": moved.count])
        updateDemand()
        for codec in Set(moved) { requestKeyframe(codec: codec, now: now, force: true) }
    }

    private func handleHello(_ hello: ClientMessage.Hello, from client: ClientSession, now: TimeInterval) {
        guard hello.v == KeyholeVersion.protocolVersion else {
            close(client, code: WSCloseCode.versionUnsupported, reason: "protocol version")
            return
        }
        if let token = hello.windowToken {
            guard hello.role == .view, hello.codec == .jpeg, client.requestClass == .proxiedHTTPS,
                  let ticket = windowTickets[token], ticket.expires > now, controllerRef == ticket.owner,
                  client.session.id == ticket.owner.session, clients[ticket.owner.connection]?.host == client.host,
                  (source as? WindowPreviewProviding)?.previewStillAllowed(ticket.window) == true,
                  clients.values.filter({ $0.preview != nil }).count < 8 else {
                close(client, code: WSCloseCode.policyViolation, reason: "preview ended")
                return
            }
            windowTickets[token] = nil
            client.preview = ticket.window
            client.previewOwner = ticket.owner
        }
        client.hello = hello
        client.helloAt = now
        client.requestedCodec = hello.codec
        client.codec = effectiveCodec(hello.codec)
        client.vw = hello.vw
        client.vh = hello.vh
        client.dpr = hello.dpr

        // The first client that asks for control gets it (design 10.4). One exception: the
        // controller is a connection of the same session that has been silent for the
        // controller-silence limit (its held input was already released). That is the page itself
        // coming back on a new socket after a path loss the server has not noticed yet; making it a
        // viewer would have it refused with `not_controller` until the user "took control" from
        // itself.
        let refused: InputState? = client.preview == nil ? inputRefused(for: client.requestClass) : .viewOnly
        var role = ClientRole.view
        if hello.role == .control, refused == nil {
            client.wantsControl = true
            if controller == nil {
                controller = client.id
                role = .control
            } else if let old = controller.flatMap({ clients[$0] }), old !== client, old.session.id == client.session.id,
                      now - old.lastMessageAt >= WireLimits.controllerSilenceRelease {
                controller = client.id
                role = .control
                old.wantsControl = false
                sink?.flush(.controllerChanged)
                audit.record(.controlTaken(by: client.session.logId, from: old.session.logId))
                log.debug("control moved to a new connection of the same session; the old one was silent")
            }
        }
        let sinkStatus = sink?.status
        var caps = ServerMessage.Caps(
            input: refused == nil,
            rightClick: refused == nil && config.allowRightClick,
            hover: refused == nil && (sinkStatus?.hover ?? false),
            takeover: refused == nil && config.allowTakeover,
            drag: refused == nil && (sinkStatus?.drag ?? false),
            pointerMods: refused == nil && config.allowPointerMods,
            paste: refused == nil && config.allowPaste,
            copy: refused == nil && config.allowCopy,
            clipOut: refused == nil && config.allowClipboardOut && transfer != nil,
            upload: refused == nil && config.allowUpload && transfer != nil)
        caps.windows = client.preview == nil && client.requestClass == .proxiedHTTPS &&
            (source as? WindowPreviewProviding)?.supportsWindowPreviews == true
        if client.preview != nil {
            caps = ServerMessage.Caps()
            caps.windowPreview = true
            caps.previewPointer = sink is WindowGestureSink && inputRefused(for: client.requestClass) == nil
            client.codec = .jpeg
        }
        client.send(.hello(ServerMessage.Hello(
            role: role, target: target, conn: client.requestClass.connectionKind, caps: caps,
            limits: ServerMessage.Limits(maxFps: config.maxFps, maxKbps: config.maxKbps, maxScale: config.maxScale,
                                         maxTransfer: config.transferMaxBytes),
            chords: refused == nil ? chords : [])))
        audit.record(.wsOpen(logId: client.session.logId, role: role, codec: client.codec))
        log.debug("ws hello", ["role": role, "codec": client.codec, "class": client.requestClass, "clients": clients.count])

        updateDemand()
        broadcastState()
        if client.preview != nil { updatePreview(client, now: now) }
        else { requestKeyframe(codec: client.codec, now: now, force: true) }
    }

    private func handleSet(_ params: ClientMessage.SetParams, from client: ClientSession, now: TimeInterval) {
        var wantsKey = false
        if let codec = params.codec {
            client.requestedCodec = codec
            let effective = effectiveCodec(codec)
            if effective != client.codec {
                client.codec = effective
                client.h264.requireKey()
                wantsKey = true
            }
        }
        if let vw = params.vw { client.vw = vw }
        if let vh = params.vh { client.vh = vh }
        if let dpr = params.dpr { client.dpr = dpr }
        if let paused = params.paused, paused != client.paused {
            client.paused = paused
            if !paused {
                // Resume sends a keyframe of the newest content.
                client.h264.requireKey()
                wantsKey = true
            }
        }

        if params.hasControllerFields {
            if inputRefused(for: client.requestClass) != nil {
                note(client, kind: .mode, why: .viewOnly, now: now)
            } else if controller != client.id {
                note(client, kind: .control, why: .notController, now: now)
            } else {
                let previousQuality = quality
                if let preset = params.quality {
                    quality = preset
                    fps = config.effectiveFps
                    kbps = config.kbps.map { min($0, config.maxKbps) }
                    scale = config.scale
                    switch preset {
                    case .host:
                        break
                    case .saver:
                        fps = max(WireLimits.fpsRange.lowerBound, fps / 2)
                        kbps = kbps.map { max(WireLimits.kbpsRange.lowerBound, $0 / 2) }
                        scale = .fixed(1)
                    case .detail:
                        scale = .fixed(config.maxScale)
                    }
                } else if params.fps != nil || params.kbps != nil || params.scale != nil {
                    quality = nil
                }
                if let value = params.fps { fps = min(value, config.maxFps) }
                if let value = params.kbps { kbps = min(value, config.maxKbps) }
                if let value = params.scale {
                    scale = value == 0 ? .auto : .fixed(min(value, config.maxScale))
                }
                if quality != previousQuality { broadcastState() }
                if let mode = params.mode {
                    if mode == .takeover, !config.allowTakeover {
                        note(client, kind: .mode, why: .noPermission, now: now)
                    } else if let why = sink?.setMode(mode) {
                        note(client, kind: .mode, why: why, now: now)
                    } else {
                        audit.record(.modeChange(logId: client.session.logId, mode: mode))
                        broadcastState()
                    }
                }
            }
        }
        updateDemand()
        if wantsKey { requestKeyframe(codec: client.codec, now: now, force: true) }
    }

    /// Gate A at arrival (design 9.1), then the sink.
    private func handleInput(_ event: InputEvent, from client: ClientSession, now: TimeInterval) {
        guard let sink, inputRefused(for: client.requestClass) == nil else {
            note(client, kind: event.noteKind, why: .viewOnly, now: now)
            return
        }
        guard controller == client.id else {
            note(client, kind: event.noteKind, why: .notController, now: now)
            return
        }
        if event.isRelease {
            // A button up or key up from the controller always reaches the sink (design 9.1: an
            // accepted down gets its up). The target may have stopped being visible because of the
            // very key that is now coming up; the sink posts the up when it holds the down and drops
            // it otherwise. Nothing is held across a lock: that transition flushes.
            if let why = sink.submit(event, from: client.session.logId) {
                note(client, kind: event.noteKind, why: why, now: now)
            }
            return
        }
        let sourceStatus = source.status
        guard sourceStatus.session == .ok else {
            note(client, kind: event.noteKind, why: .locked, now: now)
            return
        }
        guard sourceStatus.target == .visible else {
            // Hidden, minimised or not running: there is nothing on screen the event could mean.
            note(client, kind: event.noteKind, why: .outsideTarget, now: now)
            return
        }
        switch sink.status.state {
        case .on:
            break
        case .noPanelGuard:
            note(client, kind: event.noteKind, why: .blockedWindow, now: now)
            return
        case .noPermission:
            note(client, kind: event.noteKind, why: .noPermission, now: now)
            return
        case .paused, .viewOnly, .cleartextViewOnly:
            note(client, kind: event.noteKind, why: .viewOnly, now: now)
            return
        }
        if let why = sink.submit(event, from: client.session.logId) {
            note(client, kind: event.noteKind, why: why, now: now)
            // Three queue overflows in 10 s: the connection is closed (design 6.6).
            if why == .inputOverflow, !client.overflows.allow(now: now) {
                close(client, code: WSCloseCode.policyViolation, reason: "input overflow")
            }
        }
    }

    /// The one answer to a client `paste`. Refusals are counted for the audit log under the note
    /// kind `paste`, which is never sent as a note.
    private func answerPaste(_ n: UInt32, _ why: NoteReason?, to client: ClientSession, now: TimeInterval) {
        if let why { aggregator.addBlocked(kind: .paste, why: why, now: now) }
        client.send(.paste(n: n, ok: why == nil, why: why?.hidingPresence(config.hidePresence)))
    }

    /// Gate A for an upload paste (docs/transfer.md T6.2), then the sink, which answers when the
    /// job was processed.
    private func handlePaste(n: UInt32, ids: [String], from client: ClientSession, now: TimeInterval) {
        guard config.allowUpload, transfer != nil, let sink, inputRefused(for: client.requestClass) == nil else {
            answerPaste(n, .viewOnly, to: client, now: now)
            return
        }
        guard controller == client.id else {
            answerPaste(n, .notController, to: client, now: now)
            return
        }
        if let last = client.lastPasteAt, now - last < WireLimits.pasteMinInterval {
            answerPaste(n, .rate, to: client, now: now)
            return
        }
        client.lastPasteAt = now
        let sourceStatus = source.status
        guard sourceStatus.session == .ok else {
            answerPaste(n, .locked, to: client, now: now)
            return
        }
        guard sourceStatus.target == .visible else {
            answerPaste(n, .outsideTarget, to: client, now: now)
            return
        }
        switch sink.status.state {
        case .on:
            break
        case .noPanelGuard:
            answerPaste(n, .blockedWindow, to: client, now: now)
            return
        case .noPermission:
            answerPaste(n, .noPermission, to: client, now: now)
            return
        case .paused, .viewOnly, .cleartextViewOnly:
            answerPaste(n, .viewOnly, to: client, now: now)
            return
        }
        let request = PasteRequest(session: client.session.id, logId: client.session.logId, ids: ids)
        sink.submitPaste(request) { [weak self, weak client] why in
            guard let self else { return }
            self.queue.async {
                guard let client else { return }
                self.answerPaste(n, why, to: client, now: self.clock.monotonic())
            }
        }
    }

    private func handleResize(_ request: WindowResizeRequest, from client: ClientSession, now: TimeInterval) {
        func answer(_ why: NoteReason?) {
            client.send(.resizeResult(action: request.action, why: why?.hidingPresence(config.hidePresence)))
            if case .follow = request, why == .rate || why == .staleGeom { return }
            if let why { note(client, kind: .control, why: why, now: clock.monotonic()) }
        }
        guard let sink, config.allowWindowResize, !config.unsafeNoPanelGuard, inputRefused(for: client.requestClass) == nil else {
            answer(.viewOnly)
            return
        }
        guard controller == client.id else { answer(.notController); return }
        guard source.status.session == .ok else { answer(.locked); return }
        guard source.status.target == .visible, sink.status.state == .on else {
            answer(.windowSizeUnavailable)
            return
        }
        if request != .restore, let last = client.lastWindowResizeAt, now - last < 1 {
            answer(.rate)
            return
        }
        if let g = request.geometryID, !client.announcedGeometry.contains(g) {
            answer(.staleGeom)
            return
        }
        client.lastWindowResizeAt = now
        sink.resizeWindow(request) { [weak self, weak client] why in
            guard let self else { return }
            self.queue.async {
                guard let client, self.controller == client.id else { return }
                answer(why)
            }
        }
    }

    private func handleAct(_ action: ActAction, from client: ClientSession, now: TimeInterval) {
        switch action {
        case .windows:
            listPreviewWindows(for: client, now: now)
        case .windowPointer:
            note(client, kind: .control, why: .viewOnly, now: now)
        case .release:
            // Sent by every page on blur and when hidden; only the controller's has an effect.
            if controller == client.id { sink?.flush(.released) }
        case .restore:
            guard let sink, inputRefused(for: client.requestClass) == nil else {
                note(client, kind: .control, why: .viewOnly, now: now)
                return
            }
            guard controller == client.id else {
                note(client, kind: .control, why: .notController, now: now)
                return
            }
            if let why = sink.restore() { note(client, kind: .control, why: why, now: now) }
        }
    }

    private func handleControl(_ action: ControlAction, from client: ClientSession, now: TimeInterval) {
        switch action {
        case .take:
            guard inputRefused(for: client.requestClass) == nil else {
                note(client, kind: .control, why: .viewOnly, now: now)
                return
            }
            guard controller != client.id else { return }
            guard auth.sessions.allowTakeControl(id: client.session.id, now: now) else {
                note(client, kind: .control, why: .rate, now: now)
                return
            }
            let previous = controller.flatMap { clients[$0] }
            controller = client.id
            client.wantsControl = true
            previous?.wantsControl = false
            sink?.flush(.controllerChanged)
            if let previous {
                note(previous, kind: .control, why: .controlTaken, by: client.session.logId, now: now)
            }
            audit.record(.controlTaken(by: client.session.logId, from: previous?.session.logId))
        case .release:
            client.wantsControl = false
            guard controller == client.id else { return }
            controller = nil
            sink?.flush(.controllerChanged)
        }
        updateDemand()
        broadcastState()
    }

    // MARK: Notes and state

    private func note(_ client: ClientSession, kind: NoteKind, why: NoteReason, by: String? = nil, now: TimeInterval) {
        let shown = why.hidingPresence(config.hidePresence)
        if why != .controlTaken { aggregator.addBlocked(kind: kind, why: why, now: now) }
        for note in client.notes.add(kind: kind, why: shown, by: by, now: now) {
            client.send(.note(note))
        }
    }

    private func cursorAllowed(_ client: ClientSession) -> Bool {
        let status = source.status
        let input = sink?.status
        return config.allowTakeover && controller == client.id && client.isActive && !client.paused &&
            client.preview == nil && inputRefused(for: client.requestClass) == nil && input?.mode == .takeover &&
            input?.hover == true && input?.state == .on && status.capture == .running && status.capturePermitted &&
            status.session == .ok && status.target == .visible && auth.sessions.isLive(id: client.session.id, now: clock.monotonic())
    }

    private func pollCursor() {
        guard let controller, let client = clients[controller], let sink, cursorAllowed(client) else {
            if cursorShape != nil { cursorShape = nil; broadcastState() }
            return
        }
        guard !cursorInFlight else { return }
        cursorInFlight = true
        let epoch = controlEpoch
        sink.readTargetCursor { [weak self, weak client] shape in
            guard let self else { return }
            self.queue.async {
                self.cursorInFlight = false
                guard let client, self.controlEpoch == epoch else { return }
                let next = self.cursorAllowed(client) ? shape : nil
                guard next != self.cursorShape else { return }
                self.cursorShape = next
                self.broadcastState()
            }
        }
    }

    /// Sends `state` to every client whose view of it changed.
    public func broadcastState() {
        for client in clients.values where client.isActive {
            var state = stateMessage(requestClass: client.requestClass, controller: controllerStatus(for: client))
            if state.controller == .you, let status = sink?.status {
                state.backgroundInputOff = status.backgroundInputOff
                state.takeoverOff = status.takeoverOff
            }
            if cursorShape != nil && cursorAllowed(client) { state.cursor = cursorShape }
            if client.preview != nil {
                let canOperate = state.session == .ok && state.target == .visible && state.input == .on &&
                    state.mode == .background && !client.paused && sink is WindowGestureSink
                if !canOperate { revokePreviewPointer(client) }
                state.previewPointer = canOperate ? client.previewPermit?.value ?? false : nil
                state.input = .viewOnly
                state.cursor = nil
                state.windowMatched = nil
                state.hover = false
                state.capture = client.paused ? .paused : .running
            }
            if client.lastState != state {
                client.lastState = state
                client.send(.state(state))
            }
        }
    }

    // MARK: Video

    private func updateDemand() {
        var demand = FrameDemand(fps: fps, kbps: kbps, scale: scale)
        var caps = Set<Int>()
        for client in clients.values where client.isActive && !client.paused && client.preview == nil {
            switch client.codec {
            case .jpeg:
                demand.jpegClients += 1
                caps.insert(client.jpegSizeCap(maxEdge: config.jpegMaxEdge))
            case .h264:
                demand.h264Clients += 1
            }
        }
        demand.jpegSizeCaps = caps.sorted()
        let lead = controller.flatMap { clients[$0] } ?? clients.values.filter(\.isActive).min { $0.openedAt < $1.openedAt }
        if let lead, lead.isActive { demand.viewport = (lead.vw, lead.vh, lead.dpr) }
        guard demand != lastDemand else { return }
        lastDemand = demand
        source.update(demand: demand)
    }

    /// Asks the source for a keyframe. Joins, resumes and a client's own `idr` (already limited to
    /// 1/s per connection) go through at once; flow-control recovery is limited to one per second.
    private func requestKeyframe(codec: VideoCodec, now: TimeInterval, force: Bool) {
        if !force, let last = lastKeyRequest[codec], now - last < WireLimits.idrMinInterval { return }
        lastKeyRequest[codec] = now
        source.requestKeyframe(codec: codec)
    }

    public func frameSource(_ source: FrameSource, didProduce frame: EncodedFrame) {
        queue.async { self.deliver(frame) }
    }

    public func frameSourceStatusDidChange(_ source: FrameSource) {
        queue.async {
            // Lock, fast user switching or the screen saver: nothing queued may be delivered later
            // and nothing may stay held (design 9.1).
            let ok = source.status.session == .ok
            if self.sessionWasOK && !ok { self.sink?.flush(.hostLocked) }
            self.sessionWasOK = ok
            self.reviewTransferInput()
            self.reviewCodecs()
            self.broadcastState()
        }
    }

    private var transferInputAvailable: Bool {
        source.status.session == .ok && sink?.status.state == .on
    }

    /// When input becomes unavailable (locked, paused on the Mac, permission gone) the clipboard
    /// watcher disarms and the current offer dies (docs/transfer.md T5.1).
    private func reviewTransferInput() {
        let available = transferInputAvailable
        if transferInputWasAvailable && !available { transfer?.inputBecameUnavailable() }
        transferInputWasAvailable = available
    }

    /// Fan-out of one encoded frame (design 7.3).
    private func listPreviewWindows(for client: ClientSession, now: TimeInterval) {
        guard controller == client.id, let owner = controllerRef, client.requestClass == .proxiedHTTPS,
              let provider = source as? WindowPreviewProviding, provider.supportsWindowPreviews,
              !client.listingPreviews, now - client.lastPreviewList >= 1 else { return }
        client.listingPreviews = true
        client.lastPreviewList = now
        provider.previewWindows { [weak self, weak client] windows in
            self?.queue.async { [weak self, weak client] in
                guard let self, let client else { return }
                client.listingPreviews = false
                guard self.controllerRef == owner, client.isActive else { return }
                self.windowTickets.removeAll()
                let offers = windows.prefix(8).map { window -> ServerMessage.WindowOffer in
                    let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
                    self.windowTickets[token] = (window, owner, self.clock.monotonic() + 45)
                    return ServerMessage.WindowOffer(token: token, w: Int(window.size.width.rounded()),
                                                     h: Int(window.size.height.rounded()))
                }
                client.send(.windows(offers))
            }
        }
    }

    // A preview consumes JPEG flow credit independently. None of its messages reach the main
    // input, transfer or room-control paths, even when its cookie belongs to the controller.
    private func receivePreview(_ message: ClientMessage, from client: ClientSession, now: TimeInterval) {
        switch message {
        case .set(let params):
            if let vw = params.vw { client.vw = vw }
            if let vh = params.vh { client.vh = vh }
            if let dpr = params.dpr { client.dpr = dpr }
            if let paused = params.paused, client.paused != paused {
                client.paused = paused
                client.previewRevision &+= 1
                client.lastPreviewDigest = nil
                client.wakePreview()
                if paused { revokePreviewPointer(client) }
                broadcastState()
            }
        case .act(.windowPointer):
            guard let provider = source as? WindowPreviewProviding, let w = client.preview, provider.previewStillAllowed(w),
                  client.previewOwner == controllerRef, sink is WindowGestureSink, sink?.status.state == .on,
                  sink?.status.mode == .background, !client.paused, client.previewRect != nil else {
                note(client, kind: .control, why: .viewOnly, now: now); return
            }
            if client.previewPermit != nil { revokePreviewPointer(client) } else { client.previewPermit = Locked(true) }
            broadcastState()
        case .b(let b):
            guard client.previewPermit?.value == true, !client.paused, b.btn == 0, b.mods.isEmpty,
                  b.g == client.previewGeom, let rect = client.previewRect else {
                client.previewDown = nil; return
            }
            if b.down { client.previewDown = (b, now); return }
            let down = client.previewDown
            client.previewDown = nil
            guard let down, down.button.g == b.g, now - down.at <= 1,
                  abs(b.x - down.button.x) * rect.width <= 4, abs(b.y - down.button.y) * rect.height <= 4 else { return }
            submitPreview(.click(count: min(3, max(1, down.button.n))), x: down.button.x, y: down.button.y, from: client, now: now)
        case .w(let w):
            guard w.g == client.previewGeom, w.mods.isEmpty, client.previewDown == nil else { return }
            submitPreview(.wheel(dx: InputRouter.cgWheel(w.dx), dy: InputRouter.cgWheel(w.dy)),
                          x: w.x, y: w.y, from: client, now: now)
        case .ping(let c): client.send(.pong(c: c, s: clock.monotonicMs()))
        case .ack(let seq):
            if case .failure = client.acks.ack(seq) { handleUnparsed(.badField("seq"), from: client, now: now) }
        case .act(.release): client.previewDown = nil
        case .idr, .ua, .m: break
        default: note(client, kind: Hub.noteKind(of: message), why: .viewOnly, now: now)
        }
    }

    private func revokePreviewPointer(_ client: ClientSession) {
        client.previewPermit?.set(false)
        client.previewPermit = nil
        client.previewDown = nil
    }

    private func submitPreview(_ gesture: PreviewGesture, x: Double, y: Double, from client: ClientSession, now: TimeInterval) {
        guard let permit = client.previewPermit, permit.value, !client.paused, client.previewOwner == controllerRef,
              let window = client.preview, let picture = client.previewRect, let router = sink as? WindowGestureSink,
              let provider = source as? WindowPreviewProviding, provider.previewStillAllowed(window),
              auth.sessions.isLive(id: client.session.id, now: now) else {
            note(client, kind: .pointer, why: .viewOnly, now: now); return
        }
        guard !client.previewGesturePending else { note(client, kind: .pointer, why: .busy, now: now); return }
        client.previewGesturePending = true
        auth.sessions.userActivity(id: client.session.id, now: now)
        router.performPreviewGesture(gesture, in: window, picture: picture, x: x, y: y,
            authorized: { permit.value && provider.previewStillAllowed(window) }) { [weak self, weak client] why in
            self?.queue.async { [weak self, weak client] in
                guard let self, let client, client.isActive else { return }
                client.previewGesturePending = false
                if let why {
                    self.log.debug("window preview gesture refused", ["why": why])
                    self.note(client, kind: .pointer, why: why, now: self.clock.monotonic())
                } else {
                    self.log.debug("window preview gesture posted")
                    client.wakePreview()
                }
            }
        }
    }

    private func updatePreview(_ client: ClientSession, now: TimeInterval) {
        guard let window = client.preview, let provider = source as? WindowPreviewProviding, client.isActive else { return }
        guard client.previewOwner == controllerRef, provider.previewStillAllowed(window) else {
            close(client, code: WSCloseCode.policyViolation, reason: "preview ended")
            return
        }
        guard !client.paused, !client.previewPending, now >= client.previewNextPoll, client.acks.unacked < WireLimits.jpegAckWindow,
              (client.transport?.pendingBytes ?? Int.max) <= WireLimits.h264MaxPendingBytes else { return }
        client.previewPending = true
        let revision = client.previewRevision
        provider.previewPicture(window, maxEdge: client.jpegSizeCap(maxEdge: config.jpegMaxEdge)) { [weak self, weak client] result in
            self?.queue.async { [weak self, weak client] in
                guard let self, let client, client.isActive, self.clients[client.id] === client else { return }
                client.previewPending = false
                guard client.previewRevision == revision, !client.paused else { return }
                guard client.previewOwner == self.controllerRef, provider.previewStillAllowed(window),
                      self.auth.sessions.isLive(id: client.session.id, now: self.clock.monotonic()) else {
                    self.close(client, code: WSCloseCode.policyViolation, reason: "preview ended")
                    return
                }
                let picture: PreviewPicture
                switch result {
                case .picture(let captured):
                    picture = captured
                case .retryGeometry:
                    // Keep the window open during a resize; clicks need a new, stable picture.
                    client.previewRect = nil
                    client.previewDown = nil
                    client.previewNextPoll = self.clock.monotonic() + 0.25
                    return
                case .ended:
                    self.close(client, code: WSCloseCode.policyViolation, reason: "preview ended")
                    return
                }
                let size = CGSize(width: picture.jpeg.width, height: picture.jpeg.height)
                let moved = client.lastPreviewSize != size || client.previewRect != picture.rect
                let unchanged = !moved && picture.digest == client.lastPreviewDigest
                client.previewPollInterval = unchanged ? min(1, client.previewPollInterval * 2) : 0.25
                client.previewNextPoll = self.clock.monotonic() + client.previewPollInterval
                guard !unchanged else { return }
                if moved {
                    client.previewGeom &+= 1; client.lastPreviewSize = size; client.previewRect = picture.rect
                }
                let before = client.seq
                self.deliver(EncodedFrame(format: .jpeg(width: picture.jpeg.width, height: picture.jpeg.height), flags: .key,
                    captureTsMs: now * 1000, geometry: FrameGeometry(id: client.previewGeom, stageOrigin: .zero,
                    stageSize: picture.rect.size, k: size.width / picture.rect.width), payload: picture.jpeg.data), to: client)
                client.lastPreviewDigest = client.seq == before ? nil : picture.digest
            }
        }
    }

    func deliver(_ frame: EncodedFrame, to preview: ClientSession? = nil) {
        guard !shuttingDown else { return }
        let now = clock.monotonic()
        let isKey = frame.flags.contains(.key)
        var needKey = false
        for client in clients.values where client.isActive && !client.paused && client.codec == frame.format.codec {
            guard preview.map({ client === $0 }) ?? (client.preview == nil) else { continue }
            if let cap = frame.sizeCap, cap != client.jpegSizeCap(maxEdge: config.jpegMaxEdge) { continue }
            let pending = client.transport?.pendingBytes ?? 0
            switch frame.format.codec {
            case .jpeg:
                // At most 2 frames beyond the cumulative ack; otherwise this tick is skipped.
                guard client.acks.unacked < WireLimits.jpegAckWindow, pending <= WireLimits.h264MaxPendingBytes else {
                    client.framesSkipped += 1
                    client.stale = true
                    continue
                }
            case .h264:
                if client.format != frame.format { client.h264.requireKey() }
                switch client.h264.decide(isKey: isKey, pendingBytes: pending, now: now) {
                case .send:
                    break
                case .hold:
                    client.framesSkipped += 1
                    client.stale = true
                    continue
                case .resumeWithKey:
                    client.framesSkipped += 1
                    client.stale = true
                    needKey = true
                    continue
                }
            }

            // `config` for the epoch and `geom` for the geometry always precede the first frame that
            // refers to them (design 5.3).
            if client.format != frame.format {
                client.epoch &+= 1
                client.format = frame.format
                client.send(.config(ServerMessage.Config(epoch: client.epoch, codec: frame.format.codecString,
                                                         w: frame.format.width, h: frame.format.height,
                                                         desc: frame.format.description)))
            }
            let geometry = frame.geometry
            if !client.announcedGeometry.contains(geometry.id) {
                let first = client.firstStageOrigin ?? geometry.stageOrigin
                client.firstStageOrigin = first
                client.announcedGeometry.append(geometry.id)
                if client.announcedGeometry.count > WireLimits.geometryHistory {
                    client.announcedGeometry.removeFirst(client.announcedGeometry.count - WireLimits.geometryHistory)
                }
                client.send(.geom(ServerMessage.Geom(g: geometry.id, w: Double(geometry.stageSize.width),
                                                     h: Double(geometry.stageSize.height), k: geometry.k,
                                                     ox: Double(geometry.stageOrigin.x - first.x),
                                                     oy: Double(geometry.stageOrigin.y - first.y))))
            }

            client.seq &+= 1
            let header = VideoFrameHeader(type: frame.format.codec == .h264 ? .h264 : .jpeg, flags: frame.flags,
                                          epoch: client.epoch, seq: client.seq, captureTsMs: frame.captureTsMs,
                                          geomId: geometry.id)
            client.transport?.sendBinary(header.message(payload: frame.payload))
            client.acks.sent(client.seq)
            if frame.format.codec == .h264 { client.h264.sent(seq: client.seq, isKey: isKey, now: now) }
            client.framesSent += 1
            client.stale = false
        }
        if needKey { requestKeyframe(codec: .h264, now: now, force: false) }
    }
}
