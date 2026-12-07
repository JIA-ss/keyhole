import Foundation

/// A JSON value with ordered object members, so output is byte-for-byte deterministic.
///
/// Used for server messages, the status document and audit lines. Parsing of client input does not use
/// this type (see `ClientMessage.parse`).
public indirect enum JSONValue: Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([JSONMember])

    public static func int(_ v: Int) -> JSONValue { .int(Int64(v)) }
    public static func int(_ v: UInt32) -> JSONValue { .int(Int64(v)) }
    public static func int(_ v: UInt16) -> JSONValue { .int(Int64(v)) }

    /// Compact serialisation: no whitespace, members in the given order.
    public func serialized() -> String {
        var out = ""
        write(to: &out)
        return out
    }

    private func write(to out: inout String) {
        switch self {
        case .null: out += "null"
        case .bool(let b): out += b ? "true" : "false"
        case .int(let i): out += String(i)
        case .double(let d): out += JSONValue.format(d)
        case .string(let s): JSONValue.writeString(s, to: &out)
        case .array(let items):
            out += "["
            for (i, item) in items.enumerated() {
                if i > 0 { out += "," }
                item.write(to: &out)
            }
            out += "]"
        case .object(let members):
            out += "{"
            for (i, member) in members.enumerated() {
                if i > 0 { out += "," }
                JSONValue.writeString(member.key, to: &out)
                out += ":"
                member.value.write(to: &out)
            }
            out += "}"
        }
    }

    /// Integral values print without a fraction; everything else uses the shortest round-trip form.
    /// JSON has no NaN or infinity; those become `null`.
    static func format(_ d: Double) -> String {
        guard d.isFinite else { return "null" }
        if d == d.rounded(), abs(d) < 9_007_199_254_740_992 {
            return String(Int64(d))
        }
        return "\(d)"
    }

    static func writeString(_ s: String, to out: inout String) {
        out += "\""
        for u in s.unicodeScalars {
            switch u.value {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            case 0x00...0x1F, 0x7F, 0x2028, 0x2029:
                out += String(format: "\\u%04x", u.value)
            // Never emit characters that could end a script or start markup if a value is ever
            // embedded in HTML by mistake.
            case 0x3C, 0x3E, 0x26:
                out += String(format: "\\u%04x", u.value)
            default:
                out.unicodeScalars.append(u)
            }
        }
        out += "\""
    }
}

/// One `"key": value` pair of a JSON object.
public struct JSONMember: Sendable, Equatable {
    public var key: String
    public var value: JSONValue

    public init(_ key: String, _ value: JSONValue) {
        self.key = key
        self.value = value
    }
}

extension JSONValue {
    /// Builds an object from pairs, dropping members whose value is `nil`.
    public static func obj(_ members: (String, JSONValue?)...) -> JSONValue {
        .object(members.compactMap { pair in pair.1.map { JSONMember(pair.0, $0) } })
    }
}
