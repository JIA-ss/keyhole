import Foundation
import AppKit
import KeyholeCore

/// `keyhole doctor [--json]` (design section 11): exit 0 ok, 2 permission missing, 3 not
/// self-responsible, 4 configuration error.
///
/// This milestone checks what exists so far: configuration, the support directory and its file
/// modes, passwords, permissions (read, never requested), the responsible process and the embedded
/// web client. The checks that belong to capture, input and signing arrive with those stages.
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

    /// Builds the report. `permissions` and `selfResponsible` are parameters so that tests can state
    /// them.
    public static func report(flags: ConfigLayer, environment: [String: String],
                              permissions: SystemState.Permissions = SystemState.preflightPermissions(),
                              selfResponsible: Bool? = SystemState.isSelfResponsible()) -> Report {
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

        report.add("capture", .info, "not part of this build")
        report.add("input", .info, "not part of this build")

        if configFailed {
            report.exitCode = CLI.exitConfig
        } else if selfResponsible == false {
            report.exitCode = CLI.exitNotSelfResponsible
        } else if permissionMissing {
            report.exitCode = CLI.exitPermissionMissing
        }
        return report
    }

    public static func run(json: Bool, flags: ConfigLayer, environment: [String: String]) -> Int32 {
        let report = self.report(flags: flags, environment: environment)
        print(json ? report.json.serialized() : report.text)
        return report.exitCode
    }
}

/// `keyhole setup` (design section 12). The guided setup needs the signed app bundle of a later
/// stage; this milestone prepares the support directory, sets the password when none exists and
/// shows the permission state. It never requests a permission.
public enum SetupCommand {
    public static func run(environment: [String: String]) -> Int32 {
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
        let permissions = SystemState.preflightPermissions()
        CLI.note("Screen Recording: \(permissions.capture ? "granted" : "missing")")
        CLI.note("Accessibility:    \(permissions.accessibility ? "granted" : "missing")")
        CLI.note("Post events:      \(permissions.postEvents ? "granted" : "missing")")
        CLI.note("The guided permission setup needs the signed Keyhole.app, which this build does not contain.")
        return CLI.exitOK
    }
}

/// `keyhole list-apps`: the applications that could be a `--target`, one per line as
/// `bundle-id<TAB>name`. Names and identifiers only; nothing is captured.
public enum ListAppsCommand {
    public static func run() -> Int32 {
        var seen = Set<String>()
        var lines: [String] = []
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            guard let bundle = app.bundleIdentifier, seen.insert(bundle).inserted else { continue }
            let flag = RiskyTargets.isRisky(bundle) ? "\tfull-access" : ""
            lines.append("\(bundle)\t\(app.localizedName ?? "")\(flag)")
        }
        print(lines.sorted().joined(separator: "\n"))
        return CLI.exitOK
    }
}
