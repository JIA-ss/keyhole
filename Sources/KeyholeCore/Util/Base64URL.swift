import Foundation

/// RFC 4648 section 5 base64url without padding.
public enum Base64URL {
    public static func encode(_ bytes: [UInt8]) -> String {
        encode(Data(bytes))
    }

    public static func encode(_ data: Data) -> String {
        var s = data.base64EncodedString()
        s = s.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        while s.hasSuffix("=") { s.removeLast() }
        return s
    }

    /// Strict decoder: only the URL-safe alphabet, no padding, no whitespace, no dangling bits.
    public static func decode(_ string: String) -> Data? {
        let utf8 = Array(string.utf8)
        guard utf8.count % 4 != 1 else { return nil }
        var std = [UInt8]()
        std.reserveCapacity(utf8.count + 3)
        for c in utf8 {
            switch c {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"):
                std.append(c)
            case UInt8(ascii: "-"): std.append(UInt8(ascii: "+"))
            case UInt8(ascii: "_"): std.append(UInt8(ascii: "/"))
            default: return nil
            }
        }
        while std.count % 4 != 0 { std.append(UInt8(ascii: "=")) }
        guard let data = Data(base64Encoded: Data(std)) else { return nil }
        // Reject non-canonical encodings (unused trailing bits set), so one value has one spelling.
        guard encode(data) == string else { return nil }
        return data
    }
}

/// Lower-case hex, used for hashes in logs and in the session table.
public enum Hex {
    public static func encode<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        let digits = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        for b in bytes {
            out.append(digits[Int(b >> 4)])
            out.append(digits[Int(b & 15)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    public static func decode(_ string: String) -> [UInt8]? {
        let utf8 = Array(string.utf8)
        guard utf8.count % 2 == 0 else { return nil }
        func nibble(_ c: UInt8) -> UInt8? {
            switch c {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): return c - UInt8(ascii: "0")
            case UInt8(ascii: "a")...UInt8(ascii: "f"): return c - UInt8(ascii: "a") + 10
            case UInt8(ascii: "A")...UInt8(ascii: "F"): return c - UInt8(ascii: "A") + 10
            default: return nil
            }
        }
        var out = [UInt8]()
        out.reserveCapacity(utf8.count / 2)
        var i = 0
        while i < utf8.count {
            guard let hi = nibble(utf8[i]), let lo = nibble(utf8[i + 1]) else { return nil }
            out.append(hi << 4 | lo)
            i += 2
        }
        return out
    }
}
