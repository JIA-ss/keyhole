import Foundation
import KeyholeCore

/// The transfer directory (docs/transfer.md T7): one private directory per upload, the quota, and
/// the prune rules. Thread-safe; the registry is in memory, the directory is the only thing on disk.
///
/// ```
/// <state>/transfer/            0700
/// <state>/transfer/<id>/       0700, one upload
/// <state>/transfer/<id>/.part  0600, while receiving
/// <state>/transfer/<id>/<name> 0600, complete
/// <state>/transfer/out/        0700, spool for offered images
/// ```
public final class TransferStore: @unchecked Sendable {
    public enum Kind: String, Sendable, Equatable {
        case file, image
    }

    public struct Upload: Sendable, Equatable {
        public var id: String
        /// `nil` for an upload kept from an earlier run.
        public var session: SessionID?
        public var kind: Kind
        /// The sanitised file name inside the upload's directory.
        public var name: String
        /// `Content-Length` while receiving, the stored size afterwards.
        public var size: Int
        public var complete: Bool
        /// Monotonic time of the last paste; `nil` when never pasted.
        public var pastedAt: TimeInterval?
        /// Monotonic time the upload was accepted (for an upload of an earlier run: derived from
        /// the directory's modification time).
        public var createdAt: TimeInterval
    }

    public enum ReserveError: Error, Sendable, Equatable {
        case busy
        case quota
    }

    public struct Reservation {
        public var id: String
        /// The open `.part` file. The receiver closes it.
        public var fd: Int32
    }

    public enum DirectoryState: Sendable, Equatable {
        case absent
        case ok
        case bad
    }

    public static let partName = ".part"
    public static let spoolName = "out"
    static let pastedAttribute = "dev.keyhole.pasted"
    static let quarantineAttribute = "com.apple.quarantine"

    public let root: String
    private let quotaBytes: Int
    private let log: Log
    private let lock = NSLock()
    private var uploads: [String: Upload] = [:]
    /// Free bytes of the volume that holds `path`; replaced in tests.
    public var freeSpace: (String) -> Int64? = TransferStore.volumeFreeSpace

    public init(root: String, quotaBytes: Int, log: Log = .disabled) {
        self.root = root
        self.quotaBytes = quotaBytes
        self.log = log
    }

    public var spoolDirectory: String { root + "/" + TransferStore.spoolName }

    public func directory(of id: String) -> String { root + "/" + id }

    // MARK: The directory

    /// What is at `path`: nothing, a real directory of this user with mode 0700, or anything else.
    public static func inspect(_ path: String) -> DirectoryState {
        var st = stat()
        guard lstat(path, &st) == 0 else { return errno == ENOENT ? .absent : .bad }
        guard (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == geteuid(), (st.st_mode & 0o777) == 0o700 else { return .bad }
        return .ok
    }

    /// Creates the directory and its spool when absent and checks both. `false`: the transfer
    /// feature must stay off for this run.
    public func prepare() -> Bool {
        for path in [root, spoolDirectory] {
            switch TransferStore.inspect(path) {
            case .absent:
                guard mkdir(path, 0o700) == 0, TransferStore.inspect(path) == .ok else { return false }
            case .ok:
                break
            case .bad:
                // The spool is Keyhole's own scratch space: a wrong entry there is replaced.
                guard path == spoolDirectory, (try? FileManager.default.removeItem(atPath: path)) != nil,
                      mkdir(path, 0o700) == 0, TransferStore.inspect(path) == .ok else { return false }
            }
        }
        return true
    }

    static func volumeFreeSpace(_ path: String) -> Int64? {
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return nil }
        return Int64(fs.f_bavail) * Int64(fs.f_bsize)
    }

    private func remove(_ path: String) {
        // `removeItem` removes a symbolic link itself and never follows links inside a directory.
        try? FileManager.default.removeItem(atPath: path)
    }

    private static func fileSize(_ path: String) -> Int? {
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        return Int(st.st_size)
    }

    // MARK: Start

    /// The prune at start: nothing of an earlier run survives except uploads that were pasted less
    /// than 24 h ago (the target may still read them).
    @discardableResult
    public func loadAtStart(now: TimeInterval, wallNow: TimeInterval) -> (removed: Int, bytes: Int) {
        lock.lock()
        defer { lock.unlock() }
        uploads.removeAll()
        var removed = 0, bytes = 0
        for name in (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? [] {
            let path = root + "/" + name
            if name == TransferStore.spoolName {
                emptySpool()
                continue
            }
            var st = stat()
            guard lstat(path, &st) == 0 else { continue }
            let isDirectory = (st.st_mode & S_IFMT) == S_IFDIR
            var kept = false
            if isDirectory, TransferName.isUploadId(name), getxattr(path, TransferStore.pastedAttribute, nil, 0, 0, XATTR_NOFOLLOW) >= 0 {
                let age = max(0, wallNow - TimeInterval(st.st_mtimespec.tv_sec))
                let files = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
                if age <= WireLimits.uploadRetention, files.count == 1, let file = files.first, file != TransferStore.partName,
                   let size = TransferStore.fileSize(path + "/" + file) {
                    let kind: Kind = file.hasPrefix("image-") && file.hasSuffix(".png") ? .image : .file
                    uploads[name] = Upload(id: name, session: nil, kind: kind, name: file, size: size, complete: true,
                                           pastedAt: now - WireLimits.pastedGrace - 1, createdAt: now - age)
                    kept = true
                }
            }
            if !kept {
                if isDirectory, TransferName.isUploadId(name) {
                    removed += 1
                    bytes += directoryBytes(path)
                }
                remove(path)
            }
        }
        return (removed, bytes)
    }

    private func directoryBytes(_ path: String) -> Int {
        var total = 0
        for file in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] {
            total += TransferStore.fileSize(path + "/" + file) ?? 0
        }
        return total
    }

    private func emptySpool() {
        let spool = spoolDirectory
        guard TransferStore.inspect(spool) == .ok else { return }
        for file in (try? FileManager.default.contentsOfDirectory(atPath: spool)) ?? [] {
            remove(spool + "/" + file)
        }
    }

    // MARK: Uploads

    private func storedBytes() -> Int {
        uploads.values.reduce(0) { $0 + $1.size }
    }

    /// Reserves room for an upload and creates its directory and `.part` file.
    ///
    /// Concurrency first (`busy`), then the quota with eviction of uploads pasted more than 600 s
    /// ago, then the free space of the volume.
    public func reserve(session: SessionID, kind: Kind, name: String, size: Int, now: TimeInterval) -> Result<Reservation, ReserveError> {
        lock.lock()
        defer { lock.unlock() }
        let receiving = uploads.values.filter { !$0.complete }
        guard receiving.count < WireLimits.maxUploadsTotal,
              receiving.filter({ $0.session == session }).count < WireLimits.maxUploadsPerSession else { return .failure(.busy) }

        var total = storedBytes()
        if total + size > quotaBytes {
            let evictable = uploads.values
                .filter { $0.complete && $0.pastedAt.map { now - $0 > WireLimits.pastedGrace } == true }
                .sorted { ($0.pastedAt ?? 0, $0.id) < ($1.pastedAt ?? 0, $1.id) }
            var victims: [Upload] = []
            for upload in evictable where total + size > quotaBytes {
                victims.append(upload)
                total -= upload.size
            }
            guard total + size <= quotaBytes else { return .failure(.quota) }
            for victim in victims {
                uploads[victim.id] = nil
                remove(directory(of: victim.id))
            }
        }
        if let free = freeSpace(root), free < Int64(size) + Int64(WireLimits.transferFreeSpaceReserve) {
            return .failure(.quota)
        }

        let id = TransferName.newUploadId()
        let dir = directory(of: id)
        guard mkdir(dir, 0o700) == 0 else { return .failure(.quota) }
        let fd = open(dir + "/" + TransferStore.partName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            remove(dir)
            return .failure(.quota)
        }
        uploads[id] = Upload(id: id, session: session, kind: kind, name: name, size: size, complete: false,
                             pastedAt: nil, createdAt: now)
        return .success(Reservation(id: id, fd: fd))
    }

    /// The body arrived: gives the file its name and the quarantine attribute. `false` when the
    /// upload is gone (its session ended) or the rename failed; the directory is then removed.
    public func complete(id: String, wallNow: TimeInterval) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard var upload = uploads[id], !upload.complete else { return false }
        let dir = directory(of: id)
        let final = dir + "/" + upload.name
        guard rename(dir + "/" + TransferStore.partName, final) == 0, let size = TransferStore.fileSize(final) else {
            uploads[id] = nil
            remove(dir)
            return false
        }
        let quarantine = String(format: "0081;%08x;Keyhole;", UInt32(truncatingIfNeeded: Int(wallNow)))
        let failed = quarantine.withCString { setxattr(final, TransferStore.quarantineAttribute, $0, strlen($0), 0, XATTR_NOFOLLOW) } != 0
        if failed { log.debug("quarantine attribute not set", ["errno": errno]) }
        upload.size = size
        upload.complete = true
        uploads[id] = upload
        return true
    }

    /// Forgets an upload and deletes its directory (failed, cancelled, refused).
    public func discard(id: String) {
        lock.lock()
        defer { lock.unlock() }
        guard uploads.removeValue(forKey: id) != nil else { return }
        remove(directory(of: id))
    }

    /// `true` while `id` names an upload that is still wanted (its session has not ended).
    public func isReceiving(id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return uploads[id].map { !$0.complete } ?? false
    }

    /// The complete uploads behind `ids`, in order, when every one belongs to `session` and its
    /// file still exists; `nil` otherwise (`bad_upload`).
    public func resolve(ids: [String], session: SessionID) -> [(upload: Upload, path: String)]? {
        lock.lock()
        defer { lock.unlock() }
        var out: [(Upload, String)] = []
        for id in ids {
            guard let upload = uploads[id], upload.complete, upload.session == session else { return nil }
            let path = directory(of: id) + "/" + upload.name
            guard TransferStore.fileSize(path) != nil else { return nil }
            out.append((upload, path))
        }
        return out
    }

    public func markPasted(ids: [String], now: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        for id in ids {
            guard uploads[id] != nil else { continue }
            uploads[id]?.pastedAt = now
            _ = setxattr(directory(of: id), TransferStore.pastedAttribute, "1", 1, 0, XATTR_NOFOLLOW)
        }
    }

    /// Sessions ended: their uploads that were never pasted (complete or still arriving) go.
    @discardableResult
    public func sessionsEnded(_ sessions: Set<SessionID>) -> (removed: Int, bytes: Int) {
        lock.lock()
        defer { lock.unlock() }
        var removed = 0, bytes = 0
        for upload in uploads.values {
            guard let session = upload.session, sessions.contains(session), upload.pastedAt == nil else { continue }
            uploads[upload.id] = nil
            remove(directory(of: upload.id))
            removed += 1
            bytes += upload.size
        }
        return (removed, bytes)
    }

    /// The periodic prune: uploads older than 24 h, the spool, and everything in the directory that
    /// is not a known upload (stray `.part` files, entries that are not id-named directories,
    /// symbolic links), removed without being followed.
    @discardableResult
    public func prune(now: TimeInterval) -> (removed: Int, bytes: Int) {
        lock.lock()
        defer { lock.unlock() }
        var removed = 0, bytes = 0
        for upload in uploads.values where upload.complete && now - upload.createdAt > WireLimits.uploadRetention {
            uploads[upload.id] = nil
            remove(directory(of: upload.id))
            removed += 1
            bytes += upload.size
        }
        for name in (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? [] {
            if name == TransferStore.spoolName {
                emptySpool()
                continue
            }
            let path = root + "/" + name
            var st = stat()
            guard lstat(path, &st) == 0 else { continue }
            let isDirectory = (st.st_mode & S_IFMT) == S_IFDIR
            if isDirectory, uploads[name] != nil {
                // A known upload holds exactly its one file; anything else in there is removed.
                let expected = uploads[name].map { $0.complete ? $0.name : TransferStore.partName }
                for file in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] where file != expected {
                    remove(path + "/" + file)
                }
                continue
            }
            remove(path)
        }
        return (removed, bytes)
    }

    /// Forgets and deletes every upload. Unit tests only.
    func discardAllForTests() {
        lock.lock()
        defer { lock.unlock() }
        for id in uploads.keys { remove(directory(of: id)) }
        uploads.removeAll()
    }

    // MARK: Reports

    public var snapshot: [Upload] {
        lock.lock()
        defer { lock.unlock() }
        return uploads.values.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }

    public var totalBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return storedBytes()
    }

    /// For `doctor`: the number and total size of the uploads stored under `root`, read from disk.
    public static func summary(root: String) -> (count: Int, bytes: Int) {
        var count = 0, bytes = 0
        for name in (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? [] where TransferName.isUploadId(name) {
            let dir = root + "/" + name
            var st = stat()
            guard lstat(dir, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { continue }
            count += 1
            for file in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] {
                bytes += fileSize(dir + "/" + file) ?? 0
            }
        }
        return (count, bytes)
    }
}
