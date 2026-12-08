import Foundation
import AppKit
import ScreenCaptureKit
import KeyholeCore

/// `keyhole doctor [--json]` (design section 11): exit 0 ok, 2 permission missing, 3 not
/// self-responsible, 4 configuration error.
///
/// Checked so far: configuration, the support directory and its file modes, passwords, permissions
/// (read, never requested), the responsible process, the embedded web client and capture
/// (ScreenCaptureKit reachable, the H.264 encoder, the target, other instances, the session). The
/// checks that belong to input and signing arrive with those stages.
public enum DoctorCommand {
    public enum Level: String, Sendable {
        case ok, warn, fail, info
    }

    public struct Check: Sendable {
        public var name: String
        public var level: Level
        public var detail: String
    }

    public struct Report: Sendable {
        public var checks: [Check] = []
        public var exitCode: Int32 = CLI.exitOK

        mutating func add(_ name: String, _ level: Level, _ detail: String) {
            checks.append(Check(name: name, level: level, detail: detail))
        }

        public var json: JSONValue {
            .obj(("version", .string(KeyholeVersion.string)),
                 ("exit", .int(Int(exitCode))),
                 ("checks", .array(checks.map {
                     .obj(("name", .string($0.name)), ("level", .string($0.level.rawValue)), ("detail", .string($0.detail)))
                 })))
        }

        public var text: String {
            checks.map { "[\($0.level.rawValue.padding(toLength: 4, withPad: " ", startingAt: 0))] \($0.name): \($0.detail)" }
                .joined(separator: "\n")
        }
    }

    /// What `doctor` found out about capture. Gathered by `gatherCaptureFacts` (which talks to the
    /// system) and judged by `report` (which does not), so the judging can be tested anywhere.
    public struct CaptureFacts: Sendable, Equatable {
        public enum Content: Sendable, Equatable {
            /// Not asked: the permission is missing, and asking would be refused or would prompt.
            case notAsked
            case reachable(displays: Int, applications: Int)
            case failed(String)
        }

        public struct Target: Sendable, Equatable {
            public var running: Bool
            public var kind: TargetKind?
            public var processes: Int
            public var windows: Int
            /// ScreenCaptureKit lists the main process (only known when the content was read).
            public var shareable: Bool?

            public init(running: Bool, kind: TargetKind? = nil, processes: Int = 0, windows: Int = 0, shareable: Bool? = nil) {
                self.running = running
                self.kind = kind
                self.processes = processes
                self.windows = windows
                self.shareable = shareable
            }
        }

        public var content: Content = .notAsked
        /// `nil`: not tried. Otherwise whether a low-latency H.264 session could be made, and whether
        /// it is hardware accelerated.
        public var encoder: (available: Bool, hardware: Bool?)?
        public var target: Target?
        public var otherInstances = 0
        public var session: HostSessionState?
        public var displays = 0

        public init() {}

        public static func == (a: CaptureFacts, b: CaptureFacts) -> Bool {
            a.content == b.content && a.encoder?.available == b.encoder?.available && a.encoder?.hardware == b.encoder?.hardware
                && a.target == b.target && a.otherInstances == b.otherInstances && a.session == b.session && a.displays == b.displays
        }
    }

    /// Reads the capture facts from the system. Nothing is captured: the window list is read for
    /// counts and owners, ScreenCaptureKit is asked for its content list only when the permission
    /// is already granted (it would prompt otherwise), and the encoder is made and released.
    public static func gatherCaptureFacts(config: Config?, permissions: SystemState.Permissions) -> CaptureFacts {
        var facts = CaptureFacts()
        facts.otherInstances = SystemState.otherInstances().count
        facts.session = SessionMonitor().poll()
        facts.displays = WindowTracker.activeDisplays().count
        facts.encoder = H264Encoder.probe()
        var shareablePids: Set<pid_t>?
        if permissions.capture {
            let shim = SCKShim()
            let done = DispatchSemaphore(value: 0)
            let answer = Locked<CaptureFacts.Content>(.failed("no answer"))
            let pids = Locked<Set<pid_t>?>(nil)
            shim.shareableContent(queue: DispatchQueue(label: "dev.keyhole.doctor")) { result in
                switch result {
                case .success(let content):
                    answer.set(.reachable(displays: content.displays.count, applications: content.applications.count))
                    pids.set(Set(content.applications.map(\.processID)))
                case .failure(let failure):
                    answer.set(.failed("\(failure.logCode)"))
                }
                done.signal()
            }
            if done.wait(timeout: .now() + SCKShim.contentTimeout + 1) == .timedOut {
                answer.set(.failed("timeout"))
            }
            facts.content = answer.value
            shareablePids = pids.value
        }
        if let config, !config.testPattern {
            let raw = WindowTracker.readWindowList()
            var owners: [pid_t] = []
            for window in raw where !owners.contains(window.pid) { owners.append(window.pid) }
            // A report, not an attach: the full-access rule is not applied here.
            let resolver = TargetResolver(target: config.target, includeHelpers: !config.noHelpers, kindOverride: config.targetKind,
                                          fullAccessAcknowledged: true)
            if let group = resolver.resolve(windowOwners: owners) {
                let windows = raw.filter { group.contains($0.pid) && $0.layer == 0 }.count
                facts.target = .init(running: true, kind: group.kind, processes: group.pids.count, windows: windows,
                                     shareable: shareablePids.map { $0.contains(group.mainPid) })
            } else {
                facts.target = .init(running: false)
            }
        }
        return facts
    }

    /// Builds the report. `permissions`, `selfResponsible` and `capture` are parameters so that tests
    /// can state them; without `capture` the capture checks say that they were not run.
    public static func report(flags: ConfigLayer, environment: [String: String],
                              permissions: SystemState.Permissions = SystemState.preflightPermissions(),
                              selfResponsible: Bool? = SystemState.isSelfResponsible(),
                              capture: CaptureFacts? = nil,
                              pasteboardAccess: PasteboardAccessState? = nil,
                              insideAppBundle: Bool = SystemState.runsInsideAppBundle()) -> Report {
        var report = Report()
        let directory = StateDirectory.resolve(environment: environment)
        var configFailed = false

        // Configuration: checked when one is given (flags, KEYHOLE_TARGET or a config file).
        let configFile = environment[StateDirectory.environmentOverride].map { !$0.isEmpty } ?? false
            ? directory.path + "/config.json" : ServeCommand.expand(Config.defaultConfigPath)
        let hasConfig = !flags.isEmpty || environment["KEYHOLE_TARGET"] != nil
            || FileManager.default.fileExists(atPath: configFile)
        var config: Config?
        if hasConfig {
            switch ServeCommand.plan(flags: flags, environment: environment) {
            case .success(let plan):
                config = plan.config
                report.add("config", .ok, "valid; port \(plan.config.port)")
                for warning in plan.config.warnings { report.add("config", .warn, warning) }
                if !plan.config.riskFlags.isEmpty {
                    report.add("config", .warn, "risk flags on: \(plan.config.riskFlags.joined(separator: ", "))")
                }
            case .failure(let failure):
                configFailed = true
                report.add("config", .fail, failure.message)
            }
        } else {
            report.add("config", .info, "no configuration given; pass the serve options to check them")
        }

        // Support directory and passwords.
        if let mode = StateDirectory.mode(of: directory.path) {
            report.add("state-dir", mode & 0o077 == 0 ? .ok : .warn,
                       mode & 0o077 == 0 ? "private" : "readable by other users; expected mode 700")
        } else {
            report.add("state-dir", .info, "not created yet")
        }
        switch directory.loadAuth() {
        case .loaded(let file):
            let mode = StateDirectory.mode(of: directory.authPath) ?? 0
            if mode & 0o077 != 0 {
                report.add("password", .warn, "auth.json is readable by other users; expected mode 600")
            } else {
                report.add("password", .ok, file.lan == nil ? "main password set; no LAN password" : "main and LAN password set")
            }
        case .missing:
            if config?.testPasswordFromEnv ?? false {
                report.add("password", .info, "none stored")
            } else {
                // `serve` refuses to start without one.
                configFailed = true
                report.add("password", .fail, "not set; run 'keyhole set-password'")
            }
        case .invalid(let why):
            configFailed = true
            report.add("password", .fail, why)
        }
        if config?.testPasswordFromEnv ?? false {
            report.add("password", .warn, "test password in use (--test-password-from-env)")
        }

        // Permissions.
        report.add("screen-recording", permissions.capture ? .ok : .fail,
                   permissions.capture ? "granted" : "missing; run 'keyhole setup'")
        let viewOnly = config?.viewOnly ?? false
        let inputLevel: Level = viewOnly ? .info : .fail
        report.add("accessibility", permissions.accessibility ? .ok : inputLevel,
                   permissions.accessibility ? "granted" : (viewOnly ? "missing; not needed with --view-only" : "missing; run 'keyhole setup'"))
        report.add("post-events", permissions.postEvents ? .ok : inputLevel,
                   permissions.postEvents ? "granted" : (viewOnly ? "missing; not needed with --view-only" : "missing; run 'keyhole setup'"))
        let permissionMissing = !permissions.capture || (!viewOnly && !permissions.input)

        // Responsible process.
        switch selfResponsible {
        case .some(true):
            report.add("responsible-process", .ok, "keyhole answers for its own permissions")
        case .some(false):
            report.add("responsible-process", .fail,
                       "another process (the terminal or app that started keyhole) answers for its permissions; "
                       + "start Keyhole.app through LaunchServices")
        case .none:
            report.add("responsible-process", .info, "unknown")
        }

        // Web client.
        let assets = WebAssets(webRoot: config?.webRoot.map(ServeCommand.expand))
        let missing = assets.missingFiles()
        report.add("web-client", missing.isEmpty ? .ok : .fail,
                   missing.isEmpty ? "\(assets.names.count) files\(assets.usesWebRoot ? " from --web-root" : " embedded")"
                                   : "missing: \(missing.joined(separator: ", "))")
        if !missing.isEmpty { configFailed = true }

        // Capture (design 6, 7, 8). A failure here does not change the exit code beyond what the
        // permission check already decided: the exit codes of section 11 have no value for it.
        if let capture {
            addCaptureChecks(capture, permissions: permissions, to: &report)
        } else {
            report.add("capture", .info, "not checked")
        }
        // The capability table of design 9.7: which private symbols resolved in this process.
        let caps = SkyLight.shared.capabilities
        for capability in InputCapability.allCases {
            let has = caps.has(capability)
            report.add("input-" + capability.rawValue, has ? .ok : .info,
                       has ? "available" : "unavailable: \(capability.whenUnavailable)")
        }
        report.add("secure-input", .info, SecureInput.isEnabled
            ? "on (a password field has the keyboard somewhere); typed keys may not reach the target"
            : "off")

        // Transfer (docs/transfer.md T9). Shown always; a problem is a warning or a failure only when
        // a transfer option is configured.
        let transferOn = (config?.allowClipboardOut ?? false) || (config?.allowUpload ?? false)
        // The access behaviour is read on the main thread only; elsewhere it is not checked.
        if let access = pasteboardAccess ?? (Thread.isMainThread ? PasteboardAccessState.readOnMainThread() : nil) {
            var detail = access.report
            if !access.allowsReading {
                detail += ": clipboard-out is inactive and the previous clipboard is not restored after a remote paste; "
                    + "allow Keyhole under Privacy & Security > Paste from Other Apps"
            }
            if !insideAppBundle, access != .unavailable { detail += " (measured for this process; the installed app can differ)" }
            report.add("pasteboard-access", access.allowsReading ? .ok : (transferOn ? .warn : .info), detail)
        } else {
            report.add("pasteboard-access", .info, "not checked")
        }
        switch TransferStore.inspect(directory.transferDirectory) {
        case .absent:
            report.add("transfer-dir", .ok, "not created yet")
        case .ok:
            let stored = TransferStore.summary(root: directory.transferDirectory)
            report.add("transfer-dir", .ok, "private; \(stored.count) uploads, \(stored.bytes) bytes")
        case .bad:
            report.add("transfer-dir", .fail, "not a private directory of this user (expected a directory with mode 700); "
                + "uploads and clipboard-out stay off")
            if transferOn { configFailed = true }
        }

        if configFailed {
            report.exitCode = CLI.exitConfig
        } else if selfResponsible == false {
            report.exitCode = CLI.exitNotSelfResponsible
        } else if permissionMissing {
            report.exitCode = CLI.exitPermissionMissing
        }
        return report
    }

    static func addCaptureChecks(_ capture: CaptureFacts, permissions: SystemState.Permissions, to report: inout Report) {
        switch capture.content {
        case .notAsked:
            report.add("capture", permissions.capture ? .info : .fail,
                       permissions.capture ? "not checked" : "Screen Recording permission is missing; nothing can be captured")
        case .reachable(let displays, let applications):
            report.add("capture", displays > 0 ? .ok : .fail,
                       "ScreenCaptureKit answers: \(displays) display\(displays == 1 ? "" : "s"), \(applications) shareable applications")
        case .failed(let why):
            report.add("capture", .fail, "ScreenCaptureKit does not answer (\(why))")
        }
        if capture.displays > 1 {
            report.add("displays", .warn, "\(capture.displays) displays; the stream shows the one that holds most of the target's windows")
        }
        if let encoder = capture.encoder {
            if encoder.available {
                let how = encoder.hardware.map { $0 ? "hardware" : "software" } ?? "unknown acceleration"
                report.add("h264-encoder", encoder.hardware == false ? .warn : .ok, "low-latency H.264 available (\(how))")
            } else {
                report.add("h264-encoder", .warn, "no H.264 encoder session; clients get JPEG")
            }
        }
        if let target = capture.target {
            if !target.running {
                report.add("target", .info, "not running; the stream starts when it does")
            } else {
                var detail = "running; kind \(target.kind?.rawValue ?? "unknown"), \(target.processes) process\(target.processes == 1 ? "" : "es"), "
                    + "\(target.windows) window\(target.windows == 1 ? "" : "s") on screen"
                var level: Level = .ok
                if target.shareable == false {
                    level = .warn
                    detail += "; ScreenCaptureKit does not list it yet"
                } else if target.windows == 0 {
                    level = .info
                }
                report.add("target", level, detail)
            }
        }
        if capture.otherInstances > 0 {
            report.add("other-instances", .warn,
                       "\(capture.otherInstances) other keyhole process\(capture.otherInstances == 1 ? "" : "es") from this executable: "
                       + SystemState.otherInstanceNote)
        }
        switch capture.session {
        case .some(.locked):
            report.add("session", .warn, "the screen is locked; nothing is streamed until it is unlocked")
        case .some(.offConsole):
            report.add("session", .warn, "the login session is not on the console; nothing is streamed")
        case .some(.displayAsleep):
            report.add("session", .info, "the display is asleep")
        case .some(.ok):
            report.add("session", .ok, "unlocked and on the console (lock detection unverified in this build)")
        case .some(.unavailable), .none:
            break
        }
    }

    public static func run(json: Bool, flags: ConfigLayer, environment: [String: String]) -> Int32 {
        let permissions = SystemState.preflightPermissions()
        let config: Config?
        if case .success(let plan) = ServeCommand.plan(flags: flags, environment: environment), !flags.isEmpty || environment["KEYHOLE_TARGET"] != nil {
            config = plan.config
        } else {
            config = nil
        }
        let facts = gatherCaptureFacts(config: config, permissions: permissions)
        let report = self.report(flags: flags, environment: environment, permissions: permissions, capture: facts)
        print(json ? report.json.serialized() : report.text)
        return report.exitCode
    }
}

/// `keyhole setup` (design section 12). The guided setup needs the signed app bundle of a later
/// stage; this milestone prepares the support directory, sets the password when none exists and
/// shows the permission state. It never requests a permission.
public enum SetupCommand {
    public static func run(environment: [String: String], requestPermissions: Bool = false) -> Int32 {
        let directory = StateDirectory.resolve(environment: environment)
        do throws(StateDirectory.IOError) {
            try directory.ensure()
        } catch {
            CLI.error(error.message)
            return CLI.exitFailure
        }
        if case .missing = directory.loadAuth() {
            CLI.note("No password is set yet.")
            let code = SetPasswordCommand.run(lan: false, generate: false, environment: environment)
            if code != CLI.exitOK { return code }
        }
        var permissions = SystemState.preflightPermissions()
        // The system prompts are shown only from the app bundle (the grant then belongs to
        // Keyhole.app) or when the owner asks for them explicitly.
        let mayRequest = SelfTestCommand.mayRequest(option: requestPermissions, insideAppBundle: SystemState.runsInsideAppBundle())
        if mayRequest {
            if !permissions.capture { _ = CGRequestScreenCaptureAccess() }
            if !permissions.input { SelfTestCommand.requestInputPermissions() }
            permissions = SystemState.preflightPermissions()
        }
        CLI.note("Screen Recording: \(permissions.capture ? "granted" : "missing")")
        CLI.note("Accessibility:    \(permissions.accessibility ? "granted" : "missing")")
        CLI.note("Post events:      \(permissions.postEvents ? "granted" : "missing")")
        if !mayRequest, !(permissions.capture && permissions.input) {
            CLI.note("Permissions are requested from Keyhole.app (scripts/make-app.sh, scripts/install.sh), or here with "
                + "--request-permissions; a grant made that way belongs to the program that started keyhole.")
        } else if !(permissions.capture && permissions.input) {
            CLI.note("Grant the missing permissions in System Settings > Privacy & Security, then start Keyhole again.")
        }
        return permissions.capture && permissions.input ? CLI.exitOK : CLI.exitPermissionMissing
    }
}

/// `keyhole list-apps`: the applications that could be a `--target`, one per line, tab separated:
/// `bundle-id  name  pid:N  windows=N  kind [full-access]`. An application without a bundle
/// identifier is listed by `pid:N`, which `--target` accepts too. Listed are the regular
/// applications and every other one that has a normal window on screen (an accessory application
/// can be a target as well). Names, identifiers and window counts only: nothing is captured, and no
/// window title is read.
public enum ListAppsCommand {
    public struct Entry: Sendable, Equatable {
        public var bundleId: String?
        public var name: String
        public var pid: pid_t
        public var windows: Int
        public var kind: TargetKind

        public var line: String {
            var fields = [bundleId ?? "pid:\(pid)", name, "pid:\(pid)", "windows=\(windows)", kind.rawValue]
            // The rule of design 6.1: `serve` asks for the acknowledgement flag for these.
            if FullAccessRule.evaluate(bundleId: bundleId, kind: kind, acknowledged: false) == .needsAcknowledgement {
                fields.append("full-access")
            }
            return fields.joined(separator: "\t")
        }
    }

    /// Sorted by the first column; one line per bundle identifier (the process with most windows).
    public static func lines(_ entries: [Entry]) -> [String] {
        var best: [String: Entry] = [:]
        for entry in entries {
            let key = entry.bundleId ?? "pid:\(entry.pid)"
            if let old = best[key], old.windows >= entry.windows { continue }
            best[key] = entry
        }
        return best.keys.sorted().compactMap { best[$0]?.line }
    }

    public static func entries() -> [Entry] {
        var windows: [pid_t: Int] = [:]
        for window in WindowTracker.readWindowList() where window.layer == 0 {
            windows[window.pid, default: 0] += 1
        }
        var entries: [Entry] = []
        var seen = Set<pid_t>()
        func add(_ app: NSRunningApplication) {
            guard !app.isTerminated, seen.insert(app.processIdentifier).inserted else { return }
            entries.append(Entry(bundleId: app.bundleIdentifier, name: app.localizedName ?? "",
                                 pid: app.processIdentifier, windows: windows[app.processIdentifier] ?? 0,
                                 kind: TargetResolver.kind(bundleURL: app.bundleURL, bundleId: app.bundleIdentifier)))
        }
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular { add(app) }
        // Window owners that the workspace list does not show as regular (accessory applications).
        for pid in windows.keys.sorted() where !seen.contains(pid) {
            if let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy != .prohibited { add(app) }
        }
        return entries
    }

    public static func run() -> Int32 {
        print(lines(entries()).joined(separator: "\n"))
        return CLI.exitOK
    }
}
