import XCTest
@testable import KeyholeCore

private func parseError(_ args: [String]) -> String? {
    do throws(ConfigError) { _ = try ArgParser.parse(args); return nil } catch { return error.message }
}

private func serveFlags(_ args: [String]) throws -> ConfigLayer {
    try ArgParser.parse(["serve"] + args).flags
}

private func config(_ args: [String], env: [String: String] = [:], file: String? = nil) throws -> Config {
    try Config.load(flags: try serveFlags(args), environment: env, readFile: { _ in file.map { Data($0.utf8) } })
}

private func configError(_ args: [String], env: [String: String] = [:], file: String? = nil) -> String? {
    do {
        _ = try config(args, env: env, file: file)
        return nil
    } catch let error as ConfigError {
        return error.message
    } catch {
        return "unexpected error type"
    }
}

final class ArgParserTests: XCTestCase {
    func testCommands() throws {
        XCTAssertEqual(try ArgParser.parse([]).command, .help)
        XCTAssertEqual(try ArgParser.parse(["help"]).command, .help)
        XCTAssertEqual(try ArgParser.parse(["--help"]).command, .help)
        XCTAssertEqual(try ArgParser.parse(["-h"]).command, .help)
        XCTAssertEqual(try ArgParser.parse(["version"]).command, .version)
        XCTAssertEqual(try ArgParser.parse(["--version"]).command, .version)
        XCTAssertEqual(try ArgParser.parse(["serve", "--target", "X"]).command, .serve)
        XCTAssertEqual(try ArgParser.parse(["set-password"]).command, .setPassword(lan: false, generate: false))
        XCTAssertEqual(try ArgParser.parse(["set-password", "--lan"]).command, .setPassword(lan: true, generate: false))
        XCTAssertEqual(try ArgParser.parse(["set-password", "--generate", "--lan"]).command, .setPassword(lan: true, generate: true))
        XCTAssertEqual(try ArgParser.parse(["unlock-logins"]).command, .unlockLogins)
        XCTAssertEqual(try ArgParser.parse(["notify"]).command, .notify)
        XCTAssertThrowsError(try ArgParser.parse(["notify", "private text"]))
        XCTAssertEqual(try ArgParser.parse(["setup"]).command, .setup)
        XCTAssertEqual(try ArgParser.parse(["doctor"]).command, .doctor(json: false))
        XCTAssertEqual(try ArgParser.parse(["doctor", "--json"]).command, .doctor(json: true))
        XCTAssertEqual(try ArgParser.parse(["list-apps"]).command, .listApps)
        XCTAssertEqual(try ArgParser.parse(["selftest"]).command, .selftest(capture: false, input: false, takeover: false, report: nil))
        XCTAssertEqual(try ArgParser.parse(["selftest", "--capture", "--input", "--report", "out.json"]).command,
                       .selftest(capture: true, input: true, takeover: false, report: "out.json"))
        XCTAssertEqual(try ArgParser.parse(["selftest", "--takeover", "--report=r.json"]).command,
                       .selftest(capture: false, input: false, takeover: true, report: "r.json"))
    }

    func testCommandNames() {
        XCTAssertEqual(Command.setPassword(lan: true, generate: false).name, "set-password")
        XCTAssertEqual(Command.doctor(json: true).name, "doctor")
        XCTAssertEqual(Command.listApps.name, "list-apps")
        XCTAssertEqual(Command.unlockLogins.name, "unlock-logins")
    }

    func testCommandErrors() {
        XCTAssertEqual(parseError(["frobnicate"]), "unknown command 'frobnicate'")
        XCTAssertEqual(parseError(["set-password", "--bogus"]), "unknown option '--bogus'")
        XCTAssertEqual(parseError(["set-password", "stray"]), "unexpected argument 'stray'")
        XCTAssertEqual(parseError(["set-password", "--lan=yes"]), "--lan takes no value")
        XCTAssertEqual(parseError(["selftest", "--report"]), "--report needs a value")
        XCTAssertEqual(parseError(["setup", "--now"]), "unknown option '--now'")
        XCTAssertEqual(parseError(["list-apps", "x"]), "unexpected argument 'x'")
        XCTAssertEqual(parseError(["unlock-logins", "--all"]), "unknown option '--all'")
    }

    func testServeOptionForms() throws {
        let flags = try serveFlags(["--target", "com.example.App", "--port=9000", "--view-only", "--bind-all=false",
                                    "--allowed-host", "a.example.com,b.example.com", "--allowed-host=c.example.com:8443",
                                    "--allow-chord", "Cmd+K", "--allow-chord", "Opt+Shift+Tab"])
        XCTAssertEqual(flags["target"], .scalar("com.example.App"))
        XCTAssertEqual(flags["port"], .scalar("9000"))
        XCTAssertEqual(flags["view-only"], .bool(true))
        XCTAssertEqual(flags["bind-all"], .bool(false))
        XCTAssertEqual(flags["allowed-host"], .list(["a.example.com", "b.example.com", "c.example.com:8443"]))
        XCTAssertEqual(flags["allow-chord"], .list(["Cmd+K", "Opt+Shift+Tab"]))
        XCTAssertNil(flags["fps"])
    }

    func testServeOptionErrors() {
        XCTAssertEqual(parseError(["serve", "--no-such-option"]), "unknown option '--no-such-option'")
        XCTAssertEqual(parseError(["serve", "--lan"]), "unknown option '--lan'", "there is no --lan flag")
        XCTAssertEqual(parseError(["serve", "--port"]), "--port needs a value")
        XCTAssertEqual(parseError(["serve", "--port", "1", "--port", "2"]), "--port given more than once")
        XCTAssertEqual(parseError(["serve", "target"]), "unexpected argument 'target'")
        XCTAssertEqual(parseError(["serve", "-p", "1"]), "unexpected argument '-p'")
        XCTAssertEqual(parseError(["serve", "--view-only=maybe"]), "--view-only: expected true or false")
        XCTAssertEqual(parseError(["serve", "--"]), "unexpected argument '--'")
    }

    func testDoctorAcceptsServeOptions() throws {
        let parsed = try ArgParser.parse(["doctor", "--target", "com.example.App", "--json", "--port", "9001"])
        XCTAssertEqual(parsed.command, .doctor(json: true))
        XCTAssertEqual(parsed.flags["port"], .scalar("9001"))
        XCTAssertNil(parsed.flags["json"])
    }

    func testEveryDesignOptionExists() {
        let expected = ["config", "target", "target-kind", "no-helpers", "i-understand-full-access", "port", "bind", "bind-all",
                        "behind-proxy", "trusted-proxy", "allowed-host", "view-only", "lan-allow-input", "fps", "scale", "kbps",
                        "max-fps", "max-kbps", "max-scale", "encoder", "annexb", "jpeg-quality", "jpeg-fps", "jpeg-max-edge",
                        "allow-right-click", "allow-pointer-mods", "allow-paste", "allow-copy", "allow-chord", "allow-takeover",
                        "allow-window-resize", "takeover-idle-sec", "unsafe-takeover-hid-keys", "unsafe-no-panel-guard", "allow-pasteboard-text",
                        "allow-clipboard-out", "allow-upload", "transfer-max-mb", "transfer-quota-mb",
                        "hide-presence", "allow-audio", "notify-badges", "wake-display-on-connect", "idle-timeout-min", "session-hours", "max-clients",
                        "web-root", "log-level", "log-dir", "test-hooks", "test-password-from-env"]
        XCTAssertEqual(ArgParser.serveOptions.map(\.name), expected)
        XCTAssertEqual(Set(ArgParser.serveOptions.map(\.name)).count, expected.count)
        XCTAssertEqual(ArgParser.spec(named: "allow-right-click")?.environmentName, "KEYHOLE_ALLOW_RIGHT_CLICK")
        XCTAssertEqual(ArgParser.spec(named: "port")?.environmentName, "KEYHOLE_PORT")
        XCTAssertNil(ArgParser.spec(named: "password"), "a password is never a command-line option")
    }

    func testUsageListsEveryCommandAndOption() {
        for command in ["serve", "set-password", "unlock-logins", "setup", "doctor", "list-apps", "selftest", "version"] {
            XCTAssertTrue(ArgParser.usage.contains("keyhole \(command)"), command)
        }
        for option in ArgParser.serveOptions {
            XCTAssertTrue(ArgParser.usage.contains("--\(option.name)"), option.name)
            XCTAssertFalse(option.help.isEmpty)
        }
    }
}

final class ConfigTests: XCTestCase {
    func testDefaults() throws {
        let c = try config(["--target", "com.example.App"])
        XCTAssertEqual(c.target, "com.example.App")
        XCTAssertNil(c.targetKind)
        XCTAssertEqual(c.port, 8787)
        XCTAssertEqual(c.bind, PeerAddress("127.0.0.1"))
        XCTAssertFalse(c.bindAll)
        XCTAssertFalse(c.behindProxy)
        XCTAssertEqual(c.trustedProxies, [])
        XCTAssertEqual(c.allowedHosts, [])
        XCTAssertFalse(c.viewOnly)
        XCTAssertFalse(c.lanAllowInput)
        XCTAssertEqual(c.fps, 30)
        XCTAssertEqual(c.scale, .auto)
        XCTAssertNil(c.kbps, "the bitrate comes from the picture size")
        XCTAssertEqual(c.maxFps, 30)
        XCTAssertEqual(c.maxKbps, 12000)
        XCTAssertEqual(c.maxScale, 2)
        XCTAssertEqual(c.encoder, .lowlatency)
        XCTAssertFalse(c.annexB)
        XCTAssertEqual(c.jpegQuality, 0.6)
        XCTAssertEqual(c.jpegFps, 12)
        XCTAssertEqual(c.jpegMaxEdge, 1920)
        XCTAssertEqual(c.takeoverIdleSec, 3)
        XCTAssertEqual(c.idleTimeoutMin, 10)
        XCTAssertEqual(c.sessionHours, 12)
        XCTAssertEqual(c.maxClients, 4)
        XCTAssertNil(c.webRoot)
        XCTAssertEqual(c.logLevel, .info)
        XCTAssertEqual(c.logDir, "~/Library/Logs/Keyhole")
        XCTAssertEqual(c.riskFlags, [], "everything risky is off by default")
        XCTAssertEqual(c.warnings, [])
        XCTAssertFalse(c.isCleartextReachable)
        XCTAssertEqual(c.keyPolicyOptions, KeyPolicyOptions())
        XCTAssertEqual(c.pointerOptions, PointerOptions())
    }

    func testTargetIsRequired() {
        XCTAssertEqual(configError([]), "--target is required (bundle id, app name or pid:N)")
        XCTAssertEqual(configError(["--target", "  "]), "--target is required (bundle id, app name or pid:N)")
        XCTAssertNil(configError(["--target", "pid:4242"]))
        XCTAssertEqual(configError(["--target", "pid:abc"]), "--target: pid:N needs a positive number")
        XCTAssertEqual(configError(["--target", "pid:0"]), "--target: pid:N needs a positive number")
        XCTAssertNil(configError(["--target", "Some App Name"]))
    }

    func testPrecedenceFlagOverEnvironmentOverFileOverDefault() throws {
        let file = #"{"target":"com.example.FromFile","port":7001,"fps":20,"max-clients":2}"#
        let env = ["KEYHOLE_PORT": "7002", "KEYHOLE_FPS": "25"]
        let c = try config(["--port", "7003"], env: env, file: file)
        XCTAssertEqual(c.port, 7003, "flag")
        XCTAssertEqual(c.fps, 25, "environment over file")
        XCTAssertEqual(c.maxClients, 2, "file over default")
        XCTAssertEqual(c.target, "com.example.FromFile")
        XCTAssertEqual(c.jpegFps, 12, "default")
        XCTAssertEqual(try config([], env: ["KEYHOLE_TARGET": "com.example.Env"], file: file).target, "com.example.Env")
    }

    func testAnExplicitFalseFlagOverridesTheEnvironment() throws {
        let c = try config(["--target", "X", "--allow-paste=false"], env: ["KEYHOLE_ALLOW_PASTE": "1"])
        XCTAssertFalse(c.allowPaste)
        XCTAssertTrue(try config(["--target", "X"], env: ["KEYHOLE_ALLOW_PASTE": "1"]).allowPaste)
        XCTAssertFalse(try config(["--target", "X"], env: ["KEYHOLE_ALLOW_PASTE": "0"], file: #"{"allow-paste":true}"#).allowPaste)
    }

    func testEnvironmentLayer() throws {
        let layer = try Config.environmentLayer(["KEYHOLE_VIEW_ONLY": "yes", "KEYHOLE_ALLOWED_HOST": "a.example.com, b.example.com",
                                                 "KEYHOLE_ALLOW_CHORD": "Cmd+K; Cmd+Shift+P", "KEYHOLE_MAX_FPS": "60", "KEYHOLE_FPS": "",
                                                 "KEYHOLE_UNRELATED": "x", "PATH": "/usr/bin"])
        XCTAssertEqual(layer["view-only"], .bool(true))
        XCTAssertEqual(layer["allowed-host"], .list(["a.example.com", "b.example.com"]))
        XCTAssertEqual(layer["allow-chord"], .list(["Cmd+K", "Cmd+Shift+P"]))
        XCTAssertEqual(layer["max-fps"], .scalar("60"))
        XCTAssertNil(layer["fps"], "an empty variable is unset")
        XCTAssertEqual(layer.values.count, 4)
    }

    func testEnvironmentErrors() {
        XCTAssertEqual(configError(["--target", "X"], env: ["KEYHOLE_VIEW_ONLY": "perhaps"]), "KEYHOLE_VIEW_ONLY: expected true or false")
        XCTAssertEqual(configError(["--target", "X"], env: ["KEYHOLE_PORT": "http"]), "--port: expected a whole number from 1 to 65535")
    }

    func testThePasswordVariableIsNotAConfigOption() throws {
        // KEYHOLE_PASSWORD is read only by --test-password-from-env, never as configuration.
        let layer = try Config.environmentLayer(["KEYHOLE_PASSWORD": "should never be parsed"])
        XCTAssertTrue(layer.isEmpty)
    }

    func testFileLayer() throws {
        let layer = try Config.fileLayer(Data(#"{"target":"com.example.App","port":9000,"view-only":true,"jpeg-quality":0.8,"allowed-host":["a.example.com"],"trusted-proxy":"192.0.2.9","scale":2}"#.utf8))
        XCTAssertEqual(layer["target"], .scalar("com.example.App"))
        XCTAssertEqual(layer["port"], .scalar("9000"))
        XCTAssertEqual(layer["view-only"], .bool(true))
        XCTAssertEqual(layer["jpeg-quality"], .scalar("0.8"))
        XCTAssertEqual(layer["allowed-host"], .list(["a.example.com"]))
        XCTAssertEqual(layer["trusted-proxy"], .list(["192.0.2.9"]))
        XCTAssertEqual(layer["scale"], .scalar("2"), "a number where a string is expected is read as text")
    }

    func testFileErrors() {
        XCTAssertEqual(configError([], file: "not json"), "config file is not valid JSON")
        XCTAssertEqual(configError([], file: "[1,2]"), "config file must be a JSON object")
        XCTAssertEqual(configError([], file: #"{"target":"X","tarmac":1}"#), "config file: unknown key 'tarmac'")
        XCTAssertEqual(configError([], file: #"{"target":"X","config":"other.json"}"#), "config file: unknown key 'config'")
        XCTAssertEqual(configError([], file: #"{"target":"X","view-only":"yes"}"#), "config file: 'view-only' must be true or false")
        XCTAssertEqual(configError([], file: #"{"target":"X","view-only":1}"#), "config file: 'view-only' must be true or false")
        XCTAssertEqual(configError([], file: #"{"target":"X","port":"9000"}"#), "config file: 'port' must be a number")
        XCTAssertEqual(configError([], file: #"{"target":"X","port":true}"#), "config file: 'port' must be a number")
        XCTAssertEqual(configError([], file: #"{"target":["X"]}"#), "config file: 'target' must be a string")
        XCTAssertEqual(configError([], file: #"{"target":"X","allowed-host":[1]}"#), "config file: 'allowed-host' must be a string or a list of strings")
        XCTAssertEqual(configError([], file: #"{"target":"X","password":"hunter2hunter2"}"#), "config file: unknown key 'password'",
                       "a password in the config file is refused, not silently ignored")
    }

    func testExplicitConfigPath() throws {
        var asked: [String] = []
        let flags = try serveFlags(["--config", "/tmp/example/keyhole.json"])
        let c = try Config.load(flags: flags, environment: [:], readFile: { path in
            asked.append(path)
            return Data(#"{"target":"com.example.App"}"#.utf8)
        })
        XCTAssertEqual(asked, ["/tmp/example/keyhole.json"])
        XCTAssertEqual(c.configPath, "/tmp/example/keyhole.json")
        // A missing explicit file is an error; a missing default file is not.
        XCTAssertThrowsError(try Config.load(flags: flags, environment: [:], readFile: { _ in nil })) { error in
            XCTAssertEqual((error as? ConfigError)?.message, "config file not found: /tmp/example/keyhole.json")
        }
        var defaultAsked: [String] = []
        _ = try Config.load(flags: try serveFlags(["--target", "X"]), environment: [:], readFile: { defaultAsked.append($0); return nil })
        XCTAssertEqual(defaultAsked, [Config.defaultConfigPath])
        // KEYHOLE_CONFIG works too; the flag wins.
        var envAsked: [String] = []
        _ = try Config.load(flags: try serveFlags(["--target", "X"]), environment: ["KEYHOLE_CONFIG": "env.json"],
                            readFile: { envAsked.append($0); return Data("{}".utf8) })
        XCTAssertEqual(envAsked, ["env.json"])
    }

    func testNumericRanges() {
        XCTAssertEqual(configError(["--target", "X", "--port", "0"]), "--port: expected a whole number from 1 to 65535")
        XCTAssertEqual(configError(["--target", "X", "--port", "65536"]), "--port: expected a whole number from 1 to 65535")
        XCTAssertEqual(configError(["--target", "X", "--port", "80.5"]), "--port: expected a whole number from 1 to 65535")
        XCTAssertEqual(configError(["--target", "X", "--fps", "4"]), "--fps: expected a whole number from 5 to 60")
        XCTAssertEqual(configError(["--target", "X", "--fps", "61"]), "--fps: expected a whole number from 5 to 60")
        XCTAssertEqual(configError(["--target", "X", "--kbps", "199"]), "--kbps: expected a whole number from 200 to 20000")
        XCTAssertEqual(configError(["--target", "X", "--max-kbps", "20001"]), "--max-kbps: expected a whole number from 200 to 20000")
        XCTAssertEqual(configError(["--target", "X", "--max-scale", "3"]), "--max-scale: expected a whole number from 1 to 2")
        XCTAssertEqual(configError(["--target", "X", "--jpeg-quality", "1.5"]), "--jpeg-quality: expected a number from 0.1 to 1.0")
        XCTAssertEqual(configError(["--target", "X", "--jpeg-quality", "nan"]), "--jpeg-quality: expected a number from 0.1 to 1.0")
        XCTAssertEqual(configError(["--target", "X", "--jpeg-fps", "31"]), "--jpeg-fps: expected a whole number from 1 to 30")
        XCTAssertEqual(configError(["--target", "X", "--max-clients", "0"]), "--max-clients: expected a whole number from 1 to 16")
        XCTAssertEqual(configError(["--target", "X", "--idle-timeout-min", "0"]), "--idle-timeout-min: expected a whole number from 1 to 1440")
        XCTAssertEqual(configError(["--target", "X", "--session-hours", "200"]), "--session-hours: expected a whole number from 1 to 168")
        XCTAssertNil(configError(["--target", "X", "--fps", "5", "--max-fps", "60", "--kbps", "20000", "--max-kbps", "20000", "--port", "65535"]))
    }

    func testChoices() throws {
        XCTAssertEqual(try config(["--target", "X", "--scale", "2"]).scale, .fixed(2))
        XCTAssertEqual(try config(["--target", "X", "--scale", "1"]).scale, .fixed(1))
        XCTAssertEqual(try config(["--target", "X", "--scale", "AUTO"]).scale, .auto)
        XCTAssertEqual(configError(["--target", "X", "--scale", "3"]), "--scale: expected auto, 1 or 2")
        XCTAssertEqual(try config(["--target", "X", "--encoder", "standard"]).encoder, .standard)
        XCTAssertEqual(configError(["--target", "X", "--encoder", "x265"]), "--encoder: expected one of lowlatency, standard")
        XCTAssertEqual(try config(["--target", "X", "--target-kind", "chromium"]).targetKind, .chromium)
        XCTAssertEqual(configError(["--target", "X", "--target-kind", "gtk"]), "--target-kind: expected one of appkit, chromium, qt")
        XCTAssertEqual(try config(["--target", "X", "--log-level", "debug"]).logLevel, .debug)
        XCTAssertEqual(configError(["--target", "X", "--log-level", "loud"]), "--log-level: expected one of debug, info, warn, error")
    }

    func testBindRules() throws {
        XCTAssertEqual(try config(["--target", "X", "--bind", "192.0.2.10"]).bind, PeerAddress("192.0.2.10"))
        XCTAssertTrue(try config(["--target", "X", "--bind", "192.0.2.10"]).isCleartextReachable)
        XCTAssertFalse(try config(["--target", "X", "--bind", "::1"]).isCleartextReachable)
        XCTAssertEqual(configError(["--target", "X", "--bind", "0.0.0.0"]), "--bind 0.0.0.0 listens on every interface; say --bind-all if that is intended")
        XCTAssertEqual(configError(["--target", "X", "--bind", "::"]), "--bind :: listens on every interface; say --bind-all if that is intended")
        XCTAssertEqual(configError(["--target", "X", "--bind", "localhost"]), "--bind: 'localhost' is not an IP address")
        XCTAssertEqual(configError(["--target", "X", "--bind", "192.0.2.10", "--bind-all"]), "--bind and --bind-all cannot be combined")
        let all = try config(["--target", "X", "--bind-all"])
        XCTAssertTrue(all.bindAll)
        XCTAssertTrue(all.isCleartextReachable)
        XCTAssertNil(configError(["--target", "X", "--bind", "0.0.0.0", "--bind-all"]))
    }

    func testANonLoopbackBindWarns() throws {
        let warning = "listening beyond loopback: plain-HTTP access is readable and modifiable by anyone on that network path"
        XCTAssertEqual(try config(["--target", "X", "--bind", "192.0.2.10"]).warnings, [warning])
        XCTAssertEqual(try config(["--target", "X", "--bind-all"]).warnings, [warning])
        XCTAssertEqual(try config(["--target", "X"]).warnings, [])
    }

    func testProxyOptions() throws {
        let c = try config(["--target", "X", "--behind-proxy"])
        XCTAssertEqual(c.trustedProxies, [PeerAddress("127.0.0.1")!, PeerAddress("::1")!])
        let d = try config(["--target", "X", "--trusted-proxy", "192.0.2.1,192.0.2.2", "--trusted-proxy", "192.0.2.1"])
        XCTAssertEqual(d.trustedProxies, [PeerAddress("192.0.2.1")!, PeerAddress("192.0.2.2")!])
        XCTAssertFalse(d.behindProxy)
        let both = try config(["--target", "X", "--behind-proxy", "--trusted-proxy", "127.0.0.1"])
        XCTAssertEqual(both.trustedProxies, [PeerAddress("127.0.0.1")!, PeerAddress("::1")!])
        XCTAssertEqual(configError(["--target", "X", "--trusted-proxy", "proxy.example.com"]), "--trusted-proxy: 'proxy.example.com' is not an IP address")
        XCTAssertEqual(configError(["--target", "X", "--trusted-proxy", "0.0.0.0"]), "--trusted-proxy: '0.0.0.0' is not an IP address")
        XCTAssertEqual(try config(["--target", "X"]).trustedProxies, [], "no proxy is trusted by default")
    }

    func testAllowedHosts() throws {
        let c = try config(["--target", "X", "--allowed-host", "Keyhole.Example.com", "--allowed-host", "keyhole.example.com,mac.example.net:8443"])
        XCTAssertEqual(c.allowedHosts, ["keyhole.example.com", "mac.example.net:8443"])
        XCTAssertEqual(configError(["--target", "X", "--allowed-host", "https://keyhole.example.com"]), "--allowed-host: 'https://keyhole.example.com' is not host[:port]")
        XCTAssertEqual(configError(["--target", "X", "--allowed-host", "*.example.com"]), "--allowed-host: '*.example.com' is not host[:port]")
    }

    func testHostPolicyFromConfig() throws {
        let c = try config(["--target", "X", "--port", "9000", "--bind", "192.0.2.10", "--allowed-host", "keyhole.example.com", "--behind-proxy"])
        let policy = c.hostPolicy()
        XCTAssertEqual(policy.match("192.0.2.10:9000"), "192.0.2.10:9000")
        XCTAssertEqual(policy.match("localhost:9000"), "localhost:9000")
        XCTAssertEqual(policy.match("keyhole.example.com"), "keyhole.example.com")
        XCTAssertNil(policy.match("localhost:8787"))
        XCTAssertTrue(policy.isTrustedProxy(PeerAddress("127.0.0.1")!))
        // With --bind-all the interface addresses are supplied by the Host and re-read on changes.
        let all = try config(["--target", "X", "--bind-all"])
        XCTAssertNil(all.hostPolicy().match("192.0.2.20:8787"))
        XCTAssertEqual(all.hostPolicy(bindAddresses: [PeerAddress("192.0.2.20")!]).match("192.0.2.20:8787"), "192.0.2.20:8787")
    }

    func testChordOption() throws {
        let c = try config(["--target", "X", "--allow-chord", "Cmd+K", "--allow-chord", "opt+shift+tab", "--allow-chord", "cmd+k"])
        XCTAssertEqual(c.allowChords, [Chord(.command, char: "k"), Chord([.option, .shift], vk: VK.tab)])
        XCTAssertTrue(KeyPolicy(options: c.keyPolicyOptions).allowedChordStrings.contains("Cmd+K"))
        XCTAssertEqual(configError(["--target", "X", "--allow-chord", "Cmd+Banana"]),
                       "--allow-chord: cannot read 'Cmd+Banana' (write it like Cmd+K or Opt+Shift+Left)")
        XCTAssertEqual(configError(["--target", "X", "--allow-chord", "K"]),
                       "--allow-chord: 'K' has no Command, Control or Option; plain keys are always allowed")
    }

    func testHardDeniedChordsCannotBeConfigured() {
        for chord in ["Cmd+Space", "Cmd+Tab", "Cmd+Opt+Esc", "Ctrl+Cmd+Q", "Cmd+Shift+4", "Ctrl+Left", "Ctrl+1", "Cmd+F5", "Cmd+Opt+D", "Ctrl+Cmd+F", "Cmd+`"] {
            let message = configError(["--target", "X", "--allow-chord", chord])
            XCTAssertNotNil(message, chord)
            XCTAssertTrue(message?.hasSuffix("is a system shortcut that can never be allowed") ?? false, "\(chord): \(message ?? "")")
        }
    }

    func testGatedChordsPointAtTheirOwnOption() {
        XCTAssertEqual(configError(["--target", "X", "--allow-chord", "Cmd+V"]), "--allow-chord: 'Cmd+V' has its own option, --allow-paste")
        XCTAssertEqual(configError(["--target", "X", "--allow-chord", "Cmd+C"]), "--allow-chord: 'Cmd+C' has its own option, --allow-copy")
        XCTAssertEqual(configError(["--target", "X", "--allow-chord", "Cmd+X"]), "--allow-chord: 'Cmd+X' has its own option, --allow-copy")
        XCTAssertEqual(configError(["--target", "X", "--allow-chord", "Ctrl+Return"]), "--allow-chord: 'Ctrl+Return' has its own option, --allow-right-click")
    }

    func testInputOptionsReachThePolicies() throws {
        let c = try config(["--target", "X", "--allow-right-click", "--allow-pointer-mods", "--allow-paste", "--allow-copy"])
        XCTAssertEqual(c.pointerOptions, PointerOptions(allowRightClick: true, allowPointerMods: true))
        XCTAssertEqual(c.keyPolicyOptions, KeyPolicyOptions(allowPaste: true, allowCopy: true, allowRightClick: true))
        XCTAssertEqual(c.riskFlags, ["allow-right-click", "allow-pointer-mods", "allow-paste", "allow-copy"])
    }

    func testDependentOptions() {
        XCTAssertEqual(configError(["--target", "X", "--unsafe-takeover-hid-keys"]), "--unsafe-takeover-hid-keys needs --allow-takeover")
        XCTAssertNil(configError(["--target", "X", "--unsafe-takeover-hid-keys", "--allow-takeover"]))
        XCTAssertEqual(configError(["--target", "X", "--takeover-idle-sec", "-1"]), "--takeover-idle-sec: expected a number from 0.0 to 3600.0")
    }

    func testCeilingsClampWithAWarning() throws {
        let c = try config(["--target", "X", "--fps", "60", "--kbps", "15000", "--scale", "2", "--max-scale", "1"])
        XCTAssertEqual(c.fps, 60)
        XCTAssertEqual(c.effectiveFps, 30)
        XCTAssertEqual(c.kbps, 12000)
        XCTAssertEqual(c.scale, .fixed(1))
        XCTAssertEqual(c.outputCeilings.maxScale, 1)
        XCTAssertEqual(c.warnings, ["--fps 60 is above --max-fps 30; using 30", "--kbps 15000 is above --max-kbps 12000; using 12000",
                                    "--scale 2 is above --max-scale 1; using 1"])
        let raised = try config(["--target", "X", "--fps", "60", "--max-fps", "60"])
        XCTAssertEqual(raised.effectiveFps, 60)
        XCTAssertEqual(raised.warnings, [])
    }

    func testViewOnlyWarnsAboutIgnoredInputOptions() throws {
        XCTAssertEqual(try config(["--target", "X", "--view-only", "--allow-paste"]).warnings, ["--view-only is set; input options have no effect"])
        XCTAssertEqual(try config(["--target", "X", "--view-only", "--allow-chord", "Cmd+K"]).warnings, ["--view-only is set; input options have no effect"])
        XCTAssertEqual(try config(["--target", "X", "--view-only"]).warnings, [])
    }

    func testLanAllowInputWithoutAReachableAddressWarns() throws {
        XCTAssertEqual(try config(["--target", "X", "--lan-allow-input"]).warnings, ["--lan-allow-input has no effect while only loopback is bound"])
        XCTAssertEqual(try config(["--target", "X", "--lan-allow-input", "--bind", "192.0.2.10"]).warnings.count, 1)
    }

    func testInputRightsPerRequestClass() throws {
        let normal = try config(["--target", "X"])
        XCTAssertTrue(normal.inputAllowed(for: .proxiedHTTPS))
        XCTAssertTrue(normal.inputAllowed(for: .loopback))
        XCTAssertFalse(normal.inputAllowed(for: .cleartext), "cleartext sessions are view-only by default")
        let lan = try config(["--target", "X", "--lan-allow-input", "--bind", "192.0.2.10"])
        XCTAssertTrue(lan.inputAllowed(for: .cleartext))
        let viewOnly = try config(["--target", "X", "--view-only", "--lan-allow-input"])
        for cls in RequestClass.allCases { XCTAssertFalse(viewOnly.inputAllowed(for: cls)) }
    }

    func testSessionStoreFromConfig() throws {
        let store = try config(["--target", "X", "--idle-timeout-min", "5", "--session-hours", "2"]).sessionStore()
        XCTAssertEqual(store.idleTimeout, 300)
        XCTAssertEqual(store.absoluteLifetime, 7200)
        XCTAssertEqual(store.maxSessions, 8)
        XCTAssertEqual(try config(["--target", "X"]).sessionStore().idleTimeout, 600)
        XCTAssertEqual(try config(["--target", "X", "--idle-timeout-min", "1440"]).sessionStore().idleTimeout, 86400)
        XCTAssertThrowsError(try config(["--target", "X", "--idle-timeout-min", "1441"]))
    }

    func testRiskFlags() throws {
        let c = try config(["--target", "X", "--bind-all", "--lan-allow-input", "--allow-takeover", "--unsafe-takeover-hid-keys",
                            "--unsafe-no-panel-guard", "--allow-pasteboard-text", "--i-understand-full-access", "--test-hooks",
                            "--test-password-from-env", "--allow-chord", "Cmd+K"])
        // `--allow-pasteboard-text` is accepted and does nothing in this build: it is a warning,
        // not a risk flag in the audit log.
        XCTAssertEqual(c.riskFlags, ["bind-all", "lan-allow-input", "allow-chord", "allow-takeover", "unsafe-takeover-hid-keys",
                                     "unsafe-no-panel-guard", "i-understand-full-access", "test-hooks",
                                     "test-password-from-env"])
        XCTAssertTrue(c.warnings.contains { $0.contains("--allow-pasteboard-text is not implemented") }, "\(c.warnings)")
    }

    func testOptionsWithoutAnImplementationWarnAndSaySoInTheHelp() throws {
        XCTAssertEqual(Config.unimplementedOptions, ["allow-pasteboard-text", "wake-display-on-connect"])
        let plain = try config(["--target", "X"])
        XCTAssertFalse(plain.warnings.contains { $0.contains("not implemented") })
        for name in Config.unimplementedOptions {
            let c = try config(["--target", "X", "--\(name)"])
            XCTAssertEqual(c.warnings.filter { $0.contains("not implemented") },
                           ["--\(name) is not implemented in this build and has no effect"])
            XCTAssertFalse(c.riskFlags.contains(name))
            let spec = try XCTUnwrap(ArgParser.serveOptions.first { $0.name == name })
            XCTAssertTrue(spec.help.contains("NOT IMPLEMENTED"), spec.help)
        }
    }

    func testMiscellaneousOptions() throws {
        let c = try config(["--target", "X", "--no-helpers", "--annexb", "--hide-presence", "--notify-badges", "--wake-display-on-connect",
                            "--web-root", "Web", "--log-dir", "logs", "--jpeg-max-edge", "1280", "--max-clients", "2"])
        XCTAssertTrue(c.noHelpers)
        XCTAssertTrue(c.annexB)
        XCTAssertTrue(c.hidePresence)
        XCTAssertTrue(c.notifyBadges)
        XCTAssertFalse(try config(["--target", "X"]).notifyBadges)
        XCTAssertTrue(c.wakeDisplayOnConnect)
        XCTAssertEqual(c.webRoot, "Web")
        XCTAssertEqual(c.logDir, "logs")
        XCTAssertEqual(c.jpegMaxEdge, 1280)
        XCTAssertEqual(c.maxClients, 2)
    }
}

final class RiskyTargetsTests: XCTestCase {
    func testCategoriesNamedByTheDesign() {
        XCTAssertEqual(RiskyTargets.category(of: "com.apple.Terminal"), .terminal)
        XCTAssertEqual(RiskyTargets.category(of: "com.googlecode.iterm2"), .terminal)
        XCTAssertEqual(RiskyTargets.category(of: "com.apple.Safari"), .browser)
        XCTAssertEqual(RiskyTargets.category(of: "com.google.Chrome"), .browser)
        XCTAssertEqual(RiskyTargets.category(of: "org.mozilla.firefox"), .browser)
        XCTAssertEqual(RiskyTargets.category(of: "com.apple.finder"), .fileManager)
        XCTAssertEqual(RiskyTargets.category(of: "com.apple.dt.Xcode"), .ide)
        XCTAssertEqual(RiskyTargets.category(of: "com.microsoft.VSCode"), .ide)
        XCTAssertEqual(RiskyTargets.category(of: "com.anthropic.claudefordesktop"), .agent)
        XCTAssertEqual(RiskyTargets.category(of: "com.apple.systempreferences"), .systemSettings)
        XCTAssertEqual(RiskyTargets.category(of: "com.apple.ScriptEditor2"), .automation)
        XCTAssertEqual(RiskyTargets.category(of: "com.apple.keychainaccess"), .credentials)
    }

    func testMatchingIsCaseInsensitive() {
        XCTAssertTrue(RiskyTargets.isRisky("COM.APPLE.TERMINAL"))
        XCTAssertTrue(RiskyTargets.isRisky("com.apple.terminal"))
        XCTAssertTrue(RiskyTargets.isRisky("Com.Google.Chrome"))
    }

    func testPrefixes() {
        XCTAssertEqual(RiskyTargets.category(of: "com.jetbrains.intellij"), .ide)
        XCTAssertEqual(RiskyTargets.category(of: "com.jetbrains.pycharm.ce"), .ide)
        XCTAssertEqual(RiskyTargets.category(of: "com.google.Chrome.canary"), .browser)
        XCTAssertEqual(RiskyTargets.category(of: "org.mozilla.somethingnew"), .browser)
        XCTAssertNil(RiskyTargets.category(of: "com.jetbrains"), "the prefix needs the dot")
    }

    func testOrdinaryAppsAreNotListed() {
        for id in ["com.apple.TextEdit", "com.apple.Notes", "com.apple.Preview", "com.apple.calculator", "dev.keyhole.fixture", "com.example.App", ""] {
            XCTAssertFalse(RiskyTargets.isRisky(id), id)
        }
        // A look-alike is not the listed app.
        XCTAssertFalse(RiskyTargets.isRisky("com.apple.Terminal.evil"))
        XCTAssertFalse(RiskyTargets.isRisky("xcom.apple.Terminal"))
    }

    func testTableIsLowerCase() {
        for key in RiskyTargets.exact.keys { XCTAssertEqual(key, key.lowercased()) }
        for entry in RiskyTargets.prefixes {
            XCTAssertEqual(entry.prefix, entry.prefix.lowercased())
            XCTAssertTrue(entry.prefix.hasSuffix("."))
        }
        XCTAssertFalse(RiskyTargets.warning.isEmpty)
    }

    func testFullAccessRule() {
        XCTAssertEqual(FullAccessRule.evaluate(bundleId: "com.apple.TextEdit", kind: .appkit, acknowledged: false), .allowed)
        XCTAssertEqual(FullAccessRule.evaluate(bundleId: "com.apple.TextEdit", kind: .qt, acknowledged: false), .allowed)
        XCTAssertEqual(FullAccessRule.evaluate(bundleId: "com.apple.Terminal", kind: .appkit, acknowledged: false), .needsAcknowledgement)
        XCTAssertEqual(FullAccessRule.evaluate(bundleId: "com.apple.Terminal", kind: .appkit, acknowledged: true), .allowedWithWarning)
        // Any Chromium-based app (embedded browser) needs the acknowledgement, listed or not.
        XCTAssertEqual(FullAccessRule.evaluate(bundleId: "com.example.ElectronChat", kind: .chromium, acknowledged: false), .needsAcknowledgement)
        XCTAssertEqual(FullAccessRule.evaluate(bundleId: "com.example.ElectronChat", kind: .chromium, acknowledged: true), .allowedWithWarning)
        XCTAssertEqual(FullAccessRule.evaluate(bundleId: nil, kind: .chromium, acknowledged: false), .needsAcknowledgement)
        XCTAssertEqual(FullAccessRule.evaluate(bundleId: nil, kind: .appkit, acknowledged: false), .allowed)
        XCTAssertEqual(FullAccessRule.evaluate(bundleId: "com.apple.TextEdit", kind: .appkit, acknowledged: true), .allowed)
    }
}

/// Command aliases and the hidden test option added with the server milestone.
final class ArgParserAliasTests: XCTestCase {
    func testRunAndPasswdAreAliases() throws {
        XCTAssertEqual(try ArgParser.parse(["run", "--target", "com.example.App"]).command, .serve)
        XCTAssertEqual(try ArgParser.parse(["run", "--target", "com.example.App"]),
                       try ArgParser.parse(["serve", "--target", "com.example.App"]))
        XCTAssertEqual(try ArgParser.parse(["passwd", "--lan"]).command, .setPassword(lan: true, generate: false))
        XCTAssertEqual(try ArgParser.parse(["passwd"]).command, .setPassword(lan: false, generate: false))
    }

    func testPasswordCommandsTakeNoPositionalArgument() {
        // A password can never be given on the command line, under either spelling.
        for name in ["set-password", "passwd"] {
            XCTAssertThrowsError(try ArgParser.parse([name, "correct horse battery"]))
            XCTAssertThrowsError(try ArgParser.parse([name, "--password", "x"]))
            XCTAssertThrowsError(try ArgParser.parse([name, "--password=x"]))
        }
    }

    func testHiddenTestPatternIsCommandLineOnly() throws {
        XCTAssertFalse(ArgParser.usage.contains("test-pattern"), "hidden options are not advertised")
        XCTAssertNil(ArgParser.spec(named: "test-pattern"))
        let on = try Config.load(flags: try ArgParser.parse(["serve", "--target", "com.example.App", "--test-pattern"]).flags,
                                 environment: [:], readFile: { _ in nil })
        XCTAssertTrue(on.testPattern)
        XCTAssertTrue(on.riskFlags.contains("test-pattern"))
        let off = try Config.load(flags: try ArgParser.parse(["serve", "--target", "com.example.App"]).flags,
                                  environment: ["KEYHOLE_TEST_PATTERN": "1"], readFile: { _ in nil })
        XCTAssertFalse(off.testPattern, "the environment cannot switch it on")
        XCTAssertThrowsError(try Config.load(flags: try ArgParser.parse(["serve", "--target", "com.example.App"]).flags,
                                             environment: [:], readFile: { _ in Data(#"{"test-pattern": true}"#.utf8) }),
                             "the config file cannot switch it on")
    }
}
