import Foundation
import CoreGraphics
import CoreVideo
import KeyholeCore

/// From gated frames to encoded pictures (design 6.4 step 7, section 7): the latest-wins slot, mask
/// painting, geometry ids, the frame store, both encoders, settle refreshes, the JPEG rate cap and
/// rate adaptation. Per-client delivery (acks, flow control, `config` and `geom` ordering) is the
/// Hub's part.
///
/// Everything runs on the `pipeline` queue; the public methods may be called from any queue and hop
/// there. `onFrame` is called on the pipeline queue.
public final class VideoPipeline {
    public struct Options {
        public var maxKbps: Int
        public var jpegQuality: Double
        public var jpegFps: Int
        public var encoderMode: EncoderMode
        public var annexB: Bool

        public init(maxKbps: Int = 12000, jpegQuality: Double = 0.6, jpegFps: Int = 12,
                    encoderMode: EncoderMode = .lowlatency, annexB: Bool = false) {
            self.maxKbps = maxKbps
            self.jpegQuality = jpegQuality
            self.jpegFps = jpegFps
            self.encoderMode = encoderMode
            self.annexB = annexB
        }
    }

    /// What has to be produced right now.
    public struct Demand: Equatable {
        public var h264 = false
        /// Distinct longest-edge caps of the JPEG clients; empty when there is none.
        public var jpegCaps: [Int] = []
        public var fps = 30
        /// The configured or `set` bitrate; `nil` derives it from the picture size.
        public var kbps: Int?

        public init(h264: Bool = false, jpegCaps: [Int] = [], fps: Int = 30, kbps: Int? = nil) {
            self.h264 = h264
            self.jpegCaps = jpegCaps
            self.fps = fps
            self.kbps = kbps
        }

        public var isIdle: Bool { !h264 && jpegCaps.isEmpty }
    }

    public struct Stats: Sendable, Equatable {
        public var framesIn = 0
        public var framesStale = 0
        public var h264Out = 0
        public var h264Keys = 0
        public var h264Refreshes = 0
        public var h264Bytes = 0
        /// Frames handed to the encoder, and frames it chose not to output (rate control).
        public var h264Submitted = 0
        public var h264Dropped = 0
        public var jpegOut = 0
        public var jpegBytes = 0
        public var masked = 0
        public var maskFailures = 0
        public var encodeErrors = 0
        public var lastJpegEncodeMs = 0.0
        public var kbps = 0
        public var deliveredFps = 0
        public var geomId: UInt32 = 0
        public var retainedSurfaces = 0
    }

    /// How often the pipeline looks for due refreshes and trailing frames.
    static let timerInterval: TimeInterval = 0.025

    public let queue: DispatchQueue
    public let slot = FrameSlot()
    private let clock: any KeyholeClock
    private let options: Options
    private let log: Log?

    /// Called on the pipeline queue for every encoded picture.
    public var onFrame: ((EncodedFrame) -> Void)?
    /// Called on the pipeline queue when a keyframe was asked for and there is no picture to encode:
    /// the frame gate must let the next captured frame through.
    public var onNeedFrame: (() -> Void)?
    /// Called on the pipeline queue when H.264 encoding failed `encoderFailureLimit` times in a row,
    /// each time with a new session: whoever owns the pipeline should serve those clients JPEG.
    public var onEncoderGaveUp: (() -> Void)?

    /// Consecutive failures, each on a fresh session, before H.264 is given up on for a while.
    static let encoderFailureLimit = 3
    /// After that many failures a new session is tried this often at most.
    static let encoderRetryInterval: TimeInterval = 5
    /// At most one "encode failed" log line in this time.
    static let encoderErrorLogInterval: TimeInterval = 5

    // Confined to `queue`.
    private let store = FrameStore()
    private let painter = MaskPainter()
    private var encoder: H264Encoder?
    private var demand = Demand()
    /// Frames of a capture generation below this one are discarded (set by `reset`).
    private var minGeneration = 0
    private var settle = SettlePlan()
    private var rate: RateAdapt?
    private var rateSize: (width: Int, height: Int)?
    private var timer: DispatchSourceTimer?
    private var lastContentTs = 0.0
    private var lastH264Ts = -1.0
    /// Content time of the last H.264 frame that came out of the encoder.
    private var lastEmittedH264Ts = -1.0
    private var lastJpegTs = -1.0
    private var nextH264At: TimeInterval = 0
    private var nextJpegAt: TimeInterval = 0
    private var h264Trailing = false
    private var jpegTrailing = false
    private var h264KeyPending = false
    /// Bits the H.264 stream may still send at the target bitrate (see `payForH264`).
    private var h264Credit = 0.0
    private var h264CreditAt: TimeInterval?
    private var jpegForcePending = false
    private var processing = false
    /// Encode errors since the last frame that came out.
    private var h264Failures = 0
    private var h264RetryAt: TimeInterval = 0
    private var lastEncodeErrorLog = -TimeInterval.infinity
    private var encodeErrorsUnlogged = 0

    // Shared.
    private let history = Locked(GeometryHistory())
    private let statsBox = Locked(Stats())

    public init(queue: DispatchQueue = DispatchQueue(label: "dev.keyhole.pipeline"), clock: any KeyholeClock,
                options: Options = Options(), log: Log? = nil) {
        self.queue = queue
        self.clock = clock
        self.options = options
        self.log = log
    }

    // MARK: Entry points (any queue)

    public var stats: Stats { statsBox.value }

    /// The geometry a client refers to with `geomId`, or `nil` when it is unknown or older than the
    /// last 64 (`stale_geom`).
    public func geometry(for id: UInt32) -> StageGeometry? {
        history.withLock { $0.lookup(id) }
    }

    public var currentGeometryId: UInt32? {
        history.withLock { $0.currentId }
    }

    /// A frame passed the gate: it replaces whatever still waits in the slot.
    public func submit(_ frame: CapturedFrame) {
        slot.put(frame)
        queue.async { self.drain() }
    }

    public func setDemand(_ new: Demand) {
        queue.async { self.apply(new) }
    }

    /// A client joined, resumed or asked for `idr`. With a live frame waiting, the request only marks
    /// that frame; the stored frame is re-encoded only when the slot is empty, so content never goes
    /// backwards (design 7.1).
    public func requestKeyframe(codec: VideoCodec) {
        queue.async {
            let now = self.clock.monotonic()
            switch codec {
            case .h264:
                self.log?.debug("keyframe requested", ["demand": self.demand.h264, "waiting": self.slot.isOccupied,
                                                       "stored": self.store.last != nil])
                // The request of a joining client can arrive before the demand that includes it:
                // it is remembered either way.
                if !self.demand.h264 || self.slot.isOccupied || self.store.last == nil {
                    self.h264KeyPending = true
                    if self.store.last == nil { self.onNeedFrame?() }
                } else {
                    self.encodeH264(forceKey: true, now: now)
                }
            case .jpeg:
                if self.demand.jpegCaps.isEmpty || self.slot.isOccupied || self.store.last == nil {
                    self.jpegForcePending = true
                    if self.store.last == nil { self.onNeedFrame?() }
                } else {
                    self.encodeJPEG(force: true, now: now)
                }
            }
        }
    }

    /// One 500 ms step of rate adaptation on the lead client's ack delay (design 7.3).
    public func flowFeedback(ewmaMs: Double?, unacked: Int) {
        queue.async {
            guard self.demand.h264, var rate = self.rate else { return }
            if let target = rate.step(ewmaMs: ewmaMs, unacked: unacked, now: self.clock.monotonic()) {
                self.encoder?.update(fps: target.fps, kbps: target.kbps)
                self.statsBox.withLock {
                    $0.kbps = target.kbps
                    $0.deliveredFps = target.fps
                }
                self.log?.debug("rate adapted", ["kbps": target.kbps, "fps": target.fps])
            }
            self.rate = rate
        }
    }

    /// Releases every retained frame (before a stream restart and when capture stops). The encoder
    /// session is kept; with `teardownEncoder` it is closed too. Frames of a capture generation
    /// below `before` that are still on their way are discarded when they arrive.
    public func reset(teardownEncoder: Bool = false, before generation: Int? = nil) {
        slot.clear()
        queue.async {
            if let generation { self.minGeneration = max(self.minGeneration, generation) }
            self.slot.clear()
            self.store.clear()
            self.painter.reset()
            self.settle.cancel()
            self.h264Trailing = false
            self.jpegTrailing = false
            if teardownEncoder {
                self.encoder?.teardown()
                self.endH264Session()
            }
            self.updateRetained()
        }
    }

    /// The 32x32 luma hash of the stored frame, for the stall probe. `nil` when there is none or it
    /// is masked (a masked picture cannot be compared with a fresh capture).
    public func storedLumaHash(completion: @escaping ([UInt8]?) -> Void) {
        queue.async {
            guard let last = self.store.last, !last.masked else {
                completion(nil)
                return
            }
            completion(FrameStore.lumaHash(last.pixelBuffer))
        }
    }

    // MARK: Pipeline queue

    private func apply(_ new: Demand) {
        guard new != demand else { return }
        let old = demand
        demand = new
        if new.isIdle {
            timer?.cancel()
            timer = nil
            settle.cancel()
        } else if timer == nil {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + VideoPipeline.timerInterval, repeating: VideoPipeline.timerInterval,
                           leeway: .milliseconds(5))
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
        }
        if !new.h264, old.h264 {
            // No H.264 client is left: the session is closed; the next one starts with a keyframe.
            encoder?.teardown()
            endH264Session()
            lastH264Ts = -1
            lastEmittedH264Ts = -1
        }
        if new.h264, new.fps != old.fps || new.kbps != old.kbps {
            rateSize = nil  // recomputed with the next frame
        }
        // A client whose keyframe request came before this demand (it is sent first): with a still
        // screen no captured frame would ever answer it, so the stored picture does.
        if store.last != nil, !slot.isOccupied {
            let now = clock.monotonic()
            if new.h264, h264KeyPending { encodeH264(forceKey: true, now: now) }
            if !new.jpegCaps.isEmpty, jpegForcePending { encodeJPEG(force: true, now: now) }
        }
    }

    /// The H.264 session ended (nobody watches it, or capture stopped). What rate adaptation learned
    /// belongs to the clients and the link of that session: the next one starts at the configured
    /// bitrate and frame rate, with no debt and no failure count.
    private func endH264Session() {
        rate = nil
        rateSize = nil
        h264Credit = 0
        h264CreditAt = nil
        h264Failures = 0
        h264RetryAt = 0
    }

    /// The encoder reported an error, at submission or for a frame it had accepted. A session that
    /// failed once is not fed again (an invalid session fails every frame from then on, and the
    /// clients' pictures freeze): it is closed, and the next frame makes a new one, which starts with
    /// a keyframe. After `encoderFailureLimit` failures in a row the owner is told and new sessions
    /// are tried only every `encoderRetryInterval`.
    private func encoderFailed(_ status: OSStatus) {
        let now = clock.monotonic()
        statsBox.withLock { $0.encodeErrors += 1 }
        h264Failures += 1
        encodeErrorsUnlogged += 1
        if now - lastEncodeErrorLog >= VideoPipeline.encoderErrorLogInterval {
            log?.warn("h264 encode failed; the encoder session is rebuilt",
                      ["status": Int(status), "failures_in_a_row": h264Failures, "since_last_line": encodeErrorsUnlogged])
            lastEncodeErrorLog = now
            encodeErrorsUnlogged = 0
        }
        encoder?.teardown(completeFrames: false)
        // Whatever the decoder has is now of unknown use: start over with a keyframe, from the
        // stored picture if no new one comes.
        h264KeyPending = true
        h264Trailing = true
        if h264Failures >= VideoPipeline.encoderFailureLimit {
            h264RetryAt = now + VideoPipeline.encoderRetryInterval
            if h264Failures == VideoPipeline.encoderFailureLimit {
                log?.error("h264 encoding keeps failing", ["failures_in_a_row": h264Failures])
                onEncoderGaveUp?()
            }
        }
    }

    /// Test hook: what the encoder's error callback does.
    func simulateEncoderError(_ status: OSStatus) {
        queue.async { self.encoderFailed(status) }
    }

    // MARK: Bitrate budget

    /// The encoder's rate control follows a new, lower target only slowly, and for content it
    /// cannot compress it stays above the target (measured: about 1 Mbit/s at a 300 kbit/s target).
    /// The budget makes the target hold in real time: every frame that comes out is paid for at the
    /// target bitrate, and no new frame is submitted while the account is overdrawn. Unused budget
    /// is kept for at most `creditCapSeconds`, so a still period does not buy a burst.
    static let creditCapSeconds = 0.25

    private func refillH264Credit(now: TimeInterval) {
        let rateBits = Double(rate?.current.kbps ?? 0) * 1000
        guard rateBits > 0 else { return }
        if let last = h264CreditAt {
            h264Credit = min(rateBits * VideoPipeline.creditCapSeconds, h264Credit + rateBits * max(0, now - last))
        } else {
            h264Credit = rateBits * VideoPipeline.creditCapSeconds
        }
        h264CreditAt = now
    }

    /// `true` while the frames already sent have not been paid for.
    private func h264Overdrawn(now: TimeInterval) -> Bool {
        refillH264Credit(now: now)
        return h264Credit < 0
    }

    private func payForH264(bytes: Int, now: TimeInterval) {
        refillH264Credit(now: now)
        h264Credit -= Double(bytes * 8)
    }

    private func updateRetained() {
        var count = slot.isOccupied ? 1 : 0
        if processing { count += 1 }
        if let last = store.last, !last.masked { count += 1 }
        store.setRetained(min(count, FrameStore.maxRetainedSurfaces))
        statsBox.withLock { $0.retainedSurfaces = count }
    }

    private func drain() {
        guard let frame = slot.take() else { return }
        guard frame.generation >= minGeneration else {
            statsBox.withLock { $0.framesStale += 1 }
            return
        }
        processing = true
        defer {
            processing = false
            updateRetained()
        }
        var buffer = frame.pixelBuffer
        var masked = false
        if !frame.maskRects.isEmpty {
            // A frame that should be masked and cannot be is dropped, never sent as it is.
            guard let painted = painter.paint(buffer, rects: frame.maskRects) else {
                statsBox.withLock { $0.maskFailures += 1 }
                return
            }
            buffer = painted
            masked = true
        }
        let id = history.withLock { $0.record(frame.geometry).id }
        // Strictly increasing between content frames, whatever the capture clock did.
        var ts = frame.contentTsMs
        if ts <= lastContentTs { ts = lastContentTs + 0.001 }
        lastContentTs = ts
        let geometry = FrameGeometry(id: id, stageOrigin: frame.geometry.stage.origin, stageSize: frame.geometry.stage.size,
                                     k: frame.geometry.k)
        store.store(FrameStore.Stored(pixelBuffer: buffer, contentTsMs: ts, geometry: geometry, masked: masked))
        statsBox.withLock {
            $0.framesIn += 1
            $0.geomId = id
            if masked { $0.masked += 1 }
        }
        let now = clock.monotonic()
        if demand.h264 {
            let key = h264KeyPending
            if key || (now >= nextH264At && !h264Overdrawn(now: now)) {
                encodeH264(forceKey: key, now: now)
            } else {
                // Skipped by the delivered frame rate or the bitrate budget; the timer sends it if
                // nothing newer comes.
                h264Trailing = true
            }
        }
        if !demand.jpegCaps.isEmpty {
            let force = jpegForcePending
            if force || now >= nextJpegAt {
                encodeJPEG(force: force, now: now)
            } else {
                jpegTrailing = true
            }
        }
    }

    private func tick() {
        let now = clock.monotonic()
        guard store.last != nil else { return }
        if demand.h264, !h264Overdrawn(now: now) {
            if h264Trailing, now >= nextH264At {
                encodeH264(forceKey: false, now: now)
            } else if !slot.isOccupied, settle.takeDue(now: now) {
                // A settle refresh: the unchanged picture again, so the rate controller can spend
                // bits on it and text sharpens.
                encodeH264(forceKey: false, now: now)
            }
        }
        if !demand.jpegCaps.isEmpty, jpegTrailing, now >= nextJpegAt {
            encodeJPEG(force: false, now: now)
        }
    }

    private func ensureEncoder(width: Int, height: Int) -> H264Encoder {
        let ceilingFps = max(RateAdapt.minFps, demand.fps)
        if rateSize?.width != width || rateSize?.height != height || rate == nil {
            let ceiling = min(demand.kbps ?? RateAdapt.defaultKbps(width: width, height: height, fps: ceilingFps, maxKbps: options.maxKbps),
                              options.maxKbps)
            if var existing = rate {
                existing.setCeiling(kbps: ceiling, fps: ceilingFps)
                rate = existing
            } else {
                rate = RateAdapt(ceilingKbps: ceiling, fps: ceilingFps)
            }
            rateSize = (width, height)
        }
        let targetKbps = rate?.current.kbps ?? 800
        let targetFps = rate?.current.fps ?? ceilingFps
        statsBox.withLock {
            $0.kbps = targetKbps
            $0.deliveredFps = targetFps
        }
        if let encoder {
            encoder.update(fps: targetFps, kbps: targetKbps)
            return encoder
        }
        let created = H264Encoder(queue: queue, settings: H264Encoder.Settings(fps: targetFps, kbps: targetKbps,
                                                                               mode: options.encoderMode, annexB: options.annexB))
        created.onOutput = { [weak self] output in self?.emit(output) }
        created.onError = { [weak self] (status: OSStatus) in self?.encoderFailed(status) }
        created.onDropped = { [weak self] _ in
            // Rate control left the frame out. The picture it showed is still the newest one, so
            // it is offered again; otherwise a still screen would stay on an older picture.
            self?.h264Trailing = true
        }
        encoder = created
        return created
    }

    private func encodeH264(forceKey: Bool, now: TimeInterval) {
        guard let stored = store.last else { return }
        guard now >= h264RetryAt else {
            // The encoder keeps failing: wait for the next try, and start it with a keyframe.
            if forceKey { h264KeyPending = true }
            h264Trailing = true
            return
        }
        let width = CVPixelBufferGetWidth(stored.pixelBuffer), height = CVPixelBufferGetHeight(stored.pixelBuffer)
        let encoder = ensureEncoder(width: width, height: height)
        let isNewContent = stored.contentTsMs > lastH264Ts
        // REFRESH is decided when the frame comes out (`emit`): the encoder may drop a frame.
        var flags: VideoFrameFlags = []
        if stored.masked { flags.insert(.masked) }
        let key = forceKey || h264KeyPending
        h264KeyPending = false
        h264Trailing = false
        if key {
            log?.debug("keyframe encode", ["new_content": isNewContent, "geom": Int(stored.geometry.id), "w": width, "h": height])
        }
        guard encoder.encode(stored.pixelBuffer, forceKey: key, at: clock.monotonic(),
                             tag: H264Encoder.Tag(captureTsMs: stored.contentTsMs, geometry: stored.geometry, flags: flags)) else {
            h264KeyPending = true
            return
        }
        lastH264Ts = stored.contentTsMs
        // Creating a session takes a while (about 0.2 s): what follows is timed from the moment
        // the frame was really submitted.
        let now = clock.monotonic()
        let fps = max(1, rate?.current.fps ?? demand.fps)
        // A little slack, so a capture running at exactly this rate is not halved by timer jitter.
        nextH264At = now + (1.0 / Double(fps)) * 0.6
        if key {
            settle.forcedKeyframe(now: now)
        } else if isNewContent {
            settle.realFrame(now: now)
        }
    }

    private func emit(_ output: H264Encoder.Output) {
        let submitted = encoder?.framesSubmitted ?? 0, dropped = encoder?.framesDropped ?? 0
        statsBox.withLock {
            $0.h264Submitted = submitted
            $0.h264Dropped = dropped
            $0.h264Out += 1
            $0.h264Bytes += output.payload.count
            if output.isKey { $0.h264Keys += 1 }
        }
        h264Failures = 0
        payForH264(bytes: output.payload.count, now: clock.monotonic())
        // The same content as the frame before it: a refresh.
        var flags = output.tag.flags
        if output.tag.captureTsMs <= lastEmittedH264Ts {
            flags.insert(.refresh)
            statsBox.withLock { $0.h264Refreshes += 1 }
        }
        lastEmittedH264Ts = max(lastEmittedH264Ts, output.tag.captureTsMs)
        onFrame?(EncodedFrame(format: output.format, flags: flags, captureTsMs: output.tag.captureTsMs,
                              geometry: output.tag.geometry, payload: output.payload))
    }

    private func encodeJPEG(force: Bool, now: TimeInterval) {
        guard let stored = store.last, !demand.jpegCaps.isEmpty else { return }
        jpegForcePending = false
        jpegTrailing = false
        let started = clock.monotonic()
        guard let image = JPEGEncoder.image(from: stored.pixelBuffer) else {
            statsBox.withLock { $0.encodeErrors += 1 }
            return
        }
        var flags: VideoFrameFlags = [.key]
        if stored.contentTsMs <= lastJpegTs { flags.insert(.refresh) }
        if stored.masked { flags.insert(.masked) }
        // One encode per distinct output size; caps that do not shrink the picture share one.
        var bySize: [String: JPEGEncoder.Picture] = [:]
        var bytes = 0, count = 0
        for cap in demand.jpegCaps {
            let size = JPEGEncoder.cappedSize(width: image.width, height: image.height, maxEdge: cap)
            let key = "\(size.width)x\(size.height)"
            let picture: JPEGEncoder.Picture
            if let cached = bySize[key] {
                picture = cached
            } else if let encoded = JPEGEncoder.encode(image, quality: options.jpegQuality, maxEdge: cap) {
                bySize[key] = encoded
                picture = encoded
            } else {
                statsBox.withLock { $0.encodeErrors += 1 }
                continue
            }
            bytes += picture.data.count
            count += 1
            onFrame?(EncodedFrame(format: .jpeg(width: picture.width, height: picture.height), flags: flags,
                                  captureTsMs: stored.contentTsMs, geometry: stored.geometry, payload: picture.data, sizeCap: cap))
        }
        lastJpegTs = stored.contentTsMs
        let fps = max(1, min(options.jpegFps, demand.fps))
        nextJpegAt = now + 1.0 / Double(fps)
        let elapsed = (clock.monotonic() - started) * 1000
        statsBox.withLock {
            $0.jpegOut += count
            $0.jpegBytes += bytes
            $0.lastJpegEncodeMs = elapsed
        }
    }
}
