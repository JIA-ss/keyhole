import Foundation
import CommonCrypto
import CryptoKit

/// One stored password: PBKDF2-HMAC-SHA256 with a per-record salt.
public struct PasswordRecord: Codable, Sendable, Equatable {
    /// Always `pbkdf2-sha256`.
    public var kdf: String
    public var iter: Int
    /// Base64 (standard alphabet), 16 bytes.
    public var salt: String
    /// Base64 (standard alphabet), 32 bytes.
    public var hash: String

    public init(kdf: String, iter: Int, salt: String, hash: String) {
        self.kdf = kdf; self.iter = iter; self.salt = salt; self.hash = hash
    }
}

/// The contents of `auth.json` (0600): `{v:2, main:{...}, lan:{...}?}` (design 10.1).
public struct AuthFile: Codable, Sendable, Equatable {
    public static let currentVersion = 2

    public var v: Int
    /// Password for the `proxiedHTTPS` and `loopback` classes.
    public var main: PasswordRecord
    /// Separate password for the `cleartext` class. Without it cleartext logins are refused.
    public var lan: PasswordRecord?

    public init(main: PasswordRecord, lan: PasswordRecord? = nil) {
        self.v = AuthFile.currentVersion
        self.main = main
        self.lan = lan
    }

    public enum DecodeError: Error, Sendable, Equatable {
        case malformed
        case unsupportedVersion
        case invalidRecord
    }

    /// Strict decoding: version 2, known KDF, sane iteration count, well-formed salt and hash.
    public static func decode(_ data: Data) throws(DecodeError) -> AuthFile {
        guard data.count <= 16384, let file = try? JSONDecoder().decode(AuthFile.self, from: data) else {
            throw .malformed
        }
        guard file.v == currentVersion else { throw .unsupportedVersion }
        guard PasswordHash.isWellFormed(file.main) else { throw .invalidRecord }
        if let lan = file.lan, !PasswordHash.isWellFormed(lan) { throw .invalidRecord }
        return file
    }

    /// Stable, human-readable JSON for writing to disk.
    public func encode() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        // Encoding a struct of strings and integers cannot fail.
        return (try? encoder.encode(self)) ?? Data()
    }

    /// The record a request of `requestClass` is checked against: the LAN password for `cleartext`
    /// only, the main password for everything else. `nil` when cleartext has no password set.
    public func record(for requestClass: RequestClass) -> PasswordRecord? {
        requestClass == .cleartext ? lan : main
    }
}

/// Password hashing, verification, the strength floor and the generator (design 10.1).
public enum PasswordHash {
    public static let kdfName = "pbkdf2-sha256"
    public static let defaultIterations = 600_000
    /// Records with fewer iterations are refused when `auth.json` is loaded.
    public static let minimumStoredIterations = 100_000
    /// Upper bound, so a hostile `auth.json` cannot stall the `auth` queue for minutes.
    public static let maximumStoredIterations = 10_000_000
    public static let minimumLength = 12
    public static let saltBytes = 16
    public static let hashBytes = 32

    public enum Problem: Error, Sendable, Equatable {
        /// Fewer than 12 characters.
        case tooShort
        /// More than 1024 UTF-8 bytes (the login form cap).
        case tooLong
        /// Contains a control character or line break, which the login form cannot carry reliably.
        case controlCharacter
    }

    /// The strength floor for `set-password`. `nil` means acceptable.
    public static func problem(with password: String) -> Problem? {
        if password.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) { return .controlCharacter }
        if password.count < minimumLength { return .tooShort }
        if password.utf8.count > WireLimits.maxPasswordBytes { return .tooLong }
        return nil
    }

    /// Raw PBKDF2-HMAC-SHA256.
    public static func derive(password: String, salt: [UInt8], iterations: Int) -> [UInt8] {
        precondition(iterations >= 1 && iterations <= Int(UInt32.max))
        var out = [UInt8](repeating: 0, count: hashBytes)
        // Swift bridges the String to a NUL-terminated UTF-8 buffer; the explicit length makes
        // interior NULs and the empty string behave.
        let status = CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), password, password.utf8.count,
                                          salt, salt.count,
                                          CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(iterations),
                                          &out, out.count)
        precondition(status == kCCSuccess, "PBKDF2 failed")
        return out
    }

    /// Creates a record. `salt` is random unless given (tests).
    public static func makeRecord(password: String, iterations: Int = defaultIterations,
                                  salt: [UInt8]? = nil) -> PasswordRecord {
        let s = salt ?? SecureRandom.bytes(saltBytes)
        let h = derive(password: password, salt: s, iterations: iterations)
        return PasswordRecord(kdf: kdfName, iter: iterations, salt: Data(s).base64EncodedString(),
                              hash: Data(h).base64EncodedString())
    }

    /// Shape check without the iteration floor (used by `verify`).
    static func decoded(_ record: PasswordRecord) -> (salt: [UInt8], hash: [UInt8])? {
        guard record.kdf == kdfName, record.iter >= 1, record.iter <= maximumStoredIterations,
              let salt = Data(base64Encoded: record.salt), salt.count >= 8, salt.count <= 64,
              let hash = Data(base64Encoded: record.hash), hash.count == hashBytes else { return nil }
        return ([UInt8](salt), [UInt8](hash))
    }

    /// `true` when a record loaded from disk is acceptable.
    public static func isWellFormed(_ record: PasswordRecord) -> Bool {
        decoded(record) != nil && record.iter >= minimumStoredIterations
    }

    /// Verifies a password attempt. Pure and slow (about 85 ms at 600k iterations): run it on the
    /// `auth` queue. Attempts longer than the form cap are refused without hashing.
    public static func verify(password: String, record: PasswordRecord) -> Bool {
        guard let (salt, hash) = decoded(record) else { return false }
        guard password.utf8.count <= WireLimits.maxPasswordBytes else { return false }
        let attempt = derive(password: password, salt: salt, iterations: record.iter)
        return constantTimeEqual(attempt, hash)
    }

    /// Runs the same amount of work as `verify` against a throwaway record. Used when no record
    /// exists for the request class, so the response time does not reveal that.
    public static func burn(iterations: Int = defaultIterations) {
        _ = derive(password: "keyhole-timing-equaliser", salt: [UInt8](repeating: 0x5A, count: saltBytes), iterations: iterations)
    }

    /// Length- and content-independent comparison: compares HMACs of both inputs under a random key.
    public static func constantTimeEqual(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        let key = SymmetricKey(size: .bits256)
        let ma = HMAC<SHA256>.authenticationCode(for: a, using: key)
        let mb = HMAC<SHA256>.authenticationCode(for: b, using: key)
        return ma == mb
    }

    /// 32 symbols, 5 bits each; look-alikes (0/O, 1/l/I) are left out.
    static let generatorAlphabet = Array("abcdefghijkmnpqrstuvwxyz23456789")

    /// A random 20-character password in four groups of five (100 bits): `xxxxx-xxxxx-xxxxx-xxxxx`.
    public static func generate(random: [UInt8]? = nil) -> String {
        let bytes = random ?? SecureRandom.bytes(20)
        precondition(bytes.count == 20)
        var groups: [String] = []
        for g in 0..<4 {
            // 32 divides 256, so `& 31` is unbiased.
            groups.append(String(bytes[(g * 5)..<(g * 5 + 5)].map { generatorAlphabet[Int($0 & 31)] }))
        }
        return groups.joined(separator: "-")
    }
}
