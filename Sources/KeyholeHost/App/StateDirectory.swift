import Foundation
import KeyholeCore

/// The per-user support directory (`~/Library/Application Support/Keyhole`) and the files in it:
///
/// | File | Mode | Content |
/// |---|---|---|
/// | `auth.json` | 0600 | password records (design 10.1) |
/// | `device.key` | 0600 | HMAC key of the device cookie (10.3) |
/// | `limiter.json` | 0600 | daily failure count and revoked device ids (10.3) |
/// | `serve.lock` | 0600 | single-instance lock of `serve` (11) |
/// | `control/unlock-logins` | 0600 | request from `keyhole unlock-logins` to a running `serve` |
///
/// The directory itself is 0700. `KEYHOLE_STATE_DIR` moves it (tests, several instances).
public struct StateDirectory: Sendable, Equatable {
    public static let environmentOverride = "KEYHOLE_STATE_DIR"

    public let path: String

    public init(path: String) {
        self.path = (path as NSString).expandingTildeInPath
    }

    /// `KEYHOLE_STATE_DIR` when set and not empty, else the default under the user's Library.
    public static func resolve(environment: [String: String]) -> StateDirectory {
        if let override = environment[environmentOverride], !override.isEmpty {
            return StateDirectory(path: override)
        }
        return StateDirectory(path: Config.defaultSupportDirectory)
    }

    public var authPath: String { path + "/auth.json" }
    public var deviceKeyPath: String { path + "/device.key" }
    public var limiterPath: String { path + "/limiter.json" }
    public var lockPath: String { path + "/serve.lock" }
    public var controlDirectory: String { path + "/control" }
    public var unlockRequestPath: String { controlDirectory + "/unlock-logins" }
    public var attentionRequestPath: String { controlDirectory + "/notify" }
    /// Uploads and the spool of offered images (docs/transfer.md T7).
    public var transferDirectory: String { path + "/transfer" }
    /// `--test-pasteboard` only: the files `/api/test/pasteboard` puts on the pasteboard.
    public var testClipDirectory: String { path + "/test-clip" }

    public struct IOError: Error, Sendable, Equatable {
        public let message: String
    }

    /// Creates the directory and `control/` with mode 0700. An existing directory is tightened to 0700.
    public func ensure() throws(IOError) {
        for dir in [path, controlDirectory] {
            do {
                try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            } catch {
                throw IOError(message: "cannot create \(dir): \(error.localizedDescription)")
            }
            _ = chmod(dir, 0o700)
        }
    }

    // MARK: Low-level file access

    /// Writes `data` to `file` atomically (temporary file in the same directory, then `rename`), with
    /// mode 0600 from the first byte on.
    public static func writePrivate(_ data: Data, to file: String) throws(IOError) {
        let tmp = file + ".tmp-\(getpid())-\(UInt32.random(in: 0...UInt32.max))"
        let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw IOError(message: "cannot write \(file): \(String(cString: strerror(errno)))") }
        var ok = data.withUnsafeBytes { raw -> Bool in
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
        if ok, fsync(fd) != 0 { ok = false }
        close(fd)
        guard ok, rename(tmp, file) == 0 else {
            let reason = String(cString: strerror(errno))
            unlink(tmp)
            throw IOError(message: "cannot write \(file): \(reason)")
        }
    }

    /// The bytes of a file, or `nil` when it does not exist or cannot be read. Files above 1 MiB are
    /// refused: nothing in this directory is that large.
    public static func readSmall(_ file: String) -> Data? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file),
              let size = (attributes[.size] as? NSNumber)?.intValue, size <= 1 << 20 else { return nil }
        return FileManager.default.contents(atPath: file)
    }

    /// The permission bits of a file, or `nil` when it does not exist.
    public static func mode(of file: String) -> Int? {
        var st = stat()
        guard stat(file, &st) == 0 else { return nil }
        return Int(st.st_mode & 0o7777)
    }

    // MARK: auth.json

    public enum AuthLoad: Sendable, Equatable {
        case loaded(AuthFile)
        /// No file: no password has been set.
        case missing
        /// The file exists but is not usable; the text says why (shown to the owner only).
        case invalid(String)
    }

    public func loadAuth() -> AuthLoad {
        guard FileManager.default.fileExists(atPath: authPath) else { return .missing }
        guard let data = StateDirectory.readSmall(authPath) else { return .invalid("auth.json cannot be read") }
        do throws(AuthFile.DecodeError) {
            return .loaded(try AuthFile.decode(data))
        } catch {
            switch error {
            case .malformed: return .invalid("auth.json is not valid")
            case .unsupportedVersion: return .invalid("auth.json has an unsupported version; run 'keyhole set-password' again")
            case .invalidRecord: return .invalid("auth.json holds an invalid password record; run 'keyhole set-password' again")
            }
        }
    }

    public func writeAuth(_ file: AuthFile) throws(IOError) {
        try ensure()
        try StateDirectory.writePrivate(file.encode(), to: authPath)
    }

    // MARK: device.key

    /// The device-cookie key, created on first use.
    public func loadOrCreateDeviceKey() throws(IOError) -> [UInt8] {
        if let data = StateDirectory.readSmall(deviceKeyPath), data.count == DeviceCookie.keyBytes {
            _ = chmod(deviceKeyPath, 0o600)
            return [UInt8](data)
        }
        try ensure()
        let key = DeviceCookie.generateKey()
        try StateDirectory.writePrivate(Data(key), to: deviceKeyPath)
        return key
    }

    // MARK: limiter.json

    public func loadLimiter() -> LoginLimiter.Persisted? {
        guard let data = StateDirectory.readSmall(limiterPath) else { return nil }
        return try? JSONDecoder().decode(LoginLimiter.Persisted.self, from: data)
    }

    public func saveLimiter(_ persisted: LoginLimiter.Persisted) {
        guard let data = try? JSONEncoder().encode(persisted) else { return }
        try? StateDirectory.writePrivate(data, to: limiterPath)
    }

    // MARK: serve.lock

    /// Takes the single-instance lock. Returns the open descriptor (keep it open for the life of the
    /// process) or `nil` when another `serve` holds it.
    public func acquireServeLock() throws(IOError) -> Int32? {
        try ensure()
        let fd = open(lockPath, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw IOError(message: "cannot open \(lockPath): \(String(cString: strerror(errno)))") }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            close(fd)
            return nil
        }
        return fd
    }
}
