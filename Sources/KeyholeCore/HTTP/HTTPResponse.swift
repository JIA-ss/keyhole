import Foundation

/// One HTTP/1.1 response with a `Content-Length` body.
public struct HTTPResponse: Sendable, Equatable {
    public var status: Int
    /// Extra header fields in output order. `Content-Length` and `Connection` are added by `serialize`.
    public var headers: [Header]
    public var body: Data
    /// Close the connection after this response. Forced for every 4xx/5xx status (design 5.1).
    public var close: Bool

    public struct Header: Sendable, Equatable {
        public var name: String
        public var value: String
        public init(_ name: String, _ value: String) { self.name = name; self.value = value }
    }

    public init(status: Int, headers: [Header] = [], body: Data = Data(), close: Bool = false) {
        self.status = status
        self.headers = headers
        self.body = body
        self.close = close
    }

    /// `true` when the connection must be closed after writing: asked for, or any 4xx/5xx.
    public var closesConnection: Bool { close || status >= 400 }

    public static func text(_ status: Int, _ text: String, close: Bool = false) -> HTTPResponse {
        HTTPResponse(status: status, headers: [Header("Content-Type", "text/plain; charset=utf-8")],
                     body: Data(text.utf8), close: close)
    }

    public static func html(_ status: Int, _ html: Data) -> HTTPResponse {
        HTTPResponse(status: status, headers: [Header("Content-Type", "text/html; charset=utf-8")], body: html)
    }

    public static func json(_ status: Int, _ value: JSONValue) -> HTTPResponse {
        HTTPResponse(status: status, headers: [Header("Content-Type", "application/json")],
                     body: Data(value.serialized().utf8))
    }

    /// `303 See Other` to a same-site path.
    public static func seeOther(_ location: String) -> HTTPResponse {
        HTTPResponse(status: 303, headers: [Header("Location", location)])
    }

    /// The response for a parser error: plain status text, connection closed.
    public static func parseError(_ error: HTTPParseError) -> HTTPResponse {
        var r = HTTPResponse.text(error.status, HTTPResponse.reason(error.status), close: true)
        if error == .methodNotAllowed { r.headers.append(Header("Allow", "GET, HEAD, POST")) }
        return r
    }

    public mutating func add(_ name: String, _ value: String) {
        headers.append(Header(name, value))
    }

    public mutating func add(contentsOf more: [Header]) {
        headers.append(contentsOf: more)
    }

    /// Bytes to write. With `forHead`, the body is omitted but `Content-Length` still states its size.
    ///
    /// CR, LF and NUL are stripped from names and values so no caller can split the response.
    public func serialize(forHead: Bool = false) -> Data {
        var head = "HTTP/1.1 \(status) \(HTTPResponse.reason(status))\r\n"
        for h in headers {
            let lower = h.name.lowercased()
            if lower == "content-length" || lower == "connection" { continue }
            head += "\(HTTPResponse.clean(h.name)): \(HTTPResponse.clean(h.value))\r\n"
        }
        // 1xx and 204/304 carry no body and no Content-Length.
        if !(status < 200 || status == 204 || status == 304) {
            head += "Content-Length: \(body.count)\r\n"
        }
        if closesConnection { head += "Connection: close\r\n" }
        head += "\r\n"
        var out = Data(head.utf8)
        if !forHead, status >= 200, status != 204, status != 304 { out.append(body) }
        return out
    }

    /// The head of a `200` response whose body of `contentLength` bytes is streamed afterwards
    /// (downloads, docs/transfer.md T4.1). The connection is always closed after it: a body that
    /// ends early must not be followed by another response.
    public static func streamHead(headers: [Header], contentLength: Int) -> Data {
        var head = "HTTP/1.1 200 \(reason(200))\r\n"
        for h in headers {
            let lower = h.name.lowercased()
            if lower == "content-length" || lower == "connection" { continue }
            head += "\(clean(h.name)): \(clean(h.value))\r\n"
        }
        head += "Content-Length: \(max(0, contentLength))\r\nConnection: close\r\n\r\n"
        return Data(head.utf8)
    }

    /// `{"error":"<code>"}` with `status` (the transfer routes).
    public static func error(_ status: Int, _ code: String) -> HTTPResponse {
        var r = json(status, .obj(("error", .string(code))))
        r.close = true
        return r
    }

    static func clean(_ s: String) -> String {
        String(String.UnicodeScalarView(s.unicodeScalars.filter { $0.value != 0x0D && $0.value != 0x0A && $0.value != 0 }))
    }

    public static func reason(_ status: Int) -> String {
        switch status {
        case 101: return "Switching Protocols"
        case 200: return "OK"
        case 204: return "No Content"
        case 303: return "See Other"
        case 304: return "Not Modified"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 408: return "Request Timeout"
        case 411: return "Length Required"
        case 413: return "Content Too Large"
        case 421: return "Misdirected Request"
        case 426: return "Upgrade Required"
        case 429: return "Too Many Requests"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        case 503: return "Service Unavailable"
        case 507: return "Insufficient Storage"
        default: return "Status"
        }
    }
}

/// The header set every response carries (design 5.1).
public enum SecurityHeaders {
    /// - Parameters:
    ///   - host: the canonical text of the allowlist entry that matched (`HostPolicy.match`), never the
    ///     raw `Host` header. `nil` for responses sent before or instead of a host match (400, 421):
    ///     the policy then names no WebSocket origin.
    ///   - requestClass: `Strict-Transport-Security` is added for `proxiedHTTPS` only.
    public static func build(host: String?, requestClass: RequestClass) -> [HTTPResponse.Header] {
        var connect = "connect-src 'self'"
        if let host, HostPolicy.isCanonicalHostText(host) {
            connect += " ws://\(host) wss://\(host)"
        }
        let csp = "default-src 'self'; \(connect); img-src 'self'; object-src 'none'; "
            + "frame-ancestors 'none'; base-uri 'none'; form-action 'self'"
        var out = [
            HTTPResponse.Header("Cache-Control", "no-store"),
            HTTPResponse.Header("Content-Security-Policy", csp),
            HTTPResponse.Header("X-Content-Type-Options", "nosniff"),
            HTTPResponse.Header("X-Frame-Options", "DENY"),
            HTTPResponse.Header("Referrer-Policy", "same-origin"),
            HTTPResponse.Header("Cross-Origin-Resource-Policy", "same-origin"),
            HTTPResponse.Header("Permissions-Policy", "camera=(), microphone=(), geolocation=()"),
        ]
        if requestClass == .proxiedHTTPS {
            out.append(HTTPResponse.Header("Strict-Transport-Security", "max-age=31536000"))
        }
        return out
    }
}
