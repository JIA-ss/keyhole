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
