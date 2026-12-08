import Foundation

/// Every numeric limit of the wire protocol and the policies around it (design sections 5.1, 5.2, 5.6).
///
/// One place, so the server, the tests and the documentation cannot drift apart.
public enum WireLimits {
    // MARK: HTTP (5.1)

    /// Largest request head, bytes. Above: `431`.
    public static let maxHTTPHead = 16384
    /// Largest request body, bytes. Above: `413`.
    public static let maxHTTPBody = 8192
    /// Largest `password` form value accepted by `POST /login`, bytes.
    public static let maxPasswordBytes = 1024

    /// Request head must be complete this long after its first byte.
    public static let headDeadline: TimeInterval = 5
    /// Request body must be complete this long after the head.
    public static let bodyDeadline: TimeInterval = 10
    /// A response write that makes no progress for this long closes the connection.
    public static let writeStallDeadline: TimeInterval = 30
    /// Idle keep-alive between requests, direct peers.
    public static let idleKeepAliveDirect: TimeInterval = 15
    /// Idle keep-alive between requests, trusted-proxy peers (longer than the proxy's own keep-alive).
    public static let idleKeepAliveProxy: TimeInterval = 150

    /// Connections in total.
    public static let maxConnections = 128
    /// Connections that have not yet carried a valid session cookie.
    public static let maxUnprovenConnections = 48
    /// Unproven connections per client key.
    public static let maxUnprovenPerClient = 8
    /// Simultaneous WebSocket clients (default of `--max-clients`).
    public static let maxWSClients = 4

    // MARK: WebSocket (5.2)

    /// Largest client message after reassembly, bytes. Enforced from the length header (1009).
    public static let maxClientMessage = 16384
    /// Deepest nesting of JSON containers in a client message. The protocol's messages are flat
    /// objects (depth 1); the margin is for unknown fields, which are tolerated. Deeper: `bad_msg`.
    public static let maxClientMessageNesting = 8
    /// Server ping period.
    public static let serverPingInterval: TimeInterval = 15
    /// A client that sent nothing for this long is closed.
    public static let clientSilenceTimeout: TimeInterval = 45
    /// More client messages than this in one second closes 1008.
    public static let maxMessagesPerSecond = 300
    /// The first message must be `hello` within this time.
    public static let helloDeadline: TimeInterval = 5
    /// This many `bad_msg` errors within `badMessageWindow` close 1008.
    public static let badMessageLimit = 3
    public static let badMessageWindow: TimeInterval = 10

    // MARK: Message field ranges (5.4)

    /// `text.s`, UTF-16 code units.
    public static let maxTextUnits = 4096
    /// `w.dx`, `w.dy` magnitude.
    public static let maxWheelDelta = 2000
    /// `k.vk` upper bound, inclusive.
    public static let maxVirtualKey = 127
    /// `set.fps`.
    public static let fpsRange = 5...60
    /// `set.kbps`.
    public static let kbpsRange = 200...20000
    /// `hello`/`set` viewport edge in CSS px. Zero (a collapsed or hidden frame) is accepted and
    /// stored as 1.
    public static let viewportRange = 0...32768
    /// `hello`/`set` device pixel ratio.
    public static let dprRange = 0.1...16.0
    /// `m.b`: the DOM `buttons` bitmask.
    public static let buttonsMaskRange = 0...31
    /// `mods` values accepted on the wire; masked to bits 0-3 afterwards.
    public static let modsRange = 0...255
    /// Click count after clamping.
    public static let clickCountRange = 1...3

    // MARK: Per-kind rates per connection (5.6)

    public static let rateMove = 120
    public static let rateWheel = 60
    public static let rateButton = 30
    public static let rateKey = 120
    public static let rateTextMessages = 30
    public static let rateTextUnits = 2000
    /// Deviation from the design text ("everything else 10/s"): a cumulative ack for every 2nd frame at
    /// 60 fps is 30 messages per second, so `ack` has its own lane. See docs/deviations.md.
    public static let rateAck = 120
    public static let rateOther = 10
    /// `idr`: at most one per second.
    public static let idrMinInterval: TimeInterval = 1
    /// `ua`: at most one per 30 s is expected; more are ignored without a note.
    public static let userActivityMinInterval: TimeInterval = 30
    /// `ctl take`: at most one per 10 s per session.
    public static let takeControlMinInterval: TimeInterval = 10
    /// `note` messages to one client per second.
    public static let maxNotesPerSecond = 2

    // MARK: Input queue (5.6, 9.1)

    public static let maxPendingInputJobs = 64
    public static let maxPendingTextUnits = 8192
    /// Pointer and key jobs older than this at dequeue are dropped.
    public static let inputJobTTL: TimeInterval = 1.5
    /// Text jobs older than this at dequeue are dropped.
    public static let textJobTTL: TimeInterval = 5
    /// This many overflows within `inputOverflowWindow` close 1008.
    public static let inputOverflowLimit = 3
    public static let inputOverflowWindow: TimeInterval = 10
    /// Text is delivered in chunks of at most this many UTF-16 units.
    public static let textChunkUnits = 16
    /// Held keys and buttons are released after this long without any message from the controller.
    public static let controllerSilenceRelease: TimeInterval = 10

    // MARK: Video delivery (5.6, 7.3)

    /// Geometries a connection can still refer to.
    public static let geometryHistory = 64
    /// JPEG frames allowed beyond the cumulative ack.
    public static let jpegAckWindow = 2
    /// H.264 backstop: pending bytes above which a client is stopped.
    public static let h264MaxPendingBytes = 512 * 1024
    /// Bytes that may wait to be written on one WebSocket. Frames stop at `h264MaxPendingBytes`
    /// plus the frame that crossed it; a connection above this limit is one whose peer does not
    /// read, and it is closed at once instead of after the write-stall deadline.
    public static let wsMaxPendingBytes = 8 * 1024 * 1024
    /// H.264 backstop: unacked frames above which a client is stopped.
    public static let h264MaxUnackedFrames = 45
    /// Flow-control resumptions: at most one per this interval.
    public static let flowResumeMinInterval: TimeInterval = 2
    /// Ring of send timestamps used for the ack-delay estimate.
    public static let ackDelayRing = 256

    // MARK: Transfer (docs/transfer.md T4.4)

    /// `--transfer-max-mb`: default and range, MiB. The upper bound keeps `Content-Length` within
    /// the 9 digits the HTTP parser accepts.
    public static let transferMaxMBDefault = 100
    public static let transferMaxMBRange = 1...900
    /// `--transfer-quota-mb`: default and upper bound, MiB.
    public static let transferQuotaMBDefault = 1024
    public static let transferQuotaMBMax = 102_400
    /// Free space that must remain on the volume beyond an upload's size, bytes.
    public static let transferFreeSpaceReserve = 1 << 30
    /// Uploads in progress per session and in total.
    public static let maxUploadsPerSession = 2
    public static let maxUploadsTotal = 4
    /// Downloads in progress.
    public static let maxDownloads = 2
    /// Bytes moved per step of an upload or download.
    public static let transferChunk = 65536
    /// A transfer must end within `transferDeadlineBase + size / transferChunk` seconds and may not
    /// stall for longer than `transferStallDeadline`.
    public static let transferDeadlineBase: TimeInterval = 30
    public static let transferStallDeadline: TimeInterval = 30
    /// An upload in progress refreshes its session's idle timer at most this often.
    public static let uploadActivityInterval: TimeInterval = 30
    /// Bytes read and discarded after an error answer to a request with a body, and for how long.
    public static let rejectedBodyDrainBytes = 1 << 20
    public static let rejectedBodyDrainTime: TimeInterval = 1
    /// Upload name, decoded UTF-8 bytes.
    public static let maxUploadNameBytes = 255
    /// Largest image upload and largest offered image, bytes.
    public static let maxTransferImageBytes = 33_554_432
    /// Largest decoded bitmap (width x height x 4 x bytes per component) Keyhole converts itself
    /// between PNG and TIFF. The size of the compressed file says nothing about it.
    public static let maxImageConvertBytes = 33_554_432
    /// Largest decoded bitmap of a pasted image. Between `maxImageConvertBytes` and this, only the
    /// PNG is written and the system offers the TIFF form to readers (T2.3, W3 and W4).
    public static let maxPasteImageDecodedBytes = 268_435_456
    /// `paste.ids`.
    public static let maxPasteIds = 16
    /// `paste`: at most one per this interval per connection.
    public static let pasteMinInterval: TimeInterval = 1
    /// Paste jobs older than this at dequeue are dropped.
    public static let pasteJobTTL: TimeInterval = 5
    /// How long a paste waits for the pasteboard lock.
    public static let pasteboardTakeDeadline: TimeInterval = 2
    /// Bounds of the saved pasteboard.
    public static let pasteboardSaveMaxItems = 64
    public static let pasteboardSaveMaxTypes = 64
    public static let pasteboardSaveMaxBytes = 33_554_432
    public static let pasteboardSaveDeadline: TimeInterval = 2
    /// The owner's clipboard is restored this long after the last internal Cmd+V.
    public static let pasteRestoreDelay: TimeInterval = 2
    /// How long the clipboard is watched after delivered input.
    public static let clipWindow: TimeInterval = 3
    public static let clipPollInterval: TimeInterval = 0.1
    public static let clipSettle: TimeInterval = 0.15
    /// Local hardware input this long before the last unchanged poll makes a change implausible.
    public static let clipLocalIdleMargin: TimeInterval = 1
    public static let clipReadDeadline: TimeInterval = 5
    public static let clipOpenDeadline: TimeInterval = 2
    /// `clip.s`, UTF-8 bytes.
    public static let maxClipTextBytes = 262_144
    public static let maxClipFiles = 16
    public static let clipTokenLifetime: TimeInterval = 300
    /// Offers per connection: one per second and this many per minute.
    public static let clipOfferMinInterval: TimeInterval = 1
    public static let clipOffersPerMinute = 20
    public static let maxBlockedOpens = 2
    public static let blockedPrefixMemory: TimeInterval = 600
    /// The access behaviour of the pasteboard is re-read at most this often.
    public static let pasteboardAccessRefresh: TimeInterval = 10
    public static let uploadRetention: TimeInterval = 86400
    public static let transferPruneInterval: TimeInterval = 3600
    public static let pastedGrace: TimeInterval = 600

    // MARK: Sessions (10.4)

    public static let maxSessions = 8
    public static let sessionAbsoluteLifetime: TimeInterval = 12 * 3600
    public static let sessionIdleTimeout: TimeInterval = 10 * 60
}
