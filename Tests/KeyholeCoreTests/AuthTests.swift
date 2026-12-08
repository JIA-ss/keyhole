import XCTest
import CryptoKit
@testable import KeyholeCore

final class PasswordHashTests: XCTestCase {
    private let salt = Array("salt".utf8)

    func testPBKDF2KnownVectors() {
        // PBKDF2-HMAC-SHA256, password "password", salt "salt", dkLen 32.
        XCTAssertEqual(Hex.encode(PasswordHash.derive(password: "password", salt: salt, iterations: 1)),
                       "120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b")
        XCTAssertEqual(Hex.encode(PasswordHash.derive(password: "password", salt: salt, iterations: 2)),
                       "ae4d0c95af6b46d32d0adff928f06dd02a303f8ef3c251dfd6e2d85a95474c43")
        XCTAssertEqual(Hex.encode(PasswordHash.derive(password: "password", salt: salt, iterations: 4096)),
                       "c5e478d59288c841aa530db6845c4c8d962893a001ce4e11a4963873aa98134a")
    }

    func testDeriveHandlesEmptyAndNonASCIIPasswords() {
        let empty = PasswordHash.derive(password: "", salt: salt, iterations: 10)
        XCTAssertEqual(empty.count, 32)
        XCTAssertNotEqual(empty, PasswordHash.derive(password: "a", salt: salt, iterations: 10))
        let a = PasswordHash.derive(password: "p\u{E4}ssw\u{F6}rd-\u{1F511}", salt: salt, iterations: 10)
        let b = PasswordHash.derive(password: "passwo\u{308}rd", salt: salt, iterations: 10)
        XCTAssertNotEqual(a, b)
        XCTAssertNotEqual(PasswordHash.derive(password: "x", salt: [1, 2, 3, 4, 5, 6, 7, 8], iterations: 10),
                          PasswordHash.derive(password: "x", salt: [1, 2, 3, 4, 5, 6, 7, 9], iterations: 10))
    }

    func testRecordRoundTrip() {
        let record = PasswordHash.makeRecord(password: "correct horse battery", iterations: 100_000)
        XCTAssertEqual(record.kdf, "pbkdf2-sha256")
        XCTAssertEqual(record.iter, 100_000)
        XCTAssertEqual(Data(base64Encoded: record.salt)?.count, 16)
        XCTAssertEqual(Data(base64Encoded: record.hash)?.count, 32)
        XCTAssertTrue(PasswordHash.isWellFormed(record))
        XCTAssertTrue(PasswordHash.verify(password: "correct horse battery", record: record))
        XCTAssertFalse(PasswordHash.verify(password: "correct horse batterY", record: record))
        XCTAssertFalse(PasswordHash.verify(password: "", record: record))
        XCTAssertFalse(PasswordHash.verify(password: "correct horse battery ", record: record))
    }

    func testDefaultIterationCountIs600000() {
        XCTAssertEqual(PasswordHash.defaultIterations, 600_000)
        let record = PasswordHash.makeRecord(password: "correct horse battery")
        XCTAssertEqual(record.iter, 600_000)
        XCTAssertTrue(PasswordHash.verify(password: "correct horse battery", record: record))
    }

    func testSaltsAreRandom() {
        let a = PasswordHash.makeRecord(password: "correct horse battery", iterations: 1000)
        let b = PasswordHash.makeRecord(password: "correct horse battery", iterations: 1000)
        XCTAssertNotEqual(a.salt, b.salt)
        XCTAssertNotEqual(a.hash, b.hash)
    }

    func testMalformedRecordsNeverVerify() {
        var record = PasswordHash.makeRecord(password: "correct horse battery", iterations: 1000)
        XCTAssertTrue(PasswordHash.verify(password: "correct horse battery", record: record))
        XCTAssertFalse(PasswordHash.isWellFormed(record), "below the stored-iteration floor")
        record.kdf = "md5"
        XCTAssertFalse(PasswordHash.verify(password: "correct horse battery", record: record))
        record = PasswordHash.makeRecord(password: "correct horse battery", iterations: 1000)
        record.hash = "AAAA"
        XCTAssertFalse(PasswordHash.verify(password: "correct horse battery", record: record))
        record = PasswordHash.makeRecord(password: "correct horse battery", iterations: 1000)
        record.salt = "!!!"
        XCTAssertFalse(PasswordHash.verify(password: "correct horse battery", record: record))
        record = PasswordHash.makeRecord(password: "correct horse battery", iterations: 1000)
        record.iter = 0
        XCTAssertFalse(PasswordHash.verify(password: "correct horse battery", record: record))
        record.iter = 2_000_000_000
        XCTAssertFalse(PasswordHash.verify(password: "correct horse battery", record: record), "absurd counts are refused, not computed")
    }

    func testOverlongPasswordIsRefusedWithoutHashing() {
        let record = PasswordHash.makeRecord(password: "correct horse battery", iterations: 1000)
        XCTAssertFalse(PasswordHash.verify(password: String(repeating: "a", count: 1025), record: record))
    }

    func testStrengthFloor() {
        XCTAssertEqual(PasswordHash.problem(with: "short"), .tooShort)
        XCTAssertEqual(PasswordHash.problem(with: "elevenchars"), .tooShort)
        XCTAssertNil(PasswordHash.problem(with: "twelve chars"))
        XCTAssertNil(PasswordHash.problem(with: String(repeating: "\u{4E2D}", count: 12)), "characters, not bytes")
        XCTAssertEqual(PasswordHash.problem(with: String(repeating: "a", count: 1025)), .tooLong)
        XCTAssertNil(PasswordHash.problem(with: String(repeating: "a", count: 1024)))
        XCTAssertEqual(PasswordHash.problem(with: "twelve chars\n"), .controlCharacter)
        XCTAssertEqual(PasswordHash.problem(with: "twelve\tcharacters"), .controlCharacter)
        XCTAssertEqual(PasswordHash.problem(with: "twelve\u{0}characters"), .controlCharacter)
        XCTAssertEqual(PasswordHash.problem(with: "twelve\u{7F}characters"), .controlCharacter)
    }

    func testGeneratorShape() {
        var seen = Set<String>()
        for _ in 0..<50 {
            let p = PasswordHash.generate()
            XCTAssertEqual(p.count, 23)
            let groups = p.split(separator: "-")
            XCTAssertEqual(groups.count, 4)
            for g in groups {
                XCTAssertEqual(g.count, 5)
                XCTAssertTrue(g.allSatisfy { "abcdefghijkmnpqrstuvwxyz23456789".contains($0) }, p)
            }
            XCTAssertNil(PasswordHash.problem(with: p))
            seen.insert(p)
        }
        XCTAssertEqual(seen.count, 50)
    }

    func testGeneratorIsUnbiasedOverTheAlphabet() {
        XCTAssertEqual(PasswordHash.generatorAlphabet.count, 32, "32 symbols: 5 bits each, 100 bits in 20 characters")
        XCTAssertEqual(Set(PasswordHash.generatorAlphabet).count, 32)
        XCTAssertEqual(PasswordHash.generate(random: [UInt8](repeating: 0, count: 20)), "aaaaa-aaaaa-aaaaa-aaaaa")
        XCTAssertEqual(PasswordHash.generate(random: [UInt8](repeating: 255, count: 20)), "99999-99999-99999-99999")
        XCTAssertEqual(PasswordHash.generate(random: [UInt8](repeating: 32, count: 20)), "aaaaa-aaaaa-aaaaa-aaaaa")
        // No look-alikes.
        for c in "lo01" { XCTAssertFalse(PasswordHash.generatorAlphabet.contains(c)) }
    }

    func testConstantTimeEqual() {
        XCTAssertTrue(PasswordHash.constantTimeEqual([1, 2, 3], [1, 2, 3]))
        XCTAssertFalse(PasswordHash.constantTimeEqual([1, 2, 3], [1, 2, 4]))
        XCTAssertFalse(PasswordHash.constantTimeEqual([1, 2, 3], [1, 2]))
        XCTAssertTrue(PasswordHash.constantTimeEqual([], []))
    }
}

final class AuthFileTests: XCTestCase {
    private func record(_ password: String) -> PasswordRecord {
        PasswordHash.makeRecord(password: password, iterations: 100_000, salt: [UInt8](repeating: 3, count: 16))
    }

    func testRoundTrip() throws {
        let file = AuthFile(main: record("main password 1"), lan: record("lan password 22"))
        XCTAssertEqual(file.v, 2)
        let decoded = try AuthFile.decode(file.encode())
        XCTAssertEqual(decoded, file)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: file.encode()) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["v", "main", "lan"])
        XCTAssertEqual(Set((object["main"] as? [String: Any] ?? [:]).keys), ["kdf", "iter", "salt", "hash"])
    }

    func testLanIsOptional() throws {
        let file = AuthFile(main: record("main password 1"))
        let decoded = try AuthFile.decode(file.encode())
        XCTAssertNil(decoded.lan)
        XCTAssertFalse(String(decoding: file.encode(), as: UTF8.self).contains("lan"))
    }

    func testRecordPerRequestClass() {
        let file = AuthFile(main: record("main password 1"), lan: record("lan password 22"))
        XCTAssertEqual(file.record(for: .proxiedHTTPS), file.main)
        XCTAssertEqual(file.record(for: .loopback), file.main)
        XCTAssertEqual(file.record(for: .cleartext), file.lan)
        XCTAssertNil(AuthFile(main: record("main password 1")).record(for: .cleartext),
                     "no LAN password: a cleartext login cannot succeed with the main one")
    }

    func testRejections() {
        func decode(_ text: String) -> AuthFile.DecodeError? {
            do { _ = try AuthFile.decode(Data(text.utf8)); return nil } catch { return error }
        }
        let good = record("main password 1")
        XCTAssertEqual(decode(""), .malformed)
        XCTAssertEqual(decode("[]"), .malformed)
        XCTAssertEqual(decode(#"{"v":2}"#), .malformed)
        XCTAssertEqual(decode(#"{"v":1,"main":{"kdf":"pbkdf2-sha256","iter":600000,"salt":"\#(good.salt)","hash":"\#(good.hash)"}}"#), .unsupportedVersion)
        XCTAssertEqual(decode(#"{"v":2,"main":{"kdf":"plain","iter":600000,"salt":"\#(good.salt)","hash":"\#(good.hash)"}}"#), .invalidRecord)
        XCTAssertEqual(decode(#"{"v":2,"main":{"kdf":"pbkdf2-sha256","iter":10,"salt":"\#(good.salt)","hash":"\#(good.hash)"}}"#), .invalidRecord,
                       "a downgraded iteration count is refused")
        XCTAssertEqual(decode(#"{"v":2,"main":{"kdf":"pbkdf2-sha256","iter":600000,"salt":"","hash":"\#(good.hash)"}}"#), .invalidRecord)
        XCTAssertEqual(decode(#"{"v":2,"main":{"kdf":"pbkdf2-sha256","iter":600000,"salt":"\#(good.salt)","hash":"QUJD"}}"#), .invalidRecord)
        XCTAssertEqual(decode(#"{"v":2,"main":{"kdf":"pbkdf2-sha256","iter":600000,"salt":"\#(good.salt)","hash":"\#(good.hash)"},"lan":{"kdf":"x","iter":600000,"salt":"\#(good.salt)","hash":"\#(good.hash)"}}"#), .invalidRecord)
        XCTAssertEqual(decode(String(repeating: " ", count: 20000)), .malformed)
    }
}

final class SessionStoreTests: XCTestCase {
    private let key = ClientKey(PeerAddress("192.0.2.1")!)

    func testCreateAndLookup() {
        var store = SessionStore()
        let made = store.create(requestClass: .loopback, clientKey: key, now: 100)
        XCTAssertEqual(made.token.count, 43)
        XCTAssertTrue(RequestSecurity.isTokenShaped(made.token))
        XCTAssertEqual(Base64URL.decode(made.token)?.count, 32)
        XCTAssertTrue(made.ended.isEmpty)
        XCTAssertEqual(store.lookup(token: made.token, requestClass: .loopback, now: 101)?.id, made.session.id)
        XCTAssertNil(store.lookup(token: made.token + "x", requestClass: .loopback, now: 101))
        XCTAssertNil(store.lookup(token: "", requestClass: .loopback, now: 101))
        XCTAssertEqual(store.count, 1)
    }

    func testOnlyTheHashOfTheTokenIsKept() {
        var store = SessionStore()
        let bytes = [UInt8](repeating: 0xAB, count: 32)
        let made = store.create(requestClass: .loopback, clientKey: key, now: 0, tokenBytes: bytes)
        XCTAssertEqual(made.token, Base64URL.encode(bytes))
        XCTAssertEqual(made.session.id.hex, Hex.encode(SHA256.hash(data: Data(made.token.utf8))))
        XCTAssertEqual(made.session.id.hex.count, 64)
        XCTAssertFalse("\(made.session)".contains(made.token), "the session value never carries the token")
        XCTAssertFalse("\(store)".contains(made.token))
        XCTAssertTrue(made.session.logId.hasPrefix("s-"))
        XCTAssertEqual(made.session.logId.count, 10)
        XCTAssertFalse(made.session.id.hex.contains(made.session.logId.dropFirst(2)), "logId is not derived from the token")
    }

    func testSessionIsBoundToItsRequestClass() {
        var store = SessionStore()
        let made = store.create(requestClass: .cleartext, clientKey: key, now: 0)
        XCTAssertNil(store.lookup(token: made.token, requestClass: .proxiedHTTPS, now: 1), "a LAN session is no HTTPS session")
        XCTAssertNil(store.lookup(token: made.token, requestClass: .loopback, now: 1))
        XCTAssertNotNil(store.lookup(token: made.token, requestClass: .cleartext, now: 1))
        XCTAssertEqual(store.count, 1, "a class mismatch does not destroy the session")
    }

    func testIdleTimeout() {
        var store = SessionStore(absoluteLifetime: 1000, idleTimeout: 60)
        let made = store.create(requestClass: .loopback, clientKey: key, now: 0)
        XCTAssertNotNil(store.lookup(token: made.token, requestClass: .loopback, now: 59))
        // Looking a session up is not user activity.
        XCTAssertNil(store.lookup(token: made.token, requestClass: .loopback, now: 60))
        XCTAssertEqual(store.count, 0)
    }

    func testUserActivityExtendsIdleButNotAbsolute() {
        var store = SessionStore(absoluteLifetime: 100, idleTimeout: 60)
        let made = store.create(requestClass: .loopback, clientKey: key, now: 0)
        store.userActivity(id: made.session.id, now: 50)
        XCTAssertTrue(store.isLive(id: made.session.id, now: 99))
        store.userActivity(id: made.session.id, now: 99)
        XCTAssertFalse(store.isLive(id: made.session.id, now: 100), "absolute lifetime is not extended")
        XCTAssertEqual(store.sweep(now: 100).map(\.reason), [.expiredAbsolute])
    }

    func testActivityCannotReviveAnExpiredSession() {
        var store = SessionStore(absoluteLifetime: 1000, idleTimeout: 60)
        let made = store.create(requestClass: .loopback, clientKey: key, now: 0)
        store.userActivity(id: made.session.id, now: 61)
        XCTAssertFalse(store.isLive(id: made.session.id, now: 61))
        XCTAssertNil(store.lookup(token: made.token, requestClass: .loopback, now: 61))
    }

    func testActivityNeverMovesBackwards() {
        var store = SessionStore(absoluteLifetime: 1000, idleTimeout: 60)
        let made = store.create(requestClass: .loopback, clientKey: key, now: 0)
        store.userActivity(id: made.session.id, now: 50)
        store.userActivity(id: made.session.id, now: 10)
        XCTAssertEqual(store.all.first?.lastUserActivity, 50)
    }

    func testSweepReportsReasons() {
        var store = SessionStore(absoluteLifetime: 100, idleTimeout: 30)
        let a = store.create(requestClass: .loopback, clientKey: key, now: 0)
        let b = store.create(requestClass: .loopback, clientKey: key, now: 20)
        store.userActivity(id: a.session.id, now: 25)
        XCTAssertEqual(store.nextExpiry(), 50)
        XCTAssertTrue(store.sweep(now: 49).isEmpty)
        let ended = store.sweep(now: 52)
        XCTAssertEqual(ended.map(\.session.id), [b.session.id])
        XCTAssertEqual(ended.map(\.reason), [.expiredIdle])
        XCTAssertEqual(store.nextExpiry(), 55)
        XCTAssertEqual(store.sweep(now: 500).map(\.session.id), [a.session.id])
        XCTAssertNil(store.nextExpiry())
    }

    func testCapEvictsTheLongestIdleSession() {
        var store = SessionStore(maxSessions: 3, absoluteLifetime: 10_000, idleTimeout: 10_000)
        let a = store.create(requestClass: .loopback, clientKey: key, now: 0)
        let b = store.create(requestClass: .loopback, clientKey: key, now: 1)
        let c = store.create(requestClass: .loopback, clientKey: key, now: 2)
        store.userActivity(id: a.session.id, now: 10)
        let d = store.create(requestClass: .loopback, clientKey: key, now: 11)
        XCTAssertEqual(d.ended.map(\.session.id), [b.session.id])
        XCTAssertEqual(d.ended.map(\.reason), [.evicted])
        XCTAssertEqual(store.count, 3)
        XCTAssertNil(store.lookup(token: b.token, requestClass: .loopback, now: 12))
        XCTAssertNotNil(store.lookup(token: a.token, requestClass: .loopback, now: 12))
        XCTAssertNotNil(store.lookup(token: c.token, requestClass: .loopback, now: 12))
    }

    func testDefaultCapIsEight() {
        var store = SessionStore()
        XCTAssertEqual(store.maxSessions, 8)
        for i in 0..<12 { _ = store.create(requestClass: .loopback, clientKey: key, now: Double(i)) }
        XCTAssertEqual(store.count, 8)
    }

    func testCreateSweepsExpiredSessionsBeforeEvicting() {
        var store = SessionStore(maxSessions: 2, absoluteLifetime: 1000, idleTimeout: 10)
        _ = store.create(requestClass: .loopback, clientKey: key, now: 0)
        _ = store.create(requestClass: .loopback, clientKey: key, now: 1)
        let c = store.create(requestClass: .loopback, clientKey: key, now: 100)
        XCTAssertEqual(c.ended.map(\.reason), [.expiredIdle, .expiredIdle])
        XCTAssertEqual(store.count, 1)
    }

    func testRevoke() {
        var store = SessionStore()
        let a = store.create(requestClass: .loopback, clientKey: key, now: 0)
        let b = store.create(requestClass: .loopback, clientKey: key, now: 0)
        XCTAssertEqual(store.revoke(token: a.token)?.id, a.session.id)
        XCTAssertNil(store.revoke(token: a.token))
        XCTAssertNil(store.lookup(token: a.token, requestClass: .loopback, now: 1))
        XCTAssertNotNil(store.lookup(token: b.token, requestClass: .loopback, now: 1))
        XCTAssertEqual(store.revokeAll().map(\.id), [b.session.id])
        XCTAssertEqual(store.count, 0)
        XCTAssertFalse(store.isLive(id: b.session.id, now: 1))
    }

    func testTakeControlAtMostOncePerTenSeconds() {
        var store = SessionStore()
        let a = store.create(requestClass: .loopback, clientKey: key, now: 0)
        let b = store.create(requestClass: .loopback, clientKey: key, now: 0)
        XCTAssertTrue(store.allowTakeControl(id: a.session.id, now: 5))
        XCTAssertFalse(store.allowTakeControl(id: a.session.id, now: 14.9))
        XCTAssertTrue(store.allowTakeControl(id: b.session.id, now: 6), "the limit is per session")
        XCTAssertTrue(store.allowTakeControl(id: a.session.id, now: 15))
        XCTAssertFalse(store.allowTakeControl(id: SessionID(token: "nope"), now: 15))
    }

    func testDefaultLifetimes() {
        let store = SessionStore()
        XCTAssertEqual(store.absoluteLifetime, WireLimits.sessionAbsoluteLifetime)
        XCTAssertEqual(store.idleTimeout, WireLimits.sessionIdleTimeout)
        XCTAssertGreaterThan(store.absoluteLifetime, store.idleTimeout)
    }
}

final class DeviceCookieTests: XCTestCase {
    private let key = [UInt8](repeating: 0x11, count: 32)
    private let wall: TimeInterval = 1_800_000_000

    func testIssueAndVerify() {
        let id = DeviceCookie.newDeviceId()
        XCTAssertEqual(Base64URL.decode(id)?.count, 16)
        let cookie = DeviceCookie.issue(deviceId: id, key: key, wallNow: wall, requestClass: .loopback)
        XCTAssertTrue(cookie.hasPrefix("v2.\(id).1800000000.o."))
        XCTAssertEqual(DeviceCookie.verify(cookie, key: key, wallNow: wall + 10, requestClass: .loopback), id)
        // The value is a cookie-octet string: no quoting needed.
        XCTAssertTrue(cookie.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 | 0x20 >= 0x61 && $0 | 0x20 <= 0x7A) || $0 == 0x2E || $0 == 0x2D || $0 == 0x5F })
    }

    func testIdsAreRandom() {
        XCTAssertNotEqual(DeviceCookie.newDeviceId(), DeviceCookie.newDeviceId())
        XCTAssertNotEqual(DeviceCookie.generateKey(), DeviceCookie.generateKey())
        XCTAssertEqual(DeviceCookie.generateKey().count, 32)
    }

    func testWrongKeyOrTamperingFails() {
        let id = DeviceCookie.newDeviceId()
        let cookie = DeviceCookie.issue(deviceId: id, key: key, wallNow: wall, requestClass: .loopback)
        XCTAssertNil(DeviceCookie.verify(cookie, key: [UInt8](repeating: 0x12, count: 32), wallNow: wall, requestClass: .loopback))
        let other = DeviceCookie.newDeviceId()
        XCTAssertNil(DeviceCookie.verify(cookie.replacingOccurrences(of: id, with: other), key: key, wallNow: wall, requestClass: .loopback))
        XCTAssertNil(DeviceCookie.verify(cookie.replacingOccurrences(of: "1800000000", with: "1800000001"), key: key, wallNow: wall, requestClass: .loopback))
        XCTAssertNil(DeviceCookie.verify(String(cookie.dropLast()), key: key, wallNow: wall, requestClass: .loopback))
        XCTAssertNil(DeviceCookie.verify(cookie + "A", key: key, wallNow: wall, requestClass: .loopback))
        XCTAssertNil(DeviceCookie.verify("v1" + cookie.dropFirst(2), key: key, wallNow: wall, requestClass: .loopback))
    }

    func testGarbageIsRejected() {
        for bad in ["", "v2", "v2....", "v2.a.b.o.c", ".....", "v2.\(DeviceCookie.newDeviceId()).-5.o.AAAA", String(repeating: "A", count: 5000),
                    "v2.\(DeviceCookie.newDeviceId()).1800000000.o.", "v2.\(DeviceCookie.newDeviceId()).1800000000.o.AAAA.extra",
                    "v1.\(DeviceCookie.newDeviceId()).1800000000.AAAA"] {
            XCTAssertNil(DeviceCookie.verify(bad, key: key, wallNow: wall, requestClass: .loopback), bad)
        }
    }

    func testExpiry() {
        let id = DeviceCookie.newDeviceId()
        let cookie = DeviceCookie.issue(deviceId: id, key: key, wallNow: wall, requestClass: .loopback)
        XCTAssertEqual(DeviceCookie.verify(cookie, key: key, wallNow: wall + 2_592_000, requestClass: .loopback), id)
        XCTAssertNil(DeviceCookie.verify(cookie, key: key, wallNow: wall + 2_592_001, requestClass: .loopback), "30 days")
        XCTAssertEqual(DeviceCookie.verify(cookie, key: key, wallNow: wall - 3600, requestClass: .loopback), id, "a small backwards clock step is tolerated")
        XCTAssertNil(DeviceCookie.verify(cookie, key: key, wallNow: wall - 90_000, requestClass: .loopback))
    }

    func testDenylist() {
        let id = DeviceCookie.newDeviceId()
        let cookie = DeviceCookie.issue(deviceId: id, key: key, wallNow: wall, requestClass: .loopback)
        var deny = DeviceDenylist()
        XCTAssertEqual(DeviceCookie.verify(cookie, key: key, wallNow: wall, requestClass: .loopback, denylist: deny), id)
        deny.add(id)
        deny.add(id)
        XCTAssertEqual(deny.ids, [id])
        XCTAssertNil(DeviceCookie.verify(cookie, key: key, wallNow: wall, requestClass: .loopback, denylist: deny))
    }

    func testDenylistIsBounded() {
        var deny = DeviceDenylist()
        for i in 0..<1100 { deny.add("id-\(i)") }
        XCTAssertEqual(deny.ids.count, 1024)
        XCTAssertFalse(deny.contains("id-0"))
        XCTAssertTrue(deny.contains("id-1099"))
        deny.removeAll()
        XCTAssertTrue(deny.ids.isEmpty)
    }
}

final class LoginLimiterTests: XCTestCase {
    private func key(_ n: Int) -> LoginLimiter.Lane { .key(ClientKey(PeerAddress("192.0.2.\(n)")!)) }
    private let t0: TimeInterval = 1_800_000_000

    func testFiveConsecutiveFailuresLockForThirtySeconds() {
        var limiter = LoginLimiter()
        for i in 0..<4 {
            XCTAssertNil(limiter.recordFailure(key(1), now: t0 + Double(i)).lock)
            XCTAssertEqual(limiter.check(key(1), now: t0 + Double(i)), .allow)
        }
        XCTAssertEqual(limiter.recordFailure(key(1), now: t0 + 4).lock, .key)
        XCTAssertEqual(limiter.check(key(1), now: t0 + 4), .locked(retryAfter: 30, by: .key))
        XCTAssertEqual(limiter.check(key(1), now: t0 + 20).retryAfterSeconds, 14)
        XCTAssertEqual(limiter.check(key(1), now: t0 + 34), .allow)
        XCTAssertEqual(limiter.check(key(2), now: t0 + 5), .allow, "another client is not locked")
    }

    func testLockDoublesUpToOneHour() {
        var limiter = LoginLimiter()
        var now = t0
        for _ in 0..<5 { _ = limiter.recordFailure(key(1), now: now) }
        var expected: [TimeInterval] = []
        var observed: [TimeInterval] = []
        var d: TimeInterval = 30
        for _ in 0..<10 {
            guard case .locked(let retry, .key) = limiter.check(key(1), now: now) else { return XCTFail("not locked") }
            observed.append(retry)
            expected.append(d)
            d = min(3600, d * 2)
            now += retry
            XCTAssertEqual(limiter.check(key(1), now: now), .allow)
            // One more wrong password after the lock ran out locks again, for longer.
            XCTAssertEqual(limiter.recordFailure(key(1), now: now).lock, .key)
        }
        XCTAssertEqual(observed, expected)
        XCTAssertEqual(observed.last, 3600)
    }

    func testSuccessResetsTheKeyLane() {
        var limiter = LoginLimiter()
        for _ in 0..<4 { _ = limiter.recordFailure(key(1), now: t0) }
        limiter.recordSuccess(key(1), now: t0)
        for _ in 0..<4 { XCTAssertNil(limiter.recordFailure(key(1), now: t0 + 1).lock) }
        XCTAssertEqual(limiter.check(key(1), now: t0 + 1), .allow)
        XCTAssertEqual(limiter.recordFailure(key(1), now: t0 + 1).lock, .key)
    }

    func testGlobalLockAfterMoreThanTwentyFailuresInTenMinutes() {
        var limiter = LoginLimiter()
        // 20 failures from 20 different clients: no lock yet.
        for i in 0..<20 { XCTAssertNil(limiter.recordFailure(key(i + 1), now: t0 + Double(i)).lock) }
        XCTAssertEqual(limiter.check(key(200), now: t0 + 20), .allow)
        XCTAssertEqual(limiter.recordFailure(key(21), now: t0 + 20).lock, .global)
        XCTAssertEqual(limiter.check(key(200), now: t0 + 20), .locked(retryAfter: 300, by: .global), "everyone is locked")
        XCTAssertEqual(limiter.check(key(200), now: t0 + 320), .allow)
    }

    func testGlobalWindowSlides() {
        var limiter = LoginLimiter()
        for i in 0..<20 { _ = limiter.recordFailure(key(i + 1), now: t0) }
        // 10 minutes later the old failures no longer count.
        XCTAssertNil(limiter.recordFailure(key(30), now: t0 + 600).lock)
        XCTAssertEqual(limiter.check(key(31), now: t0 + 600), .allow)
    }

    func testGlobalLockDoubles() {
        var limiter = LoginLimiter()
        var now = t0
        for i in 0..<21 { _ = limiter.recordFailure(key(i + 1), now: now) }
        XCTAssertEqual(limiter.check(key(100), now: now), .locked(retryAfter: 300, by: .global))
        now += 300
        for i in 0..<21 { _ = limiter.recordFailure(key(i + 30), now: now) }
        XCTAssertEqual(limiter.check(key(100), now: now), .locked(retryAfter: 600, by: .global))
    }

    func testDailyCeiling() {
        var limits = LoginLimiter.Limits()
        limits.globalFailures = 1_000_000
        limits.keyFailures = 1_000_000
        var limiter = LoginLimiter(limits: limits)
        for i in 0..<199 { XCTAssertNil(limiter.recordFailure(key(1 + i % 200), now: t0 + Double(i)).lock) }
        XCTAssertEqual(limiter.dailyFailureCount(now: t0 + 199), 199)
        XCTAssertEqual(limiter.check(key(250), now: t0 + 199), .allow)
        XCTAssertEqual(limiter.recordFailure(key(250), now: t0 + 199).lock, .daily)
        guard case .locked(let retry, .daily) = limiter.check(key(251), now: t0 + 200) else { return XCTFail("daily lock expected") }
        XCTAssertGreaterThan(retry, 22 * 3600)
        XCTAssertLessThanOrEqual(retry, 24 * 3600)
        // A day later the buckets have aged out.
        XCTAssertEqual(limiter.check(key(251), now: t0 + 25 * 3600), .allow)
        XCTAssertEqual(limiter.dailyFailureCount(now: t0 + 25 * 3600), 0)
    }

    func testDailyCountSurvivesRestart() {
        var limits = LoginLimiter.Limits()
        limits.globalFailures = 1_000_000
        var limiter = LoginLimiter(limits: limits)
        for i in 0..<150 { _ = limiter.recordFailure(key(1 + i % 200), now: t0 + Double(i * 10)) }
        let data = try! JSONEncoder().encode(limiter.persisted)
        let restored = try! JSONDecoder().decode(LoginLimiter.Persisted.self, from: data)
        var after = LoginLimiter(limits: limits, restoring: restored)
        XCTAssertEqual(after.dailyFailureCount(now: t0 + 1500), 150)
        for i in 0..<49 { XCTAssertNil(after.recordFailure(key(1 + i), now: t0 + 1600).lock) }
        XCTAssertEqual(after.recordFailure(key(60), now: t0 + 1600).lock, .daily)
        // Per-client locks are deliberately not persisted.
        XCTAssertEqual(after.trackedKeyCount, 50)
    }

    func testPersistedGarbageIsIgnored() {
        var p = LoginLimiter.Persisted()
        p.v = 99
        p.daily = [.init(h: 1, n: 5000)]
        XCTAssertEqual(LoginLimiter(restoring: p).dailyFailureCount(now: 3600), 0)
        var q = LoginLimiter.Persisted()
        q.daily = [.init(h: -3, n: 10), .init(h: 500_000, n: -4), .init(h: 500_000, n: 7)]
        XCTAssertEqual(LoginLimiter(restoring: q).dailyFailureCount(now: 500_000 * 3600 + 5), 7)
    }

    func testClockSteppingBackwardsDoesNotLeaveAnEternalLock() {
        var limits = LoginLimiter.Limits()
        limits.globalFailures = 1_000_000
        limits.keyFailures = 1_000_000
        limits.dailyFailures = 3
        var limiter = LoginLimiter(limits: limits)
        for _ in 0..<3 { _ = limiter.recordFailure(key(1), now: t0) }
        XCTAssertFalse(limiter.check(key(2), now: t0).isAllowed)
        // The wall clock is set back two days: buckets "in the future" do not count.
        XCTAssertEqual(limiter.check(key(2), now: t0 - 2 * 86400), .allow)
    }

    func testDeviceLaneIsSeparateFromTheKeyLane() {
        var limiter = LoginLimiter()
        // An attacker locks the victim's client key.
        for _ in 0..<5 { _ = limiter.recordFailure(key(1), now: t0) }
        XCTAssertFalse(limiter.check(key(1), now: t0).isAllowed)
        // A browser with a valid device cookie is judged by its own lane.
        XCTAssertEqual(limiter.check(.device("dev-a"), now: t0), .allow)
        for _ in 0..<4 { XCTAssertNil(limiter.recordFailure(.device("dev-a"), now: t0).lock) }
        XCTAssertEqual(limiter.recordFailure(.device("dev-a"), now: t0).lock, .device)
        XCTAssertEqual(limiter.check(.device("dev-a"), now: t0), .locked(retryAfter: 30, by: .device))
        XCTAssertEqual(limiter.check(.device("dev-b"), now: t0), .allow)
    }

    func testDeviceFailuresDoNotFeedTheGlobalOrDailyLanes() {
        var limiter = LoginLimiter()
        for i in 0..<60 { _ = limiter.recordFailure(.device("dev-\(i)"), now: t0) }
        XCTAssertEqual(limiter.check(key(1), now: t0), .allow)
        XCTAssertEqual(limiter.dailyFailureCount(now: t0), 0)
    }

    func testDeviceIsRevokedAfterTenFailures() {
        var limiter = LoginLimiter()
        var now = t0
        var revoked = false
        for i in 0..<10 {
            let r = limiter.recordFailure(.device("dev-a"), now: now)
            now += 4000
            if i < 9 { XCTAssertFalse(r.deviceRevoked) } else { revoked = r.deviceRevoked }
        }
        XCTAssertTrue(revoked)
        XCTAssertTrue(limiter.denylist.contains("dev-a"))
        XCTAssertEqual(limiter.persisted.denylist, ["dev-a"])
        let restored = LoginLimiter(restoring: limiter.persisted)
        XCTAssertTrue(restored.denylist.contains("dev-a"), "the denylist survives a restart")
    }

    func testDeviceSuccessResets() {
        var limiter = LoginLimiter()
        for _ in 0..<9 { _ = limiter.recordFailure(.device("dev-a"), now: t0) }
        limiter.recordSuccess(.device("dev-a"), now: t0)
        XCTAssertEqual(limiter.check(.device("dev-a"), now: t0), .allow)
        for _ in 0..<9 { XCTAssertFalse(limiter.recordFailure(.device("dev-a"), now: t0).deviceRevoked) }
    }

    func testUnlockAll() {
        var limiter = LoginLimiter()
        for i in 0..<30 { _ = limiter.recordFailure(key(1 + i % 3), now: t0) }
        XCTAssertFalse(limiter.check(key(9), now: t0).isAllowed)
        limiter.unlockAll()
        XCTAssertEqual(limiter.check(key(9), now: t0), .allow)
        XCTAssertEqual(limiter.check(key(1), now: t0), .allow)
        XCTAssertEqual(limiter.dailyFailureCount(now: t0), 0)
        XCTAssertEqual(limiter.trackedKeyCount, 0)
    }

    func testTableIsBounded() {
        var limits = LoginLimiter.Limits()
        limits.tableCapacity = 16
        limits.globalFailures = 1_000_000
        limits.dailyFailures = 1_000_000
        var limiter = LoginLimiter(limits: limits)
        for i in 0..<200 { _ = limiter.recordFailure(.key(ClientKey(PeerAddress("198.51.100.\(i)")!)), now: t0 + Double(i)) }
        XCTAssertEqual(limiter.trackedKeyCount, 16)
    }

    func testLockedEntriesAreNotEvictedBeforeUnlockedOnes() {
        var limits = LoginLimiter.Limits()
        limits.tableCapacity = 4
        limits.globalFailures = 1_000_000
        limits.dailyFailures = 1_000_000
        var limiter = LoginLimiter(limits: limits)
        for _ in 0..<5 { _ = limiter.recordFailure(key(1), now: t0) }
        for i in 2..<40 { _ = limiter.recordFailure(key(i), now: t0 + 1) }
        XCTAssertFalse(limiter.check(key(1), now: t0 + 2).isAllowed, "flooding the table does not unlock an attacker")
    }

    func testVerificationQueueIsBounded() {
        var limiter = LoginLimiter()
        for _ in 0..<4 { XCTAssertTrue(limiter.beginVerification()) }
        XCTAssertFalse(limiter.beginVerification(), "a fifth concurrent PBKDF2 is refused")
        limiter.endVerification()
        XCTAssertTrue(limiter.beginVerification())
        for _ in 0..<10 { limiter.endVerification() }
        XCTAssertEqual(limiter.pendingVerifications, 0)
    }

    func testRetryAfterIsAtLeastOneSecond() {
        XCTAssertEqual(LoginLimiter.Decision.locked(retryAfter: 0.2, by: .key).retryAfterSeconds, 1)
        XCTAssertEqual(LoginLimiter.Decision.locked(retryAfter: 29.1, by: .key).retryAfterSeconds, 30)
        XCTAssertNil(LoginLimiter.Decision.allow.retryAfterSeconds)
    }
}
