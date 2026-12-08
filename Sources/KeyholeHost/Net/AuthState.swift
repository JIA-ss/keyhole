import Foundation
import KeyholeCore

/// Passwords, sessions and the login limiter of one server. Confined to the `net` queue (design
/// section 4): nothing here is touched from the `auth` queue, which only runs PBKDF2.
public final class AuthState {
    /// The loaded password records; `nil` when `auth.json` vanished or became invalid while running
    /// (logins are then refused).
    public var auth: AuthFile?
    public var sessions: SessionStore
    public var limiter: LoginLimiter
    public let deviceKey: [UInt8]
    /// `true` when the main password came from `KEYHOLE_PASSWORD` (`--test-password-from-env`).
    public let testPasswordInUse: Bool
    /// Where the limiter state is persisted; `nil` keeps it in memory only (unit tests).
    private let stateDirectory: StateDirectory?
    private var savedLimiter: LoginLimiter.Persisted?

    /// PBKDF2 only (design section 4).
    let verifyQueue = DispatchQueue(label: "dev.keyhole.auth")

    public init(auth: AuthFile?, sessions: SessionStore, limiter: LoginLimiter = LoginLimiter(), deviceKey: [UInt8],
                testPasswordInUse: Bool = false, stateDirectory: StateDirectory? = nil) {
        self.auth = auth
        self.sessions = sessions
        self.limiter = limiter
        self.deviceKey = deviceKey
        self.testPasswordInUse = testPasswordInUse
        self.stateDirectory = stateDirectory
        self.savedLimiter = limiter.persisted
    }

    /// Writes `limiter.json` when the persisted part (daily count, revoked devices) changed.
    func persistLimiterIfNeeded() {
        guard let stateDirectory else { return }
        let current = limiter.persisted
        guard current != savedLimiter else { return }
        savedLimiter = current
        stateDirectory.saveLimiter(current)
    }

    /// The live session a request of `requestClass` carries, if any. Every candidate cookie value is
    /// tried, because a browser can send several cookies with one name.
    func session(for headers: HTTPHeaders, requestClass: RequestClass, now: TimeInterval) -> (token: String, session: Session)? {
        for token in RequestSecurity.sessionTokens(headers, requestClass: requestClass) {
            if let session = sessions.lookup(token: token, requestClass: requestClass, now: now) {
                return (token, session)
            }
        }
        return nil
    }

    /// The limiter lane of a login attempt: the device lane when the request carries a device cookie
    /// that is valid for this request class (a marker earned on another class, that is with the other
    /// password, selects nothing), else the client-key lane.
    func lane(for headers: HTTPHeaders, requestClass: RequestClass, clientKey: ClientKey, wallNow: TimeInterval) -> LoginLimiter.Lane {
        for value in RequestSecurity.deviceCookies(headers, requestClass: requestClass) {
            if let id = DeviceCookie.verify(value, key: deviceKey, wallNow: wallNow, requestClass: requestClass,
                                            denylist: limiter.denylist) {
                return .device(id)
            }
        }
        return .key(clientKey)
    }
}
