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
    private let stageController = StageController()

    // Shared.
    private let statusBox: Locked<SourceStatus>
    private let statsBox = Locked(Stats())
    private let forceNext = Locked(true)
    private let lastSampleAt = Locked<TimeInterval?>(nil)
    private let gatePaused = Locked(false)
    private let groupBox = Locked<TargetGroup?>(nil)

    // Tracker queue.
    private weak var delegate: FrameSourceDelegate?
    private var started = false
    private var demand = FrameDemand(fps: 30)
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
    private var lastAuditedCapture: CaptureState?

    // Capture queue.
    private var lastKey: GeomKey?
    private var lastMaskRects: [CGRect] = []
    private var maskLinger = 0
    private var lastMasked = false
    private var gateSerial = 0
    /// The last unmasked picture that went to the pipeline, for the unchanged-content check.
    private var lastForwarded: (buffer: CVPixelBuffer, generation: Int)?
    /// How long after a frame that was masked only by the linger rule the same picture is sent
    /// unmasked, when no newer frame arrived.
    static let unmaskDelay: TimeInterval = 0.15

    /// Called on the `tracker` queue with the pids of the new target group, before the windows are
    /// classified again (the panel guard keeps its own copy of the group).
    public var onGroupChange: (([pid_t]) -> Void)?

    public init(config: Config, clock: any KeyholeClock, log: Log, audit: AuditLog? = nil,
                classifier: WindowClassifying = UnguardedClassifier()) {
        self.config = config
        self.clock = clock
        self.log = log
        self.audit = audit
        windowTracker = WindowTracker(clock: clock, classifier: classifier)
        resolver = TargetResolver(target: config.target, includeHelpers: !config.noHelpers, kindOverride: config.targetKind)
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

    public var codecs: [VideoCodec] { [.h264, .jpeg] }
    public var status: SourceStatus { statusBox.value }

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
        engine.onSample = { [weak self] sample, generation in self?.gate(sample, generation: generation) }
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
        session = sessionMonitor.poll()
        refreshTarget(windowTracker.snapshotNow())
        windowTracker.startTimer(queue: tracker) { [weak self] snapshot in self?.tick(snapshot) }
    }

    public func update(demand: FrameDemand) {
        tracker.async {
            let wasIdle = self.demand.isIdle
            self.demand = demand
            // A stream given up on is tried again for the next viewer.
            if demand.isIdle { self.stallFailed = false }
            if wasIdle, !demand.isIdle {
                // Someone is watching again: look now instead of waiting for the timer.
                self.session = self.sessionMonitor.poll()
                self.refreshTarget(self.windowTracker.snapshotNow())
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

    public var debugStats: JSONValue? {
        let s = statsBox.value
        let p = pipeline.stats
        let st = statusBox.value
        return .obj(
            ("samples", .int(s.samples)), ("idle", .int(s.idle)), ("complete", .int(s.complete)),
            ("dirtyDropped", .int(s.dirtyDropped)), ("unchangedDropped", .int(s.unchangedDropped)), ("forwarded", .int(s.forwarded)), ("maskedFrames", .int(s.maskedFrames)),
            ("stageChanges", .int(s.stageChanges)), ("probes", .int(s.probes)),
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

    private func tick(_ snapshot: WindowSnapshot) {
        guard started else { return }
        tickCount += 1
        var snapshot = snapshot
        if tickCount % 5 == 0 {
            session = sessionMonitor.poll()
            snapshot = resolveGroup(snapshot)
        }
        observe(snapshot)
        checkStall()
    }

    /// Re-resolves the target group; when it changed, the snapshot is taken again so that it
    /// classifies the right windows.
    private func resolveGroup(_ snapshot: WindowSnapshot) -> WindowSnapshot {
        let resolved = resolver.resolve(windowOwners: snapshot.ownerPids)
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
        let stage = stageController.stage
        let wanted = !demand.isIdle && permitted && sessionAllows && group != nil && stage != nil && !stallFailed

        if wanted, let stage, let group {
            var ceilings = config.outputCeilings
            ceilings.maxScale = min(ceilings.maxScale, nativeScaleCeiling(for: snapshot.targetDisplay))
            let viewport = demand.viewport.map { Viewport(vw: $0.vw, vh: $0.vh, dpr: $0.dpr) }
            let output = StagePlanner.outputSize(stage: stage.size, scaleMode: demand.scale, viewport: viewport, ceilings: ceilings)
            let plan = CaptureEngine.Plan(stage: stage, width: output.width, height: output.height, fps: max(1, demand.fps))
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
        }
        reconcile()
    }

    private func publish(permitted: Bool, wanted: Bool) {
        let capture: CaptureState
        if !permitted || stallFailed {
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
        captureQueue.async { self.lastForwarded = nil }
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

        // 3. A fresh window list for this frame.
        let snapshot = windowTracker.snapshotNow()

        // Where the frame was taken (6.5): the frame says it itself, so a configuration update that
        // is still on its way cannot mislabel it.
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let screenRect = CaptureSource.rect(attachments[.screenRect])
            ?? CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
        let scaleFactor = (attachments[.scaleFactor] as? Double) ?? 1
        let contentScale = (attachments[.contentScale] as? Double) ?? 1
        let placed = StageGeometry.fromFrame(displayOrigin: displayFrame.origin, screenRect: screenRect, scaleFactor: scaleFactor,
                                             contentScale: contentScale, outputWidth: width)
        let windows = snapshot.target.filter { $0.rect.intersects(placed.stage) }
        let geometry = StageGeometry(stage: placed.stage, k: placed.k, windows: windows)
        let full = CGRect(x: 0, y: 0, width: width, height: height)
        func pixels(_ rect: CGRect) -> CGRect {
            DirtyRectFilter.windowRectPx(window: rect, stageOrigin: placed.stage.origin, k: placed.k)
        }

        // 4. Mask.
        var maskRects = windows.filter { WindowRules.needsMask(cls: $0.cls, rect: $0.rect, maskFilePanels: false) }
            .map { pixels($0.rect).intersection(full) }.filter { !$0.isNull && !$0.isEmpty }
        if !maskRects.isEmpty {
            lastMaskRects = maskRects
            maskLinger = 2
        } else if maskLinger > 0 {
            // The window that had to be hidden just went away; this frame may predate the list.
            maskLinger -= 1
            maskRects = lastMaskRects
        }
        let masked = !maskRects.isEmpty
        let lingering = masked && maskLinger < 2
        let maskChanged = masked != lastMasked || lingering
        lastMasked = masked

        // 5. Dirty gate: frames that only show another application redrawing under the crop are dropped.
        let key = geometry.key
        let geometryChanged = key != lastKey
        let dirty = (attachments[.dirtyRects] as? [Any])?.compactMap { CaptureSource.rect($0) }
        let forcedByRequest = forceNext.value
        let forced = forcedByRequest || geometryChanged || maskChanged || status == .started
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
        // video in another application): then the picture is the one already sent.
        if !forced, !masked, let previous = lastForwarded, previous.generation == generation,
           FrameCompare.identical(previous.buffer, buffer) {
            statsBox.withLock {
                $0.samples += 1
                $0.complete += 1
                $0.unchangedDropped += 1
            }
            return
        }
        lastForwarded = masked ? nil : (buffer, generation)
        if forcedByRequest { forceNext.set(false) }
        lastKey = key

        // 7. The capture time of the content on the server's monotonic clock.
        var contentTsMs = clock.monotonicMs()
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        if pts.isValid {
            let age = CMTimeGetSeconds(CMTimeSubtract(CMClockGetTime(CMClockGetHostTimeClock()), pts))
            if age.isFinite, age > 0, age < 2 { contentTsMs -= age * 1000 }
        }
        statsBox.withLock {
            $0.samples += 1
            $0.complete += 1
            $0.forwarded += 1
            if masked { $0.maskedFrames += 1 }
        }
        pipeline.submit(CapturedFrame(pixelBuffer: buffer, contentTsMs: contentTsMs, geometry: geometry, maskRects: maskRects,
                                      generation: generation))
        gateSerial += 1
        if lingering {
            // The window list no longer shows what had to be hidden, and this frame was masked only
            // because it might predate the list. If the screen stays still no further frame comes;
            // then this frame is the newest content, taken after the window went away, and it is
            // shown as it is.
            let serial = gateSerial
            captureQueue.asyncAfter(deadline: .now() + CaptureSource.unmaskDelay) { [weak self] in
                guard let self, self.gateSerial == serial, self.engine.generation == generation else { return }
                self.maskLinger = 0
                self.lastMasked = false
                self.lastForwarded = (buffer, generation)
                self.pipeline.submit(CapturedFrame(pixelBuffer: buffer, contentTsMs: contentTsMs + 0.001, geometry: geometry,
                                                   maskRects: [], generation: generation))
            }
        }
    }
}
