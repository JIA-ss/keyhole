import XCTest
import CoreGraphics
import KeyholeCore
@testable import KeyholeHost

/// Shared stand-ins for the Host tests. Nothing here opens a window, captures a screen or posts an
/// event.
enum Fixtures {
    static let password = "correct horse battery"
    static let lanPassword = "another long password"

    /// A configuration as `serve` would resolve it from these arguments.
    static func config(_ arguments: [String] = [], file: StaticString = #filePath, line: UInt = #line) -> Config {
        do {
            let parsed = try ArgParser.parse(["serve", "--target", "dev.keyhole.fixture"] + arguments)
            return try Config.load(flags: parsed.flags, environment: [:]) { _ in nil }
        } catch {
            XCTFail("configuration refused: \(error)", file: file, line: line)
            return Config(target: "dev.keyhole.fixture")
        }
    }

    /// Password records with few iterations, so that tests do not spend their time in PBKDF2.
    static func auth(lan: Bool = false) -> AuthFile {
        AuthFile(main: PasswordHash.makeRecord(password: password, iterations: 1000),
                 lan: lan ? PasswordHash.makeRecord(password: lanPassword, iterations: 1000) : nil)
    }

    /// Records that `auth.json` accepts: the file format refuses fewer iterations than this.
    static func storedAuth(lan: Bool = false) -> AuthFile {
        AuthFile(main: PasswordHash.makeRecord(password: password, iterations: PasswordHash.minimumStoredIterations),
                 lan: lan ? PasswordHash.makeRecord(password: lanPassword, iterations: PasswordHash.minimumStoredIterations) : nil)
    }

    /// One parsed request from its raw text.
    static func request(_ text: String, file: StaticString = #filePath, line: UInt = #line) -> HTTPRequest {
        var parser = HTTPRequestParser()
        if case .request(let request) = parser.feed(Data(text.utf8)) { return request }
        XCTFail("request did not parse", file: file, line: line)
        fatalError("unparsable test request")
    }

    static func get(_ path: String, host: String = "127.0.0.1:8787", headers: [String] = []) -> HTTPRequest {
        request((["GET \(path) HTTP/1.1", "Host: \(host)"] + headers).joined(separator: "\r\n") + "\r\n\r\n")
    }

    static func post(_ path: String, body: String, host: String = "127.0.0.1:8787",
                     origin: String? = "http://127.0.0.1:8787", headers: [String] = []) -> HTTPRequest {
        var lines = ["POST \(path) HTTP/1.1", "Host: \(host)", "Content-Type: application/x-www-form-urlencoded",
                     "Content-Length: \(body.utf8.count)"]
        if let origin { lines.append("Origin: \(origin)") }
        return request((lines + headers).joined(separator: "\r\n") + "\r\n\r\n" + body)
    }

    /// A scratch directory that is removed when the test ends.
    static func temporaryDirectory(_ test: XCTestCase) -> String {
        let path = NSTemporaryDirectory() + "keyhole-test-" + UUID().uuidString
        test.addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        return path
    }
}

extension HTTPResponse {
    func values(of name: String) -> [String] {
        headers.filter { $0.name.lowercased() == name.lowercased() }.map(\.value)
    }

    func value(of name: String) -> String? { values(of: name).first }

    var text: String { String(decoding: body, as: UTF8.self) }
}

/// Records what the Hub sends to one WebSocket.
final class FakeTransport: ClientTransport {
    let connectionID: ConnectionID
    var pendingBytes = 0
    var texts: [String] = []
    var binaries: [Data] = []
    var closed: (code: UInt16, reason: String)?

    init(id: ConnectionID) { connectionID = id }

    func sendText(_ text: String) { texts.append(text) }
    func sendBinary(_ data: Data) { binaries.append(data) }
    func closeWebSocket(code: UInt16, reason: String) { closed = (code, reason) }

    /// The JSON messages of type `t`, in order.
    func messages(_ type: String) -> [[String: Any]] {
        texts.compactMap { text in
            guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                  object["t"] as? String == type else { return nil }
            return object
        }
    }

    var types: [String] {
        texts.compactMap { text in
            (try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])?["t"] as? String
        }
    }
}

/// A frame source that produces what the test tells it to.
final class FakeSource: FrameSource {
    var previewCandidates: [PreviewWindow] = []
    var codecs: [VideoCodec] = [.jpeg]
    var currentStatus = SourceStatus(target: .visible, session: .ok, capturePermitted: true, capture: .running)
    var demands: [FrameDemand] = []
    var keyframeRequests: [VideoCodec] = []
    var stopped = false

    var status: SourceStatus { currentStatus }
    func start(delegate: FrameSourceDelegate) {}
    func update(demand: FrameDemand) { demands.append(demand) }
    func requestKeyframe(codec: VideoCodec) { keyframeRequests.append(codec) }
    func stop() { stopped = true }
    var feedback: [(delay: Double?, unacked: Int)] = []
    func flowFeedback(ewmaMs: Double?, unacked: Int) { feedback.append((ewmaMs, unacked)) }

    static func jpegFrame(geometry id: UInt32 = 1, origin: CGPoint = .zero, payload: [UInt8] = [0xFF, 0xD8, 0xFF, 0xD9],
                          width: Int = 640, height: Int = 400) -> EncodedFrame {
        EncodedFrame(format: .jpeg(width: width, height: height), flags: [.key], captureTsMs: 1234,
                     geometry: FrameGeometry(id: id, stageOrigin: origin, stageSize: CGSize(width: width, height: height), k: 1),
                     payload: Data(payload))
    }
}

/// The connection table of a router test.
final class FakeGate: AdmissionGate {
    var admission = ConnectionAdmission(limits: ConnectionAdmission.Limits())
    var evicted: [ConnectionID] = []
    func evict(_ id: ConnectionID) { evicted.append(id) }
}

/// A Hub with a manual clock, a fake source and a recording sink.
final class HubHarness {
    let clock = ManualClock()
    let queue = DispatchQueue(label: "dev.keyhole.test.net")
    let source = FakeSource()
    let sink: RecordingInputSink?
    let auth: AuthState
    let hub: Hub
    let auditSink = MemorySink()
    let config: Config
    private var nextConnection: ConnectionID = 1

    init(_ arguments: [String] = [], withSink: Bool = true, lan: Bool = false, inputOverride: InputSink? = nil) {
        config = Fixtures.config(arguments)
        sink = withSink ? RecordingInputSink(allowTakeover: config.allowTakeover) : nil
        auth = AuthState(auth: Fixtures.auth(lan: lan), sessions: config.sessionStore(),
                         deviceKey: [UInt8](repeating: 7, count: DeviceCookie.keyBytes))
        hub = Hub(config: config, queue: queue, clock: clock, auth: auth, source: source, sink: inputOverride ?? sink, log: .disabled,
                  audit: AuditLog(sink: auditSink, clock: clock), target: ServerMessage.Target(name: "Fixture", bundle: "dev.keyhole.fixture"))
        hub.start()
    }

    func session(_ requestClass: RequestClass = .loopback) -> Session {
        auth.sessions.create(requestClass: requestClass, clientKey: ClientKey(PeerAddress("127.0.0.1")!), now: clock.monotonic()).session
    }

    /// Attaches a new WebSocket; with `hello`, also sends the client hello.
    func connect(_ requestClass: RequestClass = .loopback, session: Session? = nil, role: String = "control",
                 codec: String = "jpeg", hello: Bool = true) -> (client: ClientSession, transport: FakeTransport) {
        let transport = FakeTransport(id: nextConnection)
        nextConnection += 1
        let client = hub.attach(transport: transport, session: session ?? self.session(requestClass),
                                requestClass: requestClass, host: "127.0.0.1:8787")
        if hello {
            hub.received(text: #"{"t":"hello","v":1,"codec":"\#(codec)","role":"\#(role)","dpr":2,"vw":800,"vh":600}"#, from: client)
        }
        return (client, transport)
    }

    var auditEvents: [String] {
        auditSink.lines.compactMap { line in
            (try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])?["ev"] as? String
        }
    }
}
