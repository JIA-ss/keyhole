import Foundation

/// H.264 helpers that need no codec framework: codec string, avcC, AVCC <-> Annex B, SPS dimensions.
public enum AVC {
    public enum ParseError: Error, Sendable, Equatable {
        case truncated
        case badVersion
        case badLengthSize
        case noParameterSets
        case notSPS
        case unsupported
    }

    /// Decoder configuration record (ISO/IEC 14496-15, `avcC`).
    public struct DecoderConfig: Sendable, Equatable {
        public var profile: UInt8
        public var compatibility: UInt8
        public var level: UInt8
        /// Bytes of the NAL length prefix: 1, 2 or 4.
        public var nalLengthSize: Int
        public var sps: [Data]
        public var pps: [Data]

        /// `avc1.PPCCLL`, from the record's own profile bytes.
        public var codecString: String {
            String(format: "avc1.%02X%02X%02X", profile, compatibility, level)
        }
    }

    public static let startCode = Data([0, 0, 0, 1])

    /// `avc1.` + SPS bytes 1-3 in upper-case hex, as WebCodecs expects (`avc1.640028`).
    public static func codecString(sps: Data) -> String? {
        let b = [UInt8](sps.prefix(4))
        guard b.count == 4, b[0] & 0x1F == 7 else { return nil }
        return String(format: "avc1.%02X%02X%02X", b[1], b[2], b[3])
    }

    /// Parses an `avcC` record.
    public static func parseAvcC(_ data: Data) throws(ParseError) -> DecoderConfig {
        let b = [UInt8](data)
        guard b.count >= 7 else { throw .truncated }
        guard b[0] == 1 else { throw .badVersion }
        let lengthSize = Int(b[4] & 0x03) + 1
        guard lengthSize != 3 else { throw .badLengthSize }
        var offset = 5

        func readSets(count: Int) throws(ParseError) -> [Data] {
            var sets: [Data] = []
            for _ in 0..<count {
                guard offset + 2 <= b.count else { throw .truncated }
                let n = Int(b[offset]) << 8 | Int(b[offset + 1])
                offset += 2
                guard n > 0, offset + n <= b.count else { throw .truncated }
                sets.append(Data(b[offset..<(offset + n)]))
                offset += n
            }
            return sets
        }

        let spsCount = Int(b[offset] & 0x1F)
        offset += 1
        let sps = try readSets(count: spsCount)
        guard offset < b.count else { throw .truncated }
        let ppsCount = Int(b[offset])
        offset += 1
        let pps = try readSets(count: ppsCount)
        guard !sps.isEmpty, !pps.isEmpty else { throw .noParameterSets }
        // High-profile records may continue with chroma format and bit depth bytes; they are ignored.
        return DecoderConfig(profile: b[1], compatibility: b[2], level: b[3], nalLengthSize: lengthSize, sps: sps, pps: pps)
    }

    /// Builds a minimal `avcC` record (4-byte NAL lengths) from one SPS and one PPS.
    public static func makeAvcC(sps: Data, pps: Data) -> Data? {
        let s = [UInt8](sps), p = [UInt8](pps)
        guard s.count >= 4, s.count <= 0xFFFF, !p.isEmpty, p.count <= 0xFFFF, s[0] & 0x1F == 7 else { return nil }
        var out = Data([1, s[1], s[2], s[3], 0xFF, 0xE1])
        out.append(contentsOf: [UInt8(s.count >> 8), UInt8(s.count & 0xFF)])
        out.append(contentsOf: s)
        out.append(1)
        out.append(contentsOf: [UInt8(p.count >> 8), UInt8(p.count & 0xFF)])
        out.append(contentsOf: p)
        return out
    }

    /// Splits an AVCC access unit into its NAL units. Returns `nil` when a length runs past the end.
    public static func nalUnits(avcc: Data, nalLengthSize: Int = 4) -> [Data]? {
        guard nalLengthSize == 1 || nalLengthSize == 2 || nalLengthSize == 4 else { return nil }
        let b = [UInt8](avcc)
        var units: [Data] = []
        var offset = 0
        while offset < b.count {
            guard offset + nalLengthSize <= b.count else { return nil }
            var n = 0
            for i in 0..<nalLengthSize { n = n << 8 | Int(b[offset + i]) }
            offset += nalLengthSize
            guard n > 0, offset + n <= b.count else { return nil }
            units.append(Data(b[offset..<(offset + n)]))
            offset += n
        }
        return units
    }

    /// `true` when the access unit contains an IDR slice (NAL type 5).
    public static func containsIDR(avcc: Data, nalLengthSize: Int = 4) -> Bool {
        guard let units = nalUnits(avcc: avcc, nalLengthSize: nalLengthSize) else { return false }
        return units.contains { ($0.first ?? 0) & 0x1F == 5 }
    }

    /// Converts an AVCC access unit to Annex B (the `--annexb` debug switch). With `config`, the
    /// parameter sets are written in front, as a decoder needs on keyframes.
    public static func annexB(avcc: Data, nalLengthSize: Int = 4, prepending config: DecoderConfig? = nil) -> Data? {
        guard let units = nalUnits(avcc: avcc, nalLengthSize: nalLengthSize) else { return nil }
        var out = Data(capacity: avcc.count + 64)
        if let config {
            for set in config.sps + config.pps {
                out.append(startCode)
                out.append(set)
            }
        }
        for unit in units {
            out.append(startCode)
            out.append(unit)
        }
        return out
    }

    /// Converts an Annex B stream (3- or 4-byte start codes) to AVCC with 4-byte lengths.
    public static func avcc(annexB data: Data) -> Data {
        let b = [UInt8](data)
        var starts: [(nal: Int, code: Int)] = []
        var i = 0
        while i + 3 <= b.count {
            if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
                let codeStart = (i > 0 && b[i - 1] == 0) ? i - 1 : i
                starts.append((i + 3, codeStart))
                i += 3
            } else {
                i += 1
            }
        }
        var out = Data(capacity: b.count + 16)
        for (index, start) in starts.enumerated() {
            let end = index + 1 < starts.count ? starts[index + 1].code : b.count
            let n = end - start.nal
            guard n > 0 else { continue }
            out.append(contentsOf: [UInt8((n >> 24) & 0xFF), UInt8((n >> 16) & 0xFF), UInt8((n >> 8) & 0xFF), UInt8(n & 0xFF)])
            out.append(contentsOf: b[start.nal..<end])
        }
        return out
    }

    /// What the SPS says about the picture.
    public struct SPSInfo: Sendable, Equatable {
        public var profile: UInt8
        public var compatibility: UInt8
        public var level: UInt8
        /// Display size after cropping, pixels.
        public var width: Int
        public var height: Int
    }

    /// Parses a sequence parameter set far enough to learn the cropped picture size.
    public static func parseSPS(_ sps: Data) throws(ParseError) -> SPSInfo {
        let raw = [UInt8](sps)
        guard raw.count >= 4 else { throw .truncated }
        guard raw[0] & 0x1F == 7 else { throw .notSPS }
        // Remove emulation prevention bytes (00 00 03 -> 00 00).
        var rbsp: [UInt8] = []
        rbsp.reserveCapacity(raw.count)
        var zeros = 0
        for byte in raw.dropFirst() {
            if zeros >= 2, byte == 3 {
                zeros = 0
                continue
            }
            rbsp.append(byte)
            zeros = byte == 0 ? zeros + 1 : 0
        }
        var r = BitReader(rbsp)
        let profile = UInt8(try r.bits(8))
        let compatibility = UInt8(try r.bits(8))
        let level = UInt8(try r.bits(8))
        _ = try r.ue() // seq_parameter_set_id
        var chromaFormat = 1
        var separateColourPlane = false
        if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(Int(profile)) {
            chromaFormat = try r.ue()
            if chromaFormat == 3 { separateColourPlane = try r.bits(1) == 1 }
            _ = try r.ue() // bit_depth_luma_minus8
            _ = try r.ue() // bit_depth_chroma_minus8
            _ = try r.bits(1) // qpprime_y_zero_transform_bypass_flag
            if try r.bits(1) == 1 { // seq_scaling_matrix_present_flag
                let lists = chromaFormat != 3 ? 8 : 12
                for index in 0..<lists {
                    let present = try r.bits(1)
                    if present == 0 { continue }
                    var last = 8, next = 8
                    for _ in 0..<(index < 6 ? 16 : 64) {
                        if next != 0 {
                            let delta = try r.se()
                            next = (((last + delta) % 256) + 256) % 256
                        }
                        last = next == 0 ? last : next
                    }
                }
            }
        }
        _ = try r.ue() // log2_max_frame_num_minus4
        let pocType = try r.ue()
        if pocType == 0 {
            _ = try r.ue()
        } else if pocType == 1 {
            _ = try r.bits(1)
            _ = try r.se()
            _ = try r.se()
            let cycle = try r.ue()
            guard cycle <= 255 else { throw .unsupported }
            for _ in 0..<cycle { _ = try r.se() }
        }
        _ = try r.ue() // max_num_ref_frames
        _ = try r.bits(1) // gaps_in_frame_num_value_allowed_flag
        let widthMbs = try r.ue() + 1
        let heightMapUnits = try r.ue() + 1
        let frameMbsOnly = try r.bits(1)
        if frameMbsOnly == 0 { _ = try r.bits(1) } // mb_adaptive_frame_field_flag
        _ = try r.bits(1) // direct_8x8_inference_flag
        var cropLeft = 0, cropRight = 0, cropTop = 0, cropBottom = 0
        if try r.bits(1) == 1 {
            cropLeft = try r.ue()
            cropRight = try r.ue()
            cropTop = try r.ue()
            cropBottom = try r.ue()
        }
        let chromaArrayType = separateColourPlane ? 0 : chromaFormat
        let subWidthC = (chromaArrayType == 1 || chromaArrayType == 2) ? 2 : 1
        let subHeightC = chromaArrayType == 1 ? 2 : 1
        let cropUnitX = chromaArrayType == 0 ? 1 : subWidthC
        let cropUnitY = (chromaArrayType == 0 ? 1 : subHeightC) * (2 - frameMbsOnly)
        guard widthMbs <= 4096, heightMapUnits <= 4096 else { throw .unsupported }
        let width = widthMbs * 16 - cropUnitX * (cropLeft + cropRight)
        let height = (2 - frameMbsOnly) * heightMapUnits * 16 - cropUnitY * (cropTop + cropBottom)
        guard width > 0, height > 0 else { throw .unsupported }
        return SPSInfo(profile: profile, compatibility: compatibility, level: level, width: width, height: height)
    }

    /// MSB-first bit reader with Exp-Golomb decoding.
    struct BitReader {
        private let bytes: [UInt8]
        private var position = 0

        init(_ bytes: [UInt8]) { self.bytes = bytes }

        mutating func bits(_ n: Int) throws(ParseError) -> Int {
            var value = 0
            for _ in 0..<n {
                guard position < bytes.count * 8 else { throw .truncated }
                let bit = (bytes[position >> 3] >> UInt8(7 - (position & 7))) & 1
                value = value << 1 | Int(bit)
                position += 1
            }
            return value
        }

        mutating func ue() throws(ParseError) -> Int {
            var zeros = 0
            while try bits(1) == 0 {
                zeros += 1
                guard zeros <= 31 else { throw .unsupported }
            }
            return zeros == 0 ? 0 : (1 << zeros) - 1 + (try bits(zeros))
        }

        mutating func se() throws(ParseError) -> Int {
            let k = try ue()
            return k % 2 == 1 ? (k + 1) / 2 : -(k / 2)
        }
    }
}
