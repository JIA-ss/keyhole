import Foundation
import AppKit
import KeyholeCore

/// The target process group (design 6.1): the main process plus the helper processes whose bundle
/// lies inside the target's `.app`.
public struct TargetGroup: Sendable, Equatable {
    public var mainPid: pid_t
    /// The main pid first, then the helpers in ascending order.
    public var pids: [pid_t]
    /// The application's display name, or the `--target` text when the process has none.
    public var name: String
    public var bundleId: String?
    public var kind: TargetKind
    /// `NSRunningApplication.isHidden` of the main process.
    public var hidden: Bool

    public func contains(_ pid: pid_t) -> Bool {
        pids.contains(pid)
    }
}

/// What identifies one process for as long as it lives: a pid is reused, a pid with its start
/// time is not.
public struct ProcessStamp: Sendable, Equatable {
    public var seconds: UInt64
    public var microseconds: UInt64

    public init(seconds: UInt64, microseconds: UInt64) {
        self.seconds = seconds
        self.microseconds = microseconds
    }

    /// The start time of a running process, or `nil` when there is none with this pid (or it
    /// belongs to somebody else).
    public static func of(_ pid: pid_t) -> ProcessStamp? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return ProcessStamp(seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
    }
}

/// Resolves `--target` (a bundle id, an application name or `pid:<n>`) to a `TargetGroup` and tells
/// when the group may have changed (design 6.1, 3.2).
///
/// `resolve` reads the process table afresh on every call and may run on any queue; the caller
/// repeats it once per second and whenever `onChange` fires. Only names, bundle identifiers and
/// bundle paths are read.
///
/// Two rules are applied on every call, because the process behind a target changes while the
/// server runs:
///
/// - **Full access.** The process that was found is put to `FullAccessRule` with its own bundle
///   identifier and kind. A target that needs `--i-understand-full-access` and did not get it is
///   not a target: `resolve` returns `nil` and `refusal` says why. The check at start cannot do
///   this alone: a target named by display name that is not running has no bundle identifier yet.
/// - **`pid:N` means one process.** The start time of the process is taken when the resolver is
///   made. Once that process is gone the target is gone for good; another process that is later
///   given the same pid is never attached.
public final class TargetResolver {
    enum Spec: Equatable {
        case pid(pid_t)
        case text(String)
    }

    /// A process that matches `--target` and is refused by the full-access rule.
    public struct Refusal: Sendable, Equatable {
        public var pid: pid_t
        public var name: String
        public var bundleId: String?
        public var kind: TargetKind
    }

    /// Bundle identifiers of applications known to be built on Qt without shipping `QtCore.framework`
    /// (statically linked).
    static let builtInQtBundles: Set<String> = ["com.tencent.xinwechat"]

    public let target: String
    let spec: Spec
    private let includeHelpers: Bool
    private let kindOverride: TargetKind?
    private let fullAccessAcknowledged: Bool
    private let stampOf: (pid_t) -> ProcessStamp?
    /// `pid:N` only: the process the pid meant when the resolver was made; `nil` when there was none.
    private let pinned: ProcessStamp?
    private let pidGone = Locked(false)
    private let refused = Locked<Refusal?>(nil)
    /// The pid found by the previous call: a second instance of the same application that starts
    /// later does not take over while the first is alive.
    private let sticky = Locked<pid_t?>(nil)
    private var observers: [NSObjectProtocol] = []

    /// Called on the main thread when an application was launched or terminated.
    public var onChange: (() -> Void)?

    /// - Parameters:
    ///   - fullAccessAcknowledged: `--i-understand-full-access`. Without it a risky or
    ///     Chromium-based process is never returned.
    ///   - stampOf: reads a process's start time (replaced in tests).
    public init(target: String, includeHelpers: Bool = true, kindOverride: TargetKind? = nil,
                fullAccessAcknowledged: Bool = false, stampOf: @escaping (pid_t) -> ProcessStamp? = ProcessStamp.of) {
        self.target = target
        self.includeHelpers = includeHelpers
        self.kindOverride = kindOverride
        self.fullAccessAcknowledged = fullAccessAcknowledged
        self.stampOf = stampOf
        if target.hasPrefix("pid:"), let pid = pid_t(target.dropFirst(4)), pid > 0 {
            spec = .pid(pid)
            pinned = TargetResolver.isAlive(pid) ? stampOf(pid) : nil
        } else {
            spec = .text(target)
            pinned = nil
        }
    }

    /// The process that matched `--target` in the last `resolve` and was refused by the
    /// full-access rule; `nil` when nothing was refused.
    public var refusal: Refusal? { refused.value }

    /// `pid:N` only: whether the process the pid named when the resolver was made can still be
    /// (or become) the target. `false` once it is gone, or when there never was one.
    public var pidTargetExists: Bool {
        guard case .pid = spec else { return true }
        return pinned != nil && !pidGone.value
    }

    deinit {
        stopWatching()
    }

    // MARK: Launch and terminate watch

    /// Registers for launch and termination notices. They are delivered only while the main run loop
    /// runs; the caller's periodic `resolve` is what correctness rests on.
    public func startWatching() {
        guard observers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
                     NSWorkspace.didHideApplicationNotification, NSWorkspace.didUnhideApplicationNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.onChange?()
            })
        }
    }

    public func stopWatching() {
        let center = NSWorkspace.shared.notificationCenter
        for observer in observers { center.removeObserver(observer) }
        observers = []
    }

    // MARK: Resolution

    static func isAlive(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    private func matches(_ app: NSRunningApplication, text: String) -> Bool {
        let wanted = text.lowercased()
        if app.bundleIdentifier?.lowercased() == wanted { return true }
        return app.localizedName?.lowercased() == wanted
    }

    private func findMain(windowOwners: [pid_t]) -> (pid: pid_t, app: NSRunningApplication?)? {
        switch spec {
        case .pid(let pid):
            guard let pinned, !pidGone.value else { return nil }
            guard TargetResolver.isAlive(pid), stampOf(pid) == pinned else {
                // The process ended. Whatever gets this pid next is somebody else.
                pidGone.set(true)
                return nil
            }
            return (pid, NSRunningApplication(processIdentifier: pid))
        case .text(let text):
            if let pid = sticky.value, TargetResolver.isAlive(pid) {
                if let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated, matches(app, text: text) {
                    return (pid, app)
                }
            }
            // A bundle identifier is looked up directly; this does not depend on the run loop.
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: text).first(where: { !$0.isTerminated }) {
                return (app.processIdentifier, app)
            }
            let wanted = text.lowercased()
            let running = NSWorkspace.shared.runningApplications.filter { !$0.isTerminated }
            if let app = running.first(where: { $0.bundleIdentifier?.lowercased() == wanted })
                ?? running.first(where: { $0.localizedName?.lowercased() == wanted }) {
                return (app.processIdentifier, app)
            }
            // The owners of on-screen windows: found even when the workspace list is stale because
            // the main run loop is not running.
            for pid in windowOwners {
                if let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated, matches(app, text: text) {
                    return (pid, app)
                }
            }
            return nil
        }
    }

    /// The current group, or `nil` when the target is not running.
    ///
    /// - Parameter windowOwners: pids that own on-screen windows (from a window-list snapshot); used
    ///   to find the target and its helpers without relying on the workspace's cached list.
    public func resolve(windowOwners: [pid_t] = []) -> TargetGroup? {
        var owners: [pid_t] = []
        for pid in windowOwners where !owners.contains(pid) { owners.append(pid) }
        guard let main = findMain(windowOwners: owners) else {
            sticky.set(nil)
            refused.set(nil)
            return nil
        }
        sticky.set(main.pid)
        let bundleURL = main.app?.bundleURL
        // The full-access rule, for the process that is really there now.
        let foundBundleId = main.app?.bundleIdentifier
        let foundKind = kindOverride ?? TargetResolver.kind(bundleURL: bundleURL, bundleId: foundBundleId)
        if FullAccessRule.evaluate(bundleId: foundBundleId, kind: foundKind, acknowledged: fullAccessAcknowledged) == .needsAcknowledgement {
            refused.set(Refusal(pid: main.pid, name: main.app?.localizedName ?? target, bundleId: foundBundleId, kind: foundKind))
            return nil
        }
        refused.set(nil)
        var pids = [main.pid]
        if includeHelpers, let root = bundleURL?.standardizedFileURL.path, root.hasSuffix(".app") {
            let prefix = root + "/"
            var helpers = Set<pid_t>()
            for app in NSWorkspace.shared.runningApplications where !app.isTerminated {
                if app.processIdentifier != main.pid, let path = app.bundleURL?.standardizedFileURL.path, path.hasPrefix(prefix) {
                    helpers.insert(app.processIdentifier)
                }
            }
            for pid in owners where pid != main.pid && !helpers.contains(pid) {
                if let path = NSRunningApplication(processIdentifier: pid)?.bundleURL?.standardizedFileURL.path, path.hasPrefix(prefix) {
                    helpers.insert(pid)
                }
            }
            pids.append(contentsOf: helpers.sorted())
        }
        return TargetGroup(mainPid: main.pid, pids: pids,
                           name: main.app?.localizedName ?? target,
                           bundleId: foundBundleId,
                           kind: foundKind,
                           hidden: main.app?.isHidden ?? false)
    }

    // MARK: Installed applications (names only)

    /// Where applications are looked for by name when the target is not running.
    public static let applicationDirectories = [
        "/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities",
        "/System/Library/CoreServices", "/System/Library/CoreServices/Applications", "~/Applications",
    ]

    /// An installed application that `--target` names while it is not running: by bundle identifier
    /// through LaunchServices, or by name (the bundle's file name, its `CFBundleName` or
    /// `CFBundleDisplayName`, case-insensitive) in the usual application directories. Only
    /// `Info.plist` names and the bundle's framework directory are read. Used at start so that the
    /// full-access rule can refuse a risky target before it is launched; the rule is applied again
    /// to the real process when it appears, so a miss here delays the refusal and never avoids it.
    public static func installedApplication(named target: String,
                                            directories: [String] = applicationDirectories) -> (bundleId: String?, kind: TargetKind)? {
        func describe(_ url: URL) -> (bundleId: String?, kind: TargetKind) {
            let bundleId = Bundle(url: url)?.bundleIdentifier
            return (bundleId, kind(bundleURL: url, bundleId: bundleId))
        }
        let looksLikeBundleId = target.contains(".") && !target.contains(" ") && !target.contains("/")
        if looksLikeBundleId, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: target) {
            return describe(url)
        }
        let wanted = target.lowercased()
        let manager = FileManager.default
        for directory in directories {
            let path = (directory as NSString).expandingTildeInPath
            guard let entries = try? manager.contentsOfDirectory(atPath: path) else { continue }
            for entry in entries.sorted() where entry.hasSuffix(".app") {
                let url = URL(fileURLWithPath: path).appendingPathComponent(entry)
                if String(entry.dropLast(4)).lowercased() == wanted { return describe(url) }
                guard let info = Bundle(url: url)?.infoDictionary else { continue }
                let names = ["CFBundleDisplayName", "CFBundleName"].compactMap { (info[$0] as? String)?.lowercased() }
                if names.contains(wanted) { return describe(url) }
            }
        }
        return nil
    }

    /// `chromium` when the bundle carries the Electron or CEF framework, `qt` for a QtCore framework
    /// or a bundle from the built-in table, else `appkit` (design 6.1).
    public static func kind(bundleURL: URL?, bundleId: String?) -> TargetKind {
        if let bundleId, builtInQtBundles.contains(bundleId.lowercased()) { return .qt }
        guard let bundleURL else { return .appkit }
        let frameworks = bundleURL.appendingPathComponent("Contents/Frameworks").path
        let manager = FileManager.default
        for name in ["Electron Framework.framework", "Chromium Embedded Framework.framework"]
        where manager.fileExists(atPath: frameworks + "/" + name) {
            return .chromium
        }
        if let entries = try? manager.contentsOfDirectory(atPath: frameworks) {
            // Chromium-based browsers ship "<Name> Framework.framework" with their helper apps inside.
            for entry in entries where entry.hasSuffix(" Framework.framework") {
                let base = frameworks + "/" + entry
                if manager.fileExists(atPath: base + "/Helpers") || manager.fileExists(atPath: base + "/Versions/Current/Helpers") {
                    return .chromium
                }
            }
            if entries.contains("QtCore.framework") { return .qt }
        }
        return .appkit
    }
}
