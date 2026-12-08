import Foundation
import Network
import KeyholeCore

/// Receives complete requests from `HTTPWSServer`. Called on the `net` queue.
public protocol HTTPWSServerDelegate: AnyObject {
    /// One request. The delegate answers exactly once, now or later, on the `net` queue, by calling
    /// `peer.respond(_:)` or `peer.upgrade(accept:onText:onClose:)`.
    func server(_ server: HTTPWSServer, peer: Peer, didReceive request: HTTPRequest)
    /// A few times per second, after the server checked its own deadlines.
    func serverTick(_ server: HTTPWSServer, now: TimeInterval)
    /// A request head arrived and no body byte has been taken yet: how is the body to be taken
    /// (docs/transfer.md T4.1)? The default is `.buffered`, the answer for every route but one.
    func server(_ server: HTTPWSServer, peer: Peer, bodyFor request: HTTPRequest, contentLength: Int?) -> BodyDisposition
}

extension HTTPWSServerDelegate {
    public func server(_ server: HTTPWSServer, peer: Peer, bodyFor request: HTTPRequest, contentLength: Int?) -> BodyDisposition {
        .buffered
    }
}

/// How a request body is taken.
public enum BodyDisposition {
    /// Collected in memory, at most 8192 bytes, then delivered with the request.
    case buffered
    /// Not taken at all: this response is sent and the connection closed.
    case reject(HTTPResponse)
    /// Handed to the sink one chunk at a time; the request never reaches `didReceive`.
    case stream(UploadSink)
}

/// Why a streamed body ended before its last byte.
public enum UploadEnd: Sendable, Equatable {
    case timeout
    case disconnected
    /// The sink reported a failed write.
    case failed
}

/// Receives a streamed request body. Every method is called on the `net` queue; the completions are
/// called on the `net` queue too.
public protocol UploadSink: AnyObject {
    var contentLength: Int { get }
    /// Stores one chunk. The next chunk is pulled from the socket only after `done`.
    func write(_ chunk: Data, done: @escaping (Bool) -> Void)
    /// Every byte was written: produce the response.
    func finish(_ reply: @escaping (HTTPResponse) -> Void)
    /// The body will not complete. A returned response is sent before the connection closes.
    func abort(_ end: UploadEnd) -> HTTPResponse?
}

/// Supplies a streamed response body. Called on the `net` queue; `done` is called on the `net` queue.
public protocol DownloadSource: AnyObject {
    /// Bytes announced in `Content-Length`.
    var length: Int { get }
    /// Reads exactly `count` bytes at `offset`; `nil` when that is not possible.
    func read(offset: Int, count: Int, done: @escaping (Data?) -> Void)
    /// The response ended after `sent` body bytes.
    func ended(sent: Int, complete: Bool)
}

/// One accepted TCP connection: HTTP first, then possibly WebSocket (design 3.2, 5.1, 5.2).
///
/// Owns its `HTTPRequestParser` and `WSFrameDecoder` values. Everything runs on the `net` queue.
public final class Peer: ClientTransport {
    private enum Mode {
        case http
        case webSocket
        /// The last bytes were sent with FIN; incoming data is drained until the peer closes or the
        /// deadline passes, so the peer reads our answer instead of a reset.
        case lingering(until: TimeInterval, webSocket: Bool)
        case closed
    }

    public let connectionID: ConnectionID
    /// The TCP peer.
    public let address: PeerAddress
    /// The TCP peer is a trusted proxy.
    public let viaProxy: Bool

    private let connection: NWConnection
    private unowned let server: HTTPWSServer
    private var parser = HTTPRequestParser(headFirst: true)
    private var decoder = WSFrameDecoder()
    private var mode = Mode.http
    private let deadlines: ConnectionDeadlines
    private var phase: ConnectionDeadlines.Phase
    private var idleSince: TimeInterval

    private var awaitingResponse = false
    private var requestIsHead = false
    private var requestWantsClose = false
    private var reading = false
    private var lingerDrained = 0

    public private(set) var pendingBytes = 0
    private var lastWriteProgress: TimeInterval
    private var lastReceiveAt: TimeInterval
    private var lastPingAt: TimeInterval

    /// Ping and pong frames in the last second. The 300 messages per second rule of the Hub counts
    /// text messages; control frames never reach it.
    private var controlFrames = SlidingWindowRate(limit: WireLimits.maxMessagesPerSecond)
    private var pongInFlight = false
    /// The payload of the newest ping that arrived while a pong was being written.
    private var pongWaiting: Data?
    private var onText: ((String) -> Void)?
    private var onClose: ((UInt16) -> Void)?
    private var closeNotified = false

    /// A request body that is being streamed to a sink (docs/transfer.md T4.1).
    private struct Upload {
        let sink: UploadSink
        let wantsClose: Bool
        let deadline: TimeInterval
        var lastProgress: TimeInterval
        var writing = false
    }

    /// A response body that is being streamed from a source.
    private struct Download {
        let source: DownloadSource
        let deadline: TimeInterval
        var sent = 0
        var finished = false
    }

    private var upload: Upload?
    private var download: Download?

    init(id: ConnectionID, connection: NWConnection, address: PeerAddress, viaProxy: Bool, server: HTTPWSServer, now: TimeInterval) {
        self.connectionID = id
        self.connection = connection
        self.address = address
        self.viaProxy = viaProxy
        self.server = server
        self.deadlines = ConnectionDeadlines(viaProxy: viaProxy)
        self.phase = .idle(since: now)
        self.idleSince = now
        self.lastWriteProgress = now
        self.lastReceiveAt = now
        self.lastPingAt = now
    }

    public var isWebSocket: Bool {
        if case .webSocket = mode { return true }
        return false
    }

    private var isClosed: Bool {
        if case .closed = mode { return true }
        return false
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.terminate()
            default:
                break
            }
        }
        connection.start(queue: server.queue)
        receive()
    }

    // MARK: Reading

    private func receive() {
        guard !reading, !isClosed else { return }
        reading = true
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            self.reading = false
            if self.isClosed { return }
            if let data, !data.isEmpty { self.ingest(data) }
            if self.isClosed { return }
            if isComplete || error != nil {
                self.terminate()
                return
            }
            if self.wantsMoreInput { self.receive() }
        }
    }

    /// HTTP reads stop while a request is being answered: one request at a time, natural backpressure.
    private var wantsMoreInput: Bool {
        switch mode {
        case .http:
            if let upload { return !upload.writing }
            return !awaitingResponse
        case .webSocket, .lingering: return true
        case .closed: return false
        }
    }

    private func ingest(_ data: Data) {
        let now = server.now()
        lastReceiveAt = now
        switch mode {
        case .http:
            if case .idle = phase { phase = .head(since: now) }
            process(parser.feed(data), now: now)
        case .webSocket:
            handle(decoder.feed(data))
        case .lingering(_, let webSocket):
            lingerDrained += data.count
            if webSocket {
                // Our close frame is out; the peer's close frame (or a violation) ends the wait.
                _ = decoder.feed(data)
                if decoder.isFinished { terminate() }
            }
            if lingerDrained > 1 << 20 { terminate() }
        case .closed:
            break
        }
    }

    // MARK: HTTP

    private func process(_ result: ParseResult, now: TimeInterval) {
        switch result {
        case .needMore:
            switch parser.phase {
            case .idle:
                // Only empty lines so far: still idle, measured from when the connection went idle.
                phase = .idle(since: idleSince)
            case .head:
                if case .head = phase {} else { phase = .head(since: now) }
            case .body:
                if case .body = phase {} else { phase = .body(since: now) }
            case .failed, .decision, .stream:
                break
            }
        case .request(let request):
            awaitingResponse = true
            requestIsHead = request.method == .head
            requestWantsClose = request.wantsClose
            phase = .writing(lastProgress: now)
            server.dispatch(self, request)
        case .error(let error):
            awaitingResponse = true
            requestIsHead = false
            requestWantsClose = true
            server.noteParseError(error)
            respond(server.undecided(HTTPResponse.parseError(error)))
        case .head(let request, let contentLength):
            switch server.disposition(self, request, contentLength) {
            case .buffered:
                phase = .body(since: now)
                process(parser.continueBuffered(), now: now)
            case .reject(let response):
                awaitingResponse = true
                requestIsHead = request.method == .head
                requestWantsClose = true
                var response = response
                response.close = true
                respond(response)
            case .stream(let sink):
                parser.continueStreamed()
                let length = max(0, sink.contentLength)
                upload = Upload(sink: sink, wantsClose: request.wantsClose,
                                deadline: now + WireLimits.transferDeadlineBase + Double(length) / Double(WireLimits.transferChunk),
                                lastProgress: now)
                // An upload in progress is not an idle connection the admission rules may evict.
                server.admission.setMidResponse(id: connectionID, true)
                pumpUpload(now: now)
            }
        case .body(let chunk, let last):
            guard var current = upload else {
                terminate()
                return
            }
            current.writing = true
            current.lastProgress = now
            upload = current
            current.sink.write(chunk) { [weak self] ok in
                guard let self, !self.isClosed, self.upload != nil else { return }
                let now = self.server.now()
                self.upload?.writing = false
                self.upload?.lastProgress = now
                guard ok else {
                    self.endUpload(.failed)
                    return
                }
                if last {
                    self.finishUpload(now: now)
                } else {
                    self.pumpUpload(now: now)
                }
            }
        }
    }

    // MARK: Streamed bodies

    /// Takes the next piece that is already buffered, or reads from the socket.
    private func pumpUpload(now: TimeInterval) {
        guard upload != nil else { return }
        switch parser.feed(Data()) {
        case .needMore:
            if parser.phase == .idle {
                // A body of zero bytes: nothing to pull.
                finishUpload(now: now)
            } else {
                receive()
            }
        case let result:
            process(result, now: now)
        }
    }

    private func finishUpload(now: TimeInterval) {
        guard let current = upload else { return }
        upload = nil
        awaitingResponse = true
        requestIsHead = false
        requestWantsClose = current.wantsClose
        phase = .writing(lastProgress: now)
        current.sink.finish { [weak self] response in
            self?.respond(response)
        }
    }

    private func endUpload(_ end: UploadEnd) {
        guard let current = upload else { return }
        upload = nil
        let response = current.sink.abort(end)
        guard !isClosed else { return }
        if let response {
            awaitingResponse = true
            requestIsHead = false
            requestWantsClose = true
            var response = response
            response.close = true
            respond(response)
        } else {
            terminate()
        }
    }

    /// Answers the request with a `200` whose body comes from `source`, 65536 bytes at a time, the
    /// next piece read only when the previous one has left the send buffer. The connection closes
    /// afterwards; a source that cannot deliver its announced length ends it early.
    public func respondStream(headers: [HTTPResponse.Header], source: DownloadSource) {
        guard case .http = mode, awaitingResponse, download == nil else {
            source.ended(sent: 0, complete: false)
            return
        }
        let now = server.now()
        let length = max(0, source.length)
        server.admission.setMidResponse(id: connectionID, true)
        phase = .writing(lastProgress: now)
        download = Download(source: source,
                            deadline: now + WireLimits.transferDeadlineBase + Double(length) / Double(WireLimits.transferChunk))
        let head = HTTPResponse.streamHead(headers: headers, contentLength: length)
        if length == 0 {
            finishDownload(complete: true)
            sendFinal(head, webSocket: false)
        } else {
            send(head) { [weak self] in self?.pumpDownload() }
        }
    }

    private func pumpDownload() {
        guard let current = download, !current.finished, !isClosed else { return }
        let want = min(WireLimits.transferChunk, current.source.length - current.sent)
        current.source.read(offset: current.sent, count: want) { [weak self] data in
            guard let self, !self.isClosed, let current = self.download, !current.finished else { return }
            guard let data, data.count == want else {
                // Shorter than announced or unreadable: no terminating byte count, just the close.
                self.terminate()
                return
            }
            let sent = current.sent + want
            self.download?.sent = sent
            if sent >= current.source.length {
                self.finishDownload(complete: true)
                self.sendFinal(data, webSocket: false)
            } else {
                self.send(data) { [weak self] in self?.pumpDownload() }
            }
        }
    }

    private func finishDownload(complete: Bool) {
        guard let current = download, !current.finished else { return }
        download?.finished = true
        current.source.ended(sent: current.sent, complete: complete)
    }

    /// Answers the request that was handed to the delegate.
    public func respond(_ response: HTTPResponse) {
        guard case .http = mode, awaitingResponse else { return }
        var response = response
        if requestWantsClose { response.close = true }
        let data = response.serialize(forHead: requestIsHead)
        server.admission.setMidResponse(id: connectionID, true)
        phase = .writing(lastProgress: server.now())
        if response.closesConnection {
            sendFinal(data, webSocket: false)
        } else {
            send(data) { [weak self] in self?.responseFlushed() }
        }
    }

    private func responseFlushed() {
        guard case .http = mode else { return }
        awaitingResponse = false
        server.admission.requestEnded(id: connectionID)
        let now = server.now()
        idleSince = now
        phase = .idle(since: now)
        // A pipelined request may already be buffered.
        process(parser.feed(Data()), now: now)
        if wantsMoreInput { receive() }
    }

    /// Switches the connection to WebSocket: writes the `101` and starts decoding frames.
    /// - Parameters:
    ///   - onText: one complete text message.
    ///   - onClose: the connection stopped being a usable WebSocket; called at most once, and not
    ///     when the close was started with `closeWebSocket`.
    public func upgrade(accept: String, onText: @escaping (String) -> Void, onClose: @escaping (UInt16) -> Void) {
        guard case .http = mode, awaitingResponse else { return }
        awaitingResponse = false
        mode = .webSocket
        self.onText = onText
        self.onClose = onClose
        let now = server.now()
        lastReceiveAt = now
        lastPingAt = now
        lastWriteProgress = now
        send(WSHandshake.response(accept: accept))
        let rest = parser.takeRemainder()
        if !rest.isEmpty { handle(decoder.feed(rest)) }
        receive()
    }

    // MARK: WebSocket

    private func handle(_ events: [WSEvent]) {
        for event in events {
            guard case .webSocket = mode else { return }
            switch event {
            case .text(let text):
                onText?(text)
            case .ping(let payload):
                guard controlFrames.allow(now: server.now()) else {
                    floodClose()
                    return
                }
                answerPing(payload)
            case .pong:
                guard controlFrames.allow(now: server.now()) else {
                    floodClose()
                    return
                }
            case .close(let code, _):
                // Echo the code, then close TCP after the flush (design 5.2).
                notifyClosed(code ?? 1005)
                sendFinal(WSFrameEncoder.close(code: code ?? WSCloseCode.normal), webSocket: true, peerAlreadyClosed: true)
            case .violation(let code, _):
                notifyClosed(code)
                sendFinal(WSFrameEncoder.close(code: code), webSocket: true)
            }
        }
    }

    /// At most one pong waits to be written. A ping that arrives meanwhile replaces the one that
    /// waits (RFC 6455 5.5.3 allows answering only the most recent ping), so a peer that sends
    /// pings and never reads cannot make the server queue an answer for each of them.
    private func answerPing(_ payload: Data) {
        if pongInFlight {
            pongWaiting = payload
            return
        }
        pongInFlight = true
        send(WSFrameEncoder.pong(payload)) { [weak self] in
            guard let self else { return }
            self.pongInFlight = false
            if let next = self.pongWaiting {
                self.pongWaiting = nil
                self.answerPing(next)
            }
        }
    }

    /// More control frames than any client sends: closed like a flood of messages.
    private func floodClose() {
        notifyClosed(WSCloseCode.policyViolation)
        sendFinal(WSFrameEncoder.close(code: WSCloseCode.policyViolation, reason: "flood"), webSocket: true)
    }

    private func notifyClosed(_ code: UInt16) {
        guard !closeNotified else { return }
        closeNotified = true
        let callback = onClose
        onText = nil
        onClose = nil
        callback?(code)
    }

    public func sendText(_ text: String) {
        guard case .webSocket = mode else { return }
        send(WSFrameEncoder.text(text))
    }

    public func sendBinary(_ data: Data) {
        guard case .webSocket = mode else { return }
        send(WSFrameEncoder.binary(data))
    }

    public func closeWebSocket(code: UInt16, reason: String) {
        guard case .webSocket = mode else { return }
        // The caller started this close and has done its own bookkeeping already.
        closeNotified = true
        onText = nil
        onClose = nil
        sendFinal(WSFrameEncoder.close(code: code, reason: reason), webSocket: true)
    }

    // MARK: Writing

    private func send(_ data: Data, final: Bool = false, then completion: (() -> Void)? = nil) {
        guard !isClosed else { return }
        let count = data.count
        if case .webSocket = mode, pendingBytes + count > WireLimits.wsMaxPendingBytes {
            // The peer does not read. Nothing more is queued for it.
            terminate()
            return
        }
        // A stall is measured from the moment bytes start waiting, not from the last write of an
        // earlier burst: a connection that was quiet for a while is not stalled by its next write.
        if pendingBytes == 0 { lastWriteProgress = server.now() }
        pendingBytes += count
        connection.send(content: data, contentContext: final ? .finalMessage : .defaultMessage, isComplete: true,
                        completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.pendingBytes -= count
            self.lastWriteProgress = self.server.now()
            if error != nil {
                self.terminate()
                return
            }
            completion?()
        })
    }

    /// Sends the last bytes of this connection together with FIN, then waits briefly for the peer.
    private func sendFinal(_ data: Data, webSocket: Bool, peerAlreadyClosed: Bool = false) {
        guard !isClosed else { return }
        mode = .lingering(until: server.now() + Peer.lingerSeconds, webSocket: webSocket)
        send(data, final: true) { [weak self] in
            guard let self else { return }
            if peerAlreadyClosed {
                self.terminate()
            } else {
                // The answer is out; while it lingers the connection may be evicted like an idle one.
                self.server.admission.setMidResponse(id: self.connectionID, false)
            }
        }
        receive()
    }

    static let lingerSeconds: TimeInterval = 2

    // MARK: Deadlines

    func tick(now: TimeInterval) {
        if let upload, case .http = mode {
            if now >= upload.deadline || (!upload.writing && now - upload.lastProgress >= WireLimits.transferStallDeadline) {
                endUpload(.timeout)
            }
            return
        }
        if let download, !download.finished {
            // The write stall of every response, and the absolute limit of a transfer.
            if now >= download.deadline || (pendingBytes > 0 && now - lastWriteProgress >= WireLimits.writeStallDeadline) {
                terminate()
            }
            return
        }
        switch mode {
        case .http:
            guard deadlines.isExpired(phase, now: now) else { return }
            switch phase {
            case .head, .body:
                // The request did not arrive in time (design 5.1, absolute deadlines).
                if !awaitingResponse {
                    awaitingResponse = true
                    requestIsHead = false
                    requestWantsClose = true
                    respond(server.undecided(HTTPResponse.text(408, "request timeout", close: true)))
                } else {
                    terminate()
                }
            case .idle, .writing:
                terminate()
            }
        case .webSocket:
            if pendingBytes > 0, now - lastWriteProgress >= WireLimits.writeStallDeadline {
                terminate()
            } else if now - lastReceiveAt >= WireLimits.clientSilenceTimeout {
                notifyClosed(WSCloseCode.goingAway)
                sendFinal(WSFrameEncoder.close(code: WSCloseCode.goingAway, reason: "silent"), webSocket: true)
            } else if now - lastPingAt >= WireLimits.serverPingInterval {
                lastPingAt = now
                send(WSFrameEncoder.ping())
            }
        case .lingering(let until, _):
            if now >= until { terminate() }
        case .closed:
            break
        }
    }

    /// Closes the connection at once.
    func terminate() {
        guard !isClosed else { return }
        let wasWebSocket: Bool
        switch mode {
        case .webSocket: wasWebSocket = true
        case .lingering(_, let webSocket): wasWebSocket = webSocket
        default: wasWebSocket = false
        }
        mode = .closed
        connection.stateUpdateHandler = nil
        connection.cancel()
        if let current = upload {
            upload = nil
            _ = current.sink.abort(.disconnected)
        }
        finishDownload(complete: false)
        if wasWebSocket { notifyClosed(1006) }
        onText = nil
        onClose = nil
        server.peerClosed(self)
    }
}

/// The connection table the router works with: implemented by `HTTPWSServer`, and by a stand-in in
/// unit tests.
public protocol AdmissionGate: AnyObject {
    var admission: ConnectionAdmission { get set }
    /// Closes a connection that the admission rules chose to evict.
    func evict(_ id: ConnectionID)
}

/// One `NWListener` that speaks HTTP/1.1 and RFC 6455 on the same port (design 3.2, 5.1, 11).
public final class HTTPWSServer: AdmissionGate {
    public enum StartError: Error, Equatable, CustomStringConvertible {
        case addressInUse
        case invalidAddress
        case timeout
        case failed(String)

        public var description: String {
            switch self {
            case .addressInUse: return "the address is already in use"
            case .invalidAddress: return "the bind address or port is not usable"
            case .timeout: return "the listener did not become ready within 3 s"
            case .failed(let text): return text
            }
        }
    }

    public let queue: DispatchQueue
    private let clock: any KeyholeClock
    private let log: Log
    private let bind: PeerAddress?
    public let port: UInt16
    private let trustedProxies: [PeerAddress]
    /// Connection pools and caps; shared with the router, `net` queue only.
    public var admission: ConnectionAdmission
    public weak var delegate: HTTPWSServerDelegate?

    private var listener: NWListener?
    private var peers: [ConnectionID: Peer] = [:]
    private var nextID: ConnectionID = 1
    private var timer: DispatchSourceTimer?
    private var parseErrors = 0

    /// - Parameter bind: the single address to listen on; `nil` listens on every interface
    ///   (`--bind-all`).
    public init(bind: PeerAddress?, port: UInt16, trustedProxies: [PeerAddress], maxWebSockets: Int,
                queue: DispatchQueue, clock: any KeyholeClock, log: Log) {
        self.bind = bind
        self.port = port
        self.trustedProxies = trustedProxies
        self.queue = queue
        self.clock = clock
        self.log = log
        var limits = ConnectionAdmission.Limits()
        limits.webSockets = maxWebSockets
        self.admission = ConnectionAdmission(limits: limits)
    }

    func now() -> TimeInterval { clock.monotonic() }

    public var connectionCount: Int { peers.count }

    /// The connections that are WebSockets right now. For tests.
    var webSocketPeers: [Peer] { peers.values.filter(\.isWebSocket) }

    /// Starts listening and blocks the calling thread (never the `net` queue) until the listener is
    /// ready. A busy port is reported asynchronously as `.failed(EADDRINUSE)` and returned here
    /// (design section 11).
    public func start(timeout: TimeInterval = 3) -> Result<Void, StartError> {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return .failure(.invalidAddress) }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 30
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.allowLocalEndpointReuse = true

        let listener: NWListener
        do {
            if let bind {
                parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(bind.description), port: nwPort)
                listener = try NWListener(using: parameters)
            } else {
                listener = try NWListener(using: parameters, on: nwPort)
            }
        } catch {
            return .failure(.failed("\(error)"))
        }

        let ready = DispatchSemaphore(value: 0)
        let outcome = Locked<Result<Void, StartError>?>(nil)
        listener.stateUpdateHandler = { state in
            let result: Result<Void, StartError>?
            switch state {
            case .ready:
                result = .success(())
            case .failed(let error), .waiting(let error):
                if case .posix(let code) = error, code == .EADDRINUSE {
                    result = .failure(.addressInUse)
                } else {
                    result = .failure(.failed("\(error)"))
                }
            case .cancelled:
                result = .failure(.failed("cancelled"))
            default:
                result = nil
            }
            guard let result else { return }
            let first = outcome.withLock { current -> Bool in
                if current != nil { return false }
                current = result
                return true
            }
            if first { ready.signal() }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.start(queue: queue)

        let waited = ready.wait(timeout: .now() + timeout)
        let result: Result<Void, StartError> = waited == .timedOut ? .failure(.timeout) : (outcome.value ?? .failure(.timeout))
        switch result {
        case .failure:
            listener.stateUpdateHandler = nil
            listener.cancel()
        case .success:
            queue.sync {
                self.listener = listener
                let timer = DispatchSource.makeTimerSource(queue: self.queue)
                timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250), leeway: .milliseconds(50))
                timer.setEventHandler { [weak self] in self?.tick() }
                timer.resume()
                self.timer = timer
            }
        }
        return result
    }

    /// Stops accepting and closes every connection. Call on the `net` queue.
    public func stop() {
        timer?.cancel()
        timer = nil
        listener?.cancel()
        listener = nil
        for peer in Array(peers.values) { peer.terminate() }
    }

    /// Runs the deadline checks now. Called by the timer and, with `--test-hooks`, after the fake
    /// clock moved.
    public func tick() {
        let now = now()
        for peer in Array(peers.values) { peer.tick(now: now) }
        delegate?.serverTick(self, now: now)
    }

    static func peerAddress(of endpoint: NWEndpoint) -> PeerAddress? {
        guard case .hostPort(let host, _) = endpoint else { return nil }
        switch host {
        case .ipv4(let address): return PeerAddress(bytes: [UInt8](address.rawValue))
        case .ipv6(let address): return PeerAddress(bytes: [UInt8](address.rawValue))
        case .name(let name, _): return PeerAddress(name)
        @unknown default: return nil
        }
    }

    private func accept(_ connection: NWConnection) {
        guard listener != nil, let address = HTTPWSServer.peerAddress(of: connection.endpoint) else {
            connection.start(queue: queue)
            connection.cancel()
            return
        }
        let id = nextID
        nextID += 1
        let viaProxy = trustedProxies.contains(address)
        switch admission.accept(id: id, clientKey: ClientKey(address), viaProxy: viaProxy, now: now()) {
        case .reject:
            connection.start(queue: queue)
            connection.cancel()
            return
        case .accept(let evict):
            if let evict, let victim = peers[evict] { victim.terminate() }
        }
        let peer = Peer(id: id, connection: connection, address: address, viaProxy: viaProxy, server: self, now: now())
        peers[id] = peer
        peer.start()
    }

    func dispatch(_ peer: Peer, _ request: HTTPRequest) {
        guard let delegate else {
            peer.respond(undecided(HTTPResponse.text(503, "not ready", close: true)))
            return
        }
        delegate.server(self, peer: peer, didReceive: request)
    }

    func disposition(_ peer: Peer, _ request: HTTPRequest, _ contentLength: Int?) -> BodyDisposition {
        delegate?.server(self, peer: peer, bodyFor: request, contentLength: contentLength) ?? .buffered
    }

    /// Adds the security headers to a response that is sent before any host match or request class
    /// exists (parser errors, timeouts).
    func undecided(_ response: HTTPResponse) -> HTTPResponse {
        var response = response
        response.add(contentsOf: SecurityHeaders.build(host: nil, requestClass: .cleartext))
        return response
    }

    func noteParseError(_ error: HTTPParseError) {
        parseErrors += 1
        if case .badRequest(let reason) = error {
            log.debug("request refused by the parser", ["reason": reason])
        } else {
            log.debug("request refused by the parser", ["status": error.status])
        }
    }

    func peerClosed(_ peer: Peer) {
        guard peers[peer.connectionID] === peer else { return }
        peers[peer.connectionID] = nil
        admission.remove(id: peer.connectionID)
    }

    /// Closes a connection chosen by the admission rules (eviction).
    public func evict(_ id: ConnectionID) {
        peers[id]?.terminate()
    }
}
