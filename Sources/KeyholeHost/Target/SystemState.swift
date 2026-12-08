import Foundation
import AppKit
import ApplicationServices
import CoreGraphics
import KeyholeCore

/// Facts about the process and the Mac that the commands need before anything is captured or
/// posted (design 3.2, 6.2, 10.1, 12).
///
/// This milestone holds the permission preflights, the launch-context checks and the responsible
/// process diagnostic. Lock, console and Secure Input state arrive with the capture and input stages.
public enum SystemState {
    // MARK: Permissions

    public struct Permissions: Sendable, Equatable {
        /// Screen Recording.
        public var capture: Bool
        /// Accessibility.
        public var accessibility: Bool
        /// Permission to post events.
        public var postEvents: Bool

        /// What `state.perm.input` reports: both input permissions.
        public var input: Bool { accessibility && postEvents }
    }

    /// Reads the three permission states. These calls never show a prompt and never add the process
    /// to a list in System Settings; the request variants are used by `keyhole setup` only.
    public static func preflightPermissions() -> Permissions {
        Permissions(capture: CGPreflightScreenCaptureAccess(),
                    accessibility: AXIsProcessTrusted(),
                    postEvents: CGPreflightPostEventAccess())
    }

    // MARK: Launch context

    /// The executable lives inside an `.app` bundle (`…/Name.app/Contents/MacOS/name`).
    public static func runsInsideAppBundle(executablePath: String? = Bundle.main.executablePath) -> Bool {
        guard let executablePath else { return false }
        let parts = (executablePath as NSString).resolvingSymlinksInPath.split(separator: "/")
        guard parts.count >= 4 else { return false }
        return parts[parts.count - 2] == "MacOS" && parts[parts.count - 3] == "Contents"
            && parts[parts.count - 4].hasSuffix(".app")
    }

    /// The process was started by launchd (a LaunchAgent, or LaunchServices).
    public static func runsUnderLaunchd() -> Bool {
        getppid() == 1
    }

    // MARK: Responsible process

    private typealias ResponsiblePidFunction = @convention(c) (pid_t) -> pid_t

    /// The pid macOS holds responsible for `pid` when it evaluates privacy permissions, or `nil` when
    /// the lookup function is not available (design 9.7: "unknown" in `doctor`).
    public static func responsiblePid(for pid: pid_t = getpid()) -> pid_t? {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else {
            return nil
        }
        let function = unsafeBitCast(symbol, to: ResponsiblePidFunction.self)
        let result = function(pid)
        return result > 0 ? result : nil
    }

    /// `true` when the process answers for its own permissions, `false` when another process (a
    /// terminal, an IDE) does, `nil` when unknown.
    public static func isSelfResponsible() -> Bool? {
        responsiblePid().map { $0 == getpid() }
    }

    // MARK: Other instances of this executable

    /// Explains what `otherInstances` means for capture; used by `serve`, `doctor` and the log.
    public static let otherInstanceNote = "macOS tells command-line capture clients apart by executable path, so the capture of "
        + "one keyhole process can be delivered to another one started from the same file; stop the other process, or run "
        + "this one from a copy of the executable at another path"

    /// Other running processes started from the same executable file as this one.
    ///
    /// Why it matters (measured, macOS 27): the capture daemon identifies a client without a bundle
    /// by its executable path. While an older process of the same executable is connected and not
    /// streaming, a new stream of this process stops with `SCStreamError` -3805 and the streams
    /// after it start without an error and deliver nothing. A copy of the executable at another
    /// path is a separate client and is not affected.
    public static func otherInstances(executablePath: String? = ownExecutablePath()) -> [pid_t] {
        guard let executablePath else { return [] }
        let capacity = proc_listallpids(nil, 0)
        guard capacity > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(capacity) + 32)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard count > 0 else { return [] }
        let own = getpid()
        return pids.prefix(Int(count)).filter { $0 > 0 && $0 != own && path(of: $0) == executablePath }.sorted()
    }

    public static func ownExecutablePath() -> String? {
        path(of: getpid())
    }

    private static func path(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return buffer.withUnsafeBufferPointer { String(decoding: UnsafeRawBufferPointer(start: $0.baseAddress, count: Int(length)), as: UTF8.self) }
    }

    // MARK: Network interfaces

    /// The addresses of every interface that is up, for the Host allowlist of `--bind-all`
    /// (design 5.1). Link-local IPv6 addresses are left out: a browser cannot put them in a `Host`
    /// header without a zone.
    public static func interfaceAddresses() -> [PeerAddress] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return [] }
        defer { freeifaddrs(first) }
        var out: [PeerAddress] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard entry.pointee.ifa_flags & UInt32(IFF_UP) != 0, let address = entry.pointee.ifa_addr else { continue }
            switch Int32(address.pointee.sa_family) {
            case AF_INET:
                let bytes = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { pointer in
                    withUnsafeBytes(of: pointer.pointee.sin_addr) { [UInt8]($0) }
                }
                if let peer = PeerAddress(bytes: bytes), !out.contains(peer) { out.append(peer) }
            case AF_INET6:
                let bytes = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { pointer in
                    withUnsafeBytes(of: pointer.pointee.sin6_addr) { [UInt8]($0) }
                }
                // fe80::/10
                if bytes.count == 16, bytes[0] == 0xfe, bytes[1] & 0xc0 == 0x80 { continue }
                if let peer = PeerAddress(bytes: bytes), !out.contains(peer) { out.append(peer) }
            default:
                continue
            }
        }
        return out
    }

    // MARK: Target lookup (names only)

    public struct TargetIdentity: Sendable, Equatable {
        /// The application's display name, or the `--target` text when it is not running.
        public var name: String
        /// The bundle identifier, or `nil` when it is unknown.
        public var bundleId: String?
        public var running: Bool
    }

    /// Finds the application `--target` names among the running ones: `pid:N`, a bundle identifier,
    /// or a display name (case-insensitive). Only the name and the bundle identifier are read; the
    /// target group, its windows and the launch watch belong to `TargetResolver` (a later stage).
    public static func identifyTarget(_ target: String) -> TargetIdentity {
        let apps = NSWorkspace.shared.runningApplications
        func identity(_ app: NSRunningApplication) -> TargetIdentity {
            TargetIdentity(name: app.localizedName ?? target, bundleId: app.bundleIdentifier, running: true)
        }
        if target.hasPrefix("pid:"), let pid = Int32(target.dropFirst(4)) {
            if let app = apps.first(where: { $0.processIdentifier == pid }) { return identity(app) }
            return TargetIdentity(name: target, bundleId: nil, running: false)
        }
        let wanted = target.lowercased()
        if let app = apps.first(where: { $0.bundleIdentifier?.lowercased() == wanted }) { return identity(app) }
        if let app = apps.first(where: { $0.localizedName?.lowercased() == wanted }) { return identity(app) }
        // Not running. Text shaped like a reverse-DNS name is taken as the bundle identifier, so that
        // the full-access rule applies before the application is started.
        let looksLikeBundleId = target.contains(".") && !target.contains(" ") && !target.contains("/")
        return TargetIdentity(name: target, bundleId: looksLikeBundleId ? target : nil, running: false)
    }
}

// MARK: - Lock, console and display state

/// Whether the Mac's login session can be streamed and operated right now (design section 8).
///
/// Lock detection fails closed: the session counts as locked when **either** the session dictionary
/// says so **or** a `com.apple.screenIsLocked` notification arrived without a later
/// `com.apple.screenIsUnlocked`. The notifications are delivered only while the main run loop runs;
/// the dictionary is read on every `poll`.
public final class SessionMonitor {
    private let lockedByNotification = Locked(false)
    private let sawLockNotification = Locked(false)
    private let lockCounter = Locked<UInt64>(0)
    private var observers: [NSObjectProtocol] = []

    public init() {}

    deinit {
        stop()
    }

    public func start() {
        guard observers.isEmpty else { return }
        let center = DistributedNotificationCenter.default()
        observers.append(center.addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: nil) { [weak self] _ in
            self?.lockedByNotification.set(true)
            self?.sawLockNotification.set(true)
            self?.lockCounter.withLock { $0 &+= 1 }
        })
        observers.append(center.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: nil) { [weak self] _ in
            self?.lockedByNotification.set(false)
        })
    }

    public func stop() {
        let center = DistributedNotificationCenter.default()
        for observer in observers { center.removeObserver(observer) }
        observers = []
    }

    /// `true` once a lock notification has been received in this run (for `doctor`'s "lock detection
    /// unverified" line).
    public var lockNotificationObserved: Bool { sawLockNotification.value }

    /// Invalidates badge observations even if a lock and unlock fall between tracker polls.
    var lockGeneration: UInt64 { lockCounter.value }

    /// What the session dictionary says, without the notification signal.
    public static func sessionFacts() -> (locked: Bool, onConsole: Bool) {
        guard let info = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            // No window-server session at all (an ssh login): nothing can be shown or operated.
            return (false, false)
        }
        let locked = (info["CGSSessionScreenIsLocked"] as? Bool) ?? ((info["CGSSessionScreenIsLocked"] as? Int).map { $0 != 0 } ?? false)
        let onConsole = (info["kCGSSessionOnConsoleKey"] as? Bool) ?? ((info["kCGSSessionOnConsoleKey"] as? Int).map { $0 != 0 } ?? true)
        return (locked, onConsole)
    }

    /// Combines the signals: `locked` wins over `off_console`, which wins over `display_asleep`.
    public static func combine(dictionaryLocked: Bool, notificationLocked: Bool, onConsole: Bool, displayAsleep: Bool) -> HostSessionState {
        if dictionaryLocked || notificationLocked { return .locked }
        if !onConsole { return .offConsole }
        if displayAsleep { return .displayAsleep }
        return .ok
    }

    public func poll() -> HostSessionState {
        let facts = SessionMonitor.sessionFacts()
        return SessionMonitor.combine(dictionaryLocked: facts.locked, notificationLocked: lockedByNotification.value,
                                      onConsole: facts.onConsole, displayAsleep: CGDisplayIsAsleep(CGMainDisplayID()) != 0)
    }
}
