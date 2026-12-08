import CoreGraphics
import ImageIO
import XCTest
import KeyholeCore
@testable import KeyholeHost

/// A watcher over an in-memory pasteboard, driven by explicit polls (docs/transfer.md T5).
private final class WatcherHarness {
    let board = FakePasteboard()
    let gate = PasteboardGate()
    let home: String
    let state: String
    let spool: String
    let opener: ClipFileOpener
    private(set) var watcher: ClipWatcher!

    var controller: ControllerRef? = ControllerRef(connection: 1, session: SessionID(token: "s"), logId: "s1", epoch: 1)
    var inputPossible = true
    var idle: TimeInterval = 3600
    var access = PasteboardAccessState.allow
    var bundles: Set<String> = ["dev.keyhole.fixture"]
    var now: TimeInterval = 1000
    var offers: [ClipContent] = []
    var drops: [ClipWatcher.Drop] = []

    init(_ test: XCTestCase, maxSize: Int = 1000) {
        let base = TransferFixtures.directory(test)
        home = base + "/home"
        state = home + "/state"
        spool = base + "/spool"
        for path in [home, state, spool, home + "/Documents"] { XCTAssertEqual(mkdir(path, 0o700), 0) }
        opener = ClipFileOpener(home: home, privateDirectories: [state], maxSize: maxSize)
        let environment = ClipWatcher.Environment(
            controller: { [unowned self] in self.controller },
            inputPossible: { [unowned self] in self.inputPossible },
            localIdle: { [unowned self] in self.idle },
            access: { [unowned self] in self.access },
            targetBundles: { [unowned self] in self.bundles },
            spoolDirectory: spool)
        watcher = ClipWatcher(pasteboard: board, gate: gate, environment: environment, opener: opener, clock: ManualClock(),
                              autoPoll: false)
        watcher.onOffer = { [unowned self] _, content in self.offers.append(content) }
        watcher.onDrop = { [unowned self] _, why in self.drops.append(why) }
    }

    func arm() { watcher.arm(now: now) }

    func poll(after seconds: TimeInterval) {
        now += seconds
        watcher.poll(now: now)
    }

    /// One poll sees the change, the next one after the settle time judges it.
    func settle() {
        poll(after: WireLimits.clipPollInterval)
        poll(after: WireLimits.clipSettle)
    }

    /// Remote input, then the target copies, then the watcher judges. Leaves room for the next offer.
    func copy(_ write: () -> Void) {
        now += WireLimits.clipOfferMinInterval
        arm()
        write()
        settle()
    }

    var texts: [String] {
        offers.compactMap { if case .text(let s) = $0 { return s } else { return nil } }
    }

    func path(_ name: String) -> String { home + "/Documents/" + name }
}

private func bytes(of file: HeldFile, count: Int) -> Data {
    var buffer = [UInt8](repeating: 0, count: count)
    let n = pread(file.fd, &buffer, count, 0)
    return Data(buffer.prefix(max(0, n)))
}

final class ClipWatcherTests: XCTestCase {
    // MARK: Arming

    func testNothingIsLookedAtUnlessArmed() {
        let h = WatcherHarness(self)
        h.board.setText("secret")
        h.settle()
        h.poll(after: 1)
        XCTAssertFalse(h.watcher.isArmed)
        XCTAssertTrue(h.offers.isEmpty)
        XCTAssertTrue(h.drops.isEmpty)
        XCTAssertEqual(h.board.dataReads, 0)
        // Without a controller there is nothing to arm for.
        h.controller = nil
        h.arm()
        XCTAssertFalse(h.watcher.isArmed)
    }

    func testAChangeFromBeforeArmingIsNotOffered() {
        let h = WatcherHarness(self)
        h.board.setText("older")
        h.arm()
        h.settle()
        XCTAssertTrue(h.offers.isEmpty)
        XCTAssertEqual(h.board.dataReads, 0)
        XCTAssertTrue(h.watcher.isArmed)
    }

    func testTheWindowEndsAndIsExtended() {
        let h = WatcherHarness(self)
        h.arm()
        h.poll(after: WireLimits.clipWindow - 0.1)
        XCTAssertTrue(h.watcher.isArmed)
        h.arm()
        h.poll(after: WireLimits.clipWindow - 0.1)
        XCTAssertTrue(h.watcher.isArmed, "a later event extends the window")
        h.poll(after: 0.2)
        XCTAssertFalse(h.watcher.isArmed, "the window passed without a change")
        h.board.setText("late")
        h.settle()
        XCTAssertTrue(h.offers.isEmpty)
        XCTAssertEqual(h.board.dataReads, 0)
    }

    func testSettleTimeAndOneOfferPerChange() {
        let h = WatcherHarness(self)
        h.arm()
        h.board.setText("first")
        h.poll(after: 0.1)
        XCTAssertTrue(h.offers.isEmpty)
        // The writer is still at it.
        h.board.setText("second")
        h.poll(after: 0.1)
        XCTAssertTrue(h.offers.isEmpty, "the settle time has not passed")
        XCTAssertEqual(h.board.dataReads, 0)
        h.poll(after: 0.05)
        XCTAssertEqual(h.texts, ["second"])
        h.poll(after: 0.1)
        h.poll(after: 0.2)
        XCTAssertEqual(h.texts, ["second"], "one change, one offer")
        XCTAssertTrue(h.drops.isEmpty)
    }

    func testOwnWritesAreNeverOffered() {
        let h = WatcherHarness(self)
        h.arm()
        let count = h.board.write([[PasteboardEntry(PasteboardTypes.utf8Text, Data("upload".utf8))]], currentHostOnly: true)
        h.watcher.ownWrite(changeCount: count)
        h.settle()
        h.poll(after: 0.3)
        XCTAssertTrue(h.offers.isEmpty)
        XCTAssertTrue(h.drops.isEmpty)
        XCTAssertEqual(h.board.dataReads, 0)
        // Also when the poll had already seen the change.
        let second = h.board.write([[PasteboardEntry(PasteboardTypes.utf8Text, Data("restore".utf8))]], currentHostOnly: false)
        h.poll(after: 0.1)
        h.watcher.ownWrite(changeCount: second)
        h.poll(after: 0.2)
        XCTAssertTrue(h.offers.isEmpty)
        XCTAssertEqual(h.board.dataReads, 0)
    }

    func testArmingNeverWaitsForTheGate() {
        let h = WatcherHarness(self)
        XCTAssertTrue(h.gate.tryLock())
        h.arm()
        XCTAssertTrue(h.watcher.isArmed)
        // A change made while the other operation holds the gate is not offered.
        h.board.setText("in the gap")
        h.poll(after: 0.1)
        h.gate.unlock()
        h.settle()
        h.poll(after: 0.3)
        XCTAssertTrue(h.offers.isEmpty)
        XCTAssertEqual(h.board.dataReads, 0)
        // The next one is.
        h.board.setText("after")
        h.settle()
        XCTAssertEqual(h.texts, ["after"])
    }

    func testDisarm() {
        let h = WatcherHarness(self)
        h.arm()
        h.board.setText("x")
        h.poll(after: 0.1)
        h.watcher.disarm()
        h.poll(after: 0.2)
        XCTAssertTrue(h.offers.isEmpty)
        XCTAssertEqual(h.board.dataReads, 0)
    }

    // MARK: Plausibility

    func testEveryConditionAlone() {
        // The control: everything holds.
        let ok = WatcherHarness(self)
        ok.copy { ok.board.setText("copied") }
        XCTAssertEqual(ok.texts, ["copied"])

        // 1. Control changed hands between the event and the change.
        var h = WatcherHarness(self)
        h.arm()
        h.board.setText("x")
        h.controller?.epoch = 2
        h.settle()
        XCTAssertEqual(h.drops, [.silent("not_plausible")])
        XCTAssertFalse(h.watcher.isArmed)
        XCTAssertEqual(h.board.dataReads, 0)

        // 2. The target is not visible or the host session is not ok.
        h = WatcherHarness(self)
        h.inputPossible = false
        h.copy { h.board.setText("x") }
        XCTAssertEqual(h.drops, [.silent("not_plausible")])
        XCTAssertEqual(h.board.dataReads, 0)

        // 3. Somebody used the Mac's own keyboard or pointer.
        h = WatcherHarness(self)
        h.idle = 0.4
        h.copy { h.board.setText("x") }
        XCTAssertEqual(h.drops, [.silent("local_input")])
        XCTAssertEqual(h.board.dataReads, 0)
        XCTAssertTrue(h.offers.isEmpty)

        // 4. Every marker of the first group, on its own, from the type list alone.
        for marker in PasteboardTypes.neverOffered {
            h = WatcherHarness(self)
            h.copy { h.board.setText("password", extra: [PasteboardEntry(marker)]) }
            XCTAssertEqual(h.drops, [.note(.clipConcealed)], marker)
            XCTAssertEqual(h.board.dataReads, 0, "a concealed pasteboard is never read")
            XCTAssertTrue(h.offers.isEmpty)
        }
        XCTAssertEqual(PasteboardTypes.neverOffered.count, 9)

        // 5. A declared source that is not the target.
        h = WatcherHarness(self)
        h.copy { h.board.setText("x", extra: [PasteboardEntry(PasteboardTypes.source, Data("com.example.other".utf8))]) }
        XCTAssertEqual(h.drops, [.silent("source_mismatch")])
        XCTAssertTrue(h.offers.isEmpty)
        h.copy { h.board.setText("mine", extra: [PasteboardEntry(PasteboardTypes.source, Data("dev.keyhole.fixture".utf8))]) }
        XCTAssertEqual(h.texts, ["mine"])
        // The informational marker of a restore does not hide anything.
        h.copy { h.board.setText("restored", extra: [PasteboardEntry(PasteboardTypes.restored)]) }
        XCTAssertEqual(h.texts, ["mine", "restored"])

        // 6. Reading would ask the person at the Mac.
        for access in [PasteboardAccessState.ask, .deny, .standard] {
            h = WatcherHarness(self)
            h.access = access
            h.copy { h.board.setText("x") }
            XCTAssertEqual(h.drops, [.note(.clipDenied)], access.rawValue)
            XCTAssertEqual(h.board.dataReads, 0)
        }
        h = WatcherHarness(self)
        h.access = .unavailable
        h.copy { h.board.setText("old macOS") }
        XCTAssertEqual(h.texts, ["old macOS"])
    }

    func testRates() {
        let h = WatcherHarness(self)
        h.copy { h.board.setText("1") }
        // Less than a second after the last offer.
        h.arm()
        h.board.setText("2")
        h.settle()
        XCTAssertEqual(h.texts, ["1"])
        XCTAssertEqual(h.drops, [.note(.rate)])
        XCTAssertEqual(h.board.dataReads, 1)
        // 20 per minute.
        h.drops = []
        h.now += 100
        for i in 0..<20 { h.copy { h.board.setText("n\(i)") } }
        XCTAssertEqual(h.texts.count, 21)
        XCTAssertTrue(h.drops.isEmpty)
        h.copy { h.board.setText("too many") }
        XCTAssertEqual(h.drops, [.note(.rate)])
        h.now += 60
        h.copy { h.board.setText("later") }
        XCTAssertEqual(h.texts.last, "later")
        // The count belongs to the connection.
        h.controller = ControllerRef(connection: 2, session: SessionID(token: "s"), logId: "s1", epoch: 5)
        h.arm()
        h.board.setText("other connection")
        h.settle()
        XCTAssertEqual(h.texts.last, "other connection")
    }

    // MARK: Classification and caps

    func testClassificationOrder() {
        let h = WatcherHarness(self)
        let file = TransferFixtures.file(h.path("a.txt"))
        let url = PasteboardEntry(PasteboardTypes.fileURL, Data(URL(fileURLWithPath: file).absoluteString.utf8))
        let text = PasteboardEntry(PasteboardTypes.utf8Text, Data("the text".utf8))
        let image = PasteboardEntry(PasteboardTypes.png, TransferFixtures.png)

        h.copy { h.board.set([[url, text, image]]) }
        guard case .files(let files, let skipped)? = h.offers.last else { return XCTFail("files win") }
        XCTAssertEqual(files.map(\.name), ["a.txt"])
        XCTAssertEqual(skipped, 0)

        h.copy { h.board.set([[image, text]]) }
        XCTAssertEqual(h.texts, ["the text"], "text wins over an image")

        h.copy { h.board.set([[PasteboardEntry(PasteboardTypes.legacyString, Data("legacy".utf8))]]) }
        XCTAssertEqual(h.texts.last, "legacy")

        h.copy { h.board.set([[image]]) }
        guard case .image(let held, let size)? = h.offers.last else { return XCTFail("an image") }
        XCTAssertEqual(size, TransferFixtures.png.count)
        XCTAssertEqual(bytes(of: held, count: size), TransferFixtures.png)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: h.spool), [], "the spool file is unlinked while open")

        h.copy { h.board.set([[PasteboardEntry("public.html", Data("<b>".utf8))]]) }
        XCTAssertEqual(h.drops, [.note(.clipUnsupported)])
    }

    func testTextCaps() {
        let h = WatcherHarness(self)
        h.copy { h.board.setText(String(repeating: "a", count: WireLimits.maxClipTextBytes)) }
        XCTAssertEqual(h.texts.first?.utf8.count, 262_144)
        h.copy { h.board.setText(String(repeating: "a", count: WireLimits.maxClipTextBytes + 1)) }
        h.copy { h.board.setText("") }
        h.copy { h.board.set([[PasteboardEntry(PasteboardTypes.utf8Text, Data([0xFF, 0xFE]))]]) }
        XCTAssertEqual(h.drops, [.note(.clipTooLarge), .note(.clipUnsupported), .note(.clipUnsupported)])
        XCTAssertEqual(h.offers.count, 1)
    }

    func testImageForms() {
        let h = WatcherHarness(self)
        guard let tiff = ImageConvert.tiff(fromPNG: TransferFixtures.png) else { return XCTFail("no TIFF") }
        // TIFF only: converted.
        h.copy { h.board.set([[PasteboardEntry(PasteboardTypes.tiff, tiff)]]) }
        guard case .image(let held, let size)? = h.offers.last else { return XCTFail("an image") }
        let png = bytes(of: held, count: size)
        XCTAssertTrue(ImageConvert.isPNG(png))
        XCTAssertEqual(png.count, size)
        // Something that is no PNG under the PNG type, with a TIFF beside it: the TIFF is used.
        h.copy { h.board.set([[PasteboardEntry(PasteboardTypes.png, Data("not a png".utf8)), PasteboardEntry(PasteboardTypes.tiff, tiff)]]) }
        XCTAssertEqual(h.offers.count, 2)
        // Nothing decodable.
        h.copy { h.board.set([[PasteboardEntry(PasteboardTypes.tiff, Data("not a tiff".utf8))]]) }
        h.copy { h.board.set([[PasteboardEntry(PasteboardTypes.png, Data("not a png".utf8))]]) }
        // Too large.
        var big = TransferFixtures.png
        big.append(Data(count: WireLimits.maxTransferImageBytes))
        h.copy { h.board.set([[PasteboardEntry(PasteboardTypes.png, big)]]) }
        h.copy { h.board.set([[PasteboardEntry(PasteboardTypes.tiff, Data(count: WireLimits.maxTransferImageBytes + 1))]]) }
        XCTAssertEqual(h.drops, [.note(.clipUnsupported), .note(.clipUnreadable), .note(.clipTooLarge), .note(.clipTooLarge)])
        XCTAssertEqual(h.offers.count, 2)
    }

    func testACompressedPictureThatDecodesBeyondTheBoundIsNotConverted() {
        // ImageIO reads a picture by its content, whatever the type says: a small file under the
        // TIFF type whose bitmap is larger than the conversion bound.
        let bomb = TransferFixtures.blankPNG(width: 3000, height: 3000)
        XCTAssertLessThan(bomb.count, 1 << 20)
        XCTAssertEqual(ImageConvert.decodedBytes(bomb), 3000 * 3000 * 4)
        XCTAssertGreaterThan(3000 * 3000 * 4, WireLimits.maxImageConvertBytes)
        XCTAssertEqual(ImageConvert.pngConversion(fromTIFF: bomb), .tooLarge)
        XCTAssertEqual(ImageConvert.tiffConversion(fromPNG: bomb), .tooLarge)

        let h = WatcherHarness(self)
        h.copy { h.board.set([[PasteboardEntry(PasteboardTypes.tiff, bomb)]]) }
        XCTAssertEqual(h.drops, [.note(.clipTooLarge)])
        XCTAssertTrue(h.offers.isEmpty)
        // Just within the bound it is converted.
        let fits = TransferFixtures.blankPNG(width: 2048, height: 2048)
        XCTAssertEqual(ImageConvert.decodedBytes(fits), WireLimits.maxImageConvertBytes / 2)
        h.copy { h.board.set([[PasteboardEntry(PasteboardTypes.tiff, fits)]]) }
        XCTAssertEqual(h.offers.count, 1)
    }

    func testTheDecodedSizeCountsBytesPerComponent() throws {
        // A 16-bit picture needs 8 bytes per pixel.
        let context = try XCTUnwrap(CGContext(data: nil, width: 10, height: 20, bitsPerComponent: 16, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        let out = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        XCTAssertEqual(ImageConvert.decodedBytes(out as Data), 10 * 20 * 8)
        XCTAssertNil(ImageConvert.decodedBytes(Data("not a picture".utf8)))
    }

    // MARK: Files

    func testFileRulesAgainstATree() {
        let h = WatcherHarness(self, maxSize: 20)
        let good = TransferFixtures.file(h.path("good.txt"), Data("good file".utf8))
        let other = TransferFixtures.file(h.path("\u{62A5}\u{544A} 2.bin"), Data([0, 1, 2]))
        let link = h.path("link.txt")
        XCTAssertEqual(symlink(good, link), 0)
        let directory = h.path("folder")
        XCTAssertEqual(mkdir(directory, 0o700), 0)
        let fifo = h.path("pipe")
        XCTAssertEqual(mkfifo(fifo, 0o600), 0)
        XCTAssertEqual(mkdir(h.path(".hidden"), 0o700), 0)
        let hidden = TransferFixtures.file(h.path(".hidden/inside.txt"))
        let dotfile = TransferFixtures.file(h.path(".env"))
        let secret = TransferFixtures.file(h.state + "/auth.json")
        let big = TransferFixtures.file(h.path("big.bin"), Data(count: 21))
        let exact = TransferFixtures.file(h.path("exact.bin"), Data(count: 20))
        let locked = TransferFixtures.file(h.path("locked.txt"))
        XCTAssertEqual(chmod(locked, 0), 0)
        let vanished = h.path("vanished.txt")
        XCTAssertEqual(mkdir(h.home + "/Library", 0o700), 0)
        XCTAssertEqual(mkdir(h.home + "/Library/Keychains", 0o700), 0)
        let keychain = TransferFixtures.file(h.home + "/Library/Keychains/login.keychain-db")
        // A link in a directory component is followed by the system; the real path decides.
        let through = h.path("door")
        XCTAssertEqual(symlink(h.state, through), 0)

        func outcome(_ path: String) -> String {
            switch h.opener.open(urlData: Data(URL(fileURLWithPath: path).absoluteString.utf8), now: h.now) {
            case .accepted(_, let name, let size): return "accepted \(name) \(size)"
            case .unreadable: return "unreadable"
            case .refused: return "refused"
            case .tooLarge: return "too_large"
            case .unsupported: return "unsupported"
            }
        }
        XCTAssertEqual(outcome(good), "accepted good.txt 9")
        XCTAssertEqual(outcome(other), "accepted \u{62A5}\u{544A} 2.bin 3")
        XCTAssertEqual(outcome(exact), "accepted exact.bin 20")
        XCTAssertEqual(outcome(link), "refused")
        XCTAssertEqual(outcome(directory), "unsupported")
        XCTAssertEqual(outcome(fifo), "unsupported")
        XCTAssertEqual(outcome(hidden), "refused")
        XCTAssertEqual(outcome(dotfile), "refused")
        XCTAssertEqual(outcome(secret), "refused")
        XCTAssertEqual(outcome(through + "/auth.json"), "refused")
        XCTAssertEqual(outcome(keychain), "refused")
        XCTAssertEqual(outcome(big), "too_large")
        XCTAssertEqual(outcome(locked), "unreadable")
        XCTAssertEqual(outcome(vanished), "unreadable")
        h.opener.owner = geteuid() + 1
        XCTAssertEqual(outcome(good), "refused", "a file of another user")
        h.opener.owner = geteuid()
        for text in ["https://example.com/a.txt", "not a url at all \u{0}", "file://remote-host/a.txt"] {
            if case .accepted = h.opener.open(urlData: Data(text.utf8), now: h.now) { XCTFail("accepted \(text)") }
        }
        // The exemption of --test-pasteboard.
        h.opener.exemptDirectories = [h.state]
        XCTAssertEqual(outcome(secret), "accepted auth.json 8")
        h.opener.exemptDirectories = []

        // The same through the watcher: what is offerable is offered, the rest counted.
        h.copy { h.board.setFiles([good, other, directory, link]) }
        guard case .files(let files, let skipped)? = h.offers.last else { return XCTFail("no offer") }
        XCTAssertEqual(files.map(\.name), ["good.txt", "\u{62A5}\u{544A} 2.bin"])
        XCTAssertEqual(files.map(\.size), [9, 3])
        XCTAssertEqual(skipped, 2)
        XCTAssertEqual(bytes(of: files[0].file, count: 9), Data("good file".utf8))
        // The descriptor is the file: a later replacement of the path changes nothing.
        XCTAssertEqual(unlink(good), 0)
        TransferFixtures.file(good, Data("replaced!".utf8))
        XCTAssertEqual(bytes(of: files[0].file, count: 9), Data("good file".utf8))

        // Nothing offerable: one note, by the most telling reason.
        h.copy { h.board.setFiles([locked, link, big]) }
        h.copy { h.board.setFiles([link, big, directory]) }
        h.copy { h.board.setFiles([big, directory]) }
        h.copy { h.board.setFiles([directory]) }
        XCTAssertEqual(h.drops, [.note(.clipUnreadable), .note(.clipRefused), .note(.clipTooLarge), .note(.clipUnsupported)])
        chmod(locked, 0o600)
    }

    func testAtMostSixteenFilesAreConsidered() {
        let h = WatcherHarness(self)
        let paths = (0..<20).map { TransferFixtures.file(h.path("f\($0).txt")) }
        var calls = 0
        h.opener.openCall = { path in
            calls += 1
            return Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        h.copy { h.board.setFiles(paths) }
        guard case .files(let files, let skipped)? = h.offers.last else { return XCTFail("no offer") }
        XCTAssertEqual(files.count, 16)
        XCTAssertEqual(skipped, 4)
        XCTAssertEqual(calls, 16)
    }

    func testBlockedOpensAreAbandonedCountedAndRemembered() {
        let h = WatcherHarness(self)
        for folder in ["Documents/A", "Documents/B", "Documents/C", "Desktop"] {
            XCTAssertEqual(mkdir(h.home + "/" + folder, 0o700), 0)
        }
        let release = DispatchSemaphore(value: 0)
        let calls = Locked<[String]>([])
        h.opener.deadline = 0.05
        h.opener.openCall = { path in
            calls.withLock { $0.append(path) }
            if path.contains("/blocked") {
                release.wait()
            }
            return Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        func isUnreadable(_ path: String, now: TimeInterval) -> Bool {
            if case .unreadable = h.opener.open(urlData: Data(URL(fileURLWithPath: path).absoluteString.utf8), now: now) { return true }
            return false
        }
        XCTAssertEqual(h.opener.blockPrefix(for: h.home + "/Documents/A/x/y.txt"), h.home + "/Documents/A")
        XCTAssertEqual(h.opener.blockPrefix(for: h.home + "/Desktop/y.txt"), h.home + "/Desktop")
        XCTAssertEqual(h.opener.blockPrefix(for: "/Volumes/Disk/a/b.txt"), "/Volumes/Disk")

        let first = TransferFixtures.file(h.home + "/Documents/A/blocked.txt")
        let sibling = TransferFixtures.file(h.home + "/Documents/A/fine.txt")
        XCTAssertTrue(isUnreadable(first, now: 0), "the open did not return in time")
        XCTAssertEqual(h.opener.outstandingOpens, 1)
        // The folder is not tried again for ten minutes.
        XCTAssertTrue(isUnreadable(sibling, now: 1))
        XCTAssertEqual(calls.value.count, 1)
        // Another folder is unaffected.
        let elsewhere = TransferFixtures.file(h.home + "/Desktop/fine.txt")
        XCTAssertFalse(isUnreadable(elsewhere, now: 1))

        // At most two abandoned opens at a time.
        XCTAssertTrue(isUnreadable(TransferFixtures.file(h.home + "/Documents/B/blocked.txt"), now: 2))
        XCTAssertEqual(h.opener.outstandingOpens, 2)
        let before = calls.value.count
        XCTAssertTrue(isUnreadable(TransferFixtures.file(h.home + "/Documents/C/fine.txt"), now: 3), "no third thread is spent")
        XCTAssertEqual(calls.value.count, before)

        // The system answers: the threads end and close what they got.
        let held = HeldFile.openCount
        release.signal()
        release.signal()
        let deadline = Date().addingTimeInterval(5)
        while h.opener.outstandingOpens > 0, Date() < deadline { usleep(10_000) }
        XCTAssertEqual(h.opener.outstandingOpens, 0)
        XCTAssertEqual(HeldFile.openCount, held)
        XCTAssertTrue(isUnreadable(sibling, now: 500), "still remembered")
        XCTAssertFalse(isUnreadable(sibling, now: WireLimits.blockedPrefixMemory + 1))
    }

    func testOpensThatReturnAtTheDeadlineLeaveNoSlotBehind() {
        // An open that returns just as the deadline passes races the abandoning; whichever side
        // wins, the count of outstanding opens must come back to zero.
        let h = WatcherHarness(self)
        let file = TransferFixtures.file(h.home + "/Documents/racy.txt")
        h.opener.deadline = 0.01
        h.opener.openCall = { path in
            usleep(UInt32.random(in: 8_000...12_000))
            return Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        let url = Data(URL(fileURLWithPath: file).absoluteString.utf8)
        for round in 0..<80 {
            // Past the blocked-prefix memory each time, so that every round really opens.
            _ = h.opener.open(urlData: url, now: TimeInterval(round) * (WireLimits.blockedPrefixMemory + 1))
            let deadline = Date().addingTimeInterval(2)
            while h.opener.outstandingOpens > 0, Date() < deadline { usleep(1_000) }
            XCTAssertEqual(h.opener.outstandingOpens, 0, "round \(round)")
        }
    }

    func testAReadThatHangsIsAbandonedAndKeepsTheGate() {
        let h = WatcherHarness(self)
        h.watcher.readDeadline = 0.05
        h.board.readDelay = 0.4
        h.copy { h.board.setText("slow") }
        XCTAssertEqual(h.drops, [.note(.clipUnreadable)])
        XCTAssertTrue(h.offers.isEmpty)
        XCTAssertFalse(h.gate.tryLock(), "the abandoned read still holds the gate")
        // No second read starts meanwhile.
        h.board.readDelay = 0
        h.board.setText("next")
        h.settle()
        XCTAssertTrue(h.offers.isEmpty)
        XCTAssertTrue(h.gate.lock(timeout: 5), "the read returned and gave the gate back")
        h.gate.unlock()
        XCTAssertTrue(h.offers.isEmpty, "a result that came too late is not offered")
    }
}

/// Taking and restoring the pasteboard, against a uniquely named real pasteboard (T6.3).
final class PasteboardSwapTests: XCTestCase {
    private var board: SystemPasteboard!
    private var gate: PasteboardGate!
    private var access = PasteboardAccessState.allow
    private var outcomes: [PasteboardSwap.RestoreOutcome] = []
    private var ownWrites: [Int] = []

    private let original: [[PasteboardEntry]] = [
        [PasteboardEntry(PasteboardTypes.utf8Text, Data("the owner's text \u{2713}".utf8)),
         PasteboardEntry("public.html", Data("<b>the owner's text</b>".utf8)),
         PasteboardEntry("dev.keyhole.test.binary", Data((0...255).map { UInt8($0) }))],
        [PasteboardEntry(PasteboardTypes.utf8Text, Data("second item".utf8))],
        [PasteboardEntry("dev.keyhole.test.empty", Data([1]))],
    ]

    override func setUp() {
        super.setUp()
        board = TransferFixtures.pasteboard(self)
        gate = PasteboardGate()
        access = .allow
        outcomes = []
        ownWrites = []
    }

    private func makeSwap() -> PasteboardSwap {
        let swap = PasteboardSwap(pasteboard: board, gate: gate, access: { [unowned self] in self.access })
        swap.onRestore = { [unowned self] in self.outcomes.append($0) }
        swap.onOwnWrite = { [unowned self] in self.ownWrites.append($0) }
        return swap
    }

    private func upload(_ name: String = "upload.txt") -> String {
        let directory = TransferFixtures.directory(self)
        return TransferFixtures.file(directory + "/" + name)
    }

    private func assertHoldsOriginal(restoredMarker: Bool = true, file: StaticString = #filePath, line: UInt = #line) {
        let types = board.itemTypes()
        XCTAssertEqual(types.count, original.count, file: file, line: line)
        for (index, item) in original.enumerated() where index < types.count {
            for entry in item {
                XCTAssertEqual(board.data(item: index, type: entry.type), entry.data, "\(index) \(entry.type)", file: file, line: line)
            }
        }
        XCTAssertEqual(types.first?.contains(PasteboardTypes.restored), restoredMarker, file: file, line: line)
        for marker in [PasteboardTypes.own, PasteboardTypes.transient, PasteboardTypes.autoGenerated] {
            XCTAssertFalse(types.flatMap { $0 }.contains(marker), marker, file: file, line: line)
        }
    }

    private func isSuccess(_ result: Refusable<Bool>, saved: Bool, file: StaticString = #filePath, line: UInt = #line) {
        if case .success(let value) = result {
            XCTAssertEqual(value, saved, file: file, line: line)
        } else {
            XCTFail("the pasteboard was not taken", file: file, line: line)
        }
    }

    func testFilesAreWrittenWithMarkersAndTheOriginalComesBackByteForByte() {
        _ = board.write(original, currentHostOnly: false)
        let before = board.changeCount
        let swap = makeSwap()
        let first = upload("\u{62A5}\u{544A} 2.bin"), second = upload("b.txt")
        isSuccess(swap.take(.files([first, second]), now: 100), saved: true)

        XCTAssertGreaterThan(board.changeCount, before)
        XCTAssertEqual(ownWrites, [board.changeCount])
        XCTAssertTrue(swap.pendingRestore)
        let types = board.itemTypes()
        XCTAssertEqual(types.count, 2, "one item per file")
        XCTAssertTrue(types.allSatisfy { $0.contains(PasteboardTypes.fileURL) })
        XCTAssertEqual(board.data(item: 0, type: PasteboardTypes.fileURL), Data(URL(fileURLWithPath: first).absoluteString.utf8))
        XCTAssertEqual(board.data(item: 1, type: PasteboardTypes.fileURL), Data(URL(fileURLWithPath: second).absoluteString.utf8))
        for marker in [PasteboardTypes.own, PasteboardTypes.transient, PasteboardTypes.autoGenerated] {
            XCTAssertTrue(board.types().contains(marker), marker)
        }
        XCTAssertNil(board.data(type: PasteboardTypes.utf8Text), "nothing of the owner's content is left beside the upload")

        // The restore waits for the delay after the Cmd+V.
        swap.armRestore(now: 105)
        swap.tick(now: 105 + WireLimits.pasteRestoreDelay - 0.01)
        XCTAssertTrue(swap.pendingRestore)
        swap.tick(now: 105 + WireLimits.pasteRestoreDelay)
        XCTAssertFalse(swap.pendingRestore)
        XCTAssertEqual(outcomes, [.restored])
        assertHoldsOriginal()
        XCTAssertEqual(ownWrites.count, 2)
        XCTAssertEqual(ownWrites.last, board.changeCount)
        // Nothing more happens.
        let count = board.changeCount
        swap.tick(now: 1000)
        swap.restoreNow()
        XCTAssertEqual(board.changeCount, count)
    }

    func testAPasteThatNeverGetsItsKeyIsStillGivenBack() {
        _ = board.write(original, currentHostOnly: false)
        let swap = makeSwap()
        isSuccess(swap.take(.files([upload()]), now: 100), saved: true)
        swap.tick(now: 100 + WireLimits.pasteRestoreDelay)
        XCTAssertEqual(outcomes, [.restored])
        assertHoldsOriginal()
    }

    func testAnImageIsWrittenAsPNGAndTIFF() {
        let swap = makeSwap()
        _ = board.clear()
        isSuccess(swap.take(.image(TransferFixtures.png), now: 0), saved: true)
        XCTAssertEqual(board.itemTypes().count, 1)
        XCTAssertEqual(board.data(type: PasteboardTypes.png), TransferFixtures.png, "the uploaded bytes")
        let tiff = board.data(type: PasteboardTypes.tiff)
        XCTAssertNotNil(tiff)
        XCTAssertNotNil(tiff.flatMap(ImageConvert.png(fromTIFF:)))
        XCTAssertTrue(board.types().contains(PasteboardTypes.own))
        // An empty pasteboard is restored to an empty pasteboard.
        swap.restoreNow()
        XCTAssertEqual(outcomes, [.restored])
        XCTAssertEqual(board.itemTypes().count, 0)
    }

    func testARestoreDecidedBeforeTheNextPasteDoesNotUndoIt() {
        _ = board.write(original, currentHostOnly: false)
        let swap = makeSwap()
        let first = upload("a.txt"), second = upload("b.txt")
        // Controller A pastes; control moves while its restore is pending.
        isSuccess(swap.take(.files([first]), now: 0), saved: true)
        let atChange = swap.generation
        // Before the queued restore gets the gate, controller B pastes.
        isSuccess(swap.take(.files([second]), now: 0.5), saved: true)
        swap.restoreNow(ifStill: atChange)
        XCTAssertTrue(outcomes.isEmpty, "B's upload stays for its Cmd+V")
        XCTAssertTrue(swap.pendingRestore)
        XCTAssertEqual(board.data(item: 0, type: PasteboardTypes.fileURL), Data(URL(fileURLWithPath: second).absoluteString.utf8))
        // B's own restore brings back the owner's original, not A's upload.
        swap.tick(now: 0.5 + WireLimits.pasteRestoreDelay)
        XCTAssertEqual(outcomes, [.restored])
        assertHoldsOriginal()
        // Without a later paste the queued restore runs.
        isSuccess(swap.take(.files([first]), now: 10), saved: true)
        swap.restoreNow(ifStill: swap.generation)
        XCTAssertEqual(outcomes, [.restored, .restored])
    }

    func testALargePictureIsWrittenAsPNGOnlyAndABombIsRefused() {
        // In memory: a real pasteboard would offer a TIFF form of the PNG by itself.
        let memory = FakePasteboard()
        let swap = PasteboardSwap(pasteboard: memory, gate: gate, access: { .allow })
        // Over the conversion bound (36 MB decoded): the PNG alone, never decoded by Keyhole.
        let large = TransferFixtures.blankPNG(width: 3000, height: 3000)
        isSuccess(swap.take(.image(large), now: 0), saved: true)
        let item = memory.current.first ?? []
        XCTAssertEqual(item.first(where: { $0.type == PasteboardTypes.png })?.data, large)
        XCTAssertFalse(item.contains { $0.type == PasteboardTypes.tiff })
        XCTAssertTrue(item.contains { $0.type == PasteboardTypes.own })
        swap.restoreNow()

        // Over the paste bound (a 269 MB bitmap in a file of a few hundred KB): refused, nothing written.
        let bomb = TransferFixtures.blankPNG(width: 8200, height: 8200)
        XCTAssertLessThan(bomb.count, 1 << 20)
        XCTAssertGreaterThan(ImageConvert.decodedBytes(bomb) ?? 0, WireLimits.maxPasteImageDecodedBytes)
        let count = memory.changeCount
        guard case .failure(.badImage) = swap.take(.image(bomb), now: 0) else { return XCTFail("accepted") }
        XCTAssertEqual(memory.changeCount, count)
        XCTAssertFalse(swap.pendingRestore)
    }

    func testAPictureThatCannotBeDecodedLeavesThePasteboardAlone() {
        _ = board.write(original, currentHostOnly: false)
        let count = board.changeCount
        let swap = makeSwap()
        var broken = Data(TransferName.pngSignature)
        broken.append(Data("not really a picture".utf8))
        for data in [broken, Data("GIF89a".utf8), Data()] {
            guard case .failure(.badImage) = swap.take(.image(data), now: 0) else { return XCTFail("accepted") }
        }
        guard case .failure(.badUpload) = swap.take(.files([]), now: 0) else { return XCTFail("accepted nothing") }
        XCTAssertEqual(board.changeCount, count)
        XCTAssertFalse(swap.pendingRestore)
        XCTAssertTrue(ownWrites.isEmpty)
        assertHoldsOriginal(restoredMarker: false)
    }

    func testTheRestoreIsSkippedWhenSomebodyElseWroteMeanwhile() {
        _ = board.write(original, currentHostOnly: false)
        let swap = makeSwap()
        isSuccess(swap.take(.files([upload()]), now: 0), saved: true)
        // The person at the Mac copies something.
        _ = board.write([[PasteboardEntry(PasteboardTypes.utf8Text, Data("newer".utf8))]], currentHostOnly: false)
        let count = board.changeCount
        swap.restoreNow()
        XCTAssertEqual(outcomes, [.skipped])
        XCTAssertEqual(board.changeCount, count, "nothing was touched")
        XCTAssertEqual(board.data(type: PasteboardTypes.utf8Text), Data("newer".utf8))
        XCTAssertFalse(swap.pendingRestore)
    }

    func testWhatCouldNotBeSavedIsCleared() {
        _ = board.write(original, currentHostOnly: false)
        access = .ask
        let swap = makeSwap()
        isSuccess(swap.take(.files([upload()]), now: 0), saved: false)
        XCTAssertTrue(board.types().contains(PasteboardTypes.fileURL))
        swap.restoreNow()
        XCTAssertEqual(outcomes, [.cleared])
        XCTAssertEqual(board.itemTypes().count, 0, "the upload does not stay on the owner's clipboard")
    }

    func testTheBoundsOfTheSave() {
        // More than 64 items.
        _ = board.write((0..<65).map { [PasteboardEntry(PasteboardTypes.utf8Text, Data("item \($0)".utf8))] }, currentHostOnly: false)
        var swap = makeSwap()
        isSuccess(swap.take(.files([upload()]), now: 0), saved: false)
        swap.restoreNow()
        // More than 32 MiB.
        _ = board.write([[PasteboardEntry("dev.keyhole.test.binary", Data(count: WireLimits.pasteboardSaveMaxBytes + 1))]], currentHostOnly: false)
        swap = makeSwap()
        isSuccess(swap.take(.files([upload()]), now: 0), saved: false)
        swap.restoreNow()
        // More than 64 types in one item.
        _ = board.write([(0..<65).map { PasteboardEntry("dev.keyhole.test.type\($0)", Data([UInt8($0)])) }], currentHostOnly: false)
        swap = makeSwap()
        isSuccess(swap.take(.files([upload()]), now: 0), saved: false)
        swap.restoreNow()
        // A save that takes too long.
        _ = board.write(original, currentHostOnly: false)
        swap = makeSwap()
        swap.saveDeadline = -1
        isSuccess(swap.take(.files([upload()]), now: 0), saved: false)
        swap.restoreNow()
        XCTAssertEqual(outcomes, [.cleared, .cleared, .cleared, .cleared])
        XCTAssertEqual(board.itemTypes().count, 0)
        // Exactly 64 items are saved.
        _ = board.write((0..<64).map { [PasteboardEntry(PasteboardTypes.utf8Text, Data("item \($0)".utf8))] }, currentHostOnly: false)
        swap = makeSwap()
        isSuccess(swap.take(.files([upload()]), now: 0), saved: true)
        swap.restoreNow()
        XCTAssertEqual(board.itemTypes().count, 64)
        XCTAssertEqual(board.data(item: 63, type: PasteboardTypes.utf8Text), Data("item 63".utf8))
    }

    func testASecondPasteBeforeTheRestoreKeepsTheOriginal() {
        _ = board.write(original, currentHostOnly: false)
        let swap = makeSwap()
        let first = upload("first.txt"), second = upload("second.txt")
        isSuccess(swap.take(.files([first]), now: 0), saved: true)
        swap.armRestore(now: 0.5)
        isSuccess(swap.take(.files([second]), now: 1), saved: true)
        XCTAssertEqual(board.data(item: 0, type: PasteboardTypes.fileURL), Data(URL(fileURLWithPath: second).absoluteString.utf8))
        // The first paste's delay no longer counts.
        swap.tick(now: 0.5 + WireLimits.pasteRestoreDelay)
        XCTAssertTrue(swap.pendingRestore)
        swap.armRestore(now: 1.5)
        swap.tick(now: 1.5 + WireLimits.pasteRestoreDelay)
        XCTAssertEqual(outcomes, [.restored])
        assertHoldsOriginal()
    }

    func testARestoredPasteboardIsSavedAgainWithoutASecondMarker() {
        _ = board.write(original, currentHostOnly: false)
        let swap = makeSwap()
        for _ in 0..<2 {
            isSuccess(swap.take(.files([upload()]), now: 0), saved: true)
            swap.restoreNow()
        }
        XCTAssertEqual(outcomes, [.restored, .restored])
        assertHoldsOriginal()
        XCTAssertEqual(board.itemTypes().first?.filter { $0 == PasteboardTypes.restored }.count, 1)
    }

    func testTheGate() {
        _ = board.write(original, currentHostOnly: false)
        let swap = makeSwap()
        swap.takeDeadline = 0.05
        XCTAssertTrue(gate.tryLock())
        guard case .failure(.pasteBusy) = swap.take(.files([upload()]), now: 0) else { return XCTFail("took a held pasteboard") }
        gate.unlock()
        isSuccess(swap.take(.files([upload()]), now: 0), saved: true)
        // A tick never waits: a busy gate leaves the restore for the next one.
        XCTAssertTrue(gate.tryLock())
        swap.tick(now: 100)
        XCTAssertTrue(swap.pendingRestore)
        swap.restoreNow(wait: 0.05)
        XCTAssertTrue(swap.pendingRestore)
        gate.unlock()
        swap.tick(now: 100)
        XCTAssertFalse(swap.pendingRestore)
        assertHoldsOriginal()
        XCTAssertTrue(gate.tryLock(), "the gate is free afterwards")
        gate.unlock()
    }

    func testEveryWriteAdvancesTheChangeCount() {
        // Whatever each step costs (W6 measured one per step), the count moves and the swap follows it.
        let start = board.changeCount
        let written = board.write(original, currentHostOnly: false)
        XCTAssertGreaterThan(written, start)
        let hostOnly = board.write([[PasteboardEntry(PasteboardTypes.utf8Text, Data("x".utf8))]], currentHostOnly: true)
        XCTAssertGreaterThan(hostOnly, written)
        XCTAssertEqual(hostOnly, board.changeCount)
        let cleared = board.clear()
        XCTAssertGreaterThan(cleared, hostOnly)
    }
}

/// The local idle time of clipboard-out does not count Keyhole's own posts (T5.2, condition 3).
final class LocalIdleTests: XCTestCase {
    func testOwnPostsDoNotLookLikeLocalInput() {
        let clock = ManualClock()
        // The system's counter: seconds since the last event, whoever made it.
        var lastEvent: TimeInterval = clock.monotonic() - 600
        let idle = LocalIdle(clock: clock, hidIdle: { clock.monotonic() - lastEvent })
        let poster = IdleTrackingPoster(RecordingPoster(), idle: idle)
        func ownPost() {
            guard let event = CGEvent(source: nil) else { return XCTFail("no event") }
            let built = BuiltEvent(event: event, info: EventInfo(kind: .mouseDown, pid: 1))
            poster.postHID(built)
            lastEvent = clock.monotonic() // the post reset the counter
        }
        XCTAssertEqual(idle.seconds(), 600, accuracy: 0.001, "before any post: the counter")

        // The remote click on Copy is posted at the HID tap; the counter reads 0.2 s afterwards.
        ownPost()
        clock.advance(by: 0.2)
        XCTAssertGreaterThanOrEqual(idle.seconds(), 600, "the idle period continues across the own post")
        poster.warpCursor(to: .zero)
        ownPost()
        clock.advance(by: 1)
        XCTAssertGreaterThanOrEqual(idle.seconds(), 601)

        // The person at the Mac moves the mouse after the post: that is local input.
        clock.advance(by: 1)
        lastEvent = clock.monotonic()
        clock.advance(by: 0.3)
        XCTAssertEqual(idle.seconds(), 0.3, accuracy: 0.001)

        // Local input before the next own post is not hidden by it.
        ownPost()
        clock.advance(by: 0.1)
        XCTAssertLessThan(idle.seconds(), 1)
    }
}
