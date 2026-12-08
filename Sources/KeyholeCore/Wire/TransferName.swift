import Foundation

/// Names, ids and tokens of the transfer feature (docs/transfer.md T4.1, T7.2). Pure functions, so
/// that uploads and offers sanitise the same way and the rules have one set of test vectors.
public enum TransferName {
    /// Name given to an upload or an offered file whose own name sanitises to nothing.
    public static let fallback = "upload"
    /// Name of an offered image.
    public static let imageName = "image.png"
    /// The eight bytes every PNG starts with.
    public static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    private static func isBase64URL(_ c: UInt8) -> Bool {
        (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || (c >= 0x30 && c <= 0x39) || c == 0x2D || c == 0x5F
    }

    /// An upload id: 16 random bytes in base64url are exactly 22 characters.
    public static func isUploadId(_ value: String) -> Bool {
        value.utf8.count == 22 && value.utf8.allSatisfy(isBase64URL)
    }

    /// A download token: 32 random bytes in base64url are exactly 43 characters.
    public static func isToken(_ value: String) -> Bool {
        value.utf8.count == 43 && value.utf8.allSatisfy(isBase64URL)
    }

    public static func newUploadId() -> String {
        Base64URL.encode(SecureRandom.bytes(16))
    }

    public static func newToken() -> String {
        Base64URL.encode(SecureRandom.bytes(32))
    }

    /// Compares two strings without an early exit on the first difference.
    public static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<x.count { diff |= x[i] ^ y[i] }
        return diff == 0
    }

    // MARK: Sanitising (T7.2)

    private static func isRemoved(_ u: Unicode.Scalar) -> Bool {
        switch u.value {
        case 0x00...0x1F, 0x7F...0x9F: return true
        case 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069, 0xFEFF: return true
        default: return false
        }
    }

    private static func trimmed(_ scalars: [Unicode.Scalar]) -> [Unicode.Scalar] {
        var s = scalars[...]
        while let f = s.first, f.properties.isWhitespace { s = s.dropFirst() }
        while let l = s.last, l.properties.isWhitespace { s = s.dropLast() }
        return Array(s)
    }

    /// Trims white space and strips leading dots, repeated until neither is left at the front, so
    /// that a name like `. .x` cannot end up hidden.
    private static func stripped(_ scalars: [Unicode.Scalar]) -> [Unicode.Scalar] {
        var s = trimmed(scalars)
        while s.first == "." {
            while s.first == "." { s.removeFirst() }
            s = trimmed(s)
        }
        return s
    }

    /// The file name used on disk for an upload and announced for an offered file. The result is
    /// never empty, never starts with a dot, holds no path separator and is at most 255 UTF-8 bytes.
    public static func sanitize(_ name: String) -> String {
        var scalars: [Unicode.Scalar] = []
        for u in name.precomposedStringWithCanonicalMapping.unicodeScalars where !isRemoved(u) {
            switch u {
            case "/", "\\", ":": scalars.append("_")
            default: scalars.append(u)
            }
        }
        scalars = stripped(scalars)
        var out = String(String.UnicodeScalarView(scalars))
        if out.utf8.count > WireLimits.maxUploadNameBytes { out = shortened(out) }
        return out.isEmpty ? fallback : out
    }

    /// Shortens the part before the last extension (at most 16 bytes after the last dot) on a
    /// character boundary.
    private static func shortened(_ name: String) -> String {
        var stem = name
        var ext = ""
        if let dot = name.lastIndex(of: "."), dot != name.startIndex {
            let tail = name[name.index(after: dot)...]
            if tail.utf8.count <= 16 {
                stem = String(name[..<dot])
                ext = String(name[dot...])
            }
        }
        let room = WireLimits.maxUploadNameBytes - ext.utf8.count
        var kept = ""
        var used = 0
        for ch in stem {
            let n = String(ch).utf8.count
            if used + n > room { break }
            kept.append(ch)
            used += n
        }
        // Shortening can end on white space or leave nothing before the extension.
        return String(String.UnicodeScalarView(stripped(Array((kept + ext).unicodeScalars))))
    }

    // MARK: Content-Disposition (T4.1)

    /// Every byte outside `[A-Za-z0-9._ -]` replaced with `_`.
    public static func asciiFallback(_ name: String) -> String {
        var out = ""
        for b in name.utf8 {
            let keep = (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39)
                || b == 0x2E || b == 0x5F || b == 0x20 || b == 0x2D
            out.unicodeScalars.append(keep ? Unicode.Scalar(b) : "_")
        }
        return out
    }

    /// RFC 5987 `ext-value` characters: everything outside `attr-char` percent-encoded.
    public static func rfc5987(_ name: String) -> String {
        let hex = Array("0123456789ABCDEF".unicodeScalars)
        var out = ""
        for b in name.utf8 {
            let alnum = (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39)
            // attr-char = ALPHA / DIGIT / "!" / "#" / "$" / "&" / "+" / "-" / "." / "^" / "_" / "`" / "|" / "~"
            let mark = [0x21, 0x23, 0x24, 0x26, 0x2B, 0x2D, 0x2E, 0x5E, 0x5F, 0x60, 0x7C, 0x7E].contains(Int(b))
            if alnum || mark {
                out.unicodeScalars.append(Unicode.Scalar(b))
            } else {
                out.unicodeScalars.append("%")
                out.unicodeScalars.append(hex[Int(b >> 4)])
                out.unicodeScalars.append(hex[Int(b & 0x0F)])
            }
        }
        return out
    }

    /// The `Content-Disposition` value of a download. `name` is sanitised first.
    public static func contentDisposition(_ name: String) -> String {
        let clean = sanitize(name)
        return "attachment; filename=\"\(asciiFallback(clean))\"; filename*=UTF-8''\(rfc5987(clean))"
    }

    // MARK: The `name` query parameter (T4.1)

    /// Decodes the raw (still percent-encoded) `name` value: valid percent escapes, valid UTF-8, 1 to
    /// 255 bytes decoded, no NUL. `+` is a literal plus (the client uses `encodeURIComponent`).
    public static func decodeQueryName(_ raw: String) -> String? {
        var bytes: [UInt8] = []
        var it = raw.utf8.makeIterator()
        func hex(_ c: UInt8) -> UInt8? {
            switch c {
            case 0x30...0x39: return c - 0x30
            case 0x41...0x46: return c - 0x41 + 10
            case 0x61...0x66: return c - 0x61 + 10
            default: return nil
            }
        }
        while let c = it.next() {
            if c == 0x25 {
                guard let a = it.next(), let b = it.next(), let hi = hex(a), let lo = hex(b) else { return nil }
                bytes.append(hi << 4 | lo)
            } else {
                bytes.append(c)
            }
            if bytes.count > WireLimits.maxUploadNameBytes { return nil }
        }
        guard !bytes.isEmpty, !bytes.contains(0) else { return nil }
        return String(validatingUTF8Bytes: bytes)
    }

    /// Splits a raw query string into its parameters without decoding the values. `nil` when a
    /// parameter repeats or has no `=`.
    public static func rawQuery(_ query: String) -> [String: String]? {
        var out: [String: String] = [:]
        if query.isEmpty { return out }
        for part in query.split(separator: "&", omittingEmptySubsequences: false) {
            guard let eq = part.firstIndex(of: "=") else { return nil }
            let key = String(part[..<eq])
            guard !key.isEmpty, out[key] == nil else { return nil }
            out[key] = String(part[part.index(after: eq)...])
        }
        return out
    }

    /// Name of an image upload: `image-<UTC yyyyMMdd-HHmmss>.png`.
    public static func imageUploadName(unixTime: TimeInterval) -> String {
        var t = time_t(unixTime)
        var parts = tm()
        gmtime_r(&t, &parts)
        return String(format: "image-%04d%02d%02d-%02d%02d%02d.png", Int(parts.tm_year) + 1900, Int(parts.tm_mon) + 1,
                      Int(parts.tm_mday), Int(parts.tm_hour), Int(parts.tm_min), Int(parts.tm_sec))
    }
}
