import XCTest
import KeyholeCore
@testable import KeyholeHost

/// The transfer directory (docs/transfer.md T7).
final class TransferStoreTests: XCTestCase {
    private let alice = SessionID(token: "alice")
    private let bob = SessionID(token: "bob")
    private let leak = LeakSink()

    private func makeStore(quota: Int = 1000, root: String? = nil) -> TransferStore {
        let root = root ?? Fixtures.temporaryDirectory(self) + "-transfer"
        addTeardownBlock { try? FileManager.default.removeItem(atPath: root) }
        let store = TransferStore(root: root, quotaBytes: quota, log: Log(level: .debug, sinks: [leak]))
        store.freeSpace = { _ in Int64.max / 2 }
        leak.forbid(root)
        return store
    }

    /// Reserves, writes `size` bytes and completes. Returns the id.
    @discardableResult
    private func upload(_ store: TransferStore, session: SessionID? = nil, name: String = "a.txt", size: Int = 100,
                        kind: TransferStore.Kind = .file, now: TimeInterval = 0, file: StaticString = #filePath, line: UInt = #line) -> String {
        guard case .success(let reservation) = store.reserve(session: session ?? alice, kind: kind, name: name, size: size, now: now) else {
            XCTFail("not reserved", file: file, line: line)
            return ""
        }
        let data = [UInt8](repeating: 0x61, count: size)
        XCTAssertEqual(write(reservation.fd, data, size), size, file: file, line: line)
        close(reservation.fd)
        XCTAssertTrue(store.complete(id: reservation.id, wallNow: 1_800_000_000), file: file, line: line)
        leak.forbid(reservation.id)
        return reservation.id
    }

    override func tearDown() {
        leak.verify()
        super.tearDown()
    }

    func testLayoutAndModes() {
        let store = makeStore()
        XCTAssertEqual(TransferStore.inspect(store.root), .absent)
        XCTAssertTrue(store.prepare())
        XCTAssertEqual(TransferStore.inspect(store.root), .ok)
        XCTAssertEqual(TransferFixtures.mode(store.root), 0o700)
        XCTAssertEqual(TransferFixtures.mode(store.spoolDirectory), 0o700)
        XCTAssertTrue(store.spoolDirectory.hasSuffix("/out"))
        XCTAssertTrue(store.prepare(), "preparing twice is harmless")

        guard case .success(let reservation) = store.reserve(session: alice, kind: .file, name: "\u{62A5}\u{544A} 2.bin", size: 5, now: 0) else {
            return XCTFail("not reserved")
        }
        XCTAssertTrue(TransferName.isUploadId(reservation.id))
        let dir = store.directory(of: reservation.id)
        XCTAssertEqual(TransferFixtures.mode(dir), 0o700)
        XCTAssertEqual(TransferFixtures.mode(dir + "/.part"), 0o600)
        XCTAssertTrue(store.isReceiving(id: reservation.id))
        XCTAssertNil(store.resolve(ids: [reservation.id], session: alice), "an upload in progress cannot be pasted")
        XCTAssertEqual(write(reservation.fd, "hello", 5), 5)
        close(reservation.fd)
        XCTAssertTrue(store.complete(id: reservation.id, wallNow: 1_800_000_000))
        XCTAssertFalse(TransferFixtures.exists(dir + "/.part"))
        let final = dir + "/\u{62A5}\u{544A} 2.bin"
        XCTAssertEqual(TransferFixtures.mode(final), 0o600)
        XCTAssertEqual(FileManager.default.contents(atPath: final), Data("hello".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir), ["\u{62A5}\u{544A} 2.bin"])
        // The quarantine attribute of a downloaded file.
        var buffer = [CChar](repeating: 0, count: 128)
        let length = getxattr(final, "com.apple.quarantine", &buffer, buffer.count, 0, XATTR_NOFOLLOW)
        XCTAssertGreaterThan(length, 0)
        XCTAssertTrue(String(cString: buffer).hasPrefix("0081;"))

        let resolved = store.resolve(ids: [reservation.id], session: alice)
        XCTAssertEqual(resolved?.map(\.path), [final])
        XCTAssertNil(store.resolve(ids: [reservation.id], session: bob), "another session's upload")
        XCTAssertNil(store.resolve(ids: [reservation.id, TransferName.newUploadId()], session: alice))
        XCTAssertFalse(store.complete(id: reservation.id, wallNow: 0), "completing twice")
        XCTAssertEqual(store.totalBytes, 5)
        XCTAssertEqual(TransferStore.summary(root: store.root).count, 1)
        XCTAssertEqual(TransferStore.summary(root: store.root).bytes, 5)
    }

    func testAWrongDirectoryIsRefused() {
        let base = Fixtures.temporaryDirectory(self)
        XCTAssertEqual(mkdir(base, 0o700), 0)
        // Wrong mode.
        XCTAssertEqual(mkdir(base + "/open", 0o755), 0)
        XCTAssertEqual(TransferStore.inspect(base + "/open"), .bad)
        XCTAssertFalse(TransferStore(root: base + "/open", quotaBytes: 1).prepare())
        // A file.
        TransferFixtures.file(base + "/file")
        XCTAssertEqual(TransferStore.inspect(base + "/file"), .bad)
        XCTAssertFalse(TransferStore(root: base + "/file", quotaBytes: 1).prepare())
        // A symbolic link to a good directory.
        XCTAssertEqual(mkdir(base + "/real", 0o700), 0)
        XCTAssertEqual(symlink(base + "/real", base + "/link"), 0)
        XCTAssertEqual(TransferStore.inspect(base + "/link"), .bad)
        XCTAssertFalse(TransferStore(root: base + "/link", quotaBytes: 1).prepare())
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: base + "/real"), [], "nothing was created through the link")
        // A wrong spool is Keyhole's own and is replaced.
        XCTAssertEqual(symlink(base + "/file", base + "/real/out"), 0)
        XCTAssertTrue(TransferStore(root: base + "/real", quotaBytes: 1).prepare())
        XCTAssertEqual(TransferStore.inspect(base + "/real/out"), .ok)
        XCTAssertTrue(TransferFixtures.exists(base + "/file"), "the link's target is untouched")
    }

    func testPartHandling() {
        let store = makeStore()
        XCTAssertTrue(store.prepare())
        guard case .success(let reservation) = store.reserve(session: alice, kind: .file, name: "a.txt", size: 10, now: 0) else {
            return XCTFail("not reserved")
        }
        close(reservation.fd)
        store.discard(id: reservation.id)
        XCTAssertFalse(TransferFixtures.exists(store.directory(of: reservation.id)), "no partial file is left behind")
        XCTAssertFalse(store.isReceiving(id: reservation.id))
        XCTAssertFalse(store.complete(id: reservation.id, wallNow: 0))
        XCTAssertEqual(store.totalBytes, 0)

        // A session that ends takes its upload in progress with it; completing then fails.
        guard case .success(let second) = store.reserve(session: alice, kind: .file, name: "a.txt", size: 10, now: 0) else {
            return XCTFail("not reserved")
        }
        XCTAssertEqual(store.sessionsEnded([alice]).removed, 1)
        close(second.fd)
        XCTAssertFalse(store.complete(id: second.id, wallNow: 0))
        XCTAssertFalse(TransferFixtures.exists(store.directory(of: second.id)))
    }

    func testConcurrencyLimits() {
        let store = makeStore(quota: 1_000_000)
        XCTAssertTrue(store.prepare())
        var open: [TransferStore.Reservation] = []
        func reserve(_ session: SessionID) -> Result<TransferStore.Reservation, TransferStore.ReserveError> {
            store.reserve(session: session, kind: .file, name: "a", size: 1, now: 0)
        }
        for session in [alice, alice] {
            guard case .success(let r) = reserve(session) else { return XCTFail("not reserved") }
            open.append(r)
        }
        guard case .failure(.busy) = reserve(alice) else { return XCTFail("a third upload of one session") }
        for session in [bob, bob] {
            guard case .success(let r) = reserve(session) else { return XCTFail("not reserved") }
            open.append(r)
        }
        guard case .failure(.busy) = reserve(SessionID(token: "carol")) else { return XCTFail("a fifth upload in total") }
        // One finishes: there is room again.
        close(open[0].fd)
        store.discard(id: open[0].id)
        guard case .success(let again) = reserve(SessionID(token: "carol")) else { return XCTFail("room after one ended") }
        for r in open.dropFirst() + [again] { close(r.fd) }
    }

    func testQuotaArithmeticAndEvictionOrder() {
        let store = makeStore(quota: 1000)
        XCTAssertTrue(store.prepare())
        let first = upload(store, size: 400, now: 0)
        let second = upload(store, size: 400, now: 1)
        let third = upload(store, size: 200, now: 2)
        XCTAssertEqual(store.totalBytes, 1000)

        func reserve(_ size: Int, now: TimeInterval) -> Result<TransferStore.Reservation, TransferStore.ReserveError> {
            store.reserve(session: alice, kind: .file, name: "n", size: size, now: now)
        }
        // Nothing was pasted: nothing may be deleted to make room.
        guard case .failure(.quota) = reserve(1, now: 5000) else { return XCTFail("over the quota") }
        XCTAssertEqual(store.snapshot.count, 3)

        store.markPasted(ids: [second], now: 100)
        store.markPasted(ids: [first], now: 200)
        // Pasted less than 600 s ago: still kept.
        guard case .failure(.quota) = reserve(1, now: 700) else { return XCTFail("pasted uploads are kept for 600 s") }
        XCTAssertEqual(store.snapshot.count, 3)
        // Only the older one is evictable: 400 bytes come free, 401 do not.
        guard case .failure(.quota) = reserve(401, now: 750) else { return XCTFail("one eviction is not enough") }
        XCTAssertEqual(store.snapshot.count, 3, "a refused upload evicts nothing")
        guard case .success(let r1) = reserve(400, now: 750) else { return XCTFail("fits after one eviction") }
        XCTAssertFalse(TransferFixtures.exists(store.directory(of: second)), "the oldest pasted upload went first")
        XCTAssertTrue(TransferFixtures.exists(store.directory(of: first)))
        XCTAssertTrue(TransferFixtures.exists(store.directory(of: third)))
        // An upload in progress counts by its announced size.
        XCTAssertEqual(store.totalBytes, 1000)
        close(r1.fd)
        store.discard(id: r1.id)
        XCTAssertEqual(store.totalBytes, 600)
        // Exactly the quota fits.
        guard case .success(let r2) = reserve(400, now: 760) else { return XCTFail("exactly the quota") }
        close(r2.fd)
        XCTAssertTrue(TransferFixtures.exists(store.directory(of: first)), "no eviction when it fits")
    }

    func testFreeSpace() {
        let store = makeStore(quota: 1_000_000)
        XCTAssertTrue(store.prepare())
        store.freeSpace = { _ in Int64(WireLimits.transferFreeSpaceReserve) + 99 }
        guard case .failure(.quota) = store.reserve(session: alice, kind: .file, name: "a", size: 100, now: 0) else {
            return XCTFail("the volume must keep 1 GiB free")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.root), ["out"])
        store.freeSpace = { _ in Int64(WireLimits.transferFreeSpaceReserve) + 100 }
        guard case .success(let r) = store.reserve(session: alice, kind: .file, name: "a", size: 100, now: 0) else {
            return XCTFail("enough room")
        }
        close(r.fd)
    }

    func testPruneRules() {
        let store = makeStore(quota: 100_000)
        XCTAssertTrue(store.prepare())
        let old = upload(store, now: 0)
        let pasted = upload(store, now: 10)
        store.markPasted(ids: [pasted], now: 20)
        let young = upload(store, session: bob, now: 50_000)
        guard case .success(let receiving) = store.reserve(session: bob, kind: .file, name: "r", size: 10, now: 0) else {
            return XCTFail("not reserved")
        }
        TransferFixtures.file(store.spoolDirectory + "/spooled")

        XCTAssertEqual(store.prune(now: WireLimits.uploadRetention).removed, 0, "exactly 24 h is still kept")
        XCTAssertFalse(TransferFixtures.exists(store.spoolDirectory + "/spooled"), "the spool is emptied")
        XCTAssertEqual(TransferStore.inspect(store.spoolDirectory), .ok)

        let pruned = store.prune(now: WireLimits.uploadRetention + 11)
        XCTAssertEqual(pruned.removed, 2, "older than 24 h, pasted or not")
        XCTAssertEqual(pruned.bytes, 200)
        XCTAssertFalse(TransferFixtures.exists(store.directory(of: old)))
        XCTAssertFalse(TransferFixtures.exists(store.directory(of: pasted)))
        XCTAssertTrue(TransferFixtures.exists(store.directory(of: young)))
        XCTAssertTrue(TransferFixtures.exists(store.directory(of: receiving.id) + "/.part"), "an upload in progress keeps its .part")
        close(receiving.fd)

        // A session ends: its unpasted uploads go, pasted ones stay.
        let kept = upload(store, session: bob, now: 50_001)
        store.markPasted(ids: [kept], now: 50_002)
        let ended = store.sessionsEnded([bob])
        XCTAssertEqual(ended.removed, 2)
        XCTAssertFalse(TransferFixtures.exists(store.directory(of: young)))
        XCTAssertFalse(TransferFixtures.exists(store.directory(of: receiving.id)))
        XCTAssertTrue(TransferFixtures.exists(store.directory(of: kept)))
        XCTAssertEqual(store.sessionsEnded([alice]).removed, 0)
    }

    func testHostileDirectoryContent() {
        let store = makeStore(quota: 100_000)
        XCTAssertTrue(store.prepare())
        let outside = TransferFixtures.directory(self)
        TransferFixtures.file(outside + "/precious")
        let known = upload(store, now: 0)
        let root = store.root

        // A symbolic link named like an id, a stray .part, a plain file, a directory that is not an
        // id, an id-named directory nobody knows, and a link inside a known upload.
        let linkId = TransferName.newUploadId()
        XCTAssertEqual(symlink(outside, root + "/" + linkId), 0)
        TransferFixtures.file(root + "/.part")
        TransferFixtures.file(root + "/" + TransferName.newUploadId())
        XCTAssertEqual(mkdir(root + "/not-an-id", 0o700), 0)
        XCTAssertEqual(symlink(outside + "/precious", root + "/not-an-id/link"), 0)
        let stray = root + "/" + TransferName.newUploadId()
        XCTAssertEqual(mkdir(stray, 0o700), 0)
        TransferFixtures.file(stray + "/.part")
        XCTAssertEqual(symlink(outside + "/precious", store.directory(of: known) + "/extra"), 0)
        XCTAssertEqual(symlink(outside, store.spoolDirectory + "/link"), 0)

        store.prune(now: 1)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root)), ["out", known])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.directory(of: known)), ["a.txt"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.spoolDirectory), [])
        XCTAssertTrue(TransferFixtures.exists(outside + "/precious"), "no link was followed")

        // An upload whose file was replaced by a link is not pasted.
        let path = store.directory(of: known) + "/a.txt"
        XCTAssertEqual(unlink(path), 0)
        XCTAssertEqual(symlink(outside + "/precious", path), 0)
        XCTAssertNil(store.resolve(ids: [known], session: alice))
    }

    func testStartKeepsOnlyRecentlyPastedUploads() {
        let store = makeStore(quota: 100_000)
        XCTAssertTrue(store.prepare())
        let pasted = upload(store, name: "kept.txt", now: 0)
        store.markPasted(ids: [pasted], now: 1)
        let unpasted = upload(store, now: 0)
        guard case .success(let partial) = store.reserve(session: alice, kind: .file, name: "p", size: 10, now: 0) else {
            return XCTFail("not reserved")
        }
        close(partial.fd)
        TransferFixtures.file(store.spoolDirectory + "/spooled")
        TransferFixtures.file(store.root + "/junk")
        let wall = Date().timeIntervalSince1970

        let next = TransferStore(root: store.root, quotaBytes: 100_000)
        XCTAssertTrue(next.prepare())
        let removed = next.loadAtStart(now: 5000, wallNow: wall)
        XCTAssertEqual(removed.removed, 2)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: store.root)), ["out", pasted])
        XCTAssertFalse(TransferFixtures.exists(store.directory(of: unpasted)))
        XCTAssertEqual(next.snapshot.map(\.name), ["kept.txt"])
        XCTAssertEqual(next.totalBytes, 100)
        XCTAssertNil(next.resolve(ids: [pasted], session: alice), "no session of the new run owns it")
        // It no longer protects itself from the quota, and it goes after 24 h.
        XCTAssertEqual(next.prune(now: 5000 + WireLimits.uploadRetention + 1).removed, 1)

        // After 24 h of wall time nothing survives a start.
        let later = TransferStore(root: store.root, quotaBytes: 100_000)
        let other = upload(store, name: "old.txt", now: 0)
        store.markPasted(ids: [other], now: 1)
        later.loadAtStart(now: 0, wallNow: wall + WireLimits.uploadRetention + 60)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.root), ["out"])
    }
}

/// Offers and their tokens (docs/transfer.md T5.4).
final class ClipOffersTests: XCTestCase {
    private let alice = SessionID(token: "alice")
    private let bob = SessionID(token: "bob")
    private let net = DispatchQueue(label: "dev.keyhole.test.offers")
    private let clock = ManualClock()

    private func held(_ content: String = "0123456789") -> HeldFile {
        let path = NSTemporaryDirectory() + "keyhole-test-" + UUID().uuidString
        XCTAssertTrue(FileManager.default.createFile(atPath: path, contents: Data(content.utf8)))
        let fd = open(path, O_RDONLY)
        unlink(path)
        return HeldFile(fd: fd)
    }

    private func tokens(_ clip: ServerMessage.Clip) -> [String] {
        switch clip.content {
        case .text: return []
        case .image(_, let tok): return [tok]
        case .files(let files, _): return files.map(\.tok)
        }
    }

    private func files(_ offers: ClipOffers, count: Int = 2, session: SessionID? = nil) -> [String] {
        let list = (0..<count).map { (file: held(), name: "f\($0).txt", size: 10) }
        return tokens(offers.replace(with: .files(list, skipped: 0), session: session ?? alice, logId: "s1", connection: 1,
                                     now: clock.monotonic()))
    }

    private func isNotFound(_ claim: ClipOffers.Claim) -> Bool {
        if case .notFound = claim { return true }
        return false
    }

    func testTokensAreSingleUseAndBoundToTheSession() {
        let offers = ClipOffers(net: net, clock: clock)
        let before = HeldFile.openCount
        let toks = files(offers)
        XCTAssertEqual(toks.count, 2)
        XCTAssertTrue(toks.allSatisfy(TransferName.isToken))
        XCTAssertNotEqual(toks[0], toks[1])
        XCTAssertEqual(offers.tokenCount, 2)
        XCTAssertEqual(HeldFile.openCount, before + 2)

        XCTAssertTrue(isNotFound(offers.claim(token: TransferName.newToken(), session: alice, now: clock.monotonic())))
        XCTAssertTrue(isNotFound(offers.claim(token: toks[0], session: bob, now: clock.monotonic())), "another session")
        XCTAssertEqual(offers.tokenCount, 2, "a wrong session does not consume the token")
        guard case .download(let download) = offers.claim(token: toks[0], session: alice, now: clock.monotonic()) else {
            return XCTFail("no download")
        }
        XCTAssertEqual(download.length, 10)
        XCTAssertEqual(download.name, "f0.txt")
        XCTAssertEqual(download.kind, .file)
        XCTAssertTrue(isNotFound(offers.claim(token: toks[0], session: alice, now: clock.monotonic())), "used")
        XCTAssertEqual(offers.tokenCount, 1)
        XCTAssertEqual(offers.activeDownloads, 1)
        download.ended(sent: 10, complete: true)
        XCTAssertEqual(offers.activeDownloads, 0)
    }

    func testExpiryNewOfferAndRevocation() {
        let offers = ClipOffers(net: net, clock: clock)
        let before = HeldFile.openCount
        var toks = files(offers)
        clock.advance(by: WireLimits.clipTokenLifetime - 1)
        offers.expire(now: clock.monotonic())
        XCTAssertEqual(offers.tokenCount, 2)
        clock.advance(by: 1)
        XCTAssertTrue(isNotFound(offers.claim(token: toks[0], session: alice, now: clock.monotonic())), "expired")
        XCTAssertEqual(offers.tokenCount, 0)
        XCTAssertEqual(HeldFile.openCount, before, "the descriptors of a dead offer are closed")

        // A new offer kills the previous one's tokens.
        toks = files(offers)
        let next = files(offers, count: 1)
        XCTAssertTrue(isNotFound(offers.claim(token: toks[0], session: alice, now: clock.monotonic())))
        XCTAssertEqual(offers.tokenCount, 1)
        XCTAssertEqual(HeldFile.openCount, before + 1)
        // A text offer holds no token but still replaces.
        let text = offers.replace(with: .text("x"), session: alice, logId: "s1", connection: 1, now: clock.monotonic())
        XCTAssertEqual(text.content, .text("x"))
        XCTAssertTrue(isNotFound(offers.claim(token: next[0], session: alice, now: clock.monotonic())))
        XCTAssertEqual(HeldFile.openCount, before)

        // Session end.
        toks = files(offers)
        offers.sessionsEnded([bob])
        XCTAssertEqual(offers.tokenCount, 2)
        offers.sessionsEnded([alice])
        XCTAssertEqual(offers.tokenCount, 0)
        XCTAssertTrue(isNotFound(offers.claim(token: toks[1], session: alice, now: clock.monotonic())))

        // Offer ids count up.
        let a = offers.replace(with: .text("a"), session: alice, logId: "s1", connection: 1, now: 0)
        let b = offers.replace(with: .text("b"), session: alice, logId: "s1", connection: 1, now: 0)
        XCTAssertEqual(b.id, a.id + 1)
    }

    func testAtMostTwoDownloadsAndTheThirdKeepsItsToken() {
        let offers = ClipOffers(net: net, clock: clock)
        let toks = files(offers, count: 3)
        var running: [ClipDownload] = []
        for token in toks.prefix(2) {
            guard case .download(let d) = offers.claim(token: token, session: alice, now: clock.monotonic()) else { return XCTFail("no download") }
            running.append(d)
        }
        guard case .busy = offers.claim(token: toks[2], session: alice, now: clock.monotonic()) else { return XCTFail("a third download") }
        XCTAssertEqual(offers.tokenCount, 1, "the refused request did not consume the token")
        running[0].ended(sent: 0, complete: false)
        guard case .download(let third) = offers.claim(token: toks[2], session: alice, now: clock.monotonic()) else { return XCTFail("room again") }
        running[1].ended(sent: 10, complete: true)
        third.ended(sent: 10, complete: true)
    }

    func testADownloadReadsTheHeldDescriptorAndSurvivesTheOffer() {
        let offers = ClipOffers(net: net, clock: clock)
        var ended: [(Int, Bool)] = []
        offers.onDownloadEnd = { _, sent, complete, _ in ended.append((sent, complete)) }
        let toks = tokens(offers.replace(with: .image(file: held("PNGDATA123"), size: 10), session: alice, logId: "s1", connection: 1, now: 0))
        guard case .download(let download) = offers.claim(token: toks[0], session: alice, now: 0) else { return XCTFail("no download") }
        XCTAssertEqual(download.kind, .image)
        XCTAssertEqual(download.name, "image.png")
        offers.revoke()

        func read(_ offset: Int, _ count: Int) -> Data? {
            let done = expectation(description: "read")
            var result: Data?
            download.read(offset: offset, count: count) { data in
                result = data
                done.fulfill()
            }
            wait(for: [done], timeout: 5)
            return result
        }
        XCTAssertEqual(read(0, 4), Data("PNGD".utf8))
        XCTAssertEqual(read(4, 6), Data("ATA123".utf8))
        XCTAssertNil(read(8, 6), "a file shorter than announced ends the response")
        download.cancel()
        XCTAssertNil(read(0, 4), "a cancelled download reads nothing")
        net.sync { download.ended(sent: 10, complete: true) }
        XCTAssertEqual(ended.count, 1)
        XCTAssertEqual(ended.first?.0, 10)
    }
}
