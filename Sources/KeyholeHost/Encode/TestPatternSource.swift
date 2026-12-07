import Foundation
import CoreGraphics
import ImageIO
import KeyholeCore

/// A synthetic picture behind the hidden `--test-pattern` flag: the whole client path (login, `/ws`,
/// `config`, `geom`, binary frames, acks, drawing) can be exercised without Screen Recording
/// permission and without capturing anything. JPEG only.
///
/// The picture is 640 x 400 px at one pixel per point:
///
/// ```
/// +-----------+-----------+
/// |    red    |   green   |   each quadrant 320 x 192
/// +-----------+-----------+
/// |   blue    |   white   |
/// +-----------+-----------+
/// | dark strip, 16 px, with a yellow block that moves 8 px per frame |
/// +------------------------------------------------------------------+
/// ```
public final class TestPatternSource: FrameSource {
    public static let width = 640
    public static let height = 400
    public static let stripHeight = 16
    public static let blockWidth = 32
    public static let blockStep = 8

    /// sRGB colours of the quadrants, the strip and the moving block.
    public static let red: (UInt8, UInt8, UInt8) = (255, 0, 0)
    public static let green: (UInt8, UInt8, UInt8) = (0, 255, 0)
    public static let blue: (UInt8, UInt8, UInt8) = (0, 0, 255)
    public static let white: (UInt8, UInt8, UInt8) = (255, 255, 255)
    public static let strip: (UInt8, UInt8, UInt8) = (32, 32, 32)
    public static let block: (UInt8, UInt8, UInt8) = (255, 255, 0)

    private let queue = DispatchQueue(label: "dev.keyhole.pipeline")
    private let clock: any KeyholeClock
    private let fps: Int
    private let quality: Double
    private let state: Locked<SourceStatus>

    // Confined to `queue`.
    private weak var delegate: FrameSourceDelegate?
    private var timer: DispatchSourceTimer?
    private var index = 0
    private var stopped = false

    public init(clock: any KeyholeClock, fps: Int, quality: Double = 0.9) {
        self.clock = clock
        self.fps = max(1, min(fps, 30))
        self.quality = quality
        state = Locked(SourceStatus(target: .visible, session: .ok, capturePermitted: true, capture: .paused))
    }

    public var codecs: [VideoCodec] { [.jpeg] }
    public var status: SourceStatus { state.value }

    public func start(delegate: FrameSourceDelegate) {
        queue.async { self.delegate = delegate }
    }

    public func update(demand: FrameDemand) {
        queue.async {
            guard !self.stopped else { return }
            if demand.jpegClients > 0 {
                self.startTimer()
            } else {
                self.stopTimer()
            }
        }
    }

    public func requestKeyframe(codec: VideoCodec) {
        queue.async {
            // Every JPEG is a keyframe; a join or resume simply gets the next picture at once.
            guard !self.stopped, self.timer != nil else { return }
            self.emit()
        }
    }

    public func stop() {
        queue.async {
            self.stopped = true
            self.stopTimer()
        }
    }

    private func setCapture(_ capture: CaptureState) {
        let changed = state.withLock { status -> Bool in
            guard status.capture != capture else { return false }
            status.capture = capture
            return true
        }
        if changed { delegate?.frameSourceStatusDidChange(self) }
    }

    private func startTimer() {
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let interval = DispatchTimeInterval.microseconds(1_000_000 / fps)
        timer.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in self?.emit() }
        timer.resume()
        self.timer = timer
        setCapture(.running)
    }

    private func stopTimer() {
        timer?.cancel()
        timer = nil
        setCapture(.paused)
    }

    private func emit() {
        guard let delegate, let jpeg = TestPatternSource.render(index: index, quality: quality) else { return }
        index += 1
        let frame = EncodedFrame(
            format: .jpeg(width: TestPatternSource.width, height: TestPatternSource.height),
            flags: [.key],
            captureTsMs: clock.monotonicMs(),
            geometry: FrameGeometry(id: 1, stageOrigin: .zero,
                                    stageSize: CGSize(width: TestPatternSource.width, height: TestPatternSource.height), k: 1),
            payload: jpeg)
        delegate.frameSource(self, didProduce: frame)
    }

    /// The left edge of the moving block in frame `index`.
    public static func blockX(index: Int) -> Int {
        (index * blockStep) % (width - blockWidth)
    }

    /// Draws frame `index` and encodes it as JPEG. Pure; callable from any thread.
    public static func render(index: Int, quality: Double = 0.9) -> Data? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        func fill(_ color: (UInt8, UInt8, UInt8), _ rect: CGRect) {
            context.setFillColor(CGColor(srgbRed: CGFloat(color.0) / 255, green: CGFloat(color.1) / 255,
                                         blue: CGFloat(color.2) / 255, alpha: 1))
            context.fill(rect)
        }
        // CoreGraphics has its origin at the bottom left; the strip is the bottom of the picture.
        let strip = CGFloat(stripHeight)
        let halfW = CGFloat(width / 2)
        let halfH = CGFloat((height - stripHeight) / 2)
        fill(TestPatternSource.red, CGRect(x: 0, y: strip + halfH, width: halfW, height: halfH))
        fill(TestPatternSource.green, CGRect(x: halfW, y: strip + halfH, width: halfW, height: halfH))
        fill(TestPatternSource.blue, CGRect(x: 0, y: strip, width: halfW, height: halfH))
        fill(TestPatternSource.white, CGRect(x: halfW, y: strip, width: halfW, height: halfH))
        fill(TestPatternSource.strip, CGRect(x: 0, y: 0, width: CGFloat(width), height: strip))
        fill(TestPatternSource.block, CGRect(x: CGFloat(blockX(index: index)), y: 0, width: CGFloat(blockWidth), height: strip))

        guard let image = context.makeImage() else { return nil }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return out as Data
    }
}
