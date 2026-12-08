import Foundation
import CoreMedia
import CoreVideo
import VideoToolbox
import KeyholeCore

/// H.264 through VideoToolbox (design 7.1): High profile, low-latency rate control, no frame
/// reordering, AVCC output with an `avcC` description, keyframes only on demand.
///
/// Owned by one serial queue (`pipeline`): every method is called there and `onOutput` is called
/// there. The session is created with a nil output callback and frames are submitted with the
/// block-based encode call; the block captures the session generation **by value** and its first
/// statement hops to the queue, where output of an older generation is discarded. There is no
/// refcon, so there is nothing to use after free.
public final class H264Encoder {
    /// What the caller attaches to a submitted frame and gets back with its output.
    public struct Tag {
        public var captureTsMs: Double
        public var geometry: FrameGeometry
        public var flags: VideoFrameFlags

        public init(captureTsMs: Double, geometry: FrameGeometry, flags: VideoFrameFlags = []) {
            self.captureTsMs = captureTsMs
            self.geometry = geometry
            self.flags = flags
        }
    }

    public struct Output {
        public var format: StreamFormat
        /// One access unit: AVCC (4-byte lengths), or Annex B with `annexB`.
        public var payload: Data
        public var isKey: Bool
        public var tag: Tag
        /// Presentation time of the frame in the session's 90 kHz clock.
        public var pts: Int64
    }

    public struct Settings: Equatable {
        public var fps: Int
        public var kbps: Int
        public var mode: EncoderMode
        public var annexB: Bool

        public init(fps: Int, kbps: Int, mode: EncoderMode = .lowlatency, annexB: Bool = false) {
            self.fps = fps
            self.kbps = kbps
            self.mode = mode
            self.annexB = annexB
        }
    }

    public static let timescale: Int32 = 90000
    /// The longest time one frame may stand for (the settle refresh interval): a frame after a long
    /// still period gets the bits of 0.2 s, not of the whole pause.
    public static let maxFramePeriod: TimeInterval = 0.2
    /// The shortest: frames submitted in a burst still get increasing times.
    public static let minFramePeriod: TimeInterval = 1.0 / 120

    /// How far the presentation time advances for one submitted frame.
    ///
    /// The rate controller budgets bits by presentation time, so the step is the time that really
    /// passed since the previous submission, limited to 1/120 s ... 0.2 s. A fixed step of one
    /// frame period would only be right while frames are submitted at exactly the session's rate:
    /// submissions that come faster (retries after a dropped frame) would raise the real bitrate
    /// above the target, and slower ones (settle refreshes at 5 Hz) would be starved.
    /// With no elapsed time known (first frame, or no clock given) the step is one frame period.
    static func ptsStep(elapsed: TimeInterval?, fps: Int) -> Int64 {
        let period: TimeInterval
        if let elapsed {
            period = min(maxFramePeriod, max(minFramePeriod, elapsed))
        } else {
            period = 1.0 / Double(max(1, fps))
        }
        return max(1, Int64((period * Double(timescale)).rounded()))
    }

    private let queue: DispatchQueue
    private var settings: Settings
    private var session: VTCompressionSession?
    private var width = 0
    private var height = 0
    /// Bumped whenever the session is replaced or torn down.
    public private(set) var generation = 0
    private var pts: Int64 = 0
    private var lastSubmitAt: TimeInterval?
    private var format: StreamFormat?
    private var decoderConfig: AVC.DecoderConfig?
    /// The next submitted frame must be a keyframe (new session, or asked for).
    private var keyPending = true

    /// Called on the queue for every encoded frame.
    public var onOutput: ((Output) -> Void)?
    /// Called on the queue when a frame could not be encoded; the argument is the VideoToolbox status.
    public var onError: ((OSStatus) -> Void)?
    /// Called on the queue when the encoder's rate control left a submitted frame out.
    public var onDropped: ((Tag) -> Void)?

    public private(set) var framesSubmitted = 0
    public private(set) var framesOut = 0
    public private(set) var framesDropped = 0
    public private(set) var usingHardware: Bool?

    public init(queue: DispatchQueue, settings: Settings) {
        self.queue = queue
        self.settings = settings
    }

    deinit {
        if let session {
            VTCompressionSessionInvalidate(session)
        }
    }

    /// Whether a low-latency H.264 session can be made on this Mac, and whether it is hardware
    /// accelerated (`doctor`). The session is made and released; nothing is encoded.
    public static func probe(width: Int = 1280, height: Int = 720) -> (available: Bool, hardware: Bool?) {
        var created: VTCompressionSession?
        let specification = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary
        let status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                                codecType: kCMVideoCodecType_H264, encoderSpecification: specification,
                                                imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &created)
        guard status == noErr, let created else { return (false, nil) }
        defer { VTCompressionSessionInvalidate(created) }
        VTCompressionSessionPrepareToEncodeFrames(created)
        var hardware: CFTypeRef?
        let copied = withUnsafeMutablePointer(to: &hardware) {
            VTSessionCopyProperty(created, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                                  allocator: nil, valueOut: $0)
        }
        return (true, copied == noErr ? (hardware as? Bool) : nil)
    }

    public var currentSize: (width: Int, height: Int)? {
        session == nil ? nil : (width, height)
    }

    // MARK: Session

    private func set(_ session: VTCompressionSession, _ key: CFString, _ value: CFTypeRef) {
        VTSessionSetProperty(session, key: key, value: value)
    }

    private func makeSession(width: Int, height: Int, like buffer: CVPixelBuffer) -> Bool {
        teardown()
        var specification: [CFString: Any] = [:]
        if settings.mode == .lowlatency {
            specification[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true
        }
        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                                codecType: kCMVideoCodecType_H264,
                                                encoderSpecification: specification as CFDictionary,
                                                imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &created)
        guard status == noErr, let created else {
            onError?(status)
            return false
        }
        set(created, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(created, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(created, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel)
        set(created, kVTCompressionPropertyKey_MaxKeyFrameInterval, 100_000 as CFNumber)
        set(created, kVTCompressionPropertyKey_ExpectedFrameRate, settings.fps as CFNumber)
        set(created, kVTCompressionPropertyKey_AverageBitRate, (settings.kbps * 1000) as CFNumber)
        // Colour description: copied from the captured buffer, never constants (design 7.1).
        if let attachments = CVBufferCopyAttachments(buffer, .shouldPropagate) as? [CFString: Any] {
            if let value = attachments[kCVImageBufferColorPrimariesKey] {
                set(created, kVTCompressionPropertyKey_ColorPrimaries, value as CFTypeRef)
            }
            if let value = attachments[kCVImageBufferTransferFunctionKey] {
                set(created, kVTCompressionPropertyKey_TransferFunction, value as CFTypeRef)
            }
            if let value = attachments[kCVImageBufferYCbCrMatrixKey] {
                set(created, kVTCompressionPropertyKey_YCbCrMatrix, value as CFTypeRef)
            }
        }
        VTCompressionSessionPrepareToEncodeFrames(created)
        var hardware: CFTypeRef?
        let copied = withUnsafeMutablePointer(to: &hardware) {
            VTSessionCopyProperty(created, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                                  allocator: nil, valueOut: $0)
        }
        if copied == noErr {
            usingHardware = (hardware as? Bool)
        }
        session = created
        self.width = width
        self.height = height
        generation += 1
        pts = 0
        lastSubmitAt = nil
        format = nil
        decoderConfig = nil
        keyPending = true
        return true
    }

    /// Finishes what is in flight and invalidates the session. Output that arrives afterwards belongs
    /// to an older generation and is discarded.
    /// - Parameter completeFrames: `false` after an error: a session that failed is not asked to
    ///   finish anything, it is only closed.
    public func teardown(completeFrames: Bool = true) {
        guard let session else { return }
        if completeFrames {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        }
        VTCompressionSessionInvalidate(session)
        self.session = nil
        generation += 1
        format = nil
        decoderConfig = nil
        keyPending = true
    }

    /// Changes bitrate and frame-rate hint of the running session.
    public func update(fps: Int, kbps: Int) {
        guard fps != settings.fps || kbps != settings.kbps else { return }
        settings.fps = fps
        settings.kbps = kbps
        guard let session else { return }
        set(session, kVTCompressionPropertyKey_ExpectedFrameRate, fps as CFNumber)
        set(session, kVTCompressionPropertyKey_AverageBitRate, (kbps * 1000) as CFNumber)
    }

    public var currentSettings: Settings { settings }

    /// The next frame will be a keyframe.
    public func requestKeyframe() {
        keyPending = true
    }

    // MARK: Encoding

    /// Submits one frame. A frame of another size replaces the session (new generation, new `config`
    /// for the clients, keyframe first). Returns `false` when the frame could not be submitted.
    /// - Parameter now: the monotonic time of the submission. The presentation time then advances
    ///   by the time that really passed since the previous submission (see `ptsStep`); without it,
    ///   by one frame period of the session's rate.
    @discardableResult
    public func encode(_ buffer: CVPixelBuffer, forceKey: Bool = false, at now: TimeInterval? = nil, tag: Tag) -> Bool {
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        if session == nil || w != width || h != height {
            guard makeSession(width: w, height: h, like: buffer) else { return false }
        }
        guard let session else { return false }
        // A per-session counter in a fixed timescale: strictly increasing whatever the content
        // timestamp is, so re-encoding the stored frame never repeats a PTS.
        pts += H264Encoder.ptsStep(elapsed: now.flatMap { now in lastSubmitAt.map { now - $0 } }, fps: settings.fps)
        lastSubmitAt = now
        let time = CMTime(value: pts, timescale: H264Encoder.timescale)
        let key = forceKey || keyPending
        keyPending = false
        let properties: CFDictionary? = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let generation = self.generation
        let queue = self.queue
        let submittedPts = pts
        framesSubmitted += 1
        let status = VTCompressionSessionEncodeFrame(session, imageBuffer: buffer, presentationTimeStamp: time,
                                                     duration: .invalid, frameProperties: properties,
                                                     infoFlagsOut: nil) { [weak self] status, flags, sample in
            queue.async {
                guard let self, generation == self.generation else { return }
                self.handle(status: status, flags: flags, sample: sample, tag: tag, pts: submittedPts, wasKey: key)
            }
        }
        if status != noErr {
            keyPending = keyPending || key
            onError?(status)
            return false
        }
        return true
    }

    private func handle(status: OSStatus, flags: VTEncodeInfoFlags, sample: CMSampleBuffer?, tag: Tag, pts: Int64, wasKey: Bool) {
        guard status == noErr else {
            keyPending = true
            onError?(status)
            return
        }
        // The encoder may drop a frame by itself; that is not an error (design 7.1).
        guard let sample, !flags.contains(.frameDropped), let block = CMSampleBufferGetDataBuffer(sample) else {
            framesDropped += 1
            // A dropped keyframe has to be asked for again.
            if wasKey { keyPending = true }
            onDropped?(tag)
            return
        }
        var isKey = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first {
            isKey = !((first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)
        }
        let length = CMBlockBufferGetDataLength(block)
        var data = Data(count: length)
        let copied = data.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: base)
        }
        guard copied == noErr, length > 0 else {
            framesDropped += 1
            return
        }
        if isKey || format == nil, let description = CMSampleBufferGetFormatDescription(sample) {
            readFormat(description)
        }
        guard let format else {
            // A delta frame before any parameter sets: nothing a decoder could use.
            keyPending = true
            return
        }
        var payload = data
        if settings.annexB {
            guard let converted = AVC.annexB(avcc: data, prepending: isKey ? decoderConfig : nil) else {
                framesDropped += 1
                return
            }
            payload = converted
        }
        var outTag = tag
        if isKey { outTag.flags.insert(.key) } else { outTag.flags.remove(.key) }
        framesOut += 1
        onOutput?(Output(format: format, payload: payload, isKey: isKey, tag: outTag, pts: pts))
    }

    /// Builds `config` from the format description of a keyframe: codec string from SPS bytes 1-3,
    /// `avcC` from the sample description atoms (or assembled from the parameter sets).
    private func readFormat(_ description: CMFormatDescription) {
        func parameterSet(_ index: Int) -> Data? {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(description, parameterSetIndex: index,
                                                                     parameterSetPointerOut: &pointer, parameterSetSizeOut: &size,
                                                                     parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
                  let pointer, size > 0 else { return nil }
            return Data(bytes: pointer, count: size)
        }
        guard let sps = parameterSet(0), let pps = parameterSet(1), let codec = AVC.codecString(sps: sps) else { return }
        var avcC: Data?
        if let atoms = CMFormatDescriptionGetExtension(description, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms)
            as? [String: Any], let record = atoms["avcC"] as? Data, (try? AVC.parseAvcC(record)) != nil {
            avcC = record
        }
        if avcC == nil { avcC = AVC.makeAvcC(sps: sps, pps: pps) }
        guard let avcC else { return }
        let dimensions = CMVideoFormatDescriptionGetDimensions(description)
        decoderConfig = try? AVC.parseAvcC(avcC)
        let new = StreamFormat(codec: .h264, codecString: codec, width: Int(dimensions.width), height: Int(dimensions.height),
                               description: settings.annexB ? nil : avcC)
        if new != format { format = new }
    }
}
