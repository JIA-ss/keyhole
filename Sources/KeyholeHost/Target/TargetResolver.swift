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

/// Resolves `--target` (a bundle id, an application name or `pid:<n>`) to a `TargetGroup` and tells
/// when the group may have changed (design 6.1, 3.2).
///
/// `resolve` reads the process table afresh on every call and may run on any queue; the caller
/// repeats it once per second and whenever `onChange` fires. Only names, bundle identifiers and
/// bundle paths are read.
public final class TargetResolver {
    enum Spec: Equatable {
        case pid(pid_t)
        case text(String)
    }

    /// Bundle identifiers of applications known to be built on Qt without shipping `QtCore.framework`
    /// (statically linked).
    static let builtInQtBundles: Set<String> = ["com.tencent.xinwechat"]

    public let target: String
    let spec: Spec
    private let includeHelpers: Bool
    private let kindOverride: TargetKind?
    /// The pid found by the previous call: a second instance of the same application that starts
    /// later does not take over while the first is alive.
    private let sticky = Locked<pid_t?>(nil)
    private var observers: [NSObjectProtocol] = []

    /// Called on the main thread when an application was launched or terminated.
    public var onChange: (() -> Void)?

    public init(target: String, includeHelpers: Bool = true, kindOverride: TargetKind? = nil) {
        self.target = target
        self.includeHelpers = includeHelpers
        self.kindOverride = kindOverride
        if target.hasPrefix("pid:"), let pid = pid_t(target.dropFirst(4)), pid > 0 {
            spec = .pid(pid)
        } else {
            spec = .text(target)
        }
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
            guard TargetResolver.isAlive(pid) else { return nil }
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
            return nil
        }
        sticky.set(main.pid)
        let bundleURL = main.app?.bundleURL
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
        let bundleId = main.app?.bundleIdentifier
        return TargetGroup(mainPid: main.pid, pids: pids,
                           name: main.app?.localizedName ?? target,
                           bundleId: bundleId,
                           kind: kindOverride ?? TargetResolver.kind(bundleURL: bundleURL, bundleId: bundleId),
                           hidden: main.app?.isHidden ?? false)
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
