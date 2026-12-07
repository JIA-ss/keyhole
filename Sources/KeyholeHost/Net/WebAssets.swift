import Foundation
import KeyholeCore

/// The static files of the browser client (design sections 1, 3.2 and 5.1).
///
/// The table is an exact-match list of file names; nothing is ever built from a request path, so no
/// path traversal is possible. By default the bytes come from the generated Swift source
/// (`scripts/gen-web-assets.sh`); with `--web-root` they are read from that directory on every
/// request, which is what makes editing the client without rebuilding possible.
public struct WebAssets: Sendable {
    public struct Asset: Sendable, Equatable {
        public let name: String
        public let contentType: String
        public let data: Data
    }

    /// The two pages are reachable only as `/login` and `/`; every other file is served at `/<name>`.
    public static let loginPage = "login.html"
    public static let appPage = "index.html"

    /// The opening tag that occurs exactly once in `login.html`. The server selects a variant of the
    /// page by adding class tokens to it (see the comment at the top of that file).
    static let loginBodyTag = "<body class=\"login\">"

    /// Variants of the sign-in page (class tokens on the body tag).
    public struct LoginVariant: OptionSet, Sendable, Hashable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        /// The request arrived over an unencrypted connection.
        public static let cleartext = LoginVariant(rawValue: 1)
        /// 401: wrong password.
        public static let wrong = LoginVariant(rawValue: 2)
        /// 429: too many attempts.
        public static let limited = LoginVariant(rawValue: 4)
        /// Unencrypted sign-in is refused because no LAN password is set.
        public static let noLAN = LoginVariant(rawValue: 8)

        var classTokens: [String] {
            var out: [String] = []
            if contains(.cleartext) { out.append("s-cleartext") }
            if contains(.wrong) { out.append("s-wrong") }
            if contains(.limited) { out.append("s-limited") }
            if contains(.noLAN) { out.append("s-no-lan") }
            return out
        }
    }

    private let embedded: [String: Data]
    private let webRoot: String?

    /// - Parameter webRoot: directory to read from instead of the embedded table (`--web-root`).
    public init(webRoot: String? = nil) {
        self.webRoot = webRoot
        var table: [String: Data] = [:]
        for entry in GeneratedWebAssets.files {
            table[entry.name] = Data(base64Encoded: entry.base64) ?? Data()
        }
        embedded = table
    }

    /// Every embedded file name, sorted.
    public var names: [String] { embedded.keys.sorted() }

    /// `true` when files are read from disk.
    public var usesWebRoot: Bool { webRoot != nil }

    public static func contentType(for name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "html": return "text/html; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "js", "mjs": return "text/javascript; charset=utf-8"
        case "svg": return "image/svg+xml"
        case "json": return "application/json"
        case "png": return "image/png"
        case "ico": return "image/x-icon"
        default: return "application/octet-stream"
        }
    }

    /// The bytes of one known file, or `nil`. Only names of the embedded table are ever looked up,
    /// also under `--web-root`.
    public func file(_ name: String) -> Asset? {
        guard embedded[name] != nil else { return nil }
        let data: Data?
        if let webRoot {
            // `name` is a key of the embedded table: no separators, no "..".
            data = FileManager.default.contents(atPath: (webRoot as NSString).appendingPathComponent(name))
        } else {
            data = embedded[name]
        }
        guard let data else { return nil }
        return Asset(name: name, contentType: WebAssets.contentType(for: name), data: data)
    }

    /// The asset served for a request path, or `nil` (answer `404`). `/login` and `/` are routed by
    /// `AppRouter`; the two page files are not reachable under their own names.
    public func staticAsset(path: String) -> Asset? {
        guard path.hasPrefix("/") else { return nil }
        let name = String(path.dropFirst())
        guard name != WebAssets.loginPage, name != WebAssets.appPage else { return nil }
        return file(name)
    }

    /// The app page.
    public func appPage() -> Data? {
        file(WebAssets.appPage)?.data
    }

    /// The sign-in page with the class tokens of `variant` added to its body tag.
    public func loginPage(_ variant: LoginVariant) -> Data? {
        guard let raw = file(WebAssets.loginPage)?.data else { return nil }
        let tokens = variant.classTokens
        guard !tokens.isEmpty, let text = String(data: raw, encoding: .utf8) else { return raw }
        guard let range = text.range(of: WebAssets.loginBodyTag) else { return raw }
        let tag = "<body class=\"login \(tokens.joined(separator: " "))\">"
        return Data(text.replacingCharacters(in: range, with: tag).utf8)
    }

    /// Checks that a `--web-root` directory holds every file the client needs. Returns the missing names.
    public func missingFiles() -> [String] {
        names.filter { file($0) == nil }
    }
}
