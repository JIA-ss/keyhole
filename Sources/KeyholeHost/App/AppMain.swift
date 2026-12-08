import Foundation
import KeyholeCore

/// Small helpers shared by the commands: exit codes (design section 11) and owner-facing output.
/// Everything a command tells the owner goes to standard error; standard output is kept for data
/// (`doctor --json`, `list-apps`, a generated password).
enum CLI {
    static let exitOK: Int32 = 0
    static let exitFailure: Int32 = 1
    static let exitPermissionMissing: Int32 = 2
    static let exitNotSelfResponsible: Int32 = 3
    static let exitConfig: Int32 = 4

    static func error(_ text: String) {
        FileHandle.standardError.write(Data("keyhole: \(text)\n".utf8))
    }

    static func note(_ text: String) {
        FileHandle.standardError.write(Data("\(text)\n".utf8))
    }
}

/// Entry point of the `keyhole` executable (design sections 3.3 and 11).
public func keyholeMain(_ arguments: [String]) -> Never {
    // A browser that goes away must not kill the server through SIGPIPE.
    signal(SIGPIPE, SIG_IGN)

    let parsed: ParsedCommand
    do throws(ConfigError) {
        parsed = try ArgParser.parse(Array(arguments.dropFirst()))
    } catch {
        CLI.error("\(error.message)\n\n\(ArgParser.usage)")
        exit(CLI.exitConfig)
    }
    let environment = ProcessInfo.processInfo.environment

    switch parsed.command {
    case .version:
        print("keyhole \(KeyholeVersion.string) (protocol \(KeyholeVersion.protocolVersion))")
        exit(CLI.exitOK)
    case .help:
        print(ArgParser.usage)
        exit(CLI.exitOK)
    case .serve:
        ServeCommand.run(flags: parsed.flags, environment: environment)
    case .setPassword(let lan, let generate):
        exit(SetPasswordCommand.run(lan: lan, generate: generate, environment: environment))
    case .unlockLogins:
        exit(SetPasswordCommand.unlockLogins(environment: environment))
    case .notify:
        exit(ControlWatcher.requestAttention(environment: environment))
    case .setup:
        exit(SetupCommand.run(environment: environment, requestPermissions: parsed.flags["request-permissions"] == .bool(true)))
    case .doctor(let json):
        exit(DoctorCommand.run(json: json, flags: parsed.flags, environment: environment))
    case .listApps:
        exit(ListAppsCommand.run())
    case .selftest(let capture, let input, let takeover, let report):
        var options = SelfTestCommand.Options()
        options.capture = capture
        options.input = input
        options.takeover = takeover
        options.report = report
        options.requestPermissions = parsed.flags["request-permissions"] == .bool(true)
        if case .scalar(let path)? = parsed.flags["fixture"] { options.fixture = path }
        exit(SelfTestCommand.run(options: options, environment: environment))
    }
}
