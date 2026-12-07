import Foundation
import CryptoKit

/// RFC 6455 opcodes.
public enum WSOpcode: UInt8, Sendable, Equatable {
    case continuation = 0x0
    case text = 0x1
    case binary = 0x2
    case close = 0x8
    case ping = 0x9
    case pong = 0xA
}

/// Close codes used by Keyhole (design 5.2).
public enum WSCloseCode {
    public static let normal: UInt16 = 1000
    public static let goingAway: UInt16 = 1001
    public static let protocolError: UInt16 = 1002
    public static let unsupportedData: UInt16 = 1003
    public static let invalidPayload: UInt16 = 1007
    public static let policyViolation: UInt16 = 1008
    public static let messageTooBig: UInt16 = 1009
    /// Session expired, revoked, or the password changed.
    public static let sessionEnded: UInt16 = 4001
    /// Server shutdown.
    public static let shutdown: UInt16 = 4003
    /// Protocol version not supported.
    public static let versionUnsupported: UInt16 = 4004

    /// Codes a peer may legitimately send in a close frame (RFC 6455 section 7.4).
    public static func isValidOnWire(_ code: UInt16) -> Bool {
        switch code {
        case 1000...1003, 1007...1014, 3000...4999: return true
        default: return false
        }
    }
}

/// `Sec-WebSocket-Accept` for a `Sec-WebSocket-Key` (RFC 6455 section 4.2.2).
public func wsAcceptKey(_ key: String) -> String {
    let digest = Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
    return Data(digest).base64EncodedString()
}

/// The opening handshake (design 5.1).
public enum WSHandshake {
    public enum Failure: Error, Sendable, Equatable {
        /// Not a WebSocket upgrade request, wrong version or malformed key: `426`.
        case upgradeRequired
    }

    /// Checks `GET`, `Upgrade: websocket`, `Connection` containing `upgrade`,
    /// `Sec-WebSocket-Version: 13` and a 16-byte base64 key. Returns the accept value.
    public static func validate(_ request: HTTPRequest) -> Result<String, Failure> {
        guard request.method == .get,
              request.headers.hasToken("upgrade", "websocket"),
              request.headers.hasToken("connection", "upgrade"),
              request.headers["sec-websocket-version"] == "13",
              let key = request.headers["sec-websocket-key"],
              key.utf8.count == 24,
              let raw = Data(base64Encoded: key), raw.count == 16 else {
            return .failure(.upgradeRequired)
        }
        return .success(wsAcceptKey(key))
    }

    /// The `101` response. Extensions and subprotocols are never echoed, which declines them.
    public static func response(accept: String) -> Data {
        Data(("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
            + "Sec-WebSocket-Accept: \(accept)\r\n\r\n").utf8)
    }

    /// The `426` response for a failed handshake.
    public static func upgradeRequiredResponse() -> HTTPResponse {
        var r = HTTPResponse.text(426, "websocket upgrade required", close: true)
        r.add("Sec-WebSocket-Version", "13")
        r.add("Upgrade", "websocket")
        return r
    }
}

/// Builds frames. Server frames are unfragmented and unmasked; the masked form exists for tests and
/// for tools that act as a client.
public struct WSFrameEncoder: Sendable {
    public init() {}

    /// One complete frame.
    /// - Parameters:
    ///   - fin: final fragment. Server frames always use `true`.
    ///   - maskKey: when set, the payload is masked with it and the MASK bit is set (client frames).
    public static func frame(_ opcode: WSOpcode, _ payload: Data, fin: Bool = true, maskKey: [UInt8]? = nil) -> Data {
        var out = Data(capacity: payload.count + 14)
        out.append((fin ? 0x80 : 0x00) | opcode.rawValue)
        let maskBit: UInt8 = maskKey == nil ? 0x00 : 0x80
        let n = payload.count
        if n < 126 {
            out.append(maskBit | UInt8(n))
        } else if n <= 0xFFFF {
            out.append(maskBit | 126)
            out.append(UInt8(n >> 8))
            out.append(UInt8(n & 0xFF))
        } else {
            out.append(maskBit | 127)
            for shift in stride(from: 56, through: 0, by: -8) {
                out.append(UInt8((UInt64(n) >> UInt64(shift)) & 0xFF))
            }
        }
        if let maskKey {
            precondition(maskKey.count == 4, "mask key must be 4 bytes")
            out.append(contentsOf: maskKey)
            var i = 0
            for byte in payload {
                out.append(byte ^ maskKey[i & 3])
                i += 1
            }
        } else {
            out.append(payload)
        }
        return out
    }

    public static func text(_ string: String) -> Data {
        frame(.text, Data(string.utf8))
    }

    public static func binary(_ payload: Data) -> Data {
        frame(.binary, payload)
    }

    /// Control payloads are limited to 125 bytes; longer ones are truncated.
    public static func ping(_ payload: Data = Data()) -> Data {
        frame(.ping, payload.prefix(125))
    }

    public static func pong(_ payload: Data) -> Data {
        frame(.pong, payload.prefix(125))
    }

    /// A close frame. The reason is cut to fit 123 bytes without splitting a UTF-8 sequence.
    public static func close(code: UInt16, reason: String = "") -> Data {
        var payload = Data([UInt8(code >> 8), UInt8(code & 0xFF)])
        var reasonBytes = Array(reason.utf8)
        if reasonBytes.count > 123 {
            reasonBytes = Array(reasonBytes.prefix(123))
            while !reasonBytes.isEmpty, String(bytes: reasonBytes, encoding: .utf8) == nil { reasonBytes.removeLast() }
        }
        payload.append(contentsOf: reasonBytes)
        return frame(.close, payload)
    }
}

/// What the decoder found in the bytes fed so far.
public enum WSEvent: Sendable, Equatable {
    /// One complete text message (fragments reassembled, UTF-8 validated).
    case text(String)
    /// A ping; answer with a pong carrying the same payload.
    case ping(Data)
    case pong(Data)
    /// The peer's close frame. Echo `code` (or 1000 when absent), flush, then close TCP.
    case close(code: UInt16?, reason: String)
    /// A protocol violation. Send a close frame with `code`, flush, then close TCP.
    /// The decoder ignores everything after it.
    case violation(code: UInt16, reason: StaticString)

    public static func == (lhs: WSEvent, rhs: WSEvent) -> Bool {
        switch (lhs, rhs) {
        case (.text(let a), .text(let b)): return a == b
        case (.ping(let a), .ping(let b)): return a == b
        case (.pong(let a), .pong(let b)): return a == b
        case (.close(let a, let ar), .close(let b, let br)): return a == b && ar == br
        case (.violation(let a, _), .violation(let b, _)): return a == b
        default: return false
        }
    }
}

/// Incremental decoder for frames sent by a client (design 5.2).
///
/// A value type owned by exactly one connection object on one queue.
/// - Frames must be masked and have RSV bits zero (1002).
/// - The message cap is enforced from the length header, before the payload arrives (1009).
/// - Text must be valid UTF-8 (1007). Binary messages are refused (1003).
/// - Fragments are reassembled; control frames may interleave.
public struct WSFrameDecoder: Sendable {
    public let maxMessage: Int
    /// `false` only for tests and client-side tools that read server frames.
    public let requireMask: Bool

    private var buffer = Data()
    private var fragments: Data?
    private var finished = false

    public init(maxMessage: Int = WireLimits.maxClientMessage, requireMask: Bool = true) {
        self.maxMessage = maxMessage
        self.requireMask = requireMask
    }

    /// `true` after a close frame or a violation: no further events will be produced.
    public var isFinished: Bool { finished }

    /// Bytes buffered while waiting for the rest of a frame, plus reassembled fragments.
    public var bufferedCount: Int { buffer.count + (fragments?.count ?? 0) }

    public mutating func feed(_ data: Data) -> [WSEvent] {
        guard !finished else { return [] }
        buffer.append(data)
        var events: [WSEvent] = []
        var offset = 0
        let bytes = [UInt8](buffer)
        let count = bytes.count

        func stop(_ code: UInt16, _ reason: StaticString) {
            events.append(.violation(code: code, reason: reason))
        }

        parse: while true {
            guard count - offset >= 2 else { break }
            let b0 = bytes[offset], b1 = bytes[offset + 1]
            let fin = b0 & 0x80 != 0
            let opcodeRaw = b0 & 0x0F
            let masked = b1 & 0x80 != 0
            var length = UInt64(b1 & 0x7F)
            var headerSize = 2

            if b0 & 0x70 != 0 { stop(WSCloseCode.protocolError, "rsv bits"); finished = true; break }
            guard let opcode = WSOpcode(rawValue: opcodeRaw) else {
                stop(WSCloseCode.protocolError, "unknown opcode"); finished = true; break
            }
            if requireMask, !masked { stop(WSCloseCode.protocolError, "unmasked frame"); finished = true; break }
            let isControl = opcodeRaw >= 0x8
            if isControl, !fin || length > 125 {
                stop(WSCloseCode.protocolError, "bad control frame"); finished = true; break
            }

            if length == 126 {
                guard count - offset >= 4 else { break }
                length = UInt64(bytes[offset + 2]) << 8 | UInt64(bytes[offset + 3])
                headerSize = 4
                if length < 126 { stop(WSCloseCode.protocolError, "non-minimal length"); finished = true; break }
            } else if length == 127 {
                guard count - offset >= 10 else { break }
                length = 0
                for i in 0..<8 { length = length << 8 | UInt64(bytes[offset + 2 + i]) }
                headerSize = 10
                if length >> 63 != 0 || length <= 0xFFFF {
                    stop(WSCloseCode.protocolError, "bad 64-bit length"); finished = true; break
                }
            }

            // Sequencing errors are decided from the header alone.
            switch opcode {
            case .binary:
                stop(WSCloseCode.unsupportedData, "binary not accepted"); finished = true; break parse
            case .text:
                if fragments != nil { stop(WSCloseCode.protocolError, "expected continuation"); finished = true; break parse }
            case .continuation:
                if fragments == nil { stop(WSCloseCode.protocolError, "unexpected continuation"); finished = true; break parse }
            case .close, .ping, .pong:
                break
            }

            // Size cap from the declared length, including what is already reassembled.
            if !isControl {
                let already = UInt64(fragments?.count ?? 0)
                if length > UInt64(maxMessage) || already + length > UInt64(maxMessage) {
                    stop(WSCloseCode.messageTooBig, "message too big"); finished = true; break
                }
            }

            let maskSize = masked ? 4 : 0
            let total = headerSize + maskSize + Int(length)
            guard count - offset >= total else { break }

            let payloadStart = offset + headerSize + maskSize
            var payload = Data(bytes[payloadStart..<(payloadStart + Int(length))])
            if masked {
                let keyStart = offset + headerSize
                let key = [bytes[keyStart], bytes[keyStart + 1], bytes[keyStart + 2], bytes[keyStart + 3]]
                payload.withUnsafeMutableBytes { raw in
                    for i in 0..<raw.count { raw[i] ^= key[i & 3] }
                }
            }
            offset += total

            switch opcode {
            case .ping:
                events.append(.ping(payload))
            case .pong:
                events.append(.pong(payload))
            case .close:
                finished = true
                if payload.isEmpty {
                    events.append(.close(code: nil, reason: ""))
                } else if payload.count == 1 {
                    stop(WSCloseCode.protocolError, "bad close payload")
                } else {
                    let p = [UInt8](payload)
                    let code = UInt16(p[0]) << 8 | UInt16(p[1])
                    if !WSCloseCode.isValidOnWire(code) {
                        stop(WSCloseCode.protocolError, "bad close code")
                    } else if let reason = String(validatingUTF8Bytes: Array(p.dropFirst(2))) {
                        events.append(.close(code: code, reason: reason))
                    } else {
                        stop(WSCloseCode.invalidPayload, "close reason not utf-8")
                    }
                }
                break parse
            case .text:
                if fin {
                    guard let s = String(validatingUTF8Bytes: [UInt8](payload)) else {
                        stop(WSCloseCode.invalidPayload, "invalid utf-8"); finished = true; break parse
                    }
                    events.append(.text(s))
                } else {
                    fragments = payload
                }
            case .continuation:
                fragments?.append(payload)
                if fin {
                    let whole = [UInt8](fragments ?? Data())
                    fragments = nil
                    guard let s = String(validatingUTF8Bytes: whole) else {
                        stop(WSCloseCode.invalidPayload, "invalid utf-8"); finished = true; break parse
                    }
                    events.append(.text(s))
                }
            case .binary:
                break
            }
        }

        if finished {
            buffer = Data()
            fragments = nil
        } else if offset > 0 {
            buffer = Data(bytes[offset...])
        }
        return events
    }
}
