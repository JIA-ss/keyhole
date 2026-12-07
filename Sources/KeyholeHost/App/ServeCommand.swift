import Foundation
import Network
import KeyholeCore

/// `keyhole serve` (alias `run`): design section 11.
///
/// Start-up order: configuration; single-instance lock; passwords; permission preflight (never a
/// prompt); target identity and the full-access rule; listener, blocking until it is ready; only
/// then the process reports that it is listening.
///
/// This milestone has no capture and no input delivery. The picture comes from `TestPatternSource`
/// when the hidden `--test-pattern` flag is given and from `UnavailableFrameSource` otherwise; input
/// goes to `RecordingInputSink` with `--test-hooks` and to `UnavailableInputSink` otherwise. Later
/// stages replace both behind the `FrameSource` and `InputSink` protocols.
public enum ServeCommand {
    /// Everything `serve` decides before it opens a socket. Split from `run` so that it can be
    /// checked by `doctor` and by tests without starting a server.
    public struct Plan {
        public var config: Config
        public var directory: StateDirectory
        public var logDirectory: String
        public var assets: WebAssets
    }

    public struct Failure: Error, Equatable {
        public var message: String
        public var code: Int32
    }

    static func expand(_ path: String) -> String {
        (path as NSString).expandingTildeInPath
    }

    /// Loads and validates the configuration and everything that can be checked without side
    /// effects: test-only flags in a forbidden launch context, the web root.
    public static func plan(flags: ConfigLayer, environment: [String: String],
                            insideAppBundle: Bool = SystemState.runsInsideAppBundle(),
                            underLaunchd: Bool = SystemState.runsUnderLaunchd()) -> Result<Plan, Failure> {
        let directory = StateDirectory.resolve(environment: environment)
        let overridden = environment[StateDirectory.environmentOverride].map { !$0.isEmpty } ?? false
        let config: Config
        do throws(ConfigError) {
            config = try Config.load(flags: flags, environment: environment) { path in
                // With a relocated state directory the default config file moves with it, so a test
                // run never reads the owner's real configuration.
                if overridden, path == Config.defaultConfigPath {
                    return StateDirectory.readSmall(directory.path + "/config.json")
                }
                return StateDirectory.readSmall(expand(path))
            }
        } catch {
            return .failure(Failure(message: error.message, code: CLI.exitConfig))
        }

        if insideAppBundle || underLaunchd {
            let refused = [("test-hooks", config.testHooks), ("test-password-from-env", config.testPasswordFromEnv),
                           ("test-pattern", config.testPattern)].filter(\.1).map { "--" + $0.0 }
            if !refused.isEmpty {
                let place = insideAppBundle ? "inside an app bundle" : "under launchd"
                return .failure(Failure(message: "\(refused.joined(separator: ", ")) is refused \(place)",
                                        code: CLI.exitConfig))
            }
        }

        let assets = WebAssets(webRoot: config.webRoot.map(expand))
        let missing = assets.missingFiles()
        if !missing.isEmpty {
            return .failure(Failure(message: "web assets missing: \(missing.joined(separator: ", "))", code: CLI.exitConfig))
        }
        return .success(Plan(config: config, directory: directory, logDirectory: expand(config.logDir), assets: assets))
    }

    private static func fail(_ message: String, code: Int32 = CLI.exitConfig) -> Never {
        CLI.error(message)
        exit(code)
    }

    /// Runs the server until SIGINT or SIGTERM.
    public static func run(flags: ConfigLayer, environment: [String: String]) -> Never {
        // The test password leaves the environment before anything else happens, whether or not it
        // is going to be used (design 10.1).
        let environmentPassword = environment["KEYHOLE_PASSWORD"]
        unsetenv("KEYHOLE_PASSWORD")

        let plan: Plan
        switch self.plan(flags: flags, environment: environment) {
        case .failure(let failure): fail(failure.message, code: failure.code)
        case .success(let value): plan = value
        }
        let config = plan.config
        let directory = plan.directory
        for warning in config.warnings { CLI.note("keyhole: warning: \(warning)") }

        // Single instance per support directory.
        let lock: Int32
        do throws(StateDirectory.IOError) {
            guard let fd = try directory.acquireServeLock() else {
                fail("another 'keyhole serve' is already running for this user")
            }
            lock = fd
        } catch {
            fail(error.message)
        }
        _ = lock  // Held until the process exits.

        // Passwords.
        var auth: AuthFile?
        var testPasswordInUse = false
        switch directory.loadAuth() {
        case .loaded(let file): auth = file
        case .missing: auth = nil
        case .invalid(let why): fail(why)
        }
        if config.testPasswordFromEnv {
            guard let password = environmentPassword, !password.isEmpty else {
                fail("--test-password-from-env needs KEYHOLE_PASSWORD")
            }
            if PasswordHash.problem(with: password) != nil {
                fail("KEYHOLE_PASSWORD does not meet the password rules (\(PasswordHash.minimumLength)+ characters)")
            }
            auth = AuthFile(main: PasswordHash.makeRecord(password: password), lan: auth?.lan)
            testPasswordInUse = true
            CLI.note("keyhole: test password in use (from the environment)")
        } else if environmentPassword != nil {
            CLI.note("keyhole: warning: KEYHOLE_PASSWORD is ignored without --test-password-from-env")
        }
        if auth == nil {
            fail("no password is set: run 'keyhole set-password' first")
        }
        let deviceKey: [UInt8]
        do throws(StateDirectory.IOError) {
            deviceKey = try directory.loadOrCreateDeviceKey()
        } catch {
            fail(error.message)
        }

        // Permissions: read, never requested.
        let permissions = SystemState.preflightPermissions()

        // Target identity and the full-access rule.
        let identity = SystemState.identifyTarget(config.target)
        // The kind is detected from the running target's bundle unless --target-kind names it.
        let resolved = config.testPattern
            ? nil : TargetResolver(target: config.target, includeHelpers: !config.noHelpers, kindOverride: config.targetKind).resolve()
        let targetKind = config.targetKind ?? resolved?.kind ?? .appkit
        switch FullAccessRule.evaluate(bundleId: identity.bundleId ?? resolved?.bundleId, kind: targetKind,
                                       acknowledged: config.iUnderstandFullAccess) {
        case .allowed:
            break
        case .allowedWithWarning:
            CLI.note("keyhole: warning: \(RiskyTargets.warning)")
        case .needsAcknowledgement:
            fail("'\(identity.name)' gives a remote user the run of this Mac. \(RiskyTargets.warning) "
                + "Start again with --i-understand-full-access to accept that.")
        }

        // Logs.
        do {
            try FileManager.default.createDirectory(atPath: plan.logDirectory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            fail("cannot create the log directory: \(error.localizedDescription)")
        }
        let offsetClock = config.testHooks ? OffsetClock() : nil
        let clock: any KeyholeClock = offsetClock ?? SystemClock()
        let log = Log(level: config.logLevel,
                      sinks: [RotatingFileSink(path: plan.logDirectory + "/keyhole.log"), StderrSink()], clock: clock)
        let audit = AuditLog(sink: RotatingFileSink(path: plan.logDirectory + "/audit.log"), clock: clock)

        // The pieces. Everything below lives on the `net` queue.
        let queue = DispatchQueue(label: "dev.keyhole.net")
        let authState = AuthState(auth: auth, sessions: config.sessionStore(),
                                  limiter: LoginLimiter(restoring: directory.loadLimiter()), deviceKey: deviceKey,
                                  testPasswordInUse: testPasswordInUse, stateDirectory: directory)

        let source: FrameSource
        let target: ServerMessage.Target
        if config.testPattern {
            source = TestPatternSource(clock: clock, fps: min(config.jpegFps, config.effectiveFps))
            target = ServerMessage.Target(name: "Test pattern", bundle: "dev.keyhole.test-pattern")
        } else {
            source = CaptureSource(config: config, clock: clock, log: log, audit: audit)
            target = ServerMessage.Target(name: resolved?.name ?? identity.name,
                                          bundle: identity.bundleId ?? resolved?.bundleId ?? "")
        }
        var recorder: RecordingInputSink?
        let sink: InputSink?
        if config.viewOnly {
            sink = nil
        } else if config.testHooks {
            recorder = RecordingInputSink(allowTakeover: config.allowTakeover)
            sink = recorder
        } else {
            sink = UnavailableInputSink(permitted: permissions.input)
        }

        let hub = Hub(config: config, queue: queue, clock: clock, auth: authState, source: source, sink: sink,
                      log: log, audit: audit, target: target)
        let bindAddresses = config.bindAll ? SystemState.interfaceAddresses() : nil
        let router = AppRouter(config: config, policy: config.hostPolicy(bindAddresses: bindAddresses), assets: plan.assets,
                               auth: authState, hub: hub, queue: queue, clock: clock, log: log, audit: audit)
        let server = HTTPWSServer(bind: config.bindAll ? nil : config.bind, port: config.port,
                                  trustedProxies: config.trustedProxies, maxWebSockets: config.maxClients,
                                  queue: queue, clock: clock, log: log)
        server.delegate = router
        if let offsetClock {
            let hooks = TestHooks(clock: offsetClock, sink: recorder)
            hooks.afterClockChange = { [weak server] in server?.tick() }
            hooks.stats = { [weak server, weak hub] in
                .obj(("connections", .int(server?.connectionCount ?? 0)), ("clients", .int(hub?.clientCount ?? 0)),
                     ("sessions", .int(authState.sessions.count)), ("source", source.debugStats ?? .null))
            }
            router.hooks = hooks
        }
        queue.sync { hub.start() }

        // Listener: fatal unless it becomes ready (design section 11).
        if case .failure(let error) = server.start() {
            fail("cannot listen on port \(config.port): \(error)")
        }

        // From here on the server is up.
        audit.record(.permissionState(capture: permissions.capture, input: permissions.input))
        for flag in config.riskFlags { audit.record(.unsafeFlag(name: flag)) }
        if identity.bundleId.map(RiskyTargets.isRisky) ?? false || targetKind == .chromium {
            audit.record(.fullAccessTarget(bundle: identity.bundleId ?? "", acknowledged: config.iUnderstandFullAccess))
        }
        if config.isCleartextReachable {
            let address = config.bindAll ? PeerAddress("0.0.0.0")! : config.bind
            audit.record(.cleartextBind(address: address))
            CLI.note("keyhole: warning: listening beyond loopback without TLS; everything sent to such clients, "
                + "including the password, is readable on the network")
        }
        if !permissions.capture && !config.testPattern {
            CLI.note("keyhole: warning: Screen Recording permission is missing; run 'keyhole setup'")
        }
        if !config.testPattern {
            let others = SystemState.otherInstances()
            if !others.isEmpty {
                CLI.note("keyhole: warning: another keyhole process from this executable is running; \(SystemState.otherInstanceNote)")
                log.warn("another process of this executable is running", ["count": others.count])
            }
        }
        log.info("serve started", ["port": config.port, "bind_all": config.bindAll, "view_only": config.viewOnly,
                                    "capture_permitted": permissions.capture, "input_permitted": permissions.input,
                                    "test_pattern": config.testPattern])

        let watcher = ControlWatcher(directory: directory, queue: queue, watchPasswords: !testPasswordInUse)
        watcher.onPasswordFileChange = { [weak router] load in router?.passwordFileChanged(load) }
        watcher.onUnlockRequest = { [weak router] in router?.unlockLogins() }
        watcher.start()

        // With --bind-all the Host allowlist follows the interface list.
        var pathMonitor: NWPathMonitor?
        if config.bindAll {
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak router] _ in
                router?.policy.setBindAddresses(SystemState.interfaceAddresses())
            }
            monitor.start(queue: queue)
            pathMonitor = monitor
        }

        // SIGINT and SIGTERM: say goodbye to every client, then leave.
        var signalSources: [DispatchSourceSignal] = []
        for number in [SIGINT, SIGTERM] {
            signal(number, SIG_IGN)
            let signalSource = DispatchSource.makeSignalSource(signal: number, queue: queue)
            signalSource.setEventHandler {
                log.info("shutting down")
                watcher.stop()
                pathMonitor?.cancel()
                hub.shutdown()
                // Give the close frames a moment to leave before the sockets go away.
                queue.asyncAfter(deadline: .now() + .milliseconds(300)) {
                    server.stop()
                    exit(CLI.exitOK)
                }
            }
            signalSource.resume()
            signalSources.append(signalSource)
        }

        let shown = config.bindAll ? "0.0.0.0" : config.bind.hostText
        CLI.note("keyhole: listening on http://\(shown):\(config.port)/")
        // A running main run loop, not dispatchMain(): the workspace and lock notifications the
        // capture stage listens to are delivered through it. Blocks for the main queue run too.
        // The timer keeps the loop from finishing at once when nothing else is attached to it.
        let keepAlive = Timer(timeInterval: 3600, repeats: true) { _ in }
        RunLoop.main.add(keepAlive, forMode: .common)
        while true {
            withExtendedLifetime((signalSources, watcher, router, hub, server)) {
                if CFRunLoopRunInMode(.defaultMode, 3600, false) == .finished {
                    Thread.sleep(forTimeInterval: 0.2)
                }
            }
        }
    }
}
