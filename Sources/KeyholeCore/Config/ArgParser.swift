import Foundation

/// A command-line or configuration problem. The message is built from what the owner typed and is
/// shown to the owner only.
public struct ConfigError: Error, Sendable, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
}

/// The value kinds an option can have.
public enum OptionKind: Sendable, Equatable {
    /// Present or absent; `--name` or `--name=true|false`.
    case flag
    case int
    case double
    case string
    /// Repeatable. With `splitCommas`, one occurrence may carry several values.
    case list(splitCommas: Bool)
}

/// One `serve` option: its name on the command line (without dashes), in the config file (same
/// name) and in the environment (`KEYHOLE_` + upper case with underscores).
public struct OptionSpec: Sendable, Equatable {
    public let name: String
    public let kind: OptionKind
    public let help: String

    public var environmentName: String {
        "KEYHOLE_" + name.uppercased().replacingOccurrences(of: "-", with: "_")
    }
}

/// One source of option values: the command line, the environment or the config file.
public struct ConfigLayer: Sendable, Equatable {
    public enum Value: Sendable, Equatable {
        case bool(Bool)
        case scalar(String)
        case list([String])
    }

    public var values: [String: Value] = [:]

    public init() {}

    public subscript(_ name: String) -> Value? {
        get { values[name] }
        set { values[name] = newValue }
    }

    public var isEmpty: Bool { values.isEmpty }
}

/// The commands of design section 11.
public enum Command: Sendable, Equatable {
    case serve
    case setPassword(lan: Bool, generate: Bool)
    case unlockLogins
    case notify
    case setup
    case doctor(json: Bool)
    case listApps
    case selftest(capture: Bool, input: Bool, takeover: Bool, report: String?)
    case version
    case help

    public var name: String {
        switch self {
        case .serve: return "serve"
        case .setPassword: return "set-password"
        case .unlockLogins: return "unlock-logins"
        case .notify: return "notify"
        case .setup: return "setup"
        case .doctor: return "doctor"
        case .listApps: return "list-apps"
        case .selftest: return "selftest"
        case .version: return "version"
        case .help: return "help"
        }
    }
}

public struct ParsedCommand: Sendable, Equatable {
    public var command: Command
    /// Options given on the command line. Only `serve` (and `doctor`, which inspects the same
    /// configuration) has any.
    public var flags: ConfigLayer

    public init(command: Command, flags: ConfigLayer = ConfigLayer()) {
        self.command = command
        self.flags = flags
    }
}

/// Command-line parsing. Pure: no file or environment access.
public enum ArgParser {
    /// Every `serve` option (design section 11).
    public static let serveOptions: [OptionSpec] = [
        OptionSpec(name: "config", kind: .string, help: "configuration file (default ~/Library/Application Support/Keyhole/config.json)"),
        OptionSpec(name: "target", kind: .string, help: "bundle id, app name or pid:N (required)"),
        OptionSpec(name: "target-kind", kind: .string, help: "appkit | chromium | qt (default: detected)"),
        OptionSpec(name: "no-helpers", kind: .flag, help: "do not include helper processes inside the target's bundle"),
        OptionSpec(name: "i-understand-full-access", kind: .flag, help: "acknowledge that this target gives the remote user the run of the Mac"),
        OptionSpec(name: "port", kind: .int, help: "listening port (default 8787)"),
        OptionSpec(name: "bind", kind: .string, help: "address to bind (default 127.0.0.1)"),
        OptionSpec(name: "bind-all", kind: .flag, help: "bind every interface; plain-HTTP clients become reachable"),
        OptionSpec(name: "behind-proxy", kind: .flag, help: "trust X-Forwarded-* from 127.0.0.1 and ::1"),
        OptionSpec(name: "trusted-proxy", kind: .list(splitCommas: true), help: "additional trusted proxy addresses"),
        OptionSpec(name: "allowed-host", kind: .list(splitCommas: true), help: "extra accepted Host value, host[:port] (repeatable)"),
        OptionSpec(name: "view-only", kind: .flag, help: "never accept input"),
        OptionSpec(name: "lan-allow-input", kind: .flag, help: "let plain-HTTP sessions send input (readable and modifiable on that network path)"),
        OptionSpec(name: "fps", kind: .int, help: "frames per second, 5-60 (default 30)"),
        OptionSpec(name: "scale", kind: .string, help: "auto | 1 | 2 (default auto)"),
        OptionSpec(name: "kbps", kind: .int, help: "H.264 bitrate, 200-20000 (default: from picture size)"),
        OptionSpec(name: "max-fps", kind: .int, help: "ceiling for client requests (default 30)"),
        OptionSpec(name: "max-kbps", kind: .int, help: "ceiling for client requests (default 12000)"),
        OptionSpec(name: "max-scale", kind: .int, help: "ceiling for client requests, 1 or 2 (default 2)"),
        OptionSpec(name: "encoder", kind: .string, help: "lowlatency | standard (default lowlatency)"),
        OptionSpec(name: "annexb", kind: .flag, help: "debug: send Annex B instead of AVCC"),
        OptionSpec(name: "jpeg-quality", kind: .double, help: "0.1-1.0 (default 0.6)"),
        OptionSpec(name: "jpeg-fps", kind: .int, help: "JPEG frame rate cap, 1-30 (default 12)"),
        OptionSpec(name: "jpeg-max-edge", kind: .int, help: "longest JPEG edge in pixels (default 1920)"),
        OptionSpec(name: "allow-right-click", kind: .flag, help: "right click, Control on pointer events, Ctrl+Return"),
        OptionSpec(name: "allow-pointer-mods", kind: .flag, help: "Command and Option on pointer and wheel events"),
        OptionSpec(name: "allow-paste", kind: .flag, help: "Cmd+V: the remote user can paste whatever the Mac's clipboard holds"),
        OptionSpec(name: "allow-copy", kind: .flag, help: "Cmd+C / Cmd+X: the remote user overwrites the Mac's clipboard"),
        OptionSpec(name: "allow-chord", kind: .list(splitCommas: false), help: "extra allowed chord such as Cmd+K (repeatable)"),
        OptionSpec(name: "allow-takeover", kind: .flag, help: "let the controller move the real cursor while the Mac is idle"),
        OptionSpec(name: "allow-window-resize", kind: .flag, help: "let the controller match the target's main window size to the viewer"),
        OptionSpec(name: "takeover-idle-sec", kind: .double, help: "local idle time required for takeover (default 3)"),
        OptionSpec(name: "unsafe-takeover-hid-keys", kind: .flag, help: "takeover keys through the HID tap; a focus change types into another app"),
        OptionSpec(name: "unsafe-no-panel-guard", kind: .flag, help: "accept input without file-panel detection; open/save panels become operable"),
        OptionSpec(name: "allow-pasteboard-text", kind: .flag, help: "NOT IMPLEMENTED in this build (accepted, no effect): text fallback through the pasteboard and Cmd+V"),
        OptionSpec(name: "allow-clipboard-out", kind: .flag, help: "offer what the target copies to the remote user: text, images and files the Mac's clipboard receives right after remote input"),
        OptionSpec(name: "allow-upload", kind: .flag, help: "let the remote user upload files and images and paste them into the target"),
        OptionSpec(name: "transfer-max-mb", kind: .int, help: "largest transferred file in MiB (default 100)"),
        OptionSpec(name: "transfer-quota-mb", kind: .int, help: "disk space for uploads in MiB (default 1024)"),
        OptionSpec(name: "hide-presence", kind: .flag, help: "do not tell clients whether someone is at the Mac"),
        OptionSpec(name: "allow-audio", kind: .flag, help: "let signed-in viewers enable sound from the selected application"),
        OptionSpec(name: "notify-badges", kind: .flag, help: "signal unread Dock badge increases or local notify requests to signed-in viewers"),
        OptionSpec(name: "wake-display-on-connect", kind: .flag, help: "NOT IMPLEMENTED in this build (accepted, no effect): wake the display when a client connects"),
        OptionSpec(name: "idle-timeout-min", kind: .int, help: "session idle timeout in minutes (default 10)"),
        OptionSpec(name: "session-hours", kind: .int, help: "absolute session lifetime in hours (default 12)"),
        OptionSpec(name: "max-clients", kind: .int, help: "simultaneous WebSocket clients (default 4)"),
        OptionSpec(name: "web-root", kind: .string, help: "serve web assets from this directory instead of the embedded ones"),
        OptionSpec(name: "log-level", kind: .string, help: "debug | info | warn | error (default info)"),
        OptionSpec(name: "log-dir", kind: .string, help: "log directory (default ~/Library/Logs/Keyhole)"),
        OptionSpec(name: "test-hooks", kind: .flag, help: "testing only; refused inside an app bundle"),
        OptionSpec(name: "test-password-from-env", kind: .flag, help: "testing only: read KEYHOLE_PASSWORD once; refused inside an app bundle"),
    ]

    /// Options that `serve` and `doctor` accept on the command line but that are neither listed in
    /// `usage` nor readable from the environment or the config file. Development and test aids only;
    /// the Host refuses them inside an app bundle.
    public static let hiddenServeOptions: [OptionSpec] = [
        OptionSpec(name: "test-pattern", kind: .flag, help: "testing only: stream a synthetic picture instead of a capture"),
        OptionSpec(name: "test-dry-input", kind: .flag, help: "testing only: run the input pipeline but record events instead of posting them"),
        OptionSpec(name: "test-deliver-input", kind: .flag, help: "testing only: deliver input for real although --test-hooks is on"),
        OptionSpec(name: "test-pasteboard", kind: .string, help: "testing only: use this named pasteboard instead of the general one"),
    ]

    public static func spec(named name: String) -> OptionSpec? {
        serveOptions.first { $0.name == name }
    }

    public static let usage: String = {
        var text = """
        usage:
          keyhole serve [options]
          keyhole set-password [--lan] [--generate]
          keyhole unlock-logins
          keyhole notify
          keyhole setup [--request-permissions]   must be started through LaunchServices
          keyhole doctor [--json]        exit 0 ok, 2 permission missing, 3 not self-responsible, 4 config/bind error
          keyhole list-apps
          keyhole selftest [--capture] [--input] [--takeover] [--report <path>] [--request-permissions] [--fixture <path>]   fixture only
          keyhole version

        serve options (precedence: flag, KEYHOLE_* environment, config file, default):

        """
        for o in serveOptions {
            let arg: String
            switch o.kind {
            case .flag: arg = "--\(o.name)"
            default: arg = "--\(o.name) <value>"
            }
            text += "  " + arg.padding(toLength: 34, withPad: " ", startingAt: 0) + " " + o.help + "\n"
        }
        return text
    }()

    /// Parses the arguments after the program name.
    public static func parse(_ args: [String]) throws(ConfigError) -> ParsedCommand {
        guard let first = args.first else { return ParsedCommand(command: .help) }
        let rest = Array(args.dropFirst())
        switch first {
        case "serve", "run":
            return ParsedCommand(command: .serve, flags: try parseOptions(rest, specs: serveOptions + hiddenServeOptions))
        case "set-password", "passwd":
            let f = try simpleFlags(rest, allowed: ["lan", "generate"], valued: [])
            return ParsedCommand(command: .setPassword(lan: f.flags.contains("lan"), generate: f.flags.contains("generate")))
        case "unlock-logins":
            _ = try simpleFlags(rest, allowed: [], valued: [])
            return ParsedCommand(command: .unlockLogins)
        case "notify":
            _ = try simpleFlags(rest, allowed: [], valued: [])
            return ParsedCommand(command: .notify)
        case "setup":
            let f = try simpleFlags(rest, allowed: ["request-permissions"], valued: [])
            var extras = ConfigLayer()
            if f.flags.contains("request-permissions") { extras.values["request-permissions"] = .bool(true) }
            return ParsedCommand(command: .setup, flags: extras)
        case "doctor":
            // `doctor` accepts the serve options too, so it can check the same configuration.
            var remaining: [String] = []
            var json = false
            for a in rest {
                if a == "--json" { json = true } else { remaining.append(a) }
            }
            return ParsedCommand(command: .doctor(json: json),
                                 flags: try parseOptions(remaining, specs: serveOptions + hiddenServeOptions))
        case "list-apps":
            _ = try simpleFlags(rest, allowed: [], valued: [])
            return ParsedCommand(command: .listApps)
        case "selftest":
            let f = try simpleFlags(rest, allowed: ["capture", "input", "takeover", "request-permissions"],
                                    valued: ["report", "fixture"])
            // `--request-permissions` and `--fixture` travel in `flags`, so the command value keeps
            // its shape.
            var extras = ConfigLayer()
            if f.flags.contains("request-permissions") { extras.values["request-permissions"] = .bool(true) }
            if let fixture = f.values["fixture"] { extras.values["fixture"] = .scalar(fixture) }
            return ParsedCommand(command: .selftest(capture: f.flags.contains("capture"), input: f.flags.contains("input"),
                                                    takeover: f.flags.contains("takeover"), report: f.values["report"]),
                                 flags: extras)
        case "version", "--version", "-V":
            return ParsedCommand(command: .version)
        case "help", "--help", "-h":
            return ParsedCommand(command: .help)
        default:
            throw ConfigError("unknown command '\(first)'")
        }
    }

    private static func simpleFlags(_ args: [String], allowed: Set<String>, valued: Set<String>) throws(ConfigError) -> (flags: Set<String>, values: [String: String]) {
        var flags = Set<String>()
        var values: [String: String] = [:]
        var i = 0
        while i < args.count {
            let a = args[i]
            guard a.hasPrefix("--"), a.count > 2 else { throw ConfigError("unexpected argument '\(a)'") }
            var name = String(a.dropFirst(2))
            var inline: String?
            if let eq = name.firstIndex(of: "=") {
                inline = String(name[name.index(after: eq)...])
                name = String(name[..<eq])
            }
            if valued.contains(name) {
                if let inline {
                    values[name] = inline
                } else {
                    guard i + 1 < args.count else { throw ConfigError("--\(name) needs a value") }
                    i += 1
                    values[name] = args[i]
                }
            } else if allowed.contains(name) {
                guard inline == nil else { throw ConfigError("--\(name) takes no value") }
                flags.insert(name)
            } else {
                throw ConfigError("unknown option '--\(name)'")
            }
            i += 1
        }
        return (flags, values)
    }

    /// Parses `--name value`, `--name=value` and flags against `specs`.
    public static func parseOptions(_ args: [String], specs: [OptionSpec]) throws(ConfigError) -> ConfigLayer {
        var layer = ConfigLayer()
        var i = 0
        while i < args.count {
            let a = args[i]
            guard a.hasPrefix("--"), a.count > 2 else { throw ConfigError("unexpected argument '\(a)'") }
            var name = String(a.dropFirst(2))
            var inline: String?
            if let eq = name.firstIndex(of: "=") {
                inline = String(name[name.index(after: eq)...])
                name = String(name[..<eq])
            }
            guard let spec = specs.first(where: { $0.name == name }) else { throw ConfigError("unknown option '--\(name)'") }
            switch spec.kind {
            case .flag:
                if let inline {
                    guard let b = parseBool(inline) else { throw ConfigError("--\(name): expected true or false") }
                    layer[name] = .bool(b)
                } else {
                    layer[name] = .bool(true)
                }
            case .int, .double, .string:
                let value: String
                if let inline {
                    value = inline
                } else {
                    guard i + 1 < args.count else { throw ConfigError("--\(name) needs a value") }
                    i += 1
                    value = args[i]
                }
                guard layer[name] == nil else { throw ConfigError("--\(name) given more than once") }
                layer[name] = .scalar(value)
            case .list(let splitCommas):
                let value: String
                if let inline {
                    value = inline
                } else {
                    guard i + 1 < args.count else { throw ConfigError("--\(name) needs a value") }
                    i += 1
                    value = args[i]
                }
                var items: [String] = []
                if case .list(let existing)? = layer[name] { items = existing }
                items.append(contentsOf: splitList(value, splitCommas: splitCommas))
                layer[name] = .list(items)
            }
            i += 1
        }
        return layer
    }

    static func parseBool(_ text: String) -> Bool? {
        switch text.lowercased() {
        case "1", "true", "yes", "on": return true
        case "0", "false", "no", "off": return false
        default: return nil
        }
    }

    static func splitList(_ value: String, splitCommas: Bool) -> [String] {
        let parts = splitCommas ? value.split(separator: ",").map(String.init) : [value]
        return parts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}
