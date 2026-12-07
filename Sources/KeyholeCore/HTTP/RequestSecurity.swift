import Foundation

/// The identity a limiter or connection cap is applied to: an IPv4 address (/32) or an IPv6 /64.
public struct ClientKey: Sendable, Hashable, CustomStringConvertible {
    public let text: String

    public init(_ address: PeerAddress) {
        if address.isIPv4 {
            text = address.description
        } else {
            let prefix = Array(address.bytes[0..<8]) + [UInt8](repeating: 0, count: 8)
            text = (PeerAddress(bytes: prefix)?.description ?? "::") + "/64"
        }
    }

    public var description: String { text }
}

/// Client identity and cookies (design 10.2, 10.3, 10.4).
public enum RequestSecurity {
    /// The client key of a request.
    ///
    /// For a direct peer this is the peer. For a peer in `trusted`, it is the right-most
    /// `X-Forwarded-For` entry that is not itself a trusted proxy. Entries to the left of it are
    /// client-controlled and never looked at. An unparseable entry, or a list with only trusted
    /// proxies, falls back to the peer.
    ///
    /// - Parameter xff: every `X-Forwarded-For` field value in arrival order.
    public static func clientKey(peer: PeerAddress, xff: [String], trusted: [PeerAddress]) -> ClientKey {
        guard trusted.contains(peer) else { return ClientKey(peer) }
        var entries: [Substring] = []
        for value in xff {
            entries.append(contentsOf: value.split(separator: ",", omittingEmptySubsequences: false))
        }
        for entry in entries.reversed() {
            let trimmed = entry.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            guard let address = PeerAddress(trimmed) else { return ClientKey(peer) }
            if trusted.contains(address) { continue }
            return ClientKey(address)
        }
        return ClientKey(peer)
    }

    // MARK: Cookie names

    /// Session cookie name per class: `__Host-kh`, `kh`, `khl`.
    public static func sessionCookieName(_ requestClass: RequestClass) -> String {
        switch requestClass {
        case .proxiedHTTPS: return "__Host-kh"
        case .loopback: return "kh"
        case .cleartext: return "khl"
        }
    }

    /// Device cookie name per class: `__Host-khd` on HTTPS, `khd` otherwise.
    public static func deviceCookieName(_ requestClass: RequestClass) -> String {
        requestClass == .proxiedHTTPS ? "__Host-khd" : "khd"
    }

    /// 30 days.
    public static let deviceCookieMaxAge = 2_592_000

    // MARK: Parsing

    /// Every `(name, value)` pair of the `Cookie` field(s), in order. Malformed pairs are skipped.
    public static func cookiePairs(_ headers: HTTPHeaders) -> [(name: String, value: String)] {
        var out: [(name: String, value: String)] = []
        for field in headers.all("cookie") {
            for part in field.split(separator: ";") {
                let trimmed = part.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
                guard let eq = trimmed.firstIndex(of: "=") else { continue }
                let name = String(trimmed[..<eq])
                var value = String(trimmed[trimmed.index(after: eq)...])
                if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
                    value = String(value.dropFirst().dropLast())
                }
                guard !name.isEmpty else { continue }
                out.append((name, value))
                if out.count >= 64 { return out }
            }
        }
        return out
    }

    /// Values of the cookie called exactly `name`, at most 4. A browser can send several cookies with
    /// one name (a sibling origin can plant one), so the caller tries each instead of trusting the first.
    public static func cookieValues(_ name: String, in headers: HTTPHeaders) -> [String] {
        var out: [String] = []
        for pair in cookiePairs(headers) where pair.name == name {
            if !out.contains(pair.value) { out.append(pair.value) }
            if out.count >= 4 { break }
        }
        return out
    }

    /// Candidate session tokens for a request of `requestClass`: only the cookie of that class is
    /// read, and only values shaped like a token (43 base64url characters).
    public static func sessionTokens(_ headers: HTTPHeaders, requestClass: RequestClass) -> [String] {
        cookieValues(sessionCookieName(requestClass), in: headers).filter(isTokenShaped)
    }

    /// Candidate device cookies for a request of `requestClass`.
    public static func deviceCookies(_ headers: HTTPHeaders, requestClass: RequestClass) -> [String] {
        cookieValues(deviceCookieName(requestClass), in: headers).filter { $0.utf8.count <= 256 }
    }

    /// 32 random bytes in base64url are exactly 43 characters.
    public static func isTokenShaped(_ value: String) -> Bool {
        value.utf8.count == 43 && value.utf8.allSatisfy { c in
            (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || (c >= 0x30 && c <= 0x39) || c == 0x2D || c == 0x5F
        }
    }

    // MARK: Set-Cookie values

    private static func attributes(_ requestClass: RequestClass) -> String {
        // `__Host-` requires Secure, Path=/ and no Domain.
        requestClass == .proxiedHTTPS ? "; Path=/; Secure; HttpOnly; SameSite=Strict" : "; Path=/; HttpOnly; SameSite=Strict"
    }

    /// `Set-Cookie` value for a new session. No `Max-Age`: the cookie dies with the browser; the
    /// lifetime is enforced by the server.
    public static func sessionSetCookie(token: String, requestClass: RequestClass) -> String {
        precondition(isTokenShaped(token), "session token has an unexpected shape")
        return "\(sessionCookieName(requestClass))=\(token)\(attributes(requestClass))"
    }

    /// `Set-Cookie` value that deletes the session cookie.
    public static func sessionClearCookie(requestClass: RequestClass) -> String {
        "\(sessionCookieName(requestClass))=\(attributes(requestClass)); Max-Age=0"
    }

    /// `Set-Cookie` value for the device marker (30 days).
    public static func deviceSetCookie(value: String, requestClass: RequestClass) -> String {
        precondition(value.utf8.allSatisfy { c in
            (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || (c >= 0x30 && c <= 0x39) || c == 0x2D || c == 0x5F || c == 0x2E
        }, "device cookie has an unexpected shape")
        return "\(deviceCookieName(requestClass))=\(value)\(attributes(requestClass)); Max-Age=\(deviceCookieMaxAge)"
    }
}
