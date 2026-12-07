import Foundation

/// Sanitised text ready for injection, cut into chunks (design 9.2).
public struct TextPlan: Sendable, Equatable {
    /// UTF-16 code units after sanitising.
    public let units: [UInt16]
    /// Chunks of at most 16 units; a surrogate pair is never split.
    public let chunks: [[UInt16]]
    /// `\n`, `\r`, `\t`, U+2028 or U+2029 was removed: send `note newline_removed`.
    public let removedNewlines: Bool
    /// Any code unit was removed.
    public let removedAnything: Bool

    public enum Rejection: Error, Sendable, Equatable {
        /// More than 4096 UTF-16 units.
        case tooLong
        /// Nothing is left after sanitising. The message is rejected, not sent as nothing.
        case empty

        public var note: NoteReason { .textRejected }
    }

    /// Removes: C0 and C1 controls including U+007F; `\n`, `\r`, `\t`; U+2028, U+2029;
    /// U+F700-U+F8FF (AppKit function-key code points, which act as arrows, F-keys or Delete when
    /// they arrive as key-event characters); U+FFF9-U+FFFB; lone surrogates.
    public static func sanitize(_ text: String, chunkSize: Int = WireLimits.textChunkUnits) -> Result<TextPlan, Rejection> {
        sanitize(units: Array(text.utf16), chunkSize: chunkSize)
    }

    /// The same on raw UTF-16, which is where lone surrogates can actually occur.
    public static func sanitize(units input: [UInt16], chunkSize: Int = WireLimits.textChunkUnits) -> Result<TextPlan, Rejection> {
        guard input.count <= WireLimits.maxTextUnits else { return .failure(.tooLong) }
        var out: [UInt16] = []
        out.reserveCapacity(input.count)
        var newlines = false
        var i = 0
        while i < input.count {
            let u = input[i]
            switch u {
            case 0x0A, 0x0D, 0x09, 0x2028, 0x2029:
                newlines = true
            case 0x00...0x1F, 0x7F...0x9F:
                break
            case 0xF700...0xF8FF, 0xFFF9...0xFFFB:
                break
            case 0xD800...0xDBFF:
                // High surrogate: keep only with its low half.
                if i + 1 < input.count, (0xDC00...0xDFFF).contains(input[i + 1]) {
                    out.append(u)
                    out.append(input[i + 1])
                    i += 1
                }
            case 0xDC00...0xDFFF:
                break
            default:
                out.append(u)
            }
            i += 1
        }
        guard !out.isEmpty else { return .failure(.empty) }
        return .success(TextPlan(units: out, chunks: chunk(out, size: chunkSize), removedNewlines: newlines,
                                 removedAnything: out.count != input.count))
    }

    /// Splits into chunks of at most `size` UTF-16 units without separating a surrogate pair.
    public static func chunk(_ units: [UInt16], size: Int = WireLimits.textChunkUnits) -> [[UInt16]] {
        let size = max(2, size)
        var chunks: [[UInt16]] = []
        var start = 0
        while start < units.count {
            var end = min(start + size, units.count)
            if end < units.count, (0xD800...0xDBFF).contains(units[end - 1]), (0xDC00...0xDFFF).contains(units[end]) {
                end -= 1
            }
            chunks.append(Array(units[start..<end]))
            start = end
        }
        return chunks
    }

    /// The sanitised text as a `String`.
    public var string: String {
        String(decoding: units, as: UTF16.self)
    }
}
