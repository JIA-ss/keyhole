import Foundation

/// How a request reached the server. Decides password, cookie and input rights (design 10.2).
public enum RequestClass: String, Sendable, Equatable, Hashable, CaseIterable {
    /// Peer is a trusted proxy and said `X-Forwarded-Proto: https`.
    case proxiedHTTPS
    /// Peer is loopback and the request was not proxied.
    case loopback
    /// Everything else, including proxied without HTTPS.
    case cleartext

    /// The value sent to the client in `hello.conn`.
    public var connectionKind: ConnectionKind {
        switch self {
        case .proxiedHTTPS: return .https
        case .loopback: return .loopback
        case .cleartext: return .cleartext
        }
    }

    /// The URL scheme an `Origin` header must carry for this class.
    public var originScheme: String {
        self == .proxiedHTTPS ? "https" : "http"
    }
}

/// An IPv4 or IPv6 address. IPv4-mapped IPv6 addresses are stored as IPv4.
public struct PeerAddress: Sendable, Hashable, CustomStringConvertible {
    /// 4 bytes (IPv4) or 16 bytes (IPv6), network order.
    public let bytes: [UInt8]

    public var isIPv4: Bool { bytes.count == 4 }

    public init?(bytes: [UInt8]) {
        if bytes.count == 16, bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xFF, bytes[11] == 0xFF {
            self.bytes = Array(bytes[12...])
        } else if bytes.count == 4 || bytes.count == 16 {
            self.bytes = bytes
        } else {
            return nil
        }
    }

    /// Parses a literal: `192.0.2.1`, `2001:db8::1`, `[2001:db8::1]`, `fe80::1%en0` (zone dropped).
    /// Host names are not resolved.
    public init?(_ text: String) {
        var s = text
        if s.hasPrefix("["), s.hasSuffix("]") { s = String(s.dropFirst().dropLast()) }
        if let percent = s.firstIndex(of: "%") { s = String(s[..<percent]) }
        guard !s.isEmpty, s.utf8.count <= 64 else { return nil }
        var v4 = in_addr()
        if s.withCString({ inet_pton(AF_INET, $0, &v4) }) == 1 {
            let raw = withUnsafeBytes(of: &v4) { Array($0) }
            // inet_pton accepts only dotted-quad with four parts, but be strict about leading zeros too.
            guard s.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ $0.count == 1 || !$0.hasPrefix("0") }) else { return nil }
            self.init(bytes: raw)
            return
        }
        var v6 = in6_addr()
        if s.withCString({ inet_pton(AF_INET6, $0, &v6) }) == 1 {
            self.init(bytes: withUnsafeBytes(of: &v6) { Array($0) })
            return
        }
        return nil
    }

    /// 127.0.0.0/8 or ::1.
    public var isLoopback: Bool {
        if isIPv4 { return bytes[0] == 127 }
        return bytes[0..<15].allSatisfy { $0 == 0 } && bytes[15] == 1
    }

    /// 0.0.0.0 or ::.
    public var isUnspecified: Bool {
        bytes.allSatisfy { $0 == 0 }
    }

    /// Canonical text: dotted quad, or RFC 5952 IPv6 without brackets.
    public var description: String {
        if isIPv4 { return bytes.map(String.init).joined(separator: ".") }
        var addr = in6_addr()
        withUnsafeMutableBytes(of: &addr) { $0.copyBytes(from: bytes) }
        var buf = [CChar](repeating: 0, count: 64)
        guard inet_ntop(AF_INET6, &addr, &buf, socklen_t(buf.count)) != nil else { return "::" }
        return String(decoding: buf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// The form used in a `Host` header or URL: IPv6 in brackets.
    public var hostText: String {
        isIPv4 ? description : "[\(description)]"
    }
}

/// The mandatory Host allowlist, request classification and the Origin rule (design 5.1).
public struct HostPolicy: Sendable, Equatable {
    public let port: UInt16
    public private(set) var bindAddresses: [PeerAddress]
    /// `--allowed-host` values in canonical form.
    public let allowedHosts: [String]
    public let trustedProxies: [PeerAddress]
    /// Every accepted `Host` value, canonical (lower case).
    public private(set) var entries: Set<String>

    /// - Parameters:
    ///   - port: the listening port.
    ///   - bindAddresses: the literal bind address, or with `--bind-all` every interface address.
    ///     Unspecified addresses (`0.0.0.0`, `::`) never become entries.
    ///   - allowedHosts: `host[:port]` values, already validated with `canonicalHost`.
    ///   - trustedProxies: empty by default; `--behind-proxy` sets 127.0.0.1 and ::1.
    public init(port: UInt16, bindAddresses: [PeerAddress] = [], allowedHosts: [String] = [],
                trustedProxies: [PeerAddress] = []) {
        self.port = port
        self.bindAddresses = bindAddresses
        self.allowedHosts = allowedHosts.compactMap(HostPolicy.canonicalHost)
        self.trustedProxies = trustedProxies
        self.entries = []
        rebuild()
    }

    /// Replaces the bind addresses (interface list changed).
    public mutating func setBindAddresses(_ addresses: [PeerAddress]) {
        bindAddresses = addresses
        rebuild()
    }

    private mutating func rebuild() {
        var set = Set<String>()
        var names = ["localhost", "127.0.0.1", "[::1]"]
        for a in bindAddresses where !a.isUnspecified { names.append(a.hostText) }
        for n in names {
            set.insert("\(n):\(port)")
            // Browsers omit the default port of the scheme.
            if port == 80 { set.insert(n) }
        }
        for h in allowedHosts { set.insert(h) }
        entries = set
    }

    /// Validates and lower-cases one `host[:port]` value. Accepts DNS names, IPv4 literals and
    /// bracketed IPv6 literals. Returns `nil` for anything else (wildcards, schemes, paths, spaces).
    public static func canonicalHost(_ raw: String) -> String? {
        let s = raw.lowercased()
        guard !s.isEmpty, s.utf8.count <= 255 else { return nil }
        var hostPart = Substring(s)
        var portPart: Substring?
        if s.hasPrefix("[") {
            guard let close = s.firstIndex(of: "]") else { return nil }
            hostPart = s[s.startIndex...close]
            let rest = s[s.index(after: close)...]
            if !rest.isEmpty {
                guard rest.hasPrefix(":") else { return nil }
                portPart = rest.dropFirst()
            }
            guard let addr = PeerAddress(String(hostPart)), !addr.isIPv4 else { return nil }
            hostPart = Substring(addr.hostText)
        } else {
            if let colon = s.lastIndex(of: ":") {
                hostPart = s[..<colon]
                portPart = s[s.index(after: colon)...]
            }
            guard isDNSName(hostPart) else { return nil }
        }
        if let portPart {
            guard !portPart.isEmpty, portPart.count <= 5, portPart.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
                  !portPart.hasPrefix("0"), let p = Int(portPart), p >= 1, p <= 65535 else { return nil }
            return "\(hostPart):\(p)"
        }
        return String(hostPart)
    }

    private static func isDNSName(_ s: Substring) -> Bool {
        guard !s.isEmpty, s.utf8.count <= 253, !s.hasSuffix(".") else { return false }
        for label in s.split(separator: ".", omittingEmptySubsequences: false) {
            guard !label.isEmpty, label.utf8.count <= 63, !label.hasPrefix("-"), !label.hasSuffix("-") else { return false }
            guard label.utf8.allSatisfy({ c in
                (c >= 0x61 && c <= 0x7A) || (c >= 0x30 && c <= 0x39) || c == 0x2D
            }) else { return false }
        }
        return true
    }

    /// `true` when `text` contains only characters a canonical entry can contain. A second line of
    /// defence for values placed into the Content-Security-Policy header.
    public static func isCanonicalHostText(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.allSatisfy { c in
            (c >= 0x61 && c <= 0x7A) || (c >= 0x30 && c <= 0x39) || c == 0x2D || c == 0x2E || c == 0x3A
                || c == 0x5B || c == 0x5D
        }
    }

    /// The canonical text of the allowlist entry that `rawHost` matches, or `nil` (answer `421`).
    public func match(_ rawHost: String?) -> String? {
        guard let rawHost, let canonical = HostPolicy.canonicalHost(rawHost) else { return nil }
        return entries.contains(canonical) ? canonical : nil
    }

    public func isTrustedProxy(_ peer: PeerAddress) -> Bool {
        trustedProxies.contains(peer)
    }

    /// `true` when the request came through a trusted proxy: the peer is one and it added at least one
    /// `X-Forwarded-*` field. A direct loopback client of the same address adds none.
    public func isProxied(peer: PeerAddress, headers: HTTPHeaders) -> Bool {
        guard isTrustedProxy(peer) else { return false }
        return headers.count(of: "x-forwarded-for") > 0 || headers.count(of: "x-forwarded-proto") > 0
            || headers.count(of: "x-forwarded-host") > 0
    }

    public func classify(peer: PeerAddress, headers: HTTPHeaders) -> RequestClass {
        if isProxied(peer: peer, headers: headers) {
            return headers["x-forwarded-proto"]?.lowercased() == "https" ? .proxiedHTTPS : .cleartext
        }
        return peer.isLoopback ? .loopback : .cleartext
    }

    /// The host the browser addressed: `X-Forwarded-Host` when proxied and present, else `Host`.
    /// Returns the matched canonical entry, or `nil` (answer `421` and close).
    public func requestHost(peer: PeerAddress, headers: HTTPHeaders) -> String? {
        if isProxied(peer: peer, headers: headers), headers.count(of: "x-forwarded-host") > 0 {
            return match(headers["x-forwarded-host"])
        }
        return match(headers["host"])
    }

    /// The Origin rule for `POST /login`, `POST /logout` and `GET /ws`.
    ///
    /// `Origin` must be `<scheme>://<allowlisted host>` with scheme `https` for `proxiedHTTPS` and
    /// `http` otherwise; or `Origin: null` together with `Sec-Fetch-Site: same-origin`.
    public func originAllowed(origin: String?, secFetchSite: String?, requestClass: RequestClass) -> Bool {
        guard let origin else { return false }
        if origin == "null" { return secFetchSite == "same-origin" }
        let prefix = requestClass.originScheme + "://"
        guard origin.hasPrefix(prefix) else { return false }
        let host = String(origin.dropFirst(prefix.count))
        // The serialisation of an origin has no path, query or userinfo.
        guard !host.contains("/"), !host.contains("@"), !host.contains("?"), !host.contains("#") else { return false }
        return match(host) != nil
    }

    /// Convenience over `originAllowed(origin:secFetchSite:requestClass:)`.
    public func originAllowed(headers: HTTPHeaders, requestClass: RequestClass) -> Bool {
        guard headers.count(of: "origin") == 1 else { return false }
        return originAllowed(origin: headers["origin"], secFetchSite: headers["sec-fetch-site"], requestClass: requestClass)
    }
}
