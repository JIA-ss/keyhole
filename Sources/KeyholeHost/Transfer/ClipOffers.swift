import Foundation
import KeyholeCore

/// An open file descriptor that closes when the last owner lets go of it. An offer's token holds
/// one; a download takes it over (docs/transfer.md T5.3, T5.4).
public final class HeldFile: @unchecked Sendable {
    private static let live = Locked<Int>(0)
    /// Descriptors held right now, for `/api/test/transfer`.
    public static var openCount: Int { live.value }

    public let fd: Int32

    public init(fd: Int32) {
        self.fd = fd
        HeldFile.live.withLock { $0 += 1 }
    }

    deinit {
        close(fd)
        HeldFile.live.withLock { $0 -= 1 }
    }
}

/// What the watcher read from the pasteboard and wants to offer. Files and images are already open.
public enum ClipContent {
    case text(String)
    case image(file: HeldFile, size: Int)
    case files([(file: HeldFile, name: String, size: Int)], skipped: Int)

    public var auditKind: AuditEvent.TransferKind {
        switch self {
        case .text: return .text
        case .image: return .image
        case .files: return .files
        }
    }

    public var count: Int {
        if case .files(let files, _) = self { return files.count }
        return 1
    }

    public var bytes: Int {
        switch self {
        case .text(let s): return s.utf8.count
        case .image(_, let size): return size
        case .files(let files, _): return files.reduce(0) { $0 + $1.size }
        }
    }
}

/// One download in progress: reads the held descriptor on an I/O queue, 65536 bytes at a time.
public final class ClipDownload: DownloadSource {
    public let length: Int
    public let kind: AuditEvent.TransferKind
    public let name: String
    let session: SessionID
    let logId: String
    private let file: HeldFile
    private let io: DispatchQueue
    private let net: DispatchQueue
    private let cancelled = Locked(false)
    private let startedAt: TimeInterval
    /// Called once, on the `net` queue, when the response ended.
    var onEnd: ((ClipDownload, _ sent: Int, _ complete: Bool, _ startedAt: TimeInterval) -> Void)?

    init(file: HeldFile, length: Int, kind: AuditEvent.TransferKind, name: String, session: SessionID, logId: String,
         io: DispatchQueue, net: DispatchQueue, now: TimeInterval) {
        self.file = file
        self.length = length
        self.kind = kind
        self.name = name
        self.session = session
        self.logId = logId
        self.io = io
        self.net = net
        self.startedAt = now
    }

    /// The session ended: the next read fails, which ends the response.
    func cancel() {
        cancelled.set(true)
    }

    public func read(offset: Int, count: Int, done: @escaping (Data?) -> Void) {
        let fd = file.fd
        let cancelled = cancelled
        let net = net
        // `file` is captured so that the descriptor outlives the read.
        io.async { [file] in
            _ = file
            var result: Data?
            if !cancelled.value, count > 0 {
                var buffer = [UInt8](repeating: 0, count: count)
                var got = 0
                while got < count {
                    let n = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress! + got, count - got, off_t(offset + got)) }
                    if n > 0 {
                        got += n
                    } else if n < 0, errno == EINTR {
                        continue
                    } else {
                        break
                    }
                }
                if got == count { result = Data(buffer) }
            }
            net.async { done(result) }
        }
    }

    public func ended(sent: Int, complete: Bool) {
        let callback = onEnd
        onEnd = nil
        callback?(self, sent, complete, startedAt)
    }
}

/// The one offer that is alive and its single-use tokens (docs/transfer.md T5.4). `net` queue only.
public final class ClipOffers {
    public enum Claim {
        /// The token is unknown, used, expired or belongs to another session: all the same answer.
        case notFound
        /// Two downloads are running already; the token is not consumed.
        case busy
        case download(ClipDownload)
    }

    private struct Entry {
        var token: String
        var file: HeldFile
        var size: Int
        var name: String
        var kind: AuditEvent.TransferKind
    }

    private struct Offer {
        var id: UInt32
        var session: SessionID
        var logId: String
        var connection: ConnectionID
        var expiresAt: TimeInterval
        var entries: [Entry]
    }

    private var offer: Offer?
    private var nextId: UInt32 = 0
    private var active: [ObjectIdentifier: ClipDownload] = [:]
    private let io: DispatchQueue
    private let net: DispatchQueue
    /// A download ended: for the log and the audit line.
    public var onDownloadEnd: ((ClipDownload, _ sent: Int, _ complete: Bool, _ ms: Int) -> Void)?
    private let clock: any KeyholeClock

    public init(net: DispatchQueue, clock: any KeyholeClock,
                io: DispatchQueue = DispatchQueue(label: "dev.keyhole.transfer.read", attributes: .concurrent)) {
        self.net = net
        self.io = io
        self.clock = clock
    }

    /// Unused tokens of the offer that is alive.
    public var tokenCount: Int { offer?.entries.count ?? 0 }
    public var activeDownloads: Int { active.count }

    /// Replaces the offer: the previous offer's unused tokens die first. Returns the `clip` message.
    public func replace(with content: ClipContent, session: SessionID, logId: String, connection: ConnectionID,
                        now: TimeInterval) -> ServerMessage.Clip {
        revoke()
        nextId &+= 1
        var entries: [Entry] = []
        let wire: ServerMessage.Clip.Content
        switch content {
        case .text(let text):
            wire = .text(text)
        case .image(let file, let size):
            let token = TransferName.newToken()
            entries.append(Entry(token: token, file: file, size: size, name: TransferName.imageName, kind: .image))
            wire = .image(size: size, tok: token)
        case .files(let files, let skipped):
            var list: [ServerMessage.ClipFile] = []
            for item in files {
                let token = TransferName.newToken()
                entries.append(Entry(token: token, file: item.file, size: item.size, name: item.name, kind: .file))
                list.append(ServerMessage.ClipFile(name: item.name, size: item.size, tok: token))
            }
            wire = .files(list, skipped: skipped)
        }
        if !entries.isEmpty {
            offer = Offer(id: nextId, session: session, logId: logId, connection: connection,
                          expiresAt: now + WireLimits.clipTokenLifetime, entries: entries)
        }
        return ServerMessage.Clip(id: nextId, content: wire)
    }

    /// Ends the offer; its descriptors close. Downloads in progress finish.
    public func revoke() {
        offer = nil
    }

    /// Ends the offer when it belongs to one of `sessions`, and aborts their downloads.
    public func sessionsEnded(_ sessions: Set<SessionID>) {
        if let offer, sessions.contains(offer.session) { revoke() }
        for download in active.values where sessions.contains(download.session) { download.cancel() }
    }

    public func expire(now: TimeInterval) {
        if let offer, now >= offer.expiresAt { revoke() }
    }

    /// Takes a token. Every entry is compared, in constant time each, whatever the outcome.
    public func claim(token: String, session: SessionID, now: TimeInterval) -> Claim {
        expire(now: now)
        guard let current = offer else {
            _ = TransferName.constantTimeEqual(token, token)
            return .notFound
        }
        var index: Int?
        for (i, entry) in current.entries.enumerated() where TransferName.constantTimeEqual(entry.token, token) {
            index = i
        }
        guard let index, current.session == session else { return .notFound }
        guard active.count < WireLimits.maxDownloads else { return .busy }
        let entry = current.entries[index]
        offer?.entries.remove(at: index)
        if offer?.entries.isEmpty == true { offer = nil }
        let download = ClipDownload(file: entry.file, length: entry.size, kind: entry.kind, name: entry.name,
                                    session: session, logId: current.logId, io: io, net: net, now: now)
        active[ObjectIdentifier(download)] = download
        download.onEnd = { [weak self] download, sent, complete, startedAt in
            guard let self else { return }
            self.active[ObjectIdentifier(download)] = nil
            let ms = Int(((self.clock.monotonic() - startedAt) * 1000).rounded())
            self.onDownloadEnd?(download, sent, complete, ms)
        }
        return .download(download)
    }
}
