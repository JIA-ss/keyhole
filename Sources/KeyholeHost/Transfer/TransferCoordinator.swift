import CryptoKit
import Foundation
import KeyholeCore

/// One `paste` message on its way through the input stage (docs/transfer.md T6.2).
public struct PasteRequest: Sendable, Equatable {
    public var session: SessionID
    public var logId: String
    public var ids: [String]

    public init(session: SessionID, logId: String, ids: [String]) {
        self.session = session
        self.logId = logId
        self.ids = ids
    }
}

/// A value, or the reason it was refused (`NoteReason` is wire vocabulary, not an `Error`).
public enum Refusable<Value> {
    case success(Value)
    case failure(NoteReason)
}

/// What a taken pasteboard holds, until the Cmd+V went out or was refused.
public struct PasteTicket: Sendable {
    var request: PasteRequest
    var kind: AuditEvent.TransferKind
    var bytes: Int
    var saved: Bool
    var startedAt: TimeInterval
}

/// What the input stage needs from the transfer feature. Called on the `input` queue (or the
/// recording sink's queue).
public protocol PasteEngine: AnyObject {
    /// A button-down, a key-down or text is about to be posted for the controller (T5.1).
    func willDeliverInput()
    /// Checks the uploads and puts them on the pasteboard (T6.2 steps 2 to 4).
    func preparePaste(_ request: PasteRequest) -> Refusable<PasteTicket>
    /// Both events of the Cmd+V were delivered: arm the restore.
    func pasteDelivered(_ ticket: PasteTicket)
    /// The Cmd+V was refused: the pasteboard goes back at once.
    func pasteRefused(_ ticket: PasteTicket, why: NoteReason)
}

/// Receives one upload body and stores it (docs/transfer.md T4.1). File I/O runs on the upload's
/// own queue; everything else on the `net` queue.
public final class UploadReceiver: UploadSink {
    public let contentLength: Int
    let id: String
    let kind: TransferStore.Kind
    let session: Session
    private let fd: Int32
    private let io = DispatchQueue(label: "dev.keyhole.transfer.upload")
    private let net: DispatchQueue
    private unowned let coordinator: TransferCoordinator
    private let decorate: (HTTPResponse) -> HTTPResponse
    private let startedAt: TimeInterval
    private var head: [UInt8] = []
    private var lastActivity: TimeInterval
    private var cancelled = false
    private var ended = false

    init(reservation: TransferStore.Reservation, kind: TransferStore.Kind, size: Int, session: Session, net: DispatchQueue,
         coordinator: TransferCoordinator, now: TimeInterval, decorate: @escaping (HTTPResponse) -> HTTPResponse) {
        self.id = reservation.id
        self.fd = reservation.fd
        self.kind = kind
        self.contentLength = size
        self.session = session
        self.net = net
        self.coordinator = coordinator
        self.decorate = decorate
        self.startedAt = now
        self.lastActivity = now
    }

    /// The session ended: the next write fails and the connection closes.
    func cancel() {
        cancelled = true
    }

    public func write(_ chunk: Data, done: @escaping (Bool) -> Void) {
        guard !cancelled, !ended else {
            net.async { done(false) }
            return
        }
        if head.count < TransferName.pngSignature.count {
            head.append(contentsOf: chunk.prefix(TransferName.pngSignature.count - head.count))
        }
        let now = coordinator.clock.monotonic()
        if now - lastActivity >= WireLimits.uploadActivityInterval {
            lastActivity = now
            coordinator.touchSession?(session.id, now)
        }
        let fd = fd
        let net = net
        io.async {
            let ok = chunk.withUnsafeBytes { raw -> Bool in
                var written = 0
                while written < raw.count {
                    let n = Darwin.write(fd, raw.baseAddress! + written, raw.count - written)
                    if n > 0 {
                        written += n
                    } else if n < 0, errno == EINTR {
                        continue
                    } else {
                        return false
                    }
                }
                return true
            }
            net.async { done(ok) }
        }
    }

    public func finish(_ reply: @escaping (HTTPResponse) -> Void) {
        guard !ended else { return }
        ended = true
        let fd = fd
        let net = net
        let store = coordinator.store
        let wall = coordinator.clock.wall()
        let wrongImage = kind == .image && head != TransferName.pngSignature
        let id = id
        let cancelled = cancelled
        io.async { [self] in
            close(fd)
            var ok = false
            if wrongImage || cancelled {
                store.discard(id: id)
            } else {
                ok = store.complete(id: id, wallNow: wall)
            }
            net.async {
                let size = self.contentLength
                self.coordinator.uploadEnded(self, ok: ok, error: ok ? nil : (wrongImage ? "bad_request" : "no_session"))
                if ok {
                    reply(self.decorate(.json(200, .obj(("id", .string(id)), ("size", .int(size))))))
                } else if wrongImage {
                    reply(self.decorate(.error(400, "bad_request")))
                } else {
                    reply(self.decorate(.error(401, "no_session")))
                }
            }
        }
    }

    public func abort(_ end: UploadEnd) -> HTTPResponse? {
        guard !ended else { return nil }
        ended = true
        let fd = fd
        let store = coordinator.store
        let id = id
        io.async {
            close(fd)
            store.discard(id: id)
        }
        let code: StaticString
        let response: HTTPResponse?
        switch end {
        case .timeout:
            code = "timeout"
            response = decorate(.error(408, "timeout"))
        case .disconnected:
            code = "disconnected"
            response = nil
        case .failed:
            code = cancelled ? "no_session" : "quota"
            response = cancelled ? nil : decorate(.error(507, "quota"))
        }
        coordinator.uploadEnded(self, ok: false, error: code)
        return response
    }

    var elapsedMs: Int { Int(((coordinator.clock.monotonic() - startedAt) * 1000).rounded()) }
}

/// Ties the parts of the transfer feature together (docs/transfer.md): the store, the offers, the
/// pasteboard swap and the clipboard watcher. Created when `--allow-upload` or
/// `--allow-clipboard-out` is on and the transfer directory is usable.
///
/// Unless noted, methods are called on the `net` queue.
public final class TransferCoordinator: PasteEngine, @unchecked Sendable {
    public let store: TransferStore
    public let offers: ClipOffers
    public let pasteboard: PasteboardAccess
    public let access: PasteboardAccessMonitor
    public let gate: PasteboardGate
    public let swap: PasteboardSwap?
    public private(set) var watcher: ClipWatcher?
    public let opener: ClipFileOpener
    let clock: any KeyholeClock
    private let config: Config
    private let net: DispatchQueue
    private let work = DispatchQueue(label: "dev.keyhole.transfer.work")
    private let log: Log
    private let audit: AuditLog
    private let controller = Locked<ControllerRef?>(nil)
    private var receivers: [String: UploadReceiver] = [:]
    private var lastPrune: TimeInterval
    private var stopped = false
    /// `--test-hooks`: replaces the local idle time.
    public let idleOverride = Locked<TimeInterval?>(nil)

    /// Sends a message to the connection `ref` names when it still controls. Set by the Hub.
    public var sendToController: ((ControllerRef, ServerMessage) -> Bool)?
    /// Sends a `note clip` to that connection. Set by the Hub.
    public var noteToController: ((ControllerRef, NoteReason) -> Void)?
    /// Refreshes the idle timer of a session. Set by `serve`.
    public var touchSession: ((SessionID, TimeInterval) -> Void)?

    public struct Dependencies {
        /// The target is visible, the host session `ok`, input available. Thread-safe.
        public var inputPossible: () -> Bool
        /// Seconds since the last local hardware input. Thread-safe.
        public var localIdle: () -> TimeInterval
        /// Bundle identifiers of the target and its helpers. Thread-safe.
        public var targetBundles: () -> Set<String>
        public var home: String
        /// The state directory and the log directory.
        public var privateDirectories: [String]

        public init(inputPossible: @escaping () -> Bool, localIdle: @escaping () -> TimeInterval,
                    targetBundles: @escaping () -> Set<String>, home: String, privateDirectories: [String]) {
            self.inputPossible = inputPossible
            self.localIdle = localIdle
            self.targetBundles = targetBundles
            self.home = home
            self.privateDirectories = privateDirectories
        }
    }

    public init(config: Config, store: TransferStore, pasteboard: PasteboardAccess, access: PasteboardAccessMonitor,
                dependencies: Dependencies, net: DispatchQueue, clock: any KeyholeClock, log: Log, audit: AuditLog,
                autoPoll: Bool = true) {
        self.config = config
        self.store = store
        self.pasteboard = pasteboard
        self.access = access
        self.net = net
        self.clock = clock
        self.log = log
        self.audit = audit
        self.gate = PasteboardGate()
        self.offers = ClipOffers(net: net, clock: clock)
        self.lastPrune = clock.monotonic()
        self.opener = ClipFileOpener(home: dependencies.home, privateDirectories: dependencies.privateDirectories,
                                     maxSize: config.transferMaxBytes)
        let access = access
        self.swap = config.uploadEnabled ? PasteboardSwap(pasteboard: pasteboard, gate: gate, access: { access.current }) : nil

        if config.clipboardOutEnabled {
            let controller = controller
            let idleOverride = idleOverride
            let environment = ClipWatcher.Environment(
                controller: { controller.value },
                inputPossible: dependencies.inputPossible,
                localIdle: { idleOverride.value ?? dependencies.localIdle() },
                access: { access.current },
                targetBundles: dependencies.targetBundles,
                spoolDirectory: store.spoolDirectory)
            let watcher = ClipWatcher(pasteboard: pasteboard, gate: gate, environment: environment, opener: opener,
                                      clock: clock, autoPoll: autoPoll)
            self.watcher = watcher
            watcher.onOffer = { [weak self] ref, content in
                guard let self else { return }
                self.net.async { self.deliver(content, to: ref) }
            }
            watcher.onDrop = { [weak self] ref, why in
                guard let self else { return }
                self.net.async { self.dropped(why, for: ref) }
            }
        }
        swap?.onOwnWrite = { [weak self] count in self?.watcher?.ownWrite(changeCount: count) }
        swap?.onRestore = { [weak self] outcome in
            self?.log.info("transfer restore", ["outcome": OwnerText(outcome.rawValue)])
        }
        offers.onDownloadEnd = { [weak self] download, sent, complete, ms in
            guard let self else { return }
            self.log.info("transfer download", ["session": OwnerText(download.logId), "kind": OwnerText(download.kind.rawValue),
                                                "bytes": sent, "complete": complete, "ms": ms])
            self.audit.record(.transferDownload(logId: download.logId, kind: download.kind, bytes: sent, complete: complete))
        }
    }

    public var uploadRouteEnabled: Bool { config.allowUpload }
    public var downloadRouteEnabled: Bool { config.allowClipboardOut }

    // MARK: Control and sessions

    /// Control changed hands (or nobody controls): the watcher disarms, the offer dies, and a
    /// pasteboard that is waiting for its restore gets it now.
    public func controllerChanged(_ ref: ControllerRef?) {
        controller.set(ref)
        watcher?.disarm()
        offers.revoke()
        if let swap, swap.pendingRestore {
            // Only the paste of the previous controller: one the next controller makes while this
            // waits for the gate is not undone before its Cmd+V.
            let generation = swap.generation
            work.async { swap.restoreNow(ifStill: generation) }
        }
    }

    /// Input became unavailable (host locked, input paused or without permission): the watcher
    /// disarms and the offer dies (T5.1). Control does not change, so nothing is restored here.
    public func inputBecameUnavailable() {
        watcher?.disarm()
        offers.revoke()
    }

    public func sessionsEnded(_ sessions: Set<SessionID>) {
        guard !sessions.isEmpty else { return }
        for receiver in receivers.values where sessions.contains(receiver.session.id) { receiver.cancel() }
        offers.sessionsEnded(sessions)
        let pruned = store.sessionsEnded(sessions)
        if pruned.removed > 0 {
            log.info("transfer prune", ["uploads": pruned.removed, "bytes": pruned.bytes])
        }
    }

    public func tick(now: TimeInterval) {
        guard !stopped else { return }
        access.refresh(now: now)
        swap?.tick(now: now)
        offers.expire(now: now)
        if now - lastPrune >= WireLimits.transferPruneInterval {
            lastPrune = now
            prune(now: now)
        }
    }

    private func prune(now: TimeInterval) {
        let pruned = store.prune(now: now)
        if pruned.removed > 0 {
            log.info("transfer prune", ["uploads": pruned.removed, "bytes": pruned.bytes])
        }
    }

    /// The prune at start.
    public func start() {
        let pruned = store.loadAtStart(now: clock.monotonic(), wallNow: clock.wall())
        if pruned.removed > 0 {
            log.info("transfer prune", ["uploads": pruned.removed, "bytes": pruned.bytes])
        }
    }

    public func shutdown() {
        guard !stopped else { return }
        stopped = true
        controller.set(nil)
        watcher?.disarm()
        offers.revoke()
        for receiver in receivers.values { receiver.cancel() }
        swap?.restoreNow()
        pasteboard.release()
    }

    // MARK: Uploads

    /// Reserves room and returns the sink of an accepted upload. `decorate` adds the response
    /// headers of the request's class and host.
    public func beginUpload(session: Session, kind: TransferStore.Kind, name: String, size: Int,
                            decorate: @escaping (HTTPResponse) -> HTTPResponse) -> Result<UploadReceiver, TransferStore.ReserveError> {
        let now = clock.monotonic()
        let stored = kind == .image ? TransferName.imageUploadName(unixTime: clock.wall()) : TransferName.sanitize(name)
        switch store.reserve(session: session.id, kind: kind, name: stored, size: size, now: now) {
        case .failure(let error):
            return .failure(error)
        case .success(let reservation):
            let receiver = UploadReceiver(reservation: reservation, kind: kind, size: size, session: session, net: net,
                                          coordinator: self, now: now, decorate: decorate)
            receivers[reservation.id] = receiver
            touchSession?(session.id, now)
            return .success(receiver)
        }
    }

    func uploadEnded(_ receiver: UploadReceiver, ok: Bool, error: StaticString?) {
        receivers[receiver.id] = nil
        let kind: StaticString = receiver.kind == .image ? "image" : "file"
        if ok {
            log.info("transfer upload", ["session": OwnerText(receiver.session.logId), "kind": kind,
                                         "bytes": receiver.contentLength, "ms": receiver.elapsedMs, "ok": true])
            audit.record(.transferUpload(logId: receiver.session.logId, kind: receiver.kind == .image ? .image : .file,
                                         bytes: receiver.contentLength))
        } else {
            log.info("transfer upload", ["session": OwnerText(receiver.session.logId), "kind": kind,
                                         "bytes": receiver.contentLength, "ms": receiver.elapsedMs, "ok": false,
                                         "error": error ?? "failed"])
        }
    }

    // MARK: Offers

    private func deliver(_ content: ClipContent, to ref: ControllerRef) {
        guard !stopped, controller.value == ref, let send = sendToController else { return }
        let clip = offers.replace(with: content, session: ref.session, logId: ref.logId, connection: ref.connection,
                                  now: clock.monotonic())
        guard send(ref, .clip(clip)) else {
            offers.revoke()
            return
        }
        var skipped = 0
        if case .files(_, let n) = content { skipped = n }
        log.info("clip offer", ["session": OwnerText(ref.logId), "kind": OwnerText(content.auditKind.rawValue),
                                "count": content.count, "bytes": content.bytes, "skipped": skipped])
        audit.record(.clipOffer(logId: ref.logId, kind: content.auditKind, count: content.count, bytes: content.bytes))
    }

    private func dropped(_ why: ClipWatcher.Drop, for ref: ControllerRef) {
        switch why {
        case .note(let reason):
            log.info("clip dropped", ["reason": reason])
            guard !stopped, controller.value == ref else { return }
            noteToController?(ref, reason)
        case .silent(let reason):
            log.info("clip dropped", ["reason": reason])
        }
    }

    public func claim(token: String, session: SessionID) -> ClipOffers.Claim {
        offers.claim(token: token, session: session, now: clock.monotonic())
    }

    // MARK: PasteEngine (input queue)

    public func willDeliverInput() {
        watcher?.arm(now: clock.monotonic())
    }

    public func preparePaste(_ request: PasteRequest) -> Refusable<PasteTicket> {
        guard let swap else { return .failure(.viewOnly) }
        let started = clock.monotonic()
        guard let uploads = store.resolve(ids: request.ids, session: request.session), !uploads.isEmpty else {
            return .failure(.badUpload)
        }
        let bytes = uploads.reduce(0) { $0 + $1.upload.size }
        let form: PasteboardSwap.Form
        let kind: AuditEvent.TransferKind
        if uploads.count == 1, uploads[0].upload.kind == .image {
            guard uploads[0].upload.size <= WireLimits.maxTransferImageBytes,
                  let data = FileManager.default.contents(atPath: uploads[0].path) else { return .failure(.badUpload) }
            form = .image(data)
            kind = .image
        } else {
            form = .files(uploads.map(\.path))
            kind = .files
        }
        switch swap.take(form, now: started) {
        case .failure(let why):
            logPaste(request, kind: kind, bytes: bytes, why: why, saved: false, started: started)
            return .failure(why)
        case .success(let saved):
            return .success(PasteTicket(request: request, kind: kind, bytes: bytes, saved: saved, startedAt: started))
        }
    }

    private func logPaste(_ request: PasteRequest, kind: AuditEvent.TransferKind, bytes: Int, why: NoteReason?, saved: Bool,
                          started: TimeInterval) {
        let ms = Int(((clock.monotonic() - started) * 1000).rounded())
        if let why {
            log.info("transfer paste", ["session": OwnerText(request.logId), "kind": OwnerText(kind.rawValue),
                                        "count": request.ids.count, "bytes": bytes, "ok": false, "why": why, "saved": saved, "ms": ms])
        } else {
            log.info("transfer paste", ["session": OwnerText(request.logId), "kind": OwnerText(kind.rawValue),
                                        "count": request.ids.count, "bytes": bytes, "ok": true, "saved": saved, "ms": ms])
        }
    }

    public func pasteDelivered(_ ticket: PasteTicket) {
        let now = clock.monotonic()
        swap?.armRestore(now: now)
        store.markPasted(ids: ticket.request.ids, now: now)
        logPaste(ticket.request, kind: ticket.kind, bytes: ticket.bytes, why: nil, saved: ticket.saved, started: ticket.startedAt)
        audit.record(.transferPaste(logId: ticket.request.logId, kind: ticket.kind, count: ticket.request.ids.count, bytes: ticket.bytes))
    }

    public func pasteRefused(_ ticket: PasteTicket, why: NoteReason) {
        swap?.restoreNow()
        logPaste(ticket.request, kind: ticket.kind, bytes: ticket.bytes, why: why, saved: ticket.saved, started: ticket.startedAt)
    }

    // MARK: Reports for the test hooks

    static func sha256(_ data: Data) -> String {
        Hex.encode(SHA256.hash(data: data))
    }

    /// `GET /api/test/pasteboard`: what the pasteboard of this run holds. No content, only sizes
    /// and hashes.
    public func pasteboardReport() -> JSONValue {
        guard gate.lock(timeout: 2) else { return .obj(("error", .string("busy"))) }
        defer { gate.unlock() }
        let itemTypes = pasteboard.itemTypes()
        let all = Set(pasteboard.types()).union(itemTypes.flatMap { $0 })
        var kinds: [JSONValue] = []
        var members: [(String, JSONValue?)] = [("changeCount", .int(pasteboard.changeCount))]
        var files: [JSONValue] = []
        for (index, types) in itemTypes.enumerated() where types.contains(PasteboardTypes.fileURL) {
            guard let data = pasteboard.data(item: index, type: PasteboardTypes.fileURL), let text = String(data: data, encoding: .utf8),
                  let url = URL(string: text), url.isFileURL else { continue }
            let content = FileManager.default.contents(atPath: url.path)
            files.append(.obj(("name", .string(url.lastPathComponent)), ("size", .int(content?.count ?? -1)),
                              ("sha256", .string(content.map(TransferCoordinator.sha256) ?? ""))))
        }
        if !files.isEmpty { kinds.append(.string("files")) }
        var image: JSONValue?
        if all.contains(PasteboardTypes.png), let png = pasteboard.data(type: PasteboardTypes.png) {
            kinds.append(.string("image"))
            image = .obj(("bytes", .int(png.count)), ("sha256", .string(TransferCoordinator.sha256(png))),
                         ("tiff", .bool(all.contains(PasteboardTypes.tiff))))
        }
        var text: JSONValue?
        if let data = pasteboard.data(type: PasteboardTypes.utf8Text) {
            kinds.append(.string("text"))
            text = .obj(("bytes", .int(data.count)), ("sha256", .string(TransferCoordinator.sha256(data))))
        }
        members.append(("kinds", .array(kinds)))
        members.append(("items", .int(itemTypes.count)))
        members.append(("files", .array(files)))
        members.append(("image", image))
        members.append(("text", text))
        members.append(("markers", .array(PasteboardTypes.markers.filter { all.contains($0) }.map { .string($0) })))
        members.append(("pendingRestore", .bool(swap?.pendingRestore ?? false)))
        return .object(members.compactMap { key, value in value.map { JSONMember(key, $0) } })
    }

    /// `GET /api/test/transfer`: no ids, names or tokens.
    public func transferReport() -> JSONValue {
        let uploads = store.snapshot.map { upload -> JSONValue in
            .obj(("size", .int(upload.size)), ("kind", .string(upload.kind.rawValue)), ("pasted", .bool(upload.pastedAt != nil)),
                 ("complete", .bool(upload.complete)))
        }
        return .obj(("uploads", .array(uploads)), ("bytes", .int(store.totalBytes)), ("tokens", .int(offers.tokenCount)),
                    ("openFiles", .int(HeldFile.openCount)))
    }
}
