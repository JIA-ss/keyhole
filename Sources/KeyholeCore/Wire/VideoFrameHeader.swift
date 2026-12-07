import Foundation

/// Errors of the wire layer. `code` is the value sent in an `err` message.
public enum WireError: Error, Sendable, Equatable {
    /// The text is not a JSON object.
    case invalidJSON
    /// `t` is missing, not a string, or names no known message.
    case unknownType
    /// A field is missing, has the wrong type or fails a range check. The payload names the field
    /// (a compile-time constant, never client data).
    case badField(StaticString)
    /// A binary frame header could not be decoded.
    case badHeader

    public var code: String {
        switch self {
        case .unknownType: return "unknown_type"
        case .invalidJSON, .badField, .badHeader: return "bad_msg"
        }
    }

    /// Short human-readable text for the `msg` field of `err`. Contains no client data.
    public var message: String {
        switch self {
        case .invalidJSON: return "not a JSON object"
        case .unknownType: return "unknown message type"
        case .badField(let name): return "bad field: \(name)"
        case .badHeader: return "bad frame header"
        }
    }

    public static func == (lhs: WireError, rhs: WireError) -> Bool {
        switch (lhs, rhs) {
        case (.invalidJSON, .invalidJSON), (.unknownType, .unknownType), (.badHeader, .badHeader): return true
        case (.badField(let a), .badField(let b)): return "\(a)" == "\(b)"
        default: return false
        }
    }
}

/// Payload type of a binary video message (design 5.3, offset 0).
public enum VideoFrameType: UInt8, Sendable, Equatable {
    /// One H.264 access unit, AVCC (4-byte big-endian length before each NAL unit).
    case h264 = 0x01
    /// One full JPEG picture.
    case jpeg = 0x02
}

/// Flags of a binary video message (design 5.3, offset 1). Bits 3-7 are always zero.
public struct VideoFrameFlags: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    /// Keyframe (IDR for H.264; always set for JPEG).
    public static let key = VideoFrameFlags(rawValue: 1 << 0)
    /// Re-encode of unchanged content.
    public static let refresh = VideoFrameFlags(rawValue: 1 << 1)
    /// Part of the picture was blacked out.
    public static let masked = VideoFrameFlags(rawValue: 1 << 2)

    static let knownBits: UInt8 = 0b0000_0111
}

/// The 20-byte little-endian header in front of every video payload (design 5.3).
///
/// | Offset | Size | Field |
/// |---|---|---|
/// | 0 | 1 | type |
/// | 1 | 1 | flags |
/// | 2 | 2 | epoch (u16) |
/// | 4 | 4 | seq (u32) |
/// | 8 | 8 | captureTsMs (f64) |
/// | 16 | 4 | geomId (u32) |
public struct VideoFrameHeader: Sendable, Equatable {
    public static let byteCount = 20

    public var type: VideoFrameType
    public var flags: VideoFrameFlags
    /// The `config` this frame decodes under.
    public var epoch: UInt16
    /// Per connection, first frame 1, +1 per binary message, wraps.
    public var seq: UInt32
    /// Capture time of the content, server monotonic milliseconds.
    public var captureTsMs: Double
    /// The `geom` describing this frame.
    public var geomId: UInt32

    public init(type: VideoFrameType, flags: VideoFrameFlags, epoch: UInt16, seq: UInt32,
                captureTsMs: Double, geomId: UInt32) {
        self.type = type
        self.flags = flags
        self.epoch = epoch
        self.seq = seq
        self.captureTsMs = captureTsMs
        self.geomId = geomId
    }

    /// The 20 header bytes.
    public func encode() -> Data {
        var out = Data(capacity: Self.byteCount)
        out.append(type.rawValue)
        out.append(flags.rawValue & VideoFrameFlags.knownBits)
        Self.appendLE(epoch, to: &out)
        Self.appendLE(seq, to: &out)
        Self.appendLE(captureTsMs.isFinite ? captureTsMs.bitPattern : 0, to: &out)
        Self.appendLE(geomId, to: &out)
        return out
    }

    /// Header followed by `payload`: one complete binary message.
    public func message(payload: Data) -> Data {
        var out = encode()
        out.append(payload)
        return out
    }

    /// Decodes the first 20 bytes of `data`. Unknown types, reserved flag bits and non-finite
    /// timestamps are rejected.
    public static func decode(_ data: Data) throws(WireError) -> VideoFrameHeader {
        guard data.count >= byteCount else { throw .badHeader }
        let b = [UInt8](data.prefix(byteCount))
        guard let type = VideoFrameType(rawValue: b[0]) else { throw .badHeader }
        guard b[1] & ~VideoFrameFlags.knownBits == 0 else { throw .badHeader }
        let epoch = UInt16(b[2]) | UInt16(b[3]) << 8
        let seq = readLE32(b, 4)
        var bits: UInt64 = 0
        for i in 0..<8 { bits |= UInt64(b[8 + i]) << (8 * UInt64(i)) }
        let ts = Double(bitPattern: bits)
        guard ts.isFinite else { throw .badHeader }
        return VideoFrameHeader(type: type, flags: VideoFrameFlags(rawValue: b[1]), epoch: epoch, seq: seq,
                                captureTsMs: ts, geomId: readLE32(b, 16))
    }

    private static func readLE32(_ b: [UInt8], _ at: Int) -> UInt32 {
        UInt32(b[at]) | UInt32(b[at + 1]) << 8 | UInt32(b[at + 2]) << 16 | UInt32(b[at + 3]) << 24
    }

    private static func appendLE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var v = value.littleEndian
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }
}

/// Sequence-number arithmetic modulo 2^32 (frame `seq`, cumulative `ack`).
public enum SeqMath {
    /// `a - b` interpreted as a signed distance; positive when `a` is ahead of `b`.
    public static func distance(_ a: UInt32, _ b: UInt32) -> Int {
        Int(Int32(truncatingIfNeeded: a &- b))
    }

    /// `true` when `a` is at or before `b` in wrap-aware order.
    public static func lessOrEqual(_ a: UInt32, _ b: UInt32) -> Bool {
        distance(a, b) <= 0
    }
}
