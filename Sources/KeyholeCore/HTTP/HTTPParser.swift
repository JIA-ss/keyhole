import Foundation

/// The request methods Keyhole serves.
public enum HTTPMethod: String, Sendable, Equatable, CaseIterable {
    case get = "GET"
    case head = "HEAD"
    case post = "POST"
}

/// Header fields in arrival order, with case-insensitive lookup.
public struct HTTPHeaders: Sendable, Equatable {
    /// `(lower-cased name, value)` in arrival order. Values are trimmed of optional whitespace.
    public private(set) var fields: [Field]

    public struct Field: Sendable, Equatable {
        public var name: String
        public var value: String
    }

    public init() { fields = [] }

    public init(_ pairs: [(String, String)]) {
        fields = pairs.map { Field(name: $0.0.lowercased(), value: $0.1) }
    }

    public mutating func add(_ name: String, _ value: String) {
        fields.append(Field(name: name.lowercased(), value: value))
    }

    /// The single value of `name`, or `nil` when the field is absent **or occurs more than once**.
    /// Security decisions never pick one of several conflicting values.
    public subscript(_ name: String) -> String? {
        let lower = name.lowercased()
        var found: String?
        for f in fields where f.name == lower {
            if found != nil { return nil }
            found = f.value
        }
        return found
    }

    /// Every value of `name` in arrival order.
    public func all(_ name: String) -> [String] {
        let lower = name.lowercased()
        return fields.filter { $0.name == lower }.map(\.value)
    }

    public func count(of name: String) -> Int {
        let lower = name.lowercased()
        return fields.reduce(0) { $0 + ($1.name == lower ? 1 : 0) }
    }

    /// `true` when any occurrence of the comma-separated list field `name` contains `token`
    /// (case-insensitive), as in `Connection: keep-alive, Upgrade`.
    public func hasToken(_ name: String, _ token: String) -> Bool {
        let want = token.lowercased()
        for value in all(name) {
            for part in value.split(separator: ",") {
                if part.trimmingCharacters(in: HTTPSyntax.optionalWhitespace).lowercased() == want { return true }
            }
        }
        return false
    }
}

/// One parsed request.
public struct HTTPRequest: Sendable, Equatable {
    public var method: HTTPMethod
    /// The request target exactly as sent (origin-form).
    public var target: String
    /// The part of the target before `?`. Not percent-decoded: routing is an exact-match table.
    public var path: String
    /// The part after `?`, without it. Empty when there is none.
    public var query: String
    public var headers: HTTPHeaders
    public var body: Data

    public init(method: HTTPMethod, target: String, headers: HTTPHeaders = HTTPHeaders(), body: Data = Data()) {
        self.method = method
        self.target = target
        if let q = target.firstIndex(of: "?") {
            path = String(target[..<q])
            query = String(target[target.index(after: q)...])
        } else {
            path = target
            query = ""
        }
        self.headers = headers
        self.body = body
    }

    /// `true` when the client asked to close after this response.
    public var wantsClose: Bool {
        headers.hasToken("connection", "close")
    }
}

/// Why a request was refused by the parser. Every case closes the connection after the response.
public enum HTTPParseError: Error, Sendable, Equatable {
    /// `400`. The payload names the rule (a compile-time constant, never request data).
    case badRequest(BadRequestReason)
    /// `431`: head larger than the limit.
    case headTooLarge
    /// `413`: declared body larger than the limit.
    case bodyTooLarge
    /// `405`: a syntactically valid method other than GET, HEAD, POST.
    case methodNotAllowed

    public var status: Int {
        switch self {
        case .badRequest: return 400
        case .headTooLarge: return 431
        case .bodyTooLarge: return 413
        case .methodNotAllowed: return 405
        }
    }
}

public enum BadRequestReason: String, Sendable, Equatable {
    case bareLF = "bare_lf"
    case bareCR = "bare_cr"
    case requestLine = "request_line"
    case version
    case target
    case headerSyntax = "header_syntax"
    case lineFolding = "line_folding"
    case whitespaceBeforeColon = "whitespace_before_colon"
    case transferEncoding = "transfer_encoding"
    case duplicateContentLength = "duplicate_content_length"
    case contentLengthSyntax = "content_length_syntax"
    case bodyOnGet = "body_on_get"
    case duplicateHost = "duplicate_host"
    case controlCharacter = "control_character"
}

public enum ParseResult: Sendable, Equatable {
    /// More bytes are required.
    case needMore
    /// One complete request. Call `feed(Data())` again for a pipelined one.
    case request(HTTPRequest)
    /// The stream is unusable. Answer with `error.status` and close; the parser stays failed.
    case error(HTTPParseError)
    /// Head-first mode only: a complete head, before any body byte is consumed. `contentLength` is
    /// `nil` when the request has no `Content-Length` field. The owner answers with
    /// `continueBuffered()`, `continueStreamed()`, or closes the connection.
    case head(HTTPRequest, contentLength: Int?)
    /// Streamed body only: the next piece of the body (at most `WireLimits.transferChunk` bytes).
    /// `last` is true for the piece that completes the announced length; the parser is then ready
    /// for the next request.
    case body(Data, last: Bool)
}

/// Incremental, strict HTTP/1.1 request parser (design 5.1).
///
/// A value type owned by exactly one connection object on one queue. Rules, each answered with `400`
/// and a closed connection: any `Transfer-Encoding`; more than one `Content-Length`; a length that is
/// not ASCII digits only; bare LF or bare CR; obsolete line folding; whitespace before the colon; a
/// body or `Content-Length > 0` on GET/HEAD; a request line that is not `METHOD SP target SP HTTP/1.1`.
public struct HTTPRequestParser: Sendable {
    public enum Phase: Sendable, Equatable {
        /// No byte of the next request has arrived.
        case idle
        /// Inside a request head.
        case head
        /// Head complete, waiting for the body.
        case body
        /// Head-first mode: a head was returned and the owner has not said how to take the body.
        case decision
        /// A streamed body is being handed out.
        case stream
        /// A parse error was returned; nothing more will be parsed.
        case failed
    }

    public let maxHead: Int
    public let maxBody: Int

    public private(set) var phase: Phase = .idle
    private var buffer = Data()
    /// Bytes of `buffer` already checked for line-ending violations and for the end of the head.
    private var scanned = 0
    private var pending: (request: HTTPRequest, bodyLength: Int)?
    private var failure: HTTPParseError?
    /// Head-first mode (docs/transfer.md T4.1): the head is returned before the body is taken.
    public let headFirst: Bool
    /// Bytes of a streamed body not yet handed out.
    public private(set) var streamRemaining = 0

    public init(maxHead: Int = WireLimits.maxHTTPHead, maxBody: Int = WireLimits.maxHTTPBody, headFirst: Bool = false) {
        self.maxHead = maxHead
        self.maxBody = maxBody
        self.headFirst = headFirst
    }

    /// Head-first mode, after `.head`: take the body buffered, under the `maxBody` limit, as the
    /// parser does without the mode. Returns the next result (`.request`, `.needMore` or `.error`).
    public mutating func continueBuffered() -> ParseResult {
        guard phase == .decision, let (_, length) = pending else { return .needMore }
        if length > maxBody { return fail(.bodyTooLarge) }
        phase = .body
        return advance()
    }

    /// Head-first mode, after `.head`: hand the body out in pieces through `feed`. The caller pulls
    /// one piece at a time with `feed(Data())` and adds socket bytes only when it wants more, so the
    /// parser never holds more than what one read delivered.
    public mutating func continueStreamed() {
        guard phase == .decision, let (_, length) = pending else { return }
        pending = nil
        if length == 0 {
            phase = .idle
        } else {
            streamRemaining = length
            phase = .stream
        }
    }

    /// Bytes received but not yet consumed by a returned request.
    public var bufferedCount: Int { buffer.count }

    /// Hands back everything that follows the last returned request and resets the parser. Used when a
    /// connection switches to WebSocket: those bytes belong to the frame decoder.
    public mutating func takeRemainder() -> Data {
        let rest = buffer
        buffer = Data()
        scanned = 0
        pending = nil
        streamRemaining = 0
        phase = .idle
        return rest
    }

    /// Adds bytes and returns the next result. After `.request`, call again with empty data to see
    /// whether another complete request is already buffered.
    public mutating func feed(_ data: Data) -> ParseResult {
        if let failure { return .error(failure) }
        if !data.isEmpty { buffer.append(data) }
        return advance()
    }

    private mutating func fail(_ error: HTTPParseError) -> ParseResult {
        failure = error
        phase = .failed
        buffer = Data()
        pending = nil
        return .error(error)
    }

    private mutating func advance() -> ParseResult {
        if phase == .stream {
            guard !buffer.isEmpty else { return .needMore }
            let take = min(buffer.count, streamRemaining, WireLimits.transferChunk)
            let piece = Data(buffer.prefix(take))
            buffer.removeFirst(take)
            streamRemaining -= take
            if streamRemaining == 0 { phase = .idle }
            return .body(piece, last: streamRemaining == 0)
        }
        if phase == .decision { return .needMore }
        if pending == nil {
            // Tolerate empty lines before a request line (RFC 9112 section 2.2), strictly as CRLF.
            if phase == .idle {
                while buffer.count >= 2, buffer[buffer.startIndex] == 0x0D, buffer[buffer.startIndex + 1] == 0x0A {
                    buffer.removeFirst(2)
                }
                if buffer.isEmpty { return .needMore }
                phase = .head
                scanned = 0
            }
            switch scanHead() {
            case .failure(let e): return fail(e)
            case .success(nil):
                if buffer.count > maxHead { return fail(.headTooLarge) }
                return .needMore
            case .success(let headEnd?):
                // `headEnd` is the offset just past CRLFCRLF.
                if headEnd > maxHead { return fail(.headTooLarge) }
                let headBytes = [UInt8](buffer.prefix(headEnd - 4))
                switch HTTPRequestParser.parseHead(headBytes, maxBody: headFirst ? Int.max : maxBody) {
                case .failure(let e): return fail(e)
                case .success(let parsed):
                    buffer.removeFirst(headEnd)
                    scanned = 0
                    pending = parsed
                    if headFirst {
                        phase = .decision
                        let declared = parsed.request.headers.count(of: "content-length") > 0
                        return .head(parsed.request, contentLength: declared ? parsed.bodyLength : nil)
                    }
                    phase = .body
                }
            }
        }
        guard let (request, length) = pending else { return .needMore }
        guard buffer.count >= length else { return .needMore }
        var complete = request
        complete.body = Data(buffer.prefix(length))
        buffer.removeFirst(length)
        pending = nil
        phase = .idle
        return .request(complete)
    }

    /// Scans new bytes for bare CR/LF and for the end of the head. Returns the offset past CRLFCRLF.
    private mutating func scanHead() -> Result<Int?, HTTPParseError> {
        let count = buffer.count
        let base = buffer.startIndex
        var i = scanned
        while i < count {
            let c = buffer[base + i]
            if c == 0x0A {
                // LF must follow CR.
                if i == 0 || buffer[base + i - 1] != 0x0D { return .failure(.badRequest(.bareLF)) }
                if i >= 3, buffer[base + i - 2] == 0x0A, buffer[base + i - 3] == 0x0D {
                    scanned = i + 1
                    return .success(i + 1)
                }
            } else if i > 0, buffer[base + i - 1] == 0x0D {
                // CR must be followed by LF.
                return .failure(.badRequest(.bareCR))
            }
            i += 1
            // A head that keeps growing without ending is cut off as soon as it passes the limit.
            if i > maxHead { scanned = i; return .failure(.headTooLarge) }
        }
        scanned = count
        return .success(nil)
    }

    /// Parses a complete head (without the final CRLFCRLF).
    static func parseHead(_ bytes: [UInt8], maxBody: Int) -> Result<(request: HTTPRequest, bodyLength: Int), HTTPParseError> {
        // Split on CRLF. Line endings were validated by the scanner.
        var lines: [ArraySlice<UInt8>] = []
        var start = 0
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x0D, i + 1 < bytes.count, bytes[i + 1] == 0x0A {
                lines.append(bytes[start..<i])
                start = i + 2
                i += 2
            } else {
                i += 1
            }
        }
        lines.append(bytes[start..<bytes.count])
        guard let requestLine = lines.first else { return .failure(.badRequest(.requestLine)) }

        // METHOD SP target SP HTTP/1.1 : exactly two single spaces.
        let parts = requestLine.split(separator: 0x20, omittingEmptySubsequences: false)
        guard parts.count == 3 else { return .failure(.badRequest(.requestLine)) }
        let methodBytes = parts[0], targetBytes = parts[1], versionBytes = parts[2]
        guard !methodBytes.isEmpty, methodBytes.allSatisfy(HTTPSyntax.isTokenByte) else {
            return .failure(.badRequest(.requestLine))
        }
        guard versionBytes.elementsEqual("HTTP/1.1".utf8) else { return .failure(.badRequest(.version)) }
        // Origin-form only: starts with "/", visible ASCII, no fragment.
        guard targetBytes.first == 0x2F,
              targetBytes.allSatisfy({ $0 > 0x20 && $0 < 0x7F && $0 != 0x23 }) else {
            return .failure(.badRequest(.target))
        }
        guard let method = HTTPMethod(rawValue: String(decoding: methodBytes, as: UTF8.self)) else {
            return .failure(.methodNotAllowed)
        }

        var headers = HTTPHeaders()
        for line in lines.dropFirst() {
            guard let first = line.first else { return .failure(.badRequest(.headerSyntax)) }
            if first == 0x20 || first == 0x09 { return .failure(.badRequest(.lineFolding)) }
            guard let colon = line.firstIndex(of: 0x3A) else { return .failure(.badRequest(.headerSyntax)) }
            let nameBytes = line[line.startIndex..<colon]
            guard !nameBytes.isEmpty else { return .failure(.badRequest(.headerSyntax)) }
            if let last = nameBytes.last, last == 0x20 || last == 0x09 {
                return .failure(.badRequest(.whitespaceBeforeColon))
            }
            guard nameBytes.allSatisfy(HTTPSyntax.isTokenByte) else { return .failure(.badRequest(.headerSyntax)) }
            var valueBytes = line[(colon + 1)..<line.endIndex]
            while let f = valueBytes.first, f == 0x20 || f == 0x09 { valueBytes = valueBytes.dropFirst() }
            while let l = valueBytes.last, l == 0x20 || l == 0x09 { valueBytes = valueBytes.dropLast() }
            // Field values: HTAB, visible ASCII, space and obs-text. No other control bytes.
            guard valueBytes.allSatisfy({ $0 == 0x09 || ($0 >= 0x20 && $0 != 0x7F) }) else {
                return .failure(.badRequest(.controlCharacter))
            }
            // Bytes above 0x7F are decoded as Latin-1 so that no value can fail to decode or change
            // length; nothing security-relevant accepts non-ASCII.
            let value = String(String.UnicodeScalarView(valueBytes.map { Unicode.Scalar($0) }))
            headers.add(String(decoding: nameBytes, as: UTF8.self), value)
        }

        if headers.count(of: "transfer-encoding") > 0 { return .failure(.badRequest(.transferEncoding)) }
        if headers.count(of: "host") > 1 { return .failure(.badRequest(.duplicateHost)) }

        var length = 0
        let lengths = headers.all("content-length")
        if lengths.count > 1 { return .failure(.badRequest(.duplicateContentLength)) }
        if let text = lengths.first {
            let digits = Array(text.utf8)
            guard !digits.isEmpty, digits.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else {
                return .failure(.badRequest(.contentLengthSyntax))
            }
            // More digits than any acceptable length has: too large, without parsing a huge number.
            if digits.count > 9 { return .failure(.bodyTooLarge) }
            length = digits.reduce(0) { $0 * 10 + Int($1 - 0x30) }
        }
        if method != .post, length > 0 { return .failure(.badRequest(.bodyOnGet)) }
        if length > maxBody { return .failure(.bodyTooLarge) }

        let request = HTTPRequest(method: method, target: String(decoding: targetBytes, as: UTF8.self), headers: headers)
        return .success((request, length))
    }
}

/// Character classes of RFC 9110.
public enum HTTPSyntax {
    static let optionalWhitespace = CharacterSet(charactersIn: " \t")

    /// `tchar`
    public static func isTokenByte(_ b: UInt8) -> Bool {
        switch b {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: return true
        case 0x21, 0x23, 0x24, 0x25, 0x26, 0x27, 0x2A, 0x2B, 0x2D, 0x2E, 0x5E, 0x5F, 0x60, 0x7C, 0x7E: return true
        default: return false
        }
    }
}

/// `application/x-www-form-urlencoded` bodies (the login form).
public enum URLEncodedForm {
    /// Decodes `a=b&c=d`. Returns `nil` on malformed percent escapes or invalid UTF-8.
    /// When a name repeats, the form is rejected: the login form has one `password` field.
    public static func parse(_ body: Data) -> [String: String]? {
        var out: [String: String] = [:]
        if body.isEmpty { return out }
        for pair in body.split(separator: UInt8(ascii: "&"), omittingEmptySubsequences: true) {
            let name: Data.SubSequence, value: Data.SubSequence
            if let eq = pair.firstIndex(of: UInt8(ascii: "=")) {
                name = pair[pair.startIndex..<eq]
                value = pair[(eq + 1)..<pair.endIndex]
            } else {
                name = pair
                value = pair[pair.endIndex..<pair.endIndex]
            }
            guard let n = decode(name), let v = decode(value) else { return nil }
            if out[n] != nil { return nil }
            out[n] = v
        }
        return out
    }

    private static func decode(_ bytes: Data.SubSequence) -> String? {
        var out = [UInt8]()
        out.reserveCapacity(bytes.count)
        var i = bytes.startIndex
        func hex(_ c: UInt8) -> UInt8? {
            switch c {
            case 0x30...0x39: return c - 0x30
            case 0x41...0x46: return c - 0x41 + 10
            case 0x61...0x66: return c - 0x61 + 10
            default: return nil
            }
        }
        while i < bytes.endIndex {
            let c = bytes[i]
            if c == UInt8(ascii: "+") {
                out.append(0x20)
                i += 1
            } else if c == UInt8(ascii: "%") {
                guard i + 2 < bytes.endIndex, let hi = hex(bytes[i + 1]), let lo = hex(bytes[i + 2]) else { return nil }
                out.append(hi << 4 | lo)
                i += 3
            } else {
                out.append(c)
                i += 1
            }
        }
        return String(validatingUTF8Bytes: out)
    }
}

extension String {
    /// Strict UTF-8 decoding: `nil` instead of replacement characters. A leading U+FEFF is kept as
    /// a character (`String(bytes:encoding:)` drops it, which made valid input compare unequal).
    init?(validatingUTF8Bytes bytes: [UInt8]) {
        let s = String(decoding: bytes, as: UTF8.self)
        // Invalid sequences decode to U+FFFD, whose encoding differs from the input bytes.
        guard s.utf8.elementsEqual(bytes) else { return nil }
        self = s
    }
}
