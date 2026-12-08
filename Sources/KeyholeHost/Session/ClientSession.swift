import Foundation
import CoreGraphics
import KeyholeCore

/// What a `ClientSession` needs from the connection under it. Implemented by `Peer`; unit tests use
/// a recording stand-in.
public protocol ClientTransport: AnyObject {
    var connectionID: ConnectionID { get }
    /// Bytes handed to the socket whose write has not completed.
    var pendingBytes: Int { get }
    func sendText(_ text: String)
    func sendBinary(_ data: Data)
    /// Sends a close frame, then closes the connection once it is flushed.
    func closeWebSocket(code: UInt16, reason: String)
}

/// Per-WebSocket state (design 3.2): role, codec, epoch, seq, flow, pause, viewport. Owned by the
/// `Hub` and touched on the `net` queue only.
public final class ClientSession {
    public let id: ConnectionID
    /// The login this connection belongs to (a copy taken at the upgrade).
    public let session: Session
    public let requestClass: RequestClass
    /// The canonical host text the browser addressed; not sent anywhere, kept for diagnostics.
    public let host: String
    let openedAt: TimeInterval
    var helloAt: TimeInterval?
    weak var transport: ClientTransport?

    // Set by `hello`.
    var hello: ClientMessage.Hello?
    var requestedCodec: VideoCodec = .jpeg
    /// The codec this client is actually served (the source may not produce the one it asked for).
    var codec: VideoCodec = .jpeg
    var vw = 1
    var vh = 1
    var dpr = 1.0
    var paused = false

    // Rates and notes.
    var validator = InputValidator()
    var notes = NoteThrottle()
    /// Input-queue overflows: the third within 10 s closes the connection.
    var overflows = SlidingWindowRate(limit: 2, window: 10)
    var lastUserActivityMark: TimeInterval?
    /// The last `paste` that passed the controller check (one per second, docs/transfer.md T4.2).
    var lastPasteAt: TimeInterval?
    var lastWindowResizeAt: TimeInterval?

    // Video delivery.
    /// Seq of the last binary message; the first frame is 1.
    var seq: UInt32 = 0
    var epoch: UInt16 = 0
    var format: StreamFormat?
    /// Geometry ids already announced with `geom`, oldest first (at most `WireLimits.geometryHistory`).
    var announcedGeometry: [UInt32] = []
    var firstStageOrigin: CGPoint?
    /// One cumulative ack window for the connection, across codec switches.
    var acks = AckWindow()
    var h264 = H264Flow()
    var framesSent = 0
    var framesSkipped = 0
    /// Ack-delay estimate of this client's H.264 stream (design 7.3).
    var ackDelay = AckDelayEstimator()
    /// The page asked for control (`hello role:"control"`, `ctl take`) and has not given it up or
    /// lost it to another client since. Such a connection inherits control when the controller of
    /// its own session goes away.
    var wantsControl = false
    var preview: PreviewWindow?
    var previewOwner: ControllerRef?
    var previewPending = false
    var previewRevision: UInt64 = 0
    var lastPreviewDigest: Data?
    var previewNextPoll: TimeInterval = 0
    var previewPollInterval: TimeInterval = 0.25

    func wakePreview() {
        previewPollInterval = 0.25
        previewNextPoll = 0
    }
    var previewGeom: UInt32 = 0
    var lastPreviewSize: CGSize?
    var previewRect: CGRect?
    var previewPermit: Locked<Bool>?
    var previewDown: (button: ClientMessage.Button, at: TimeInterval)?
    var previewGesturePending = false
    var listingPreviews = false
    var lastPreviewList = -Double.infinity
    /// `ackDelay.samples` at the last rate-adaptation step this client led.
    var ackSamplesFed: UInt64 = 0
    /// A frame for this client was skipped by flow control and nothing newer was sent since: its
    /// picture is behind. Cleared by the next frame that is sent.
    var stale = false
    var lastStaleRequest: TimeInterval = 0

    // Liveness.
    var lastMessageAt: TimeInterval
    var silenceReleased = false
    /// A close frame was sent or received; nothing more is sent or processed.
    var closing = false
    var lastState: ServerMessage.State?

    init(transport: ClientTransport, session: Session, requestClass: RequestClass, host: String, now: TimeInterval) {
        self.id = transport.connectionID
        self.transport = transport
        self.session = session
        self.requestClass = requestClass
        self.host = host
        self.openedAt = now
        self.lastMessageAt = now
    }

    /// The longest JPEG edge this client is sent: min(`--jpeg-max-edge`, viewport long edge x dpr)
    /// (design 7.2).
    func jpegSizeCap(maxEdge: Int) -> Int {
        let wanted = Int((Double(max(vw, vh)) * dpr).rounded(.up))
        return max(16, min(maxEdge, wanted))
    }

    func send(_ message: ServerMessage) {
        guard !closing else { return }
        transport?.sendText(message.json())
    }

    /// `true` once `hello` was accepted and while the connection is usable.
    var isActive: Bool { hello != nil && !closing }
}
