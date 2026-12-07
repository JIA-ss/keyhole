import XCTest
@testable import KeyholeCore

final class Base64URLTests: XCTestCase {
    func testKnownValues() {
        XCTAssertEqual(Base64URL.encode([UInt8]()), "")
        XCTAssertEqual(Base64URL.encode(Array("f".utf8)), "Zg")
        XCTAssertEqual(Base64URL.encode(Array("fo".utf8)), "Zm8")
        XCTAssertEqual(Base64URL.encode(Array("foo".utf8)), "Zm9v")
        XCTAssertEqual(Base64URL.encode(Array("foob".utf8)), "Zm9vYg")
        XCTAssertEqual(Base64URL.encode(Array("fooba".utf8)), "Zm9vYmE")
        XCTAssertEqual(Base64URL.encode(Array("foobar".utf8)), "Zm9vYmFy")
        // The two characters that differ from standard base64.
        XCTAssertEqual(Base64URL.encode([0xFB, 0xFF]), "-_8")
        XCTAssertEqual(Base64URL.encode(Data([0xFF, 0xEF, 0xBE])), "_---")
    }

    func testRoundTrip() {
        for length in 0..<70 {
            let bytes = (0..<length).map { UInt8(($0 * 37 + length * 11) & 0xFF) }
            let text = Base64URL.encode(bytes)
            XCTAssertFalse(text.contains("="))
            XCTAssertFalse(text.contains("+"))
            XCTAssertFalse(text.contains("/"))
            XCTAssertEqual(Base64URL.decode(text).map { [UInt8]($0) }, bytes, "length \(length)")
        }
    }

    func test32BytesAre43Characters() {
        XCTAssertEqual(Base64URL.encode([UInt8](repeating: 0, count: 32)).count, 43)
        XCTAssertEqual(Base64URL.encode([UInt8](repeating: 0xFF, count: 32)).count, 43)
        XCTAssertEqual(Base64URL.encode([UInt8](repeating: 0xFF, count: 16)).count, 22)
    }

    func testStrictDecoding() {
        XCTAssertEqual(Base64URL.decode(""), Data())
        XCTAssertNil(Base64URL.decode("Zg=="), "padding is not accepted")
        XCTAssertNil(Base64URL.decode("Zm9v+A"), "standard-alphabet characters are not accepted")
        XCTAssertNil(Base64URL.decode("Zm9v/A"))
        XCTAssertNil(Base64URL.decode("Zm 9v"))
        XCTAssertNil(Base64URL.decode("Zm9v\n"))
        XCTAssertNil(Base64URL.decode("Z"), "impossible length")
        XCTAssertNil(Base64URL.decode("Zm9vY"), "impossible length")
        XCTAssertNil(Base64URL.decode("Zm9v\u{E9}"))
    }

    func testNonCanonicalEncodingsAreRejected() {
        // "Zg" is the only encoding of "f"; "Zh" has non-zero trailing bits and would decode to the
        // same byte. Accepting both would make a token have several spellings.
        XCTAssertEqual(Base64URL.decode("Zg"), Data("f".utf8))
        XCTAssertNil(Base64URL.decode("Zh"))
        XCTAssertNil(Base64URL.decode("Zm9"), "non-zero trailing bits")
        XCTAssertEqual(Base64URL.decode("Zm8"), Data("fo".utf8))
    }
}

final class HexTests: XCTestCase {
    func testEncode() {
        XCTAssertEqual(Hex.encode([UInt8]()), "")
        XCTAssertEqual(Hex.encode([0x00, 0x0F, 0xA0, 0xFF]), "000fa0ff")
        XCTAssertEqual(Hex.encode(Data([0xDE, 0xAD, 0xBE, 0xEF])), "deadbeef")
    }

    func testDecode() {
        XCTAssertEqual(Hex.decode(""), [])
        XCTAssertEqual(Hex.decode("000fa0ff"), [0x00, 0x0F, 0xA0, 0xFF])
        XCTAssertEqual(Hex.decode("DEADbeef"), [0xDE, 0xAD, 0xBE, 0xEF])
        XCTAssertNil(Hex.decode("abc"), "odd length")
        XCTAssertNil(Hex.decode("zz"))
        XCTAssertNil(Hex.decode("0x10"))
        XCTAssertNil(Hex.decode("1 "))
        XCTAssertNil(Hex.decode("+1"))
    }

    func testRoundTrip() {
        let bytes = (0...255).map { UInt8($0) }
        XCTAssertEqual(Hex.decode(Hex.encode(bytes)), bytes)
    }
}

final class LockedTests: XCTestCase {
    func testBasicAccess() {
        let box = Locked(5)
        XCTAssertEqual(box.value, 5)
        box.set(6)
        XCTAssertEqual(box.value, 6)
        XCTAssertEqual(box.exchange(9), 6)
        XCTAssertEqual(box.value, 9)
        let doubled = box.withLock { value -> Int in
            value += 1
            return value * 2
        }
        XCTAssertEqual(doubled, 20)
        XCTAssertEqual(box.value, 10)
    }

    func testWithLockRethrows() {
        struct Boom: Error {}
        let box = Locked([1, 2, 3])
        XCTAssertThrowsError(try box.withLock { value in
            value.append(4)
            throw Boom()
        })
        XCTAssertEqual(box.value, [1, 2, 3, 4], "the lock is released and the mutation before the throw is kept")
    }

    func testConcurrentIncrements() {
        let box = Locked(0)
        DispatchQueue.concurrentPerform(iterations: 16) { _ in
            for _ in 0..<5000 { box.withLock { $0 += 1 } }
        }
        XCTAssertEqual(box.value, 80_000)
    }
}

final class ClockTests: XCTestCase {
    func testManualClock() {
        let clock = ManualClock()
        XCTAssertEqual(clock.monotonic(), 1000)
        XCTAssertEqual(clock.wall(), 1_800_000_000)
        clock.advance(by: 2.5)
        XCTAssertEqual(clock.monotonic(), 1002.5)
        XCTAssertEqual(clock.wall(), 1_800_000_002.5)
        XCTAssertEqual(clock.monotonicMs(), 1_002_500)
        // The wall clock may be set by the user; the monotonic clock is unaffected.
        clock.stepWall(by: -86_400)
        XCTAssertEqual(clock.monotonic(), 1002.5)
        XCTAssertEqual(clock.wall(), 1_799_913_602.5)
    }

    func testSystemClock() {
        let clock = SystemClock()
        let a = clock.monotonic()
        let b = clock.monotonic()
        XCTAssertGreaterThanOrEqual(b, a)
        XCTAssertGreaterThan(a, 0)
        XCTAssertGreaterThan(clock.wall(), 1_700_000_000)
    }

    func testSecureRandom() {
        XCTAssertEqual(SecureRandom.bytes(0), [])
        XCTAssertEqual(SecureRandom.bytes(32).count, 32)
        XCTAssertNotEqual(SecureRandom.bytes(32), SecureRandom.bytes(32))
        // A crude sanity check that the buffer is actually filled.
        XCTAssertGreaterThan(Set(SecureRandom.bytes(4096)).count, 200)
    }

    func testVersion() {
        XCTAssertEqual(KeyholeVersion.protocolVersion, 1)
        XCTAssertEqual(KeyholeVersion.string.split(separator: ".").count, 3)
    }
}

final class ControllerFieldTests: XCTestCase {
    func testControllerIsABooleanForTheReceivingConnection() throws {
        func controller(_ status: ControllerStatus) throws -> Any? {
            let text = ServerMessage.state(.init(target: .visible, session: .ok, perm: .init(capture: true, input: true), capture: .running,
                                                 input: .on, mode: .background, controller: status, viewers: 1)).json()
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])["controller"]
        }
        XCTAssertEqual(try controller(.you) as? Bool, true)
        XCTAssertEqual(try controller(.other) as? Bool, false)
        XCTAssertEqual(try controller(.none) as? Bool, false)
    }
}
