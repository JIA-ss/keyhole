import Foundation
import CoreGraphics
import CoreMedia
import CoreVideo
import ScreenCaptureKit
import KeyholeCore

/// Stage decisions shared by the capture queue (one window list per frame) and the tracker timer.
final class StageController {
    private let lock = NSLock()
    private var planner = StagePlanner()

    var stage: CGRect? {
        lock.lock()
        defer { lock.unlock() }
        return planner.stage
    }

    /// Applies the planner's rules to the windows of a snapshot. Returns `true` when the stage changed.
    func observe(windows: [WindowRect], display: CGRect?, now: TimeInterval) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let before = planner.stage
        let desired = display.flatMap { StagePlanner.desiredStage(windows: windows, display: $0) }
        return planner.update(desired: desired, now: now) != before
    }

    func reset() {
        lock.lock()
        planner.reset()
        lock.unlock()
    }
}

/// The real frame source (design sections 6 to 8): the target's windows, captured with
/// ScreenCaptureKit, gated, encoded and handed to the Hub.
///
/// Queues: `tracker` owns the target group, the stage plan and the engine's lifecycle; `capture`
/// runs the frame gate for every sample; `pipeline` encodes. The public `FrameSource` methods are
/// called on the `net` queue and only hop.
public final class CaptureSource: FrameSource {
    public struct Stats: Sendable, Equatable {
        public var samples = 0
        public var idle = 0
        public var complete = 0
        public var dirtyDropped = 0
        /// Frames whose dirty rectangles touched a target window but whose pixels did not change.
        public var unchangedDropped = 0
        public var forwarded = 0
        public var maskedFrames = 0
        public var stageChanges = 0
        public var probes = 0
        /// Pictures taken outside the stream because what has to be masked changed on a still screen.
        public var maskRefreshes = 0
        /// Mask refreshes that gave no usable picture (the screenshot failed, or the stream changed
        /// meanwhile); what had to be hidden was then blacked out on the picture the clients have.
        public var maskRefreshMisses = 0
    }

    private let config: Config
    private let clock: any KeyholeClock
    private let log: Log
    private let audit: AuditLog?

    private let tracker = DispatchQueue(label: "dev.keyhole.tracker")
    private let captureQueue = DispatchQueue(label: "dev.keyhole.capture")

    public let windowTracker: WindowTracker
    public let resolver: TargetResolver
    public let pipeline: VideoPipeline
    private let shim: SCKShim
    private let engine: CaptureEngine
    private let probe: StallProbe
    private let sessionMonitor = SessionMonitor()
    let previewGuard: PanelGuard?
    let previewQueue = DispatchQueue(label: "dev.keyhole.window-preview")
    var previewShim: SCKShim { shim }
    var previewJPEGQuality: Double { config.jpegQuality }
    var previewLockGeneration: UInt64 { sessionMonitor.lockGeneration }
    func previewSessionIsCurrent(_ generation: UInt64) -> Bool {
        sessionMonitor.poll() == .ok && sessionMonitor.lockGeneration == generation
    }
    private lazy var badgeMonitor = DockBadgeMonitor(owner: tracker)
    private let stageController = StageController()

    // Shared.
    private let statusBox: Locked<SourceStatus>
    private let statsBox = Locked(Stats())
    private let forceNext = Locked(true)
    private let lastSampleAt = Locked<TimeInterval?>(nil)
    private let gatePaused = Locked(false)
    private let audioFailed = Locked(false)
    private let groupBox = Locked<TargetGroup?>(nil)
    private let h264Suspended = Locked(false)
    /// Tracker queue: when H.264 was suspended.
    private var h264SuspendedAt: TimeInterval = 0
    /// How long H.264 stays off after its encoder failed repeatedly, before it is offered again.
    static let h264SuspendInterval: TimeInterval = 60

    // Tracker queue.
    private weak var delegate: FrameSourceDelegate?
    private var started = false
    private var demand = FrameDemand(fps: 30)
    enum WindowPollingRate: Int {
        case standby = 1, active = 5

        init(demand: FrameDemand, viewOnly: Bool) {
            // The Hub supplies a viewport for any active client, including a paused one.
            // Pausing video leaves input rights intact on an input-capable server, where
            // wheel, move and key routing may use the latest published window list.
            self = demand.isIdle && (demand.viewport == nil || viewOnly) ? .standby : .active
        }

        var interval: TimeInterval { 1.0 / Double(rawValue) }
    }

    private var windowPollingRate: WindowPollingRate {
        WindowPollingRate(demand: demand, viewOnly: config.viewOnly)
    }
    private var group: TargetGroup?
    private var session = HostSessionState.ok
    private var targetState = TargetState.notRunning
    private var engineWanted = false
    private var lastPlan: CaptureEngine.Plan?
    private var engineState = CaptureEngine.State.stopped
    private var runningSince: TimeInterval?
    private var tickCount = 0
    private var stall = StallPolicy()
    private var stallFailed = false
    private var stallFailedAt: TimeInterval = 0
    /// Somebody at the Mac ended the capture with the system's control. Nothing is captured again
    /// until every viewer has left (or paused) and one comes back.
    private var userStopped = false
    /// A stream that was given up on as stalled is tried again after this long, like a failed start.
    static let stallRetryInterval: TimeInterval = RestartBudget.failedRetryInterval
    private var lastAuditedCapture: CaptureState?
    private var lastRefusal: TargetResolver.Refusal?

    // Capture queue.
    private var lastKey: GeomKey?
    private var masks = MaskPlanner()
    /// The last picture that went to the pipeline, as it was captured (the pipeline paints masks on
    /// a copy), with what was blacked out on it: for the unchanged-content check, and to notice on
    /// a still screen that the masks it was sent with are no longer the right ones.
    private struct Forwarded {
        var buffer: CVPixelBuffer
        var generation: Int
        var geometry: StageGeometry
        var maskPx: [CGRect]
        var at: TimeInterval
    }
    private var lastForwarded: Forwarded?
    private var refreshInFlight = false
    private var lastRefreshAt = -TimeInterval.infinity
    /// A mask refresh waits this long after the last forwarded frame: a frame of the stream that
    /// shows the change is usually on its way.
    static let maskRefreshQuiet: TimeInterval = 0.15
    /// The age the mask rule assumes for a stream frame without a presentation time stamp.
    static let unknownContentAge: TimeInterval = 2
    /// At most one mask refresh in this time.
    static let maskRefreshInterval: TimeInterval = 0.5

    /// Called on the `tracker` queue with the pids of the new target group, before the windows are
    /// classified again (the panel guard keeps its own copy of the group).
    public var onGroupChange: (([pid_t]) -> Void)?
    /// Called on the tracker queue for a new unread indicator observed while a client was online.
    var onBadgeIncrease: ((TimeInterval) -> Void)?

    func sessionAllowsAttention() -> Bool {
        let current = sessionMonitor.poll()
        return current == .ok || current == .displayAsleep
    }

    public init(config: Config, clock: any KeyholeClock, log: Log, audit: AuditLog? = nil,
                classifier: WindowClassifying = UnguardedClassifier()) {
        self.config = config
        self.clock = clock
        self.log = log
        self.audit = audit
        self.previewGuard = classifier as? PanelGuard
        windowTracker = WindowTracker(clock: clock, classifier: classifier)
        resolver = TargetResolver(target: config.target, includeHelpers: !config.noHelpers, kindOverride: config.targetKind,
                                  fullAccessAcknowledged: config.iUnderstandFullAccess)
        pipeline = VideoPipeline(clock: clock,
                                 options: VideoPipeline.Options(maxKbps: config.maxKbps, jpegQuality: config.jpegQuality,
                                                                jpegFps: config.jpegFps, encoderMode: config.encoder,
                                                                annexB: config.annexB),
                                 log: log)
        shim = SCKShim()
        engine = CaptureEngine(shim: shim, control: tracker, captureQueue: captureQueue, log: log)
        probe = StallProbe(shim: shim)
        statusBox = Locked(SourceStatus(target: .notRunning, session: .ok, capturePermitted: SCKShim.permitted, capture: .paused))
    }

    // MARK: FrameSource

    /// H.264 is left out while its encoder keeps failing; the Hub then serves those clients JPEG.
    public var codecs: [VideoCodec] { h264Suspended.value ? [.jpeg] : [.h264, .jpeg] }
    public var status: SourceStatus { statusBox.value }
    public var audioGeneration: Int? { config.allowAudio && !audioFailed.value ? engine.generation : nil }
    public func canDeliverAudio(generation: Int) -> Bool {
        audioGeneration == generation && !gatePaused.value && sessionMonitor.poll() == .ok
    }

    public func start(delegate: FrameSourceDelegate) {
        tracker.async { self.startOnTracker(delegate) }
    }

    private func startOnTracker(_ delegate: FrameSourceDelegate) {
        guard !started else { return }
        started = true
        self.delegate = delegate
        pipeline.onFrame = { [weak self, weak delegate] frame in
            guard let self, let delegate else { return }
            delegate.frameSource(self, didProduce: frame)
        }
        pipeline.onNeedFrame = { [weak self] in self?.forceNext.set(true) }
        pipeline.onEncoderGaveUp = { [weak self] in
            guard let self else { return }
            self.tracker.async {
                guard self.started, !self.h264Suspended.value else { return }
                self.h264Suspended.set(true)
                self.h264SuspendedAt = self.clock.monotonic()
                self.log.error("the H.264 encoder keeps failing; clients get JPEG for a while")
                self.delegate?.frameSourceStatusDidChange(self)
            }
        }
        engine.onSample = { [weak self] sample, generation in self?.gate(sample, generation: generation) }
        if config.allowAudio {
            engine.onAudioUnavailable = { [weak self, weak delegate] in
                guard let self else { return }
                self.audioFailed.set(true)
                delegate?.frameSourceStatusDidChange(self)
            }
            engine.onAudioSample = { [weak self, weak delegate] sample, generation in
                guard let self, let delegate, !self.gatePaused.value, self.status.target == .visible else { return }
                let now = self.clock.monotonic()
                let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                let age = CMTimeGetSeconds(CMTimeSubtract(CMClockGetTime(CMClockGetHostTimeClock()), pts))
                guard age.isFinite, age >= -0.01, age <= 0.25, let pcm = AppAudioSample.pcm(sample) else { return }
                delegate.frameSource(self, audio: pcm, capturedAt: now - max(0, age), generation: generation)
            }
        }
        engine.onWillRestart = { [weak self] in
            guard let self else { return }
            // The old stream is gone: whatever it still delivers belongs to an older generation.
            self.pipeline.reset(before: self.engine.generation)
            self.forceNext.set(true)
            self.releaseGateFrame()
        }
        engine.onStateChange = { [weak self] state, failure in self?.engineStateChanged(state, failure: failure) }
        sessionMonitor.start()
        resolver.onChange = { [weak self] in
            guard let self else { return }
            self.tracker.async { self.refreshTarget(self.windowTracker.snapshotNow()) }
        }
        let resolver = self.resolver
        DispatchQueue.main.async { resolver.startWatching() }
        refreshSessionAndTarget()
        windowTracker.startTimer(queue: tracker, interval: windowPollingRate.interval) { [weak self] snapshot in
            self?.tick(snapshot)
        }
    }

    public func update(demand: FrameDemand) {
        tracker.async {
            let wasIdle = self.demand.isIdle
            let previousRate = self.windowPollingRate
            self.demand = demand
            guard self.started else { return }
            let rate = self.windowPollingRate
            if rate != previousRate { self.windowTracker.setTimerInterval(rate.interval) }
            // A stream given up on is tried again for the next viewer.
            if demand.isIdle {
                self.stallFailed = false
                self.userStopped = false
            }
            if rate != previousRate || (wasIdle && !demand.isIdle) {
                // Start each cadence with current session, target and window facts. A returning
                // viewer must not start capture using a snapshot taken during standby.
                self.refreshSessionAndTarget()
            } else {
                self.reconcile()
            }
        }
    }

    public func requestKeyframe(codec: VideoCodec) {
        pipeline.requestKeyframe(codec: codec)
    }

    public func flowFeedback(ewmaMs: Double?, unacked: Int) {
        pipeline.flowFeedback(ewmaMs: ewmaMs, unacked: unacked)
    }

    public func stop() {
        tracker.async {
            self.started = false
            if self.config.notifyBadges { self.badgeMonitor.reset() }
            self.windowTracker.stopTimer()
            self.sessionMonitor.stop()
            self.engine.stop()
            self.engineWanted = false
            self.pipeline.setDemand(VideoPipeline.Demand())
            self.pipeline.reset(teardownEncoder: true, before: self.engine.generation)
            self.releaseGateFrame()
            DispatchQueue.main.async { self.resolver.stopWatching() }
        }
    }

    // MARK: For the input stage and diagnostics

    /// The target group as last resolved; `nil` while the target is not running.
    public var targetGroup: TargetGroup? { groupBox.value }

    /// The geometry a client's `g` refers to (design 6.5).
    public func geometry(for id: UInt32) -> StageGeometry? {
        pipeline.geometry(for: id)
    }

    /// Lets the next captured frame through the dirty gate and re-sends the stored picture: used
    /// after a pointer event was dropped as `stale_geom`.
    public func forceRefresh() {
        forceNext.set(true)
        pipeline.requestKeyframe(codec: .jpeg)
    }

    public var stats: Stats { statsBox.value }

    public func testCommand(_ name: String) -> Bool {
        guard name == "mask-refresh" else { return false }
        captureQueue.async { self.checkMasks(always: true) }
        return true
    }

    public var debugStats: JSONValue? {
        let s = statsBox.value
        let p = pipeline.stats
        let st = statusBox.value
        return .obj(
            ("samples", .int(s.samples)), ("idle", .int(s.idle)), ("complete", .int(s.complete)),
            ("dirtyDropped", .int(s.dirtyDropped)), ("unchangedDropped", .int(s.unchangedDropped)), ("forwarded", .int(s.forwarded)), ("maskedFrames", .int(s.maskedFrames)),
            ("stageChanges", .int(s.stageChanges)), ("probes", .int(s.probes)), ("maskRefreshes", .int(s.maskRefreshes)),
            ("maskRefreshMisses", .int(s.maskRefreshMisses)),
            ("framesIn", .int(p.framesIn)), ("h264Out", .int(p.h264Out)), ("h264Keys", .int(p.h264Keys)),
            ("h264Refreshes", .int(p.h264Refreshes)), ("h264Bytes", .int(p.h264Bytes)),
            ("h264Submitted", .int(p.h264Submitted)), ("h264Dropped", .int(p.h264Dropped)),
            ("jpegOut", .int(p.jpegOut)), ("jpegBytes", .int(p.jpegBytes)), ("encodeErrors", .int(p.encodeErrors)),
            ("lastJpegEncodeMs", .double(p.lastJpegEncodeMs)), ("kbps", .int(p.kbps)), ("deliveredFps", .int(p.deliveredFps)),
            ("geomId", .int(p.geomId)), ("retainedSurfaces", .int(p.retainedSurfaces)), ("replaced", .int(pipeline.slot.replaced)),
            ("capture", .string(st.capture.rawValue)), ("target", .string(st.target.rawValue)),
            ("stage", stageController.stage.map { .array([.double(Double($0.minX)), .double(Double($0.minY)),
                                                          .double(Double($0.width)), .double(Double($0.height))]) } ?? .null),
            ("windows", .int(windowTracker.latest.target.count)),
            ("framesStale", .int(p.framesStale)), ("masked", .int(p.masked)), ("maskFailures", .int(p.maskFailures)))
    }

    // MARK: Tracker queue

    private func refreshSessionAndTarget() {
        tickCount = 0
        session = sessionMonitor.poll()
        refreshTarget(windowTracker.snapshotNow())
    }

    private func tick(_ snapshot: WindowSnapshot) {
        guard started else { return }
        tickCount += 1
        var snapshot = snapshot
        // Keep the one-second session/target check at either window polling rate.
        if tickCount >= windowPollingRate.rawValue {
            tickCount = 0
            session = sessionMonitor.poll()
            snapshot = resolveGroup(snapshot)
        }
        observe(snapshot)
        checkStall()
        if h264Suspended.value, clock.monotonic() - h264SuspendedAt >= CaptureSource.h264SuspendInterval {
            h264Suspended.set(false)
            log.info("offering H.264 again")
            delegate?.frameSourceStatusDidChange(self)
        }
        if engineState == .running, !demand.isIdle {
            captureQueue.async { self.checkMasks() }
        }
    }

    /// Re-resolves the target group; when it changed, the snapshot is taken again so that it
    /// classifies the right windows.
    private func resolveGroup(_ snapshot: WindowSnapshot) -> WindowSnapshot {
        let resolved = resolver.resolve(windowOwners: snapshot.ownerPids)
        // A process that matches --target but needs --i-understand-full-access is not attached:
        // no capture, no input, `target: not_running` for the clients; said once per process.
        let refusal = resolver.refusal
        if refusal != lastRefusal {
            lastRefusal = refusal
            if let refusal {
                log.error("the target application is running but gives a remote user the run of this Mac; it is not captured and gets no input: start keyhole again with --i-understand-full-access to accept that",
                          ["kind": refusal.kind])
                audit?.record(.fullAccessTarget(bundle: refusal.bundleId ?? "", acknowledged: false))
            }
        }
        guard resolved != group else { return snapshot }
        let pidsChanged = resolved?.pids != group?.pids
        group = resolved
        groupBox.set(resolved)
        guard pidsChanged else { return snapshot }
        onGroupChange?(resolved?.pids ?? [])
        windowTracker.setGroup(resolved?.pids ?? [])
        log.info("target group changed", ["processes": resolved?.pids.count ?? 0, "running": resolved != nil])
        if resolved == nil {
            stageController.reset()
        }
        return windowTracker.snapshotNow()
    }

    private func refreshTarget(_ snapshot: WindowSnapshot) {
        guard started else { return }
        observe(resolveGroup(snapshot))
    }

    private func observe(_ snapshot: WindowSnapshot) {
        let state: TargetState
        if let group {
            state = !snapshot.target.isEmpty ? .visible : (group.hidden ? .hidden : .noWindow)
        } else {
            state = .notRunning
        }
        targetState = state
        if stageController.observe(windows: snapshot.target, display: snapshot.targetDisplay, now: clock.monotonic()) {
            statsBox.withLock { $0.stageChanges += 1 }
        }
        reconcile(snapshot: snapshot)
    }

    private func nativeScaleCeiling(for display: CGRect?) -> Int {
        // The pixels the display really has: a 1x display is never upscaled to k = 2.
        let scale = engine.displayFrame != nil ? engine.pointPixelScale : CaptureSource.displayScale(bounds: display)
        return scale >= 1.5 ? 2 : 1
    }

    /// Native pixels per point of the display with these bounds.
    static func displayScale(bounds: CGRect?) -> Double {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return 1 }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return 1 }
        let id = ids.prefix(Int(count)).first { bounds == nil || CGDisplayBounds($0) == bounds } ?? CGMainDisplayID()
        guard let mode = CGDisplayCopyDisplayMode(id), mode.width > 0 else { return 1 }
        return Double(mode.pixelWidth) / Double(mode.width)
    }

    /// Starts, updates or stops the engine so that it matches what is wanted now.
    private func reconcile(snapshot: WindowSnapshot? = nil) {
        guard started else { return }
        let snapshot = snapshot ?? windowTracker.latest
        let permitted = SCKShim.permitted
        // Locked or off the console: the stream stops. A sleeping display only refuses input.
        let sessionAllows = session == .ok || session == .displayAsleep
        if config.notifyBadges {
            let selected: DockBadgeMonitor.Target?
            if demand.viewport != nil, permitted, sessionAllows, let group, let bundle = group.bundleId {
                selected = .init(pid: group.mainPid, bundleID: bundle, lockGeneration: sessionMonitor.lockGeneration)
            } else {
                selected = nil
            }
            let sampledAt = clock.monotonic()
            badgeMonitor.poll(selected, now: sampledAt, stillEligible: { [weak self] in
                guard let self, self.started, self.demand.viewport != nil, SCKShim.permitted,
                      selected?.lockGeneration == self.sessionMonitor.lockGeneration else { return false }
                return self.sessionAllowsAttention()
            }, onIncrease: { [weak self] in self?.onBadgeIncrease?(sampledAt) })
        }
        let stage = stageController.stage
        let wanted = !demand.isIdle && permitted && sessionAllows && group != nil && stage != nil && !stallFailed && !userStopped

        if wanted, let stage, let group {
            var ceilings = config.outputCeilings
            ceilings.maxScale = min(ceilings.maxScale, nativeScaleCeiling(for: snapshot.targetDisplay))
            let viewport = demand.viewport.map { Viewport(vw: $0.vw, vh: $0.vh, dpr: $0.dpr) }
            let output = StagePlanner.outputSize(stage: stage.size, scaleMode: demand.scale, viewport: viewport, ceilings: ceilings)
            var plan = CaptureEngine.Plan(stage: stage, width: output.width, height: output.height, fps: max(1, demand.fps))
            plan.audio = audioGeneration != nil && demand.audioRequested && session == .ok && targetState == .visible
            let rects = snapshot.target.map(\.rect)
            if plan != lastPlan {
                log.debug("capture plan", ["x": Double(stage.minX), "y": Double(stage.minY), "w": Double(stage.width),
                                           "h": Double(stage.height), "out_w": plan.width, "out_h": plan.height, "fps": plan.fps,
                                           "windows": rects.count])
            }
            if !engineWanted {
                engineWanted = true
                forceNext.set(true)
                lastPlan = plan
                engine.start(pids: group.pids, rects: rects, plan: plan)
            } else {
                if let display = engine.displayFrame, let targetDisplay = snapshot.targetDisplay, display != targetDisplay,
                   !snapshot.target.isEmpty, engineState == .running {
                    // The windows moved to another display: the filter is bound to one.
                    lastPlan = plan
                    engine.update(plan: plan)
                    engine.restart()
                } else {
                    if plan != lastPlan {
                        lastPlan = plan
                        engine.update(plan: plan)
                    }
                    engine.update(pids: group.pids, rects: rects)
                }
            }
        } else if engineWanted {
            engineWanted = false
            lastPlan = nil
            engine.stop()
            // Nobody watches, or nothing may be shown: nothing of the old picture is kept.
            pipeline.reset(teardownEncoder: demand.isIdle, before: engine.generation)
            releaseGateFrame()
        }

        pipeline.setDemand(VideoPipeline.Demand(h264: demand.h264Clients > 0, jpegCaps: demand.jpegSizeCaps,
                                                fps: max(1, demand.fps), kbps: demand.kbps))
        publish(permitted: permitted, wanted: wanted)
    }

    private func engineStateChanged(_ state: CaptureEngine.State, failure: CaptureFailure?) {
        engineState = state
        if state == .running {
            runningSince = clock.monotonic()
            gatePaused.set(false)
            forceNext.set(true)
        } else {
            runningSince = nil
        }
        if let failure {
            log.warn("capture unavailable", ["why": failure.logCode])
            if failure == .userStopped, !userStopped {
                userStopped = true
                log.error("the capture was stopped from the screen recording menu of this Mac; it stays stopped until every viewer has disconnected")
            }
        }
        reconcile()
    }

    private func publish(permitted: Bool, wanted: Bool) {
        let capture: CaptureState
        if !permitted || stallFailed || userStopped {
            capture = .failed
        } else if !wanted {
            capture = .paused
        } else {
            switch engineState {
            case .running: capture = gatePaused.value ? .paused : .running
            case .starting, .stopped: capture = .starting
            case .failed: capture = .failed
            }
        }
        let new = SourceStatus(target: targetState, session: session, capturePermitted: permitted, capture: capture)
        let changed = statusBox.withLock { current -> Bool in
            guard current != new else { return false }
            current = new
            return true
        }
        guard changed else { return }
        if capture != lastAuditedCapture {
            lastAuditedCapture = capture
            audit?.record(.captureState(capture))
            log.info("capture state", ["capture": capture, "target": targetState, "session": session])
        }
        delegate?.frameSourceStatusDidChange(self)
    }

    /// Design 6.4: no sample of any status for 10 s while someone watches a running stream.
    private func checkStall() {
        let now = clock.monotonic()
        if stallFailed {
            // Not terminal: one more try every 30 s, as for a start that failed (design 6.2).
            guard now - stallFailedAt >= CaptureSource.stallRetryInterval else { return }
            stallFailed = false
            log.info("trying the capture again after giving up on a stalled stream")
            reconcile()
            return
        }
        // With the display asleep nothing is composited; a stream that delivers nothing then is not
        // a stalled stream, and restarting it would only spend the restart budget.
        guard session != .displayAsleep else { return }
        if stall.neverDelivered(now: now, watching: !demand.isIdle, running: engineState == .running,
                                lastSampleAt: lastSampleAt.value, runningSince: runningSince) {
            if stall.allowRestart(now: now) {
                log.warn("capture delivers nothing; restarting the stream")
                engine.restart()
            } else {
                let others = SystemState.otherInstances().count
                log.error("capture delivers nothing after repeated restarts; giving up", ["same_executable_processes": others])
                if others > 0 {
                    // SystemState.otherInstanceNote, as a constant: the log takes no free text.
                    log.error("another process of this executable is running: macOS can deliver this capture to it; stop it or run from a copy")
                }
                stallFailed = true
                stallFailedAt = now
                reconcile()
            }
            return
        }
        guard stall.shouldProbe(now: now, watching: !demand.isIdle, running: engineState == .running,
                                lastSampleAt: lastSampleAt.value, runningSince: runningSince),
              let inputs = engine.probeInputs else { return }
        statsBox.withLock { $0.probes += 1 }
        pipeline.storedLumaHash { [weak self] reference in
            guard let self else { return }
            self.tracker.async {
                self.probe.run(filter: inputs.filter, configuration: inputs.configuration, reference: reference, queue: self.tracker) { verdict in
                    self.stall.finished()
                    // The answer is ignored when the stream was replaced meanwhile.
                    guard verdict == .stale, self.engine.generation == inputs.generation else { return }
                    if self.stall.allowRestart(now: self.clock.monotonic()) {
                        self.log.warn("capture stalled; restarting the stream")
                        self.engine.restart()
                    } else {
                        self.log.error("capture stalled repeatedly; giving up")
                        self.stallFailed = true
                        self.stallFailedAt = self.clock.monotonic()
                        self.reconcile()
                    }
                }
            }
        }
    }

    // MARK: Frame gate (capture queue; design 6.4)

    private static func rect(_ value: Any?) -> CGRect? {
        if let dictionary = value as? NSDictionary { return CGRect(dictionaryRepresentation: dictionary as CFDictionary) }
        if let boxed = value as? NSValue { return boxed.rectValue }
        return nil
    }

    /// Drops the picture the gate keeps for comparison (capture stopped or restarting).
    private func releaseGateFrame() {
        captureQueue.async {
            self.lastForwarded = nil
            self.masks.reset()
        }
    }

    private func setGatePaused(_ paused: Bool) {
        let changed = gatePaused.withLock { current -> Bool in
            guard current != paused else { return false }
            current = paused
            return true
        }
        if changed { tracker.async { self.reconcile() } }
    }

    private func gate(_ sample: CMSampleBuffer, generation: Int) {
        // 1. Every sample counts as a sign of life.
        let now = clock.monotonic()
        lastSampleAt.set(now)
        let attachments = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first ?? [:]
        let status = (attachments[.status] as? Int).flatMap { SCFrameStatus(rawValue: $0) }

        // 2. Status.
        switch status {
        case .some(.idle):
            statsBox.withLock {
                $0.samples += 1
                $0.idle += 1
            }
            return
        case .some(.blank), .some(.suspended), .some(.stopped):
            statsBox.withLock { $0.samples += 1 }
            setGatePaused(true)
            return
        case .some(.complete), .some(.started):
            break
        default:
            statsBox.withLock { $0.samples += 1 }
            return
        }
        guard let buffer = CMSampleBufferGetImageBuffer(sample), let displayFrame = engine.displayFrame else {
            statsBox.withLock { $0.samples += 1 }
            return
        }
        setGatePaused(false)

        // Where the frame was taken (6.5): the frame says it itself, so a configuration update that
        // is still on its way cannot mislabel it.
        let width = CVPixelBufferGetWidth(buffer)
        let screenRect = CaptureSource.rect(attachments[.screenRect])
            ?? CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(CVPixelBufferGetHeight(buffer)))
        let scaleFactor = (attachments[.scaleFactor] as? Double) ?? 1
        let contentScale = (attachments[.contentScale] as? Double) ?? 1
        let placed = StageGeometry.fromFrame(displayOrigin: displayFrame.origin, screenRect: screenRect, scaleFactor: scaleFactor,
                                             contentScale: contentScale, outputWidth: width)

        // The capture time of the content on the server's monotonic clock. For the mask rule a
        // frame without a usable time stamp counts as old; for the latency display it counts as now.
        var contentAt = now - CaptureSource.unknownContentAge
        var contentTsMs = clock.monotonicMs()
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        if pts.isValid {
            let age = CMTimeGetSeconds(CMTimeSubtract(CMClockGetTime(CMClockGetHostTimeClock()), pts))
            if age.isFinite {
                contentAt = now - max(0, age)
                if age > 0, age < 2 { contentTsMs -= age * 1000 }
            }
        }
        let dirty = (attachments[.dirtyRects] as? [Any])?.compactMap { CaptureSource.rect($0) }
        process(buffer, placed: placed, dirty: dirty, forcedBySource: status == .started, contentAt: contentAt,
                contentTsMs: contentTsMs, generation: generation, now: now)
    }

    /// The windows of a list that have to be blacked out, global points.
    private static func maskedWindows(_ snapshot: WindowSnapshot) -> [CGRect] {
        snapshot.target.filter { WindowRules.needsMask(cls: $0.cls, rect: $0.rect, maskFilePanels: false) }.map(\.rect)
    }

    private static func maskPixels(_ rects: [CGRect], stage: CGRect, k: Double, width: Int, height: Int) -> [CGRect] {
        let full = CGRect(x: 0, y: 0, width: width, height: height)
        var out: [CGRect] = []
        for rect in rects {
            let px = DirtyRectFilter.windowRectPx(window: rect, stageOrigin: stage.origin, k: k).intersection(full)
            if !px.isNull, !px.isEmpty, !out.contains(px) { out.append(px) }
        }
        return out
    }

    /// Steps 3 to 7 of the gate for one picture, from the stream or from a mask refresh.
    private func process(_ buffer: CVPixelBuffer, placed: (stage: CGRect, k: Double), dirty: [CGRect]?, forcedBySource: Bool,
                         contentAt: TimeInterval?, contentTsMs: Double, generation: Int, now: TimeInterval) {
        // 3. A fresh window list for this frame.
        let snapshot = windowTracker.snapshotNow()
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let windows = snapshot.target.filter { $0.rect.intersects(placed.stage) }
        let geometry = StageGeometry(stage: placed.stage, k: placed.k, windows: windows)
        func pixels(_ rect: CGRect) -> CGRect {
            DirtyRectFilter.windowRectPx(window: rect, stageOrigin: placed.stage.origin, k: placed.k)
        }

        // 4. Mask: what the list asks for, and what an older list asked for while this picture may
        // predate the list that stopped asking (see MaskPlanner).
        masks.observe(needed: CaptureSource.maskedWindows(snapshot), listAt: snapshot.takenAt)
        let maskRects = CaptureSource.maskPixels(masks.rects(contentAt: contentAt), stage: placed.stage, k: placed.k,
                                                 width: width, height: height)
        if let contentAt { masks.passed(contentAt: contentAt) }
        let masked = !maskRects.isEmpty
        let previous = lastForwarded.flatMap { $0.generation == generation ? $0 : nil }
        let maskChanged = maskRects != (previous?.maskPx ?? [])

        // 5. Dirty gate: frames that only show another application redrawing under the crop are dropped.
        let key = geometry.key
        let geometryChanged = key != lastKey
        let forcedByRequest = forceNext.value
        let forced = forcedByRequest || geometryChanged || maskChanged || forcedBySource
        let encode = DirtyRectFilter.shouldEncode(dirtyRects: dirty, windowsPx: windows.map { pixels($0.rect) }, forced: forced)

        // Stage planning sees every frame's window list, encoded or not.
        if stageController.observe(windows: snapshot.target, display: snapshot.targetDisplay, now: now) {
            statsBox.withLock { $0.stageChanges += 1 }
            tracker.async { self.reconcile(snapshot: snapshot) }
        }
        guard encode else {
            statsBox.withLock {
                $0.samples += 1
                $0.complete += 1
                $0.dirtyDropped += 1
            }
            return
        }
        // Something changed where a target window is, but it may be what is behind the window (a
        // video in another application): then the picture is the one already sent. The same holds
        // for a masked picture; one that is black all over is the same picture whatever is under
        // the mask.
        if !forced, let previous {
            let full = CGRect(x: 0, y: 0, width: width, height: height)
            let blackAllOver = masked && WindowRules.unionCoverage(of: maskRects, in: full) >= WindowRules.fullMaskCoverage
            if blackAllOver || FrameCompare.identical(previous.buffer, buffer) {
                statsBox.withLock {
                    $0.samples += 1
                    $0.complete += 1
                    $0.unchangedDropped += 1
                }
                return
            }
        }
        lastForwarded = Forwarded(buffer: buffer, generation: generation, geometry: geometry, maskPx: maskRects, at: now)
        if forcedByRequest { forceNext.set(false) }
        lastKey = key

        // 7. Hand over.
        statsBox.withLock {
            $0.samples += 1
            $0.complete += 1
            $0.forwarded += 1
            if masked { $0.maskedFrames += 1 }
        }
        pipeline.submit(CapturedFrame(pixelBuffer: buffer, contentTsMs: contentTsMs, geometry: geometry, maskRects: maskRects,
                                      generation: generation))
    }

    // MARK: Mask refresh (capture queue)

    /// Five times per second while a stream runs: is the picture the clients have still masked the
    /// way the window list asks for now? On a moving screen the next frame answers that. On a still
    /// one nothing arrives (ScreenCaptureKit sends idle samples only), so a window that was masked
    /// as `unknown` would stay black after Accessibility classified it, and an overlay that closed
    /// would stay black until something redraws. Then one picture is taken outside the stream and
    /// goes through the same gate. An old picture is never sent again with fewer masks.
    /// - Parameter always: take the picture whether or not the masks ask for one (the test command
    ///   `mask-refresh`: on a development Mac the stream is rarely still enough for the refresh to be
    ///   needed, and the path must be run to know that its picture fits the stream's).
    private func checkMasks(always: Bool = false) {
        guard !refreshInFlight, let last = lastForwarded, last.generation == engine.generation else { return }
        let snapshot = windowTracker.snapshotNow()
        let now = clock.monotonic()
        masks.observe(needed: CaptureSource.maskedWindows(snapshot), listAt: snapshot.takenAt)
        if !always {
            // While a hold runs, a picture taken now would be masked like the last one.
            guard !masks.holding(at: now) else { return }
            let wanted = CaptureSource.maskPixels(masks.needed, stage: last.geometry.stage, k: last.geometry.k,
                                                  width: CVPixelBufferGetWidth(last.buffer), height: CVPixelBufferGetHeight(last.buffer))
            guard wanted != last.maskPx, now - last.at >= CaptureSource.maskRefreshQuiet,
                  now - lastRefreshAt >= CaptureSource.maskRefreshInterval else { return }
        }
        refreshInFlight = true
        lastRefreshAt = now
        tracker.async {
            guard self.started, let inputs = self.engine.probeInputs else {
                self.captureQueue.async { self.refreshInFlight = false }
                return
            }
            let requestedAt = self.clock.monotonic()
            self.shim.screenshotSample(filter: inputs.filter, configuration: inputs.configuration, queue: self.captureQueue) { result in
                self.refreshInFlight = false
                switch result {
                case .success(let sample):
                    self.gateRefresh(sample, generation: inputs.generation, requestedAt: requestedAt)
                case .failure(let failure):
                    self.statsBox.withLock { $0.maskRefreshMisses += 1 }
                    self.log.debug("mask refresh: no picture", ["why": failure.logCode])
                    self.hideOnLastPicture()
                }
            }
        }
    }

    /// A picture taken for a mask refresh. Its content is not older than the request.
    private func gateRefresh(_ sample: CMSampleBuffer, generation: Int, requestedAt: TimeInterval) {
        guard engine.generation == generation, let buffer = CMSampleBufferGetImageBuffer(sample),
              let last = lastForwarded, last.generation == generation,
              CVPixelBufferGetWidth(buffer) == CVPixelBufferGetWidth(last.buffer),
              CVPixelBufferGetHeight(buffer) == CVPixelBufferGetHeight(last.buffer) else {
            // The stream changed meanwhile; its next frame carries the masks of its own list.
            statsBox.withLock { $0.maskRefreshMisses += 1 }
            log.debug("mask refresh: the picture does not fit the stream any more")
            hideOnLastPicture()
            return
        }
        statsBox.withLock { $0.maskRefreshes += 1 }
        // Same filter, same configuration, same size as the stream that produced the last frame:
        // the picture lies where that frame lay.
        process(buffer, placed: (last.geometry.stage, last.geometry.k), dirty: nil, forcedBySource: true,
                contentAt: requestedAt, contentTsMs: clock.monotonicMs(), generation: generation, now: clock.monotonic())
    }

    /// No new picture could be taken. What is masked stays masked; what is newly asked for is
    /// blacked out on the picture the clients already have.
    private func hideOnLastPicture() {
        guard var last = lastForwarded, last.generation == engine.generation else { return }
        let wanted = CaptureSource.maskPixels(masks.needed, stage: last.geometry.stage, k: last.geometry.k,
                                              width: CVPixelBufferGetWidth(last.buffer), height: CVPixelBufferGetHeight(last.buffer))
        let added = wanted.filter { !last.maskPx.contains($0) }
        guard !added.isEmpty else { return }
        last.maskPx += added
        last.at = clock.monotonic()
        lastForwarded = last
        statsBox.withLock {
            $0.forwarded += 1
            $0.maskedFrames += 1
        }
        pipeline.submit(CapturedFrame(pixelBuffer: last.buffer, contentTsMs: clock.monotonicMs(), geometry: last.geometry,
                                      maskRects: last.maskPx, generation: last.generation))
    }
}
