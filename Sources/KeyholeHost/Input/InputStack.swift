import Foundation
import AppKit
import CoreGraphics
import KeyholeCore

/// Builds the input stage: SkyLight, the event factory, the poster, the backends, the side-effect
/// monitor and the router. `serve` builds one for the configured target; `selftest` builds one per
/// transport it tries; `--test-dry-input` builds one around a `RecordingPoster`.
public final class InputStack {
    public struct Parameters {
        public var config: Config
        public var environment: InputEnvironment
        public var panelGuard: PanelGuard?
        public var poster: EventPoster
        /// `perm.input` right now.
        public var permissions: () -> Bool
        public var clock: any KeyholeClock
        public var log: Log
        public var directory: StateDirectory?
        public var targetKind: TargetKind
        public var bundleId: String?
        public var skylight: SkyLight
        /// Watch the real cursor and the front application after every action.
        public var monitorSideEffects: Bool

        public init(config: Config, environment: InputEnvironment, panelGuard: PanelGuard?, poster: EventPoster,
                    permissions: @escaping () -> Bool, clock: any KeyholeClock, log: Log = .disabled,
                    directory: StateDirectory? = nil, targetKind: TargetKind = .appkit, bundleId: String? = nil,
                    skylight: SkyLight = .shared, monitorSideEffects: Bool = true) {
            self.config = config
            self.environment = environment
            self.panelGuard = panelGuard
            self.poster = poster
            self.permissions = permissions
            self.clock = clock
            self.log = log
            self.directory = directory
            self.targetKind = targetKind
            self.bundleId = bundleId
            self.skylight = skylight
            self.monitorSideEffects = monitorSideEffects
        }
    }

    public let router: InputRouter
    public let poster: EventPoster
    public let background: BackgroundBackend
    public let takeover: TakeoverBackend?
    public let abortWatch: TakeoverAbortWatch?
    public let layout: LayoutMap
    public let probe: LiveSystemProbe
    public let hostProfile: HostProfile
    public let targetProfile: TargetProfile

    public init(_ p: Parameters) {
        let config = p.config
        let skylight = p.skylight
        let factory = EventFactory(skylight: skylight)
        let host = p.directory.map { HostProfile.load(directory: $0) } ?? HostProfile()
        let target = p.directory.map { TargetProfile.load(directory: $0, bundleId: p.bundleId, kind: p.targetKind) }
            ?? TargetProfile.defaults(for: p.targetKind)
        let caps = skylight.capabilities
        let probe = LiveSystemProbe(skylight: skylight)
        let focus = FocusSession(poster: p.poster, clock: p.clock, enabled: caps.has(.bgFocusRecord), ownerIsFront: { windowId in
            // Read live before every record: the person at the Mac can bring the target forward at
            // any moment. Without the SkyLight read, the window list and the probe decide.
            if let front = skylight.ownerIsFront(windowId: windowId) { return front }
            guard let owner = WindowTracker.readWindowList().first(where: { $0.id == windowId })?.pid else { return false }
            return probe.frontPid() == owner
        })
        var options = BackgroundBackend.Options(target: target, host: host)
        if !caps.has(.bgAuthEnvelope) { options.authEnvelope = false }
        let background = BackgroundBackend(poster: p.poster, factory: factory, focus: focus, options: options, clock: p.clock)
        weak let environment = p.environment
        probe.candidates = { environment?.targetGroup?.pids ?? [] }
        let layout = LayoutMap()
        let panelGuard = p.panelGuard

        let activation = Activation.live(skylight: skylight, poster: p.poster, probe: probe, clock: p.clock,
                                         accessibility: panelGuard.map { g in { pid, windowId in g.raise(pid: pid, windowId: windowId) } })
        var takeover: TakeoverBackend?
        var abortWatch: TakeoverAbortWatch?
        if config.allowTakeover {
            let watch = TakeoverAbortWatch(group: { Set(environment?.targetGroup?.pids ?? []) })
            takeover = TakeoverBackend(
                background: background, poster: p.poster, factory: factory, activation: activation, probe: probe,
                abortFlag: watch.flag, snapshot: { environment?.snapshotNow() ?? WindowSnapshot.empty },
                group: { Set(environment?.targetGroup?.pids ?? []) },
                options: TakeoverBackend.Options(idleSeconds: config.takeoverIdleSec, hidKeys: config.unsafeTakeoverHIDKeys),
                clock: p.clock, log: p.log, panelGuard: panelGuard)
            abortWatch = watch
        }
        let monitor = p.monitorSideEffects ? SideEffectMonitor(probe: probe, clock: p.clock) : nil
        let router = InputRouter(options: InputRouter.Options(config: config), environment: p.environment, panelGuard: panelGuard,
                                 background: background, takeover: takeover, layout: layout, monitor: monitor,
                                 permissions: p.permissions, clock: p.clock, log: p.log)
        router.apply(profile: target)
        // Qt targets take the Unicode key path like everything else. Measured with WeChat 4.x for
        // macOS (static Qt): Unicode key events routed to the pid arrive in its text fields, Chinese
        // included, while the application exposes no focused element through Accessibility, so the
        // Accessibility text path the design planned for Qt refused every chunk. That path stays
        // (`TextInjector.Path.accessibility`) is kept in the code but nothing selects it.

        let poster = p.poster
        let directory = p.directory
        let log = p.log
        var reactions = InputRouter.Reactions()
        reactions.warpCursor = { poster.warpCursor(to: $0) }
        func restoreFront(_ pid: pid_t) -> Activation.Outcome {
            // Never the private front-process call for a mere revert.
            activation.activate(pid: pid, windowId: nil, maxRung: .accessibility)
        }
        reactions.revertFront = { _ = restoreFront($0) }
        reactions.restoreObservedFront = { pid, observed in
            guard probe.frontPid() == observed else { return .failed }
            return restoreFront(pid)
        }
        reactions.primerLeaked = { [weak background] in
            background?.options.primer = false
            guard let directory else { return }
            var profile = HostProfile.load(directory: directory)
            profile.primerMoveLeaksCursor = true
            do throws(StateDirectory.IOError) {
                try profile.save(directory: directory)
            } catch {
                log.warn("cannot store the host profile")
            }
        }
        router.reactions = reactions
        panelGuard?.onAvailabilityChange = { [weak router] in router?.onStatusChange?() }

        self.router = router
        self.poster = p.poster
        self.background = background
        self.takeover = takeover
        self.abortWatch = abortWatch
        self.layout = layout
        self.probe = probe
        self.hostProfile = host
        self.targetProfile = target
    }

    /// The parts that need the main thread (keyboard layout tables, workspace notifications), then
    /// the router's timer.
    public func start() {
        let work = { [layout, abortWatch] in
            layout.reload()
            abortWatch?.start()
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
        router.start()
    }

    public func stop() {
        router.flush(.shutdown)
        router.waitUntilIdle()
        router.stop()
        let watch = abortWatch
        if Thread.isMainThread { watch?.stop() } else { DispatchQueue.main.async { watch?.stop() } }
    }
}
