import Foundation

/// `--encoder`
public enum EncoderMode: String, Sendable, Equatable, CaseIterable {
    case lowlatency
    case standard
}

/// The validated `serve` configuration (design section 11).
///
/// Precedence: command-line flag, `KEYHOLE_*` environment variable, config file, default.
/// Paths are kept as written (a leading `~` is expanded by the Host).
public struct Config: Sendable, Equatable {
    public static let defaultSupportDirectory = "~/Library/Application Support/Keyhole"
    public static let defaultConfigPath = defaultSupportDirectory + "/config.json"
    public static let defaultLogDirectory = "~/Library/Logs/Keyhole"
    public static let defaultPort: UInt16 = 8787

    // Target
    public var target: String
    public var targetKind: TargetKind?
    public var noHelpers = false
    public var iUnderstandFullAccess = false

    // Network
    public var port: UInt16 = Config.defaultPort
    /// The single address to bind when `bindAll` is off.
    public var bind: PeerAddress
    public var bindAll = false
    public var behindProxy = false
    /// Effective list: `--trusted-proxy` plus 127.0.0.1 and ::1 with `--behind-proxy`.
    public var trustedProxies: [PeerAddress] = []
    /// Canonical `host[:port]` values.
    public var allowedHosts: [String] = []

    // Rights
    public var viewOnly = false
    public var lanAllowInput = false

    // Video
    public var fps = 30
    public var scale: ScaleMode = .auto
    /// `nil`: derived from the picture size (`RateAdapt.defaultKbps`).
    public var kbps: Int?
    public var maxFps = 30
    public var maxKbps = 12000
    public var maxScale = 2
    public var encoder: EncoderMode = .lowlatency
    public var annexB = false
    public var jpegQuality = 0.6
    public var jpegFps = 12
    public var jpegMaxEdge = 1920

    // Input policy
    public var allowRightClick = false
    public var allowPointerMods = false
    public var allowPaste = false
    public var allowCopy = false
    public var allowChords: [Chord] = []
    public var allowTakeover = false
    public var allowWindowResize = false
    public var takeoverIdleSec = 3.0
    public var unsafeTakeoverHIDKeys = false
    public var unsafeNoPanelGuard = false
    public var allowPasteboardText = false

    public var allowAudio = false

    // Transfer (docs/transfer.md)
    /// `--allow-clipboard-out`: offer what the target copies to the controller.
    public var allowClipboardOut = false
    /// `--allow-upload`: the controller may upload files and images and paste them into the target.
    public var allowUpload = false
    /// `--transfer-max-mb`: largest single file or image, MiB.
    public var transferMaxMB = WireLimits.transferMaxMBDefault
    /// `--transfer-quota-mb`: total size of stored uploads, MiB.
    public var transferQuotaMB = WireLimits.transferQuotaMBDefault
    /// Hidden `--test-pasteboard`: the named pasteboard every pasteboard call of the transfer
    /// feature uses instead of the general one. Command line only; needs `--test-hooks`.
    public var testPasteboard: String?

    // Presence and power
    public var hidePresence = false
    public var notifyBadges = false
    public var wakeDisplayOnConnect = false

    // Sessions
    public var idleTimeoutMin = 10
    public var sessionHours = 12
    public var maxClients = WireLimits.maxWSClients

    // Files, logging, tests
    public var configPath: String?
    public var webRoot: String?
    public var logLevel: LogLevel = .info
    public var logDir = Config.defaultLogDirectory
    public var testHooks = false
    public var testPasswordFromEnv = false
    /// Hidden `--test-pattern`: a synthetic picture replaces the capture. Command line only.
    public var testPattern = false
    /// Hidden `--test-dry-input`: the real input pipeline (gates, hit-testing, backends) runs, but
    /// every event is recorded instead of posted. Command line only; needs `--test-hooks`.
    public var testDryInput = false
    /// Hidden `--test-deliver-input`: with `--test-hooks`, events are really delivered to the target
    /// instead of being recorded (tier 3 tests against the fixture). Command line only.
    public var testDeliverInput = false

    /// Things the owner should know that do not stop `serve` (printed and logged at start).
    public var warnings: [String] = []

    public init(target: String) {
        self.target = target
        // 127.0.0.1 always parses.
        self.bind = PeerAddress("127.0.0.1")!
    }

    // MARK: Derived values

    public var keyPolicyOptions: KeyPolicyOptions {
        KeyPolicyOptions(allowPaste: allowPaste, allowCopy: allowCopy, allowRightClick: allowRightClick, extraChords: allowChords)
    }

    public var pointerOptions: PointerOptions {
        PointerOptions(allowRightClick: allowRightClick, allowPointerMods: allowPointerMods)
    }

    public var outputCeilings: OutputCeilings {
        OutputCeilings(maxScale: maxScale)
    }

    /// `--transfer-max-mb` in bytes (`hello.limits.maxTransfer`).
    public var transferMaxBytes: Int { transferMaxMB * 1024 * 1024 }

    /// `--transfer-quota-mb` in bytes.
    public var transferQuotaBytes: Int { transferQuotaMB * 1024 * 1024 }

    /// Whether the clipboard-out feature is on at all (never with `--view-only`).
    public var clipboardOutEnabled: Bool { allowClipboardOut && !viewOnly }

    /// Whether the upload feature is on at all (never with `--view-only`).
    public var uploadEnabled: Bool { allowUpload && !viewOnly }

    /// Frame rate actually used: the configured value clamped to the ceiling.
    public var effectiveFps: Int { min(fps, maxFps) }

    /// `true` when the server listens on something other than loopback, so the cleartext class is
    /// reachable (printed, audited and shown in the status item).
    public var isCleartextReachable: Bool {
        bindAll || !bind.isLoopback
    }

    /// The host policy for the given bind addresses (with `--bind-all`: every interface address).
    public func hostPolicy(bindAddresses: [PeerAddress]? = nil) -> HostPolicy {
        HostPolicy(port: port, bindAddresses: bindAddresses ?? (bindAll ? [] : [bind]),
                   allowedHosts: allowedHosts, trustedProxies: trustedProxies)
    }

    public func sessionStore() -> SessionStore {
        SessionStore(maxSessions: WireLimits.maxSessions, absoluteLifetime: TimeInterval(sessionHours) * 3600,
                     idleTimeout: TimeInterval(idleTimeoutMin) * 60)
    }

    /// Whether sessions of `requestClass` may send input at all (design 10.2).
    public func inputAllowed(for requestClass: RequestClass) -> Bool {
        if viewOnly { return false }
        return requestClass != .cleartext || lanAllowInput
    }

    /// The `--allow-*` and `--unsafe-*` switches that are on, for `unsafe_flag` audit events and the
    /// start-up summary. Only switches that change what this build does: `--allow-pasteboard-text`
    /// is accepted but has nothing behind it (see `unimplementedOptions`), and an audit line for a
    /// risk that cannot happen would be wrong.
    public var riskFlags: [String] {
        var out: [String] = []
        if bindAll { out.append("bind-all") }
        if lanAllowInput { out.append("lan-allow-input") }
        if allowRightClick { out.append("allow-right-click") }
        if allowPointerMods { out.append("allow-pointer-mods") }
        if allowPaste { out.append("allow-paste") }
        if allowCopy { out.append("allow-copy") }
        if !allowChords.isEmpty { out.append("allow-chord") }
        if allowTakeover { out.append("allow-takeover") }
        if allowWindowResize { out.append("allow-window-resize") }
        if unsafeTakeoverHIDKeys { out.append("unsafe-takeover-hid-keys") }
        if unsafeNoPanelGuard { out.append("unsafe-no-panel-guard") }
        if iUnderstandFullAccess { out.append("i-understand-full-access") }
        if testHooks { out.append("test-hooks") }
        if testPasswordFromEnv { out.append("test-password-from-env") }
        if testPattern { out.append("test-pattern") }
        if testDryInput { out.append("test-dry-input") }
        if testDeliverInput { out.append("test-deliver-input") }
        if allowClipboardOut { out.append("allow-clipboard-out") }
        if allowUpload { out.append("allow-upload") }
        return out
    }
}

extension Config {
    /// Options from docs/design.md section 11 that are parsed and have no implementation yet
    /// (docs/deviations.md): the pasteboard text fallback of 9.4 and the display wake.
    public static let unimplementedOptions = ["allow-pasteboard-text", "wake-display-on-connect"]
}

// MARK: - Loading

extension Config {
    /// Builds the environment layer from `KEYHOLE_*` variables. Unknown variables are ignored
    /// (`KEYHOLE_PASSWORD` is not an option and is never read here).
    public static func environmentLayer(_ environment: [String: String]) throws(ConfigError) -> ConfigLayer {
        var layer = ConfigLayer()
        for spec in ArgParser.serveOptions {
            guard let raw = environment[spec.environmentName], !raw.isEmpty else { continue }
            switch spec.kind {
            case .flag:
                guard let b = ArgParser.parseBool(raw) else {
                    throw ConfigError("\(spec.environmentName): expected true or false")
                }
                layer[spec.name] = .bool(b)
            case .int, .double, .string:
                layer[spec.name] = .scalar(raw)
            case .list:
                // In the environment every list is comma-separated except chords, which use ";".
                let separator: Character = spec.name == "allow-chord" ? ";" : ","
                let items = raw.split(separator: separator).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                layer[spec.name] = .list(items)
            }
        }
        return layer
    }

    /// Builds the file layer from the JSON text of a config file: one object whose keys are option
    /// names as on the command line (`"allowed-host": ["keyhole.example.com"]`). Unknown keys are
    /// errors, so a typo cannot silently drop a setting.
    public static func fileLayer(_ data: Data) throws(ConfigError) -> ConfigLayer {
        let any: Any
        do {
            any = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw ConfigError("config file is not valid JSON")
        }
        guard let dict = any as? [String: Any] else { throw ConfigError("config file must be a JSON object") }
        var layer = ConfigLayer()
        for (key, value) in dict {
            guard let spec = ArgParser.spec(named: key), key != "config" else {
                throw ConfigError("config file: unknown key '\(key)'")
            }
            let number = value as? NSNumber
            let isBool = number.map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false
            switch spec.kind {
            case .flag:
                guard let number, isBool else { throw ConfigError("config file: '\(key)' must be true or false") }
                layer[key] = .bool(number.boolValue)
            case .int, .double:
                guard let number, !isBool else { throw ConfigError("config file: '\(key)' must be a number") }
                layer[key] = .scalar(number.stringValue)
            case .string:
                if let s = value as? String {
                    layer[key] = .scalar(s)
                } else if let number, !isBool {
                    layer[key] = .scalar(number.stringValue)
                } else {
                    throw ConfigError("config file: '\(key)' must be a string")
                }
            case .list:
                if let s = value as? String {
                    layer[key] = .list([s])
                } else if let items = value as? [String] {
                    layer[key] = .list(items)
                } else {
                    throw ConfigError("config file: '\(key)' must be a string or a list of strings")
                }
            }
        }
        return layer
    }

    /// Loads and validates the configuration.
    ///
    /// - Parameters:
    ///   - flags: the command-line layer from `ArgParser`.
    ///   - environment: the process environment.
    ///   - readFile: returns the contents of a config file, or `nil` when it does not exist. A missing
    ///     file is an error only when its path was given explicitly.
    public static func load(flags: ConfigLayer, environment: [String: String],
                            readFile: (String) -> Data?) throws(ConfigError) -> Config {
        let env = try environmentLayer(environment)
        var explicitPath: String?
        if case .scalar(let p)? = flags["config"] ?? env["config"] { explicitPath = p }
        var file = ConfigLayer()
        if let data = readFile(explicitPath ?? defaultConfigPath) {
            file = try fileLayer(data)
        } else if let explicitPath {
            throw ConfigError("config file not found: \(explicitPath)")
        }
        var config = try resolve(layers: [flags, env, file])
        config.configPath = explicitPath
        return config
    }

    /// Merges layers (first wins) and validates. Lists are not merged across layers: the first layer
    /// that sets a list replaces the lower ones.
    public static func resolve(layers: [ConfigLayer]) throws(ConfigError) -> Config {
        func raw(_ name: String) -> ConfigLayer.Value? {
            for layer in layers {
                if let v = layer[name] { return v }
            }
            return nil
        }
        func flag(_ name: String) -> Bool {
            if case .bool(let b)? = raw(name) { return b }
            return false
        }
        func string(_ name: String) -> String? {
            if case .scalar(let s)? = raw(name) { return s }
            return nil
        }
        func list(_ name: String) -> [String] {
            if case .list(let l)? = raw(name) { return l }
            return []
        }
        func int(_ name: String, _ range: ClosedRange<Int>) throws(ConfigError) -> Int? {
            guard let s = string(name) else { return nil }
            guard let v = Int(s), range.contains(v) else {
                throw ConfigError("--\(name): expected a whole number from \(range.lowerBound) to \(range.upperBound)")
            }
            return v
        }
        func double(_ name: String, _ range: ClosedRange<Double>) throws(ConfigError) -> Double? {
            guard let s = string(name) else { return nil }
            guard let v = Double(s), v.isFinite, range.contains(v) else {
                throw ConfigError("--\(name): expected a number from \(range.lowerBound) to \(range.upperBound)")
            }
            return v
        }
        func choice<T: RawRepresentable & CaseIterable>(_ name: String, _ type: T.Type) throws(ConfigError) -> T? where T.RawValue == String {
            guard let s = string(name) else { return nil }
            guard let v = T(rawValue: s.lowercased()) else {
                throw ConfigError("--\(name): expected one of \(T.allCases.map(\.rawValue).joined(separator: ", "))")
            }
            return v
        }

        guard let target = string("target")?.trimmingCharacters(in: .whitespaces), !target.isEmpty else {
            throw ConfigError("--target is required (bundle id, app name or pid:N)")
        }
        if target.hasPrefix("pid:") {
            guard let pid = Int32(target.dropFirst(4)), pid > 0 else { throw ConfigError("--target: pid:N needs a positive number") }
        }
        var c = Config(target: target)
        c.targetKind = try choice("target-kind", TargetKind.self)
        c.noHelpers = flag("no-helpers")
        c.iUnderstandFullAccess = flag("i-understand-full-access")

        // Network
        if let p = try int("port", 1...65535) { c.port = UInt16(p) }
        c.bindAll = flag("bind-all")
        if let b = string("bind") {
            guard let address = PeerAddress(b) else { throw ConfigError("--bind: '\(b)' is not an IP address") }
            if address.isUnspecified {
                guard c.bindAll else {
                    throw ConfigError("--bind \(b) listens on every interface; say --bind-all if that is intended")
                }
            } else if c.bindAll {
                throw ConfigError("--bind and --bind-all cannot be combined")
            }
            if !address.isUnspecified { c.bind = address }
        }
        c.behindProxy = flag("behind-proxy")
        var proxies: [PeerAddress] = []
        for text in list("trusted-proxy") {
            guard let address = PeerAddress(text), !address.isUnspecified else {
                throw ConfigError("--trusted-proxy: '\(text)' is not an IP address")
            }
            if !proxies.contains(address) { proxies.append(address) }
        }
        if c.behindProxy {
            for text in ["127.0.0.1", "::1"] {
                if let address = PeerAddress(text), !proxies.contains(address) { proxies.append(address) }
            }
        }
        c.trustedProxies = proxies
        for text in list("allowed-host") {
            guard let host = HostPolicy.canonicalHost(text) else {
                throw ConfigError("--allowed-host: '\(text)' is not host[:port]")
            }
            if !c.allowedHosts.contains(host) { c.allowedHosts.append(host) }
        }

        // Rights
        c.viewOnly = flag("view-only")
        c.lanAllowInput = flag("lan-allow-input")

        // Video
        if let v = try int("max-fps", WireLimits.fpsRange) { c.maxFps = v }
        if let v = try int("fps", WireLimits.fpsRange) { c.fps = v }
        if let v = try int("max-kbps", WireLimits.kbpsRange) { c.maxKbps = v }
        c.kbps = try int("kbps", WireLimits.kbpsRange)
        if let v = try int("max-scale", 1...2) { c.maxScale = v }
        if let s = string("scale") {
            switch s.lowercased() {
            case "auto": c.scale = .auto
            case "1": c.scale = .fixed(1)
            case "2": c.scale = .fixed(2)
            default: throw ConfigError("--scale: expected auto, 1 or 2")
            }
        }
        if let v = try choice("encoder", EncoderMode.self) { c.encoder = v }
        c.annexB = flag("annexb")
        if let v = try double("jpeg-quality", 0.1...1.0) { c.jpegQuality = v }
        if let v = try int("jpeg-fps", 1...30) { c.jpegFps = v }
        if let v = try int("jpeg-max-edge", 320...8192) { c.jpegMaxEdge = v }

        // Input policy
        c.allowRightClick = flag("allow-right-click")
        c.allowPointerMods = flag("allow-pointer-mods")
        c.allowPaste = flag("allow-paste")
        c.allowCopy = flag("allow-copy")
        for text in list("allow-chord") {
            let chord: Chord
            do throws(Chord.ParseError) {
                chord = try Chord(parsing: text)
            } catch {
                throw ConfigError("--allow-chord: cannot read '\(text)' (write it like Cmd+K or Opt+Shift+Left)")
            }
            guard chord.mods.hasChordModifier else {
                throw ConfigError("--allow-chord: '\(text)' has no Command, Control or Option; plain keys are always allowed")
            }
            guard !KeyPolicy.isHardDenied(chord) else {
                throw ConfigError("--allow-chord: '\(chord)' is a system shortcut that can never be allowed")
            }
            if KeyPolicy.gatedChords.contains(chord) {
                let option = chord == Chord(.command, char: "v") ? "--allow-paste"
                    : chord == Chord(.control, vk: VK.return) ? "--allow-right-click" : "--allow-copy"
                throw ConfigError("--allow-chord: '\(chord)' has its own option, \(option)")
            }
            if case .named(let vk) = chord.key, VK.neverAllowed.contains(vk) {
                throw ConfigError("--allow-chord: '\(chord)' uses a key that can never be sent")
            }
            if !c.allowChords.contains(chord) { c.allowChords.append(chord) }
        }
        c.allowTakeover = flag("allow-takeover")
        c.allowWindowResize = flag("allow-window-resize")
        if let v = try double("takeover-idle-sec", 0...3600) { c.takeoverIdleSec = v }
        c.unsafeTakeoverHIDKeys = flag("unsafe-takeover-hid-keys")
        c.unsafeNoPanelGuard = flag("unsafe-no-panel-guard")
        c.allowPasteboardText = flag("allow-pasteboard-text")
        if c.unsafeTakeoverHIDKeys, !c.allowTakeover {
            throw ConfigError("--unsafe-takeover-hid-keys needs --allow-takeover")
        }

        // Transfer (docs/transfer.md T1)
        c.allowClipboardOut = flag("allow-clipboard-out")
        c.allowUpload = flag("allow-upload")
        let maxMB = try int("transfer-max-mb", WireLimits.transferMaxMBRange)
        let quotaMB = try int("transfer-quota-mb", 1...WireLimits.transferQuotaMBMax)
        if !c.allowClipboardOut, !c.allowUpload {
            if maxMB != nil { throw ConfigError("--transfer-max-mb needs --allow-clipboard-out or --allow-upload") }
            if quotaMB != nil { throw ConfigError("--transfer-quota-mb needs --allow-clipboard-out or --allow-upload") }
        }
        if let maxMB { c.transferMaxMB = maxMB }
        if let quotaMB { c.transferQuotaMB = quotaMB }
        guard c.transferQuotaMB >= c.transferMaxMB else {
            throw ConfigError("--transfer-quota-mb: must be at least --transfer-max-mb (\(c.transferMaxMB))")
        }

        // Presence, sessions
        c.hidePresence = flag("hide-presence")
        c.allowAudio = flag("allow-audio")
        c.notifyBadges = flag("notify-badges")
        c.wakeDisplayOnConnect = flag("wake-display-on-connect")
        if let v = try int("idle-timeout-min", 1...1440) { c.idleTimeoutMin = v }
        if let v = try int("session-hours", 1...168) { c.sessionHours = v }
        if let v = try int("max-clients", 1...16) { c.maxClients = v }

        // Files, logging, tests
        c.webRoot = string("web-root")
        if let v = try choice("log-level", LogLevel.self) { c.logLevel = v }
        if let d = string("log-dir"), !d.isEmpty { c.logDir = d }
        c.testHooks = flag("test-hooks")
        c.testPasswordFromEnv = flag("test-password-from-env")
        c.testPattern = flag("test-pattern")
        c.testDryInput = flag("test-dry-input")
        c.testDeliverInput = flag("test-deliver-input")
        if c.testDryInput || c.testDeliverInput {
            guard c.testHooks else { throw ConfigError("--test-dry-input and --test-deliver-input need --test-hooks") }
            guard !(c.testDryInput && c.testDeliverInput) else {
                throw ConfigError("--test-dry-input and --test-deliver-input cannot be combined")
            }
            guard !c.testPattern else { throw ConfigError("--test-pattern has no target to send input to") }
        }
        if let name = string("test-pasteboard") {
            guard c.testHooks else { throw ConfigError("--test-pasteboard needs --test-hooks") }
            let allowed = name.utf8.allSatisfy { b in
                (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || b == 0x2E || b == 0x2D || b == 0x5F
            }
            guard !name.isEmpty, name.utf8.count <= 128, allowed else {
                throw ConfigError("--test-pasteboard: expected a name of letters, digits, '.', '-' and '_'")
            }
            c.testPasteboard = name
        }

        // Options of the design that this build accepts and does nothing with. They stay accepted
        // so that a config.json written for a later build still loads, and they are never silent.
        for name in Config.unimplementedOptions where flag(name) {
            c.warnings.append("--\(name) is not implemented in this build and has no effect")
        }

        // Warnings: consistent but probably not what was meant.
        if c.fps > c.maxFps {
            c.warnings.append("--fps \(c.fps) is above --max-fps \(c.maxFps); using \(c.maxFps)")
        }
        if let k = c.kbps, k > c.maxKbps {
            c.warnings.append("--kbps \(k) is above --max-kbps \(c.maxKbps); using \(c.maxKbps)")
            c.kbps = c.maxKbps
        }
        if case .fixed(let n) = c.scale, n > c.maxScale {
            c.warnings.append("--scale \(n) is above --max-scale \(c.maxScale); using \(c.maxScale)")
            c.scale = .fixed(c.maxScale)
        }
        if c.viewOnly {
            let ignored = ["lan-allow-input", "allow-right-click", "allow-pointer-mods", "allow-paste", "allow-copy",
                           "allow-takeover", "allow-window-resize", "unsafe-takeover-hid-keys", "unsafe-no-panel-guard", "allow-pasteboard-text",
                           "allow-clipboard-out", "allow-upload"]
                .filter { flag($0) }
            if !ignored.isEmpty || !c.allowChords.isEmpty {
                c.warnings.append("--view-only is set; input options have no effect")
            }
        }
        if c.allowClipboardOut, !c.allowCopy, !c.viewOnly {
            c.warnings.append("Cmd+C is still refused (--allow-copy is off); only copies made with the pointer are offered")
        }
        if c.lanAllowInput, !c.isCleartextReachable, c.trustedProxies.isEmpty {
            c.warnings.append("--lan-allow-input has no effect while only loopback is bound")
        }
        if c.isCleartextReachable {
            c.warnings.append("listening beyond loopback: plain-HTTP access is readable and modifiable by anyone on that network path")
        }
        return c
    }
}
