import Foundation
import CoreGraphics
import KeyholeCore

/// What the stream looks like to a decoder. A change of any field starts a new `config` epoch for the
/// clients that receive it (design 5.3, 5.5).
public struct StreamFormat: Sendable, Equatable {
    public var codec: VideoCodec
    /// `config.codec`: `jpeg` or `avc1.XXXXXX`.
    public var codecString: String
    /// Coded picture size in pixels.
    public var width: Int
    public var height: Int
    /// avcC bytes for H.264; `nil` for JPEG.
    public var description: Data?

    public init(codec: VideoCodec, codecString: String, width: Int, height: Int, description: Data? = nil) {
        self.codec = codec
        self.codecString = codecString
        self.width = width
        self.height = height
        self.description = description
    }

    public static func jpeg(width: Int, height: Int) -> StreamFormat {
        StreamFormat(codec: .jpeg, codecString: "jpeg", width: width, height: height)
    }
}

/// The geometry a frame was captured under, reduced to what the Hub needs for `geom` messages.
///
/// `id` is allocated by whoever produces frames (the pipeline's `GeomKey` table): a different id means
/// a different stage, scale or window arrangement. The absolute `stageOrigin` never leaves the
/// process; clients get it relative to the first stage of their connection.
public struct FrameGeometry: Sendable, Equatable {
    public var id: UInt32
    /// Global CoreGraphics points.
    public var stageOrigin: CGPoint
    /// Points.
    public var stageSize: CGSize
    /// Output pixels per point.
    public var k: Double

    public init(id: UInt32, stageOrigin: CGPoint, stageSize: CGSize, k: Double) {
        self.id = id
        self.stageOrigin = stageOrigin
        self.stageSize = stageSize
        self.k = k
    }
}

/// One encoded picture, ready to be put behind a 20-byte header.
public struct EncodedFrame: Sendable {
    public var format: StreamFormat
    /// `key`, `refresh`, `masked`. JPEG frames always carry `key`.
    public var flags: VideoFrameFlags
    /// Capture time of the content, server monotonic milliseconds.
    public var captureTsMs: Double
    public var geometry: FrameGeometry
    public var payload: Data
    /// JPEG only: the longest-edge cap this picture was encoded for. `nil` means "for every client of
    /// this codec". With a value, only clients whose own cap equals it receive the frame (design 7.2:
    /// one encode per frame per distinct size cap).
    public var sizeCap: Int?

    public init(format: StreamFormat, flags: VideoFrameFlags, captureTsMs: Double, geometry: FrameGeometry,
                payload: Data, sizeCap: Int? = nil) {
        self.format = format
        self.flags = flags
        self.captureTsMs = captureTsMs
        self.geometry = geometry
        self.payload = payload
        self.sizeCap = sizeCap
    }
}

/// What a frame source knows about the target and the capture; becomes part of `state`.
public struct SourceStatus: Sendable, Equatable {
    public var target: TargetState
    public var session: HostSessionState
    /// `perm.capture`.
    public var capturePermitted: Bool
    public var capture: CaptureState

    public init(target: TargetState, session: HostSessionState, capturePermitted: Bool, capture: CaptureState) {
        self.target = target
        self.session = session
        self.capturePermitted = capturePermitted
        self.capture = capture
    }
}

/// What the connected clients currently need, aggregated by the Hub. The source starts producing with
/// the first unpaused client and stops with the last (design 7.3, 11).
public struct FrameDemand: Sendable, Equatable {
    /// Unpaused clients per codec.
    public var jpegClients = 0
    public var h264Clients = 0
    public var audioRequested = false
    /// Distinct longest-edge caps of the unpaused JPEG clients, ascending.
    public var jpegSizeCaps: [Int] = []
    /// Controller settings, already clamped to the owner's ceilings.
    public var fps: Int
    public var kbps: Int?
    public var scale: ScaleMode
    /// Viewport of the controller (or of the only client) in CSS px and its device pixel ratio.
    public var viewport: (vw: Int, vh: Int, dpr: Double)?

    public init(fps: Int, kbps: Int? = nil, scale: ScaleMode = .auto) {
        self.fps = fps
        self.kbps = kbps
        self.scale = scale
    }

    /// Nobody is watching: capture and encoding stop.
    public var isIdle: Bool { jpegClients + h264Clients == 0 }

    public static func == (lhs: FrameDemand, rhs: FrameDemand) -> Bool {
        lhs.jpegClients == rhs.jpegClients && lhs.h264Clients == rhs.h264Clients && lhs.jpegSizeCaps == rhs.jpegSizeCaps
            && lhs.fps == rhs.fps && lhs.kbps == rhs.kbps && lhs.scale == rhs.scale && lhs.audioRequested == rhs.audioRequested
            && lhs.viewport?.vw == rhs.viewport?.vw && lhs.viewport?.vh == rhs.viewport?.vh
            && lhs.viewport?.dpr == rhs.viewport?.dpr
    }
}

/// Receives what a `FrameSource` produces. Both methods may be called on any queue.
public protocol FrameSourceDelegate: AnyObject {
    func frameSource(_ source: FrameSource, didProduce frame: EncodedFrame)
    func frameSource(_ source: FrameSource, audio packet: Data, capturedAt: TimeInterval, generation: Int)
    /// `status` changed; the Hub re-reads it and broadcasts `state`.
    func frameSourceStatusDidChange(_ source: FrameSource)
}

public extension FrameSourceDelegate {
    func frameSource(_ source: FrameSource, audio packet: Data, capturedAt: TimeInterval, generation: Int) {}
}

/// Where encoded pictures come from: `CaptureSource` (the real capture pipeline), the built-in
/// `TestPatternSource` behind `--test-pattern`, and `UnavailableFrameSource`.
///
/// Every method is called on the `net` queue and must return quickly; the source does its work on its
/// own queue and reports back through the delegate.
public protocol FrameSource: AnyObject {
    /// Only a target-filtered source may offer audio. A replaced capture has a new generation.
    var audioGeneration: Int? { get }
    func canDeliverAudio(generation: Int) -> Bool
    /// The codecs this source can produce. A client asking for another one is served the first entry.
    var codecs: [VideoCodec] { get }
    /// Thread-safe.
    var status: SourceStatus { get }
    func start(delegate: FrameSourceDelegate)
    /// The aggregated needs changed. An idle demand stops production.
    func update(demand: FrameDemand)
    /// A client joined, resumed, asked for `idr` or needs a keyframe to recover: produce a keyframe of
    /// `codec` soon, from the newest content.
    func requestKeyframe(codec: VideoCodec)
    func stop()
    /// One step of rate adaptation (design 7.3), called every 500 ms while an H.264 client is
    /// connected: the ack-delay estimate of the controller (or of the best client when nobody
    /// controls) and its number of unacknowledged frames.
    func flowFeedback(ewmaMs: Double?, unacked: Int)
    /// Counters for `/api/test/stats` and diagnostics; `nil` when the source has none.
    var debugStats: JSONValue? { get }
    /// `POST /api/test/source?do=<name>` (`--test-hooks` only): makes the source do something a test
    /// cannot bring about from outside. False for a name the source does not know.
    func testCommand(_ name: String) -> Bool
}

extension FrameSource {
    public var audioGeneration: Int? { nil }
    public func canDeliverAudio(generation: Int) -> Bool { audioGeneration == generation }
    public func flowFeedback(ewmaMs: Double?, unacked: Int) {}
    public var debugStats: JSONValue? { nil }
    public func testCommand(_ name: String) -> Bool { false }
}

/// The source of a build or a run that has no capture: produces nothing and says so in `state`.
public final class UnavailableFrameSource: FrameSource {
    private let capturePermitted: Bool

    public init(capturePermitted: Bool) {
        self.capturePermitted = capturePermitted
    }

    public var codecs: [VideoCodec] { [.jpeg] }
    public var status: SourceStatus {
        SourceStatus(target: .visible, session: .ok, capturePermitted: capturePermitted, capture: .failed)
    }
    public func start(delegate: FrameSourceDelegate) {}
    public func update(demand: FrameDemand) {}
    public func requestKeyframe(codec: VideoCodec) {}
    public func stop() {}
}
