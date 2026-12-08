import Foundation
import CoreGraphics
import CoreMedia
import CoreVideo
import ScreenCaptureKit
import KeyholeCore

/// The ScreenCaptureKit stream (design 6.2): one `SCStream` with an application filter on one display,
/// cropped to the stage with `sourceRect`. Owns the stream lifecycle, the configuration, the sample
/// handler and the bounded restart.
///
/// All methods are called on the control queue (`tracker`); `onSample` is called on the capture
/// queue; `onStateChange` and `onWillRestart` on the control queue.
public final class CaptureEngine: NSObject, SCStreamOutput, SCStreamDelegate {
    /// What the stream should produce.
    public struct Plan: Equatable {
        /// Stage in global points.
        public var stage: CGRect
        /// Output size in pixels (even).
        public var width: Int
        public var height: Int
        public var fps: Int
        public var audio = false

        public init(stage: CGRect, width: Int, height: Int, fps: Int) {
            self.stage = stage
            self.width = width
            self.height = height
            self.fps = fps
        }
    }

    public enum State: Equatable {
        case stopped
        case starting
        case running
        /// Gave up after the bounded restarts, or the permission is missing; retried every 30 s.
        case failed
    }

    /// The colour of stage areas no target window covers (#1E1E1E, opaque). `backgroundColor` of the
    /// configuration is `unowned(unsafe)`: assigning a temporary frees it at once, so the only value
    /// ever assigned is this constant.
    public static let stageBackground: CGColor = CGColor(srgbRed: 30.0 / 255, green: 30.0 / 255, blue: 30.0 / 255, alpha: 1)
    public static let stageBackgroundRGB = (r: 30, g: 30, b: 30)

    static let notListedRetryInterval: TimeInterval = 1
    /// `SCStreamError.Code.userStopped`: ended from the system's screen-recording menu.
    static let userStoppedCode = -3817

    private enum Phase { case idle, starting, running }

    private let shim: SCKShim
    private let control: DispatchQueue
    private let captureQueue: DispatchQueue
    private let log: Log?

    /// Called on the capture queue with every sample of the live stream and the stream's generation.
    public var onSample: ((CMSampleBuffer, Int) -> Void)?
    public var onAudioSample: ((CMSampleBuffer, Int) -> Void)?
    public var onAudioUnavailable: (() -> Void)?
    private var audioFailed = false
    public var onStateChange: ((State, CaptureFailure?) -> Void)?
    /// Every retained frame must be released now (design 6.2).
    public var onWillRestart: (() -> Void)?

    // Control queue.
    private var wanted: (pids: [pid_t], rects: [CGRect], plan: Plan)?
    private var phase = Phase.idle
    private var stream: SCStream?
    private var filter: SCContentFilter?
    private var appliedPlan: Plan?
    private var appliedPids: [pid_t] = []
    private var updateInFlight = false
    private var filterUpdateInFlight = false
    private var budget = RestartBudget()
    /// When the current stream reported that it runs (system uptime).
    private var runningSince: TimeInterval?
    private var retry: DispatchWorkItem?
    private var startToken = 0
    public private(set) var state = State.stopped
    public private(set) var restarts = 0

    // Shared with the capture queue.
    private struct Live: Sendable {
        var stream: ObjectIdentifier?
        var generation = 0
        var displayFrame: CGRect?
        var pointPixelScale = 1.0
        /// The stream of this generation delivered at least one sample.
        var delivered = false
        var audio = false
    }
    private let live = Locked(Live())

    public init(shim: SCKShim, control: DispatchQueue, captureQueue: DispatchQueue, log: Log? = nil) {
        self.shim = shim
        self.control = control
        self.captureQueue = captureQueue
        self.log = log
    }

    /// Frame of the captured display in global points; `nil` while no stream exists.
    public var displayFrame: CGRect? { live.value.displayFrame }
    /// Native pixels per point of the captured display.
    public var pointPixelScale: Double { live.value.pointPixelScale }
    public var generation: Int { live.value.generation }

    /// The filter and a configuration equal to the stream's, for the stall probe.
    public var probeInputs: (filter: SCContentFilter, configuration: SCStreamConfiguration, generation: Int)? {
        guard phase == .running, let filter, let plan = appliedPlan, let display = live.value.displayFrame else { return nil }
        return (filter, CaptureEngine.makeConfig(plan: plan, displayFrame: display), live.value.generation)
    }

    // MARK: Configuration

    /// The stream configuration for a plan (design 6.2).
    public static func makeConfig(plan: Plan, displayFrame: CGRect) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        config.colorSpaceName = CGColorSpace.sRGB
        config.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        config.showsCursor = false
        config.capturesAudio = plan.audio
        if plan.audio {
            config.sampleRate = AppAudioPacket.sampleRate
            config.channelCount = 1
            config.excludesCurrentProcessAudio = true
        }
        config.queueDepth = 6
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, plan.fps)))
        config.backgroundColor = CaptureEngine.stageBackground
        // sourceRect is relative to the display: (Sx - Dx, Sy - Dy, Sw, Sh).
        config.sourceRect = CGRect(x: plan.stage.minX - displayFrame.minX, y: plan.stage.minY - displayFrame.minY,
                                   width: plan.stage.width, height: plan.stage.height)
        config.width = plan.width
        config.height = plan.height
        return config
    }

    private func setState(_ new: State, failure: CaptureFailure? = nil) {
        guard new != state || failure != nil else { return }
        state = new
        onStateChange?(new, failure)
    }

    // MARK: Lifecycle

    /// Starts the stream for the group; a running stream is updated instead.
    /// - Parameter rects: the group's window rectangles, to choose the display.
    public func start(pids: [pid_t], rects: [CGRect], plan: Plan) {
        wanted = (pids, rects, plan)
        switch phase {
        case .idle:
            retry?.cancel()
            retry = nil
            budget.reset()
            begin()
        case .starting:
            break  // picks up `wanted` when the start completes
        case .running:
            reconcileRunning()
        }
    }

    public func update(plan: Plan) {
        guard var current = wanted else { return }
        current.plan = plan
        wanted = current
        if phase == .running { reconcileRunning() }
    }

    public func update(pids: [pid_t], rects: [CGRect]) {
        guard var current = wanted else { return }
        current.pids = pids
        current.rects = rects
        wanted = current
        if phase == .running { reconcileRunning() }
    }

    public func stop() {
        wanted = nil
        retry?.cancel()
        retry = nil
        budget.reset()
        tearDownStream()
        setState(.stopped)
    }

    /// Stops and starts the stream again (stall probe, display change). Counts as a restart.
    public func restart() {
        guard wanted != nil else { return }
        restarts += 1
        tearDownStream()
        onWillRestart?()
        begin()
    }

    private func tearDownStream() {
        startToken += 1
        let old = stream
        stream = nil
        filter = nil
        appliedPlan = nil
        appliedPids = []
        updateInFlight = false
        filterUpdateInFlight = false
        phase = .idle
        runningSince = nil
        live.withLock {
            $0.stream = nil
            $0.generation += 1
            $0.displayFrame = nil
            $0.delivered = false
        }
        if let old {
            shim.stop(old, queue: control) {}
        }
    }

    private func begin() {
        guard let request = wanted else { return }
        phase = .starting
        setState(.starting)
        startToken += 1
        let token = startToken
        shim.shareableContent(queue: control) { [weak self] result in
            guard let self, token == self.startToken, self.wanted != nil else { return }
            switch result {
            case .failure(let failure):
                self.failed(failure)
            case .success(let content):
                self.open(content: content, request: self.wanted ?? request, token: token)
            }
        }
    }

    private static func chooseDisplay(_ displays: [SCDisplay], rects: [CGRect]) -> SCDisplay? {
        var best = displays.first
        var bestArea = -1.0
        for display in displays {
            let area = rects.reduce(0.0) { $0 + WindowRules.area($1.intersection(display.frame)) }
            if area > bestArea {
                bestArea = area
                best = display
            }
        }
        return best
    }

    private func open(content: SCShareableContent, request: (pids: [pid_t], rects: [CGRect], plan: Plan), token: Int) {
        guard let display = CaptureEngine.chooseDisplay(content.displays, rects: request.rects) else {
            failed(.noDisplay)
            return
        }
        let apps = content.applications.filter { request.pids.contains($0.processID) }
        guard let main = request.pids.first, apps.contains(where: { $0.processID == main }) else {
            failed(.targetNotListed)
            return
        }
        let filter = SCContentFilter(display: display, including: apps, exceptingWindows: [])
        let config = CaptureEngine.makeConfig(plan: request.plan, displayFrame: display.frame)
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
        } catch {
            failed(.failed("addStreamOutput"))
            return
        }
        if onAudioSample != nil && !audioFailed {
            do {
                try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: captureQueue)
            } catch {
                disableAudio()
                var videoOnly = request
                videoOnly.plan.audio = false
                open(content: content, request: videoOnly, token: token)
                return
            }
        }
        self.stream = stream
        self.filter = filter
        appliedPlan = request.plan
        appliedPids = request.pids
        live.withLock {
            $0.stream = ObjectIdentifier(stream)
            $0.generation += 1
            $0.displayFrame = display.frame
            $0.pointPixelScale = Double(filter.pointPixelScale)
            $0.delivered = false
            $0.audio = request.plan.audio
        }
        shim.start(stream, queue: control) { [weak self] failure in
            guard let self, token == self.startToken, self.stream === stream else { return }
            if let failure {
                if request.plan.audio { self.disableAudio() }
                self.failed(failure)
                return
            }
            // The restart budget is not given back here: a stream that starts and is stopped
            // again right away would restart for ever. It is given back when a stream that ran
            // for a while fails (see `failed`).
            self.phase = .running
            self.runningSince = ProcessInfo.processInfo.systemUptime
            self.setState(.running)
            self.reconcileRunning()
        }
    }

    private func disableAudio() {
        audioFailed = true
        wanted?.plan.audio = false
        live.withLock { $0.audio = false }
        log?.warn("application audio unavailable; continuing with video")
        onAudioUnavailable?()
    }

    /// Brings a running stream in line with `wanted`: configuration first, then the filter.
    private func reconcileRunning() {
        guard phase == .running, let stream, let request = wanted, let display = live.value.displayFrame else { return }
        if onAudioSample != nil && request.pids != appliedPids {
            // Never reuse an audio stream across a PID-set change. SCK can have older samples
            // queued even after updateContentFilter completes.
            restart()
            return
        }
        if !request.plan.audio { live.withLock { $0.audio = false } }
        if request.plan != appliedPlan, !updateInFlight {
            let plan = request.plan
            updateInFlight = true
            shim.update(stream, configuration: CaptureEngine.makeConfig(plan: plan, displayFrame: display), queue: control) { [weak self] failure in
                guard let self, self.stream === stream else { return }
                self.updateInFlight = false
                if let failure {
                    self.log?.warn("capture configuration update failed", ["why": failure.logCode])
                    if plan.audio, self.appliedPlan?.audio != true { self.disableAudio() }
                    self.failed(failure)
                    return
                }
                self.appliedPlan = plan
                self.live.withLock { $0.audio = plan.audio && self.wanted?.plan.audio == true }
                self.reconcileRunning()
            }
        }
        if request.pids != appliedPids, !filterUpdateInFlight {
            let pids = request.pids
            filterUpdateInFlight = true
            shim.shareableContent(queue: control) { [weak self] result in
                guard let self, self.stream === stream else { return }
                guard case .success(let content) = result,
                      let scDisplay = content.displays.first(where: { $0.frame == display }) else {
                    self.filterUpdateInFlight = false
                    self.failed(.failed("content for filter update"))
                    return
                }
                let apps = content.applications.filter { pids.contains($0.processID) }
                guard let main = pids.first, apps.contains(where: { $0.processID == main }) else {
                    self.filterUpdateInFlight = false
                    self.failed(.targetNotListed)
                    return
                }
                let filter = SCContentFilter(display: scDisplay, including: apps, exceptingWindows: [])
                self.shim.update(stream, filter: filter, queue: self.control) { [weak self] failure in
                    guard let self, self.stream === stream else { return }
                    self.filterUpdateInFlight = false
                    if let failure {
                        self.failed(failure)
                        return
                    }
                    self.filter = filter
                    self.appliedPids = pids
                    self.reconcileRunning()
                }
            }
        }
    }

    /// A start, an update or the stream itself failed: bounded restart (design 6.2).
    private func failed(_ failure: CaptureFailure) {
        let ranFor = runningSince.map { ProcessInfo.processInfo.systemUptime - $0 }
        let delivered = live.value.delivered
        log?.warn("capture failed", ["why": failure.logCode, "attempt": budget.attempt])
        tearDownStream()
        onWillRestart?()
        guard wanted != nil else {
            setState(.stopped)
            return
        }
        let delay: TimeInterval
        switch failure {
        case .noPermission:
            setState(.failed, failure: failure)
            delay = RestartBudget.failedRetryInterval
        case .targetNotListed:
            // The application exists but has nothing ScreenCaptureKit can share yet; not an error.
            setState(.starting)
            delay = CaptureEngine.notListedRetryInterval
        case .userStopped:
            // Not restarted: the person at the Mac said stop. The owner of the engine decides when
            // capture may be asked for again (`start` after a `stop`).
            retry?.cancel()
            retry = nil
            setState(.failed, failure: failure)
            return
        default:
            switch budget.next(ranFor: ranFor, deliveredSample: delivered) {
            case .restart(let after):
                delay = after
                restarts += 1
                setState(.starting)
            case .failed(let retryAfter):
                setState(.failed, failure: failure)
                delay = retryAfter
            }
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.wanted != nil, self.phase == .idle else { return }
            self.begin()
        }
        retry?.cancel()
        retry = work
        control.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: SCStreamOutput, SCStreamDelegate

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        let id = ObjectIdentifier(stream)
        if type == .audio {
            let current = live.value
            if current.stream == id, current.audio { onAudioSample?(sampleBuffer, current.generation) }
            return
        }
        guard type == .screen else { return }
        let current = live.withLock { live -> Live in
            if live.stream == id { live.delivered = true }
            return live
        }
        // Samples of a stream that was already replaced are dropped.
        guard current.stream == id else { return }
        onSample?(sampleBuffer, current.generation)
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        control.async { [weak self] in
            guard let self, self.stream === stream else { return }
            let code = (error as NSError).code
            self.log?.warn("capture stream stopped", ["code": code])
            self.failed(code == CaptureEngine.userStoppedCode ? .userStopped : .failed("stream stopped (\(code))"))
        }
    }
}

/// The bounded-restart rule of design 6.2 as a value: three restarts with backoff, then `failed`
/// and one retry every 30 s.
///
/// The budget is given back only by a stream that proved itself: it ran for `stableAfter` and
/// delivered a sample. A stream that starts without an error and is stopped again right away (a
/// persistent fault after a successful start) uses the budget up like a start that fails.
public struct RestartBudget: Sendable, Equatable {
    public static let backoff: [TimeInterval] = [0.5, 1, 2]
    public static let failedRetryInterval: TimeInterval = 30
    public static let stableAfter: TimeInterval = 10

    public enum Verdict: Sendable, Equatable {
        case restart(after: TimeInterval)
        /// Report `capture: failed` and try once more after the interval.
        case failed(retryAfter: TimeInterval)
    }

    public private(set) var attempt = 0

    public init() {}

    /// A start or a stream failed.
    /// - Parameters:
    ///   - ranFor: how long the stream had reported that it runs; `nil` when it never got there.
    ///   - deliveredSample: whether it delivered any sample.
    public mutating func next(ranFor: TimeInterval?, deliveredSample: Bool) -> Verdict {
        if let ranFor, ranFor >= RestartBudget.stableAfter, deliveredSample { attempt = 0 }
        guard attempt < RestartBudget.backoff.count else { return .failed(retryAfter: RestartBudget.failedRetryInterval) }
        defer { attempt += 1 }
        return .restart(after: RestartBudget.backoff[attempt])
    }

    /// Capture is asked for anew (after a stop).
    public mutating func reset() {
        attempt = 0
    }
}
