import Foundation
import KeyholeCore

/// Notices what other `keyhole` commands wrote into the support directory while `serve` runs
/// (design 3.2, 10.1): a new `auth.json` from `keyhole set-password`, and the request file of
/// `keyhole unlock-logins`.
///
/// The directory is polled once per second with `stat`. A password change therefore takes effect
/// within about a second without any signal or socket between the two processes.
public final class ControlWatcher {
    /// What identifies one version of a file.
    struct Stamp: Equatable {
        var inode: UInt64
        var size: Int64
        var seconds: Int
        var nanoseconds: Int

        static func of(_ path: String) -> Stamp? {
            var st = stat()
            guard stat(path, &st) == 0 else { return nil }
            return Stamp(inode: UInt64(st.st_ino), size: Int64(st.st_size), seconds: st.st_mtimespec.tv_sec,
                         nanoseconds: st.st_mtimespec.tv_nsec)
        }
    }

    private let directory: StateDirectory
    private let queue: DispatchQueue
    private let watchPasswords: Bool
    private var authStamp: Stamp?
    private var timer: DispatchSourceTimer?

    /// Called on `queue` with the freshly loaded file.
    public var onPasswordFileChange: ((StateDirectory.AuthLoad) -> Void)?
    /// Called on `queue`.
    public var onUnlockRequest: (() -> Void)?

    /// - Parameter watchPasswords: `false` when the password came from the environment
    ///   (`--test-password-from-env`): the file is then not what `serve` uses.
    public init(directory: StateDirectory, queue: DispatchQueue, watchPasswords: Bool) {
        self.directory = directory
        self.queue = queue
        self.watchPasswords = watchPasswords
        self.authStamp = Stamp.of(directory.authPath)
    }

    public func start(interval: TimeInterval = 1) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in self?.poll() }
        timer.resume()
        self.timer = timer
    }

    public func stop() {
        timer?.cancel()
        timer = nil
    }

    /// One look at the directory. Internal so that tests can drive it without a timer.
    func poll() {
        if watchPasswords {
            let stamp = Stamp.of(directory.authPath)
            if stamp != authStamp {
                authStamp = stamp
                onPasswordFileChange?(directory.loadAuth())
            }
        }
        if FileManager.default.fileExists(atPath: directory.unlockRequestPath) {
            unlink(directory.unlockRequestPath)
            onUnlockRequest?()
        }
    }
}
