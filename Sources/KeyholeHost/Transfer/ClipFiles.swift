import Foundation
import KeyholeCore

/// Opens the files a pasteboard names, each with a deadline (docs/transfer.md T5.3).
///
/// An `open` can block behind a consent prompt of macOS (T2.2, F4). It therefore runs on its own
/// thread; a call that has not returned in time is abandoned (the thread stays blocked until the
/// system answers and then closes the descriptor), at most `maxBlockedOpens` of them at a time, and
/// the folder it was in is not tried again for 10 minutes.
public final class ClipFileOpener: @unchecked Sendable {
    public enum Outcome {
        case accepted(file: HeldFile, name: String, size: Int)
        case unreadable
        case refused
        case tooLarge
        case unsupported
    }

    private struct Attempt {
        var fd: Int32?
        var done = false
        var abandoned = false
    }

    private struct State {
        var outstanding = 0
        var blocked: [(prefix: String, until: TimeInterval)] = []
    }

    /// The blocking call; replaced in tests. Returns a descriptor or -1 with `errno` set.
    public var openCall: (String) -> Int32 = { path in
        Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    }
    public var deadline = WireLimits.clipOpenDeadline
    /// The user whose files may be offered; replaced in tests.
    public var owner: uid_t = geteuid()

    private let state = Locked(State())
    private let home: String
    /// Real paths (no trailing slash) nothing below which is ever offered: the state directory and
    /// the log directory.
    private let privateDirectories: [String]
    private let maxSize: Int
    /// `--test-pasteboard` only: a directory below a private one whose files may be offered (the
    /// test content of `/api/test/pasteboard` lives in the state directory).
    public var exemptDirectories: [String] = []

    public init(home: String, privateDirectories: [String], maxSize: Int) {
        self.home = ClipFileOpener.realPath(home)
        self.privateDirectories = privateDirectories.map(ClipFileOpener.realPath)
        self.maxSize = maxSize
    }

    static func realPath(_ path: String) -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        if realpath(path, &buffer) != nil { return String(cString: buffer) }
        return path
    }

    /// Abandoned opens that have not returned.
    public var outstandingOpens: Int { state.value.outstanding }

    private static func isBelow(_ path: String, _ directory: String) -> Bool {
        path == directory || path.hasPrefix(directory.hasSuffix("/") ? directory : directory + "/")
    }

    /// The folder remembered for an abandoned open: the first two components below the home
    /// directory, or the volume root otherwise.
    func blockPrefix(for path: String) -> String {
        let directory = (path as NSString).deletingLastPathComponent
        if ClipFileOpener.isBelow(directory, home), directory != home {
            let rest = directory.dropFirst(home.count).split(separator: "/")
            return home + "/" + rest.prefix(2).joined(separator: "/")
        }
        let parts = directory.split(separator: "/")
        if parts.first == "Volumes", parts.count >= 2 { return "/Volumes/" + parts[1] }
        return "/"
    }

    /// The path rules for the real path of an opened file.
    func pathAllowed(_ real: String) -> Bool {
        let exempt = exemptDirectories.contains { ClipFileOpener.isBelow(real, ClipFileOpener.realPath($0)) }
        for directory in privateDirectories where !exempt && ClipFileOpener.isBelow(real, directory) { return false }
        if ClipFileOpener.isBelow(real, home + "/Library/Keychains") { return false }
        for component in real.split(separator: "/") where component.hasPrefix(".") { return false }
        return true
    }

    /// `open` with the deadline. `nil`: unreadable (denied, blocked, vanished) or a symbolic link.
    private func timedOpen(_ path: String, now: TimeInterval) -> (fd: Int32?, error: Int32) {
        let prefix = blockPrefix(for: path)
        let allowed = state.withLock { s -> Bool in
            s.blocked.removeAll { now >= $0.until }
            if s.blocked.contains(where: { ClipFileOpener.isBelow(path, $0.prefix) }) { return false }
            return s.outstanding < WireLimits.maxBlockedOpens
        }
        guard allowed else { return (nil, EAGAIN) }

        let attempt = Locked(Attempt())
        let finished = DispatchSemaphore(value: 0)
        let call = openCall
        let state = state
        let errorBox = Locked<Int32>(0)
        Thread.detachNewThread {
            let fd = call(path)
            errorBox.set(fd < 0 ? errno : 0)
            let abandoned = attempt.withLock { a -> Bool in
                a.done = true
                if !a.abandoned { a.fd = fd >= 0 ? fd : nil }
                return a.abandoned
            }
            if abandoned {
                if fd >= 0 { close(fd) }
                state.withLock { $0.outstanding -= 1 }
            }
            finished.signal()
        }
        if finished.wait(timeout: .now() + deadline) == .timedOut {
            // The slot is counted before the attempt is marked abandoned: the thread decrements as
            // soon as it sees the mark, which must never come before the increment.
            state.withLock { $0.outstanding += 1 }
            let abandoned = attempt.withLock { a -> Bool in
                if a.done { return false }
                a.abandoned = true
                return true
            }
            if abandoned {
                state.withLock { $0.blocked.append((prefix, now + WireLimits.blockedPrefixMemory)) }
                return (nil, ETIMEDOUT)
            }
            // The open returned in time after all: nobody else touches the slot.
            state.withLock { $0.outstanding -= 1 }
        }
        return (attempt.value.fd, errorBox.value)
    }

    /// Judges one `public.file-url` value.
    public func open(urlData: Data, now: TimeInterval) -> Outcome {
        guard let text = String(data: urlData, encoding: .utf8), var url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.isFileURL else { return .unsupported }
        // File reference URLs (`file:///.file/id=...`) are resolved first.
        if (url as NSURL).isFileReferenceURL() {
            guard let resolved = (url as NSURL).filePathURL else { return .unreadable }
            url = resolved
        }
        let path = url.path
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { return .unsupported }

        let opened = timedOpen(path, now: now)
        guard let fd = opened.fd else {
            // A symbolic link in the last component is not followed and not offered.
            return opened.error == ELOOP ? .refused : .unreadable
        }
        let file = HeldFile(fd: fd)
        var st = stat()
        guard fstat(fd, &st) == 0 else { return .unreadable }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return .unsupported }
        guard st.st_uid == owner else { return .refused }
        guard st.st_size >= 0, Int(st.st_size) <= maxSize else { return .tooLarge }
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard fcntl(fd, F_GETPATH, &buffer) == 0 else { return .unreadable }
        let real = String(cString: buffer)
        guard pathAllowed(real) else { return .refused }
        // The descriptor was opened non-blocking so that a FIFO could not hang the open.
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) }
        return .accepted(file: file, name: TransferName.sanitize((real as NSString).lastPathComponent), size: Int(st.st_size))
    }
}
