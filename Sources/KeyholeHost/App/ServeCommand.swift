import AppKit
import Foundation
import Network
import KeyholeCore

/// `keyhole serve` (alias `run`): design section 11.
///
/// Start-up order: configuration; single-instance lock; passwords; permission preflight (never a
/// prompt); target identity and the full-access rule; listener, blocking until it is ready; only
/// then the process reports that it is listening.
///
/// The picture comes from `CaptureSource`, or from `TestPatternSource` with the hidden
/// `--test-pattern` flag. Input goes to `InputRouter`; with `--test-hooks` alone it goes to
/// `RecordingInputSink` (nothing is resolved or delivered), with `--test-dry-input` to a real router
/// whose poster only records, and with `--test-pattern` (no target) to `UnavailableInputSink`.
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
                           ("test-pattern", config.testPattern), ("test-dry-input", config.testDryInput),
                           ("test-deliver-input", config.testDeliverInput)].filter(\.1).map { "--" + $0.0 }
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

    /// The exit code of a `serve` that could not start. Started by launchd, a start failure ends
    /// with 0: the LaunchAgent restarts the server after every other exit code (`KeepAlive` with
    /// `SuccessfulExit` false), and a missing password, a typo in config.json or a busy port would
    /// otherwise be a respawn every ten seconds for as long as the user is logged in. A crash and a
    /// signal still restart it.
    static func startFailureExitCode(_ code: Int32, underLaunchd: Bool) -> Int32 {
        underLaunchd ? CLI.exitOK : code
    }

    /// Says why `serve` cannot start (on stderr, which the LaunchAgent sends to `agent.log` in the
    /// log directory) and ends the process.
    private static func fail(_ message: String, code: Int32 = CLI.exitConfig) -> Never {
        CLI.error(message)
        let underLaunchd = SystemState.runsUnderLaunchd()
        if underLaunchd {
            CLI.note("keyhole: not started, and not asking launchd to try again. Fix the problem above, then run: "
                + "launchctl kickstart -k gui/\(getuid())/dev.keyhole.app")
        }
        exit(startFailureExitCode(code, underLaunchd: underLaunchd))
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
        var planned = plan.config
        let directory = plan.directory
        for warning in planned.warnings { CLI.note("keyhole: warning: \(warning)") }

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

        // The transfer directory (docs/transfer.md T7.1): created when a transfer option is on. If
        // it is not a private directory of this user, both options are off for this run.
        var transferStore: TransferStore?
        var transferDirectoryRefused = false
        if planned.allowUpload || planned.allowClipboardOut {
            let store = TransferStore(root: directory.transferDirectory, quotaBytes: planned.transferQuotaBytes)
            if store.prepare() {
                transferStore = store
            } else {
                transferDirectoryRefused = true
                planned.allowUpload = false
                planned.allowClipboardOut = false
                CLI.note("keyhole: warning: the transfer directory is not a private directory of this user; "
                    + "--allow-upload and --allow-clipboard-out are off for this run")
            }
        }
        let config = planned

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
        var identity = SystemState.identifyTarget(config.target)
        // The kind is detected from the running target's bundle unless --target-kind names it. The
        // rule is evaluated here for the message and the exit code; the resolver of the capture
        // source applies it again to whatever process is the target later.
        let startResolver = config.testPattern ? nil : TargetResolver(
            target: config.target, includeHelpers: !config.noHelpers, kindOverride: config.targetKind, fullAccessAcknowledged: true)
        let resolved = startResolver?.resolve()
        if let startResolver, !startResolver.pidTargetExists {
            fail("--target \(config.target): no such process. A pid names one running process; start the application first, or name it by bundle identifier.")
        }
        // Not running: look the application up on disk, so that a risky target named by display
        // name ("Script Editor") is refused now and not attached when it is launched later.
        var installedKind: TargetKind?
        if !config.testPattern, !identity.running, resolved == nil,
           let installed = TargetResolver.installedApplication(named: config.target) {
            if identity.bundleId == nil { identity.bundleId = installed.bundleId }
            installedKind = installed.kind
        }
        let targetKind = config.targetKind ?? resolved?.kind ?? installedKind ?? .appkit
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
        if transferDirectoryRefused {
            log.error("the transfer directory is not a private directory of this user; uploads and clipboard-out are off")
        }

        // The pieces. Everything below lives on the `net` queue.
        let queue = DispatchQueue(label: "dev.keyhole.net")
        let authState = AuthState(auth: auth, sessions: config.sessionStore(),
                                  limiter: LoginLimiter(restoring: directory.loadLimiter()), deviceKey: deviceKey,
                                  testPasswordInUse: testPasswordInUse, stateDirectory: directory)

        let source: FrameSource
        let target: ServerMessage.Target
        var targetBundles: () -> Set<String> = { [] }
        var recorder: RecordingInputSink?
        var recordingPoster: RecordingPoster?
        // The local idle time of clipboard-out, which must not count Keyhole's own posts.
        let localIdle = LocalIdle(clock: clock)
        var stack: InputStack?
        let sink: InputSink?
        if config.testPattern {
            source = TestPatternSource(clock: clock, fps: min(config.jpegFps, config.effectiveFps))
            target = ServerMessage.Target(name: "Test pattern", bundle: "dev.keyhole.test-pattern")
            if config.viewOnly {
                sink = nil
            } else if config.testHooks {
                recorder = RecordingInputSink(allowTakeover: config.allowTakeover)
                sink = recorder
            } else {
                sink = UnavailableInputSink(permitted: permissions.input)
            }
        } else {
            // The panel guard classifies windows for capture (masking) and for input. It is not
            // built for a view-only server or when the owner switched it off.
            let panelGuard: PanelGuard? = config.viewOnly || config.unsafeNoPanelGuard ? nil : PanelGuard(clock: clock)
            let capture = CaptureSource(config: config, clock: clock, log: log, audit: audit,
                                        classifier: panelGuard ?? UnguardedClassifier())
            capture.onGroupChange = { [weak panelGuard] pids in panelGuard?.setGroup(pids) }
            source = capture
            // The target and its helpers, for the `org.nspasteboard.source` rule of clipboard-out.
            targetBundles = { [weak capture] in
                Set((capture?.targetGroup?.pids ?? []).compactMap { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier })
            }
            let bundleId = identity.bundleId ?? resolved?.bundleId
            target = ServerMessage.Target(name: resolved?.name ?? identity.name, bundle: bundleId ?? "")
            if config.viewOnly {
                sink = nil
            } else if config.testHooks && !config.testDryInput && !config.testDeliverInput {
                recorder = RecordingInputSink(allowTakeover: config.allowTakeover)
                sink = recorder
            } else {
                let poster: EventPoster
                let permitted: () -> Bool
                if config.testDryInput {
                    // Nothing is posted: the whole stage runs and the poster remembers.
                    let recording = RecordingPoster()
                    recordingPoster = recording
                    poster = recording
                    permitted = { true }
                } else {
                    poster = IdleTrackingPoster(LivePoster(), idle: localIdle)
                    permitted = { SystemState.preflightPermissions().input }
                }
                let built = InputStack(InputStack.Parameters(
                    config: config, environment: capture, panelGuard: panelGuard, poster: poster, permissions: permitted,
                    clock: clock, log: log, directory: directory, targetKind: targetKind, bundleId: bundleId,
                    monitorSideEffects: !config.testDryInput))
                built.start()
                stack = built
                sink = built.router
                if !config.testDryInput {
                    // The capability table (design 9.7): what resolved in this process.
                    let caps = SkyLight.shared.capabilities
                    log.info("input capabilities", ["bg_post": caps.has(.bgPost), "bg_window_location": caps.has(.bgWindowLocation),
                                                    "bg_focus_record": caps.has(.bgFocusRecord),
                                                    "bg_auth_envelope": caps.has(.bgAuthEnvelope),
                                                    "front_read": caps.has(.frontRead), "front_set": caps.has(.frontSet),
                                                    "ax_window_id": caps.has(.axWindowId)])
                }
            }
        }

        let hub = Hub(config: config, queue: queue, clock: clock, auth: authState, source: source, sink: sink,
                      log: log, audit: audit, target: target)
        if config.notifyBadges, let capture = source as? CaptureSource {
            capture.onBadgeIncrease = { [weak hub] sampledAt in
                queue.async { [weak hub] in hub?.notifyAttention(observedAt: sampledAt) }
            }
        }
        let bindAddresses = config.bindAll ? SystemState.interfaceAddresses() : nil
        let targetIcon = config.testPattern ? nil : TargetIcon.png(runningPID: resolved?.mainPid,
                                                                   bundleID: resolved?.bundleId ?? identity.bundleId)
        let router = AppRouter(config: config, policy: config.hostPolicy(bindAddresses: bindAddresses), assets: plan.assets,
                               auth: authState, hub: hub, queue: queue, clock: clock, log: log, audit: audit,
                               targetIcon: targetIcon)
        let server = HTTPWSServer(bind: config.bindAll ? nil : config.bind, port: config.port,
                                  trustedProxies: config.trustedProxies, maxWebSockets: config.maxClients,
                                  queue: queue, clock: clock, log: log)
        server.delegate = router

        // Transfer: the store, the pasteboard bridge, the watcher (docs/transfer.md).
        var transfer: TransferCoordinator?
        if let transferStore {
            // `serve` runs on the main thread: the one place the access behaviour may be read.
            let named = config.testPasteboard != nil
            let initial: PasteboardAccessState = named ? .allow : PasteboardAccessState.readOnMainThread()
            let access = PasteboardAccessMonitor(initial: initial, fixed: named, now: clock.monotonic())
            log.info("pasteboard access", ["behaviour": OwnerText(initial.report)])
            access.onChange = { value in log.info("pasteboard access", ["behaviour": OwnerText(value.report)]) }
            let bundle = target.bundle
            let groupBundles = targetBundles
            let dependencies = TransferCoordinator.Dependencies(
                inputPossible: { [weak sink] in
                    let status = source.status
                    return status.session == .ok && status.target == .visible && sink?.status.state == .on
                },
                localIdle: { localIdle.seconds() },
                targetBundles: { groupBundles().union(bundle.isEmpty ? [] : [bundle]) },
                home: NSHomeDirectory(), privateDirectories: [directory.path, plan.logDirectory])
            let coordinator = TransferCoordinator(config: config, store: transferStore,
                                                  pasteboard: SystemPasteboard(name: config.testPasteboard), access: access,
                                                  dependencies: dependencies, net: queue, clock: clock, log: log, audit: audit)
            coordinator.touchSession = { id, now in authState.sessions.userActivity(id: id, now: now) }
            if config.testHooks {
                // A person using the development Mac must not make the tests flaky.
                coordinator.idleOverride.set(3600)
            }
            if named { coordinator.opener.exemptDirectories = [directory.testClipDirectory] }
            coordinator.start()
            hub.transfer = coordinator
            router.transfer = coordinator
            stack?.router.transfer = coordinator
            recorder?.transfer = coordinator
            transfer = coordinator
        }
        if let offsetClock {
            let hooks = TestHooks(clock: offsetClock, sink: recorder)
            hooks.transfer = transfer
            hooks.testClipDirectory = config.testPasteboard != nil ? directory.testClipDirectory : nil
            hooks.poster = recordingPoster
            hooks.afterClockChange = { [weak server] in server?.tick() }
            hooks.stats = { [weak server, weak hub] in
                .obj(("connections", .int(server?.connectionCount ?? 0)), ("clients", .int(hub?.clientCount ?? 0)),
                     ("sessions", .int(authState.sessions.count)), ("source", source.debugStats ?? .null),
                     ("input", stack?.router.debugStats ?? .null))
            }
            hooks.sourceCommand = { source.testCommand($0) }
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
        if config.notifyBadges {
            watcher.onAttentionRequest = { [weak hub] createdAt in
                let age = clock.wall() - createdAt
                guard (0...5).contains(age) else { return }
                hub?.notifyAttention(observedAt: clock.monotonic() - age)
            }
        }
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
                stack?.router.stop()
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
            withExtendedLifetime((signalSources, watcher, router, hub, server, stack, transfer)) {
                if CFRunLoopRunInMode(.defaultMode, 3600, false) == .finished {
                    Thread.sleep(forTimeInterval: 0.2)
                }
            }
        }
    }
}
