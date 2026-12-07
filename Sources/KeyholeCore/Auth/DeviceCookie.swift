import Foundation
import CryptoKit

/// The device marker of the OWASP device-cookie scheme (design 10.3).
///
/// Format: `v1.<deviceId>.<issuedAt>.<HMAC-SHA256>`, every part base64url or decimal. It
/// authenticates nothing; it only selects a limiter lane, so an owner who has logged in from a browser
/// before cannot be locked out by somebody sharing the same address.
public enum DeviceCookie {
    public static let version = "v1"
    /// 30 days, the cookie's `Max-Age`.
    public static let maxAge: TimeInterval = 2_592_000
    public static let keyBytes = 32

    /// A new key for `device.key` (0600).
    public static func generateKey() -> [UInt8] {
        SecureRandom.bytes(keyBytes)
    }

    /// A new random device id (16 bytes, base64url).
    public static func newDeviceId() -> String {
        Base64URL.encode(SecureRandom.bytes(16))
    }

    private static func mac(_ message: String, key: [UInt8]) -> [UInt8] {
        Array(HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: SymmetricKey(data: key)))
    }

    /// Issues a marker. `wallNow` is seconds since 1970.
    public static func issue(deviceId: String = newDeviceId(), key: [UInt8], wallNow: TimeInterval) -> String {
        let payload = "\(version).\(deviceId).\(Int64(wallNow))"
        return payload + "." + Base64URL.encode(mac(payload, key: key))
    }

    /// Returns the device id of a valid, unexpired marker that is not on the denylist.
    public static func verify(_ value: String, key: [UInt8], wallNow: TimeInterval,
                              denylist: DeviceDenylist = DeviceDenylist()) -> String? {
        guard value.utf8.count <= 256 else { return nil }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == Substring(version) else { return nil }
        let deviceId = String(parts[1])
        guard let idBytes = Base64URL.decode(deviceId), idBytes.count == 16 else { return nil }
        guard !parts[2].isEmpty, parts[2].utf8.count <= 12, parts[2].utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
              let issuedAt = Int64(parts[2]) else { return nil }
        guard let given = Base64URL.decode(String(parts[3])), given.count == 32 else { return nil }
        let payload = "\(parts[0]).\(parts[1]).\(parts[2])"
        guard PasswordHash.constantTimeEqual(mac(payload, key: key), [UInt8](given)) else { return nil }
        let age = wallNow - TimeInterval(issuedAt)
        // A marker from the future (clock stepped back) is tolerated for a day; older than 30 days is not.
        guard age <= maxAge, age >= -86400 else { return nil }
        guard !denylist.contains(deviceId) else { return nil }
        return deviceId
    }
}

/// Revoked device ids (10 consecutive failures revoke a device id). Bounded; oldest entries leave first.
public struct DeviceDenylist: Sendable, Equatable, Codable {
    public static let capacity = 1024

    public private(set) var ids: [String] = []

    public init() {}

    public func contains(_ id: String) -> Bool {
        ids.contains(id)
    }

    public mutating func add(_ id: String) {
        guard !ids.contains(id) else { return }
        ids.append(id)
        if ids.count > DeviceDenylist.capacity { ids.removeFirst(ids.count - DeviceDenylist.capacity) }
    }

    public mutating func removeAll() {
        ids.removeAll()
    }
}
