import Foundation
import KeyholeCore

/// The connection that controls, as the transfer feature sees it. `epoch` changes whenever control
/// changes hands, so a value from before a change never equals one from after it.
public struct ControllerRef: Sendable, Equatable {
    public var connection: ConnectionID
    public var session: SessionID
    public var logId: String
    public var epoch: UInt64

    public init(connection: ConnectionID, session: SessionID, logId: String, epoch: UInt64) {
        self.connection = connection
        self.session = session
        self.logId = logId
        self.epoch = epoch
    }
}

/// Watches the pasteboard for a short time after remote input was delivered and decides whether a
/// change is offered to the controller (docs/transfer.md T5).
///
/// `arm` may be called from any thread and never blocks. `poll` runs on the watcher's queue (a
/// 100 ms timer while armed; unit tests call it directly) and does everything else: the settle
/// wait, the plausibility conditions, classification, and the reads.
public final class ClipWatcher: @unchecked Sendable {
    /// Why a change was not offered.
    public enum Drop: Sendable, Equatable {
        /// The controller is told with a `note clip`.
        case note(NoteReason)
        /// Nothing is sent: a note would tell the remote user what happens at the Mac.
        case silent(StaticString)

        public static func == (a: Drop, b: Drop) -> Bool {
            switch (a, b) {
            case (.note(let x), .note(let y)): return x == y
            case (.silent(let x), .silent(let y)): return "\(x)" == "\(y)"
            default: return false
            }
        }
    }

    public struct Environment {
        /// Who controls now.
        public var controller: () -> ControllerRef?
        /// The target is visible, the host session is `ok` and input is available.
        public var inputPossible: () -> Bool
        /// Seconds since the last local hardware input.
        public var localIdle: () -> TimeInterval
        public var access: () -> PasteboardAccessState
        /// Bundle identifiers of the target and its helpers.
        public var targetBundles: () -> Set<String>
        /// Where offered images are spooled.
        public var spoolDirectory: String

        public init(controller: @escaping () -> ControllerRef?, inputPossible: @escaping () -> Bool,
                    localIdle: @escaping () -> TimeInterval, access: @escaping () -> PasteboardAccessState,
                    targetBundles: @escaping () -> Set<String>, spoolDirectory: String) {
            self.controller = controller
            self.inputPossible = inputPossible
            self.localIdle = localIdle
            self.access = access
            self.targetBundles = targetBundles
            self.spoolDirectory = spoolDirectory
        }
    }

    private enum Raw {
        case text(Data?)
        case image(png: Data?, tiff: Data?)
        case urls([Data], total: Int)
    }

    private struct ReadSlot {
        var result: Raw?
        var abandoned = false
    }

    private let pasteboard: PasteboardAccess
    private let gate: PasteboardGate
    private let environment: Environment
    private let opener: ClipFileOpener
    private let clock: any KeyholeClock
    private let queue: DispatchQueue
    private let readQueue = DispatchQueue(label: "dev.keyhole.clip.read")
    private let autoPoll: Bool

    private let lock = NSLock()
    private var armedFor: ControllerRef?
    private var armedUntil: TimeInterval = 0
    private var baseline = 0
    private var baselinePending = false
    private var lastSameAt: TimeInterval = 0
    private var settleAt: TimeInterval?
    private var readOutstanding = false
    private var rateConnection: ConnectionID?
    private var offerTimes: [TimeInterval] = []
    private var timer: DispatchSourceTimer?

    /// Called on the watcher's queue.
    public var onOffer: ((ControllerRef, ClipContent) -> Void)?
    public var onDrop: ((ControllerRef, Drop) -> Void)?
    /// The watchdog of a content read; shortened in tests.
    public var readDeadline = WireLimits.clipReadDeadline

    public init(pasteboard: PasteboardAccess, gate: PasteboardGate, environment: Environment, opener: ClipFileOpener,
                clock: any KeyholeClock, queue: DispatchQueue = DispatchQueue(label: "dev.keyhole.clip"), autoPoll: Bool = true) {
        self.pasteboard = pasteboard
        self.gate = gate
        self.environment = environment
        self.opener = opener
        self.clock = clock
        self.queue = queue
        self.autoPoll = autoPoll
    }

    deinit {
        timer?.cancel()
    }

    public var isArmed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return armedFor != nil
    }

    // MARK: Arming (any thread)

    /// Remote input is about to be delivered for the controller: watch for `clipWindow` from now.
    public func arm(now: TimeInterval) {
        guard let controller = environment.controller() else { return }
        lock.lock()
        let fresh = armedFor != controller
        if fresh {
            armedFor = controller
            settleAt = nil
            lastSameAt = now
            baselinePending = true
        }
        armedUntil = now + WireLimits.clipWindow
        lock.unlock()
        if fresh {
            // The baseline is taken now unless a read or a paste holds the gate; then it becomes
            // the count seen when that operation ends, and a change made in the gap is not offered.
            if gate.tryLock() {
                let count = pasteboard.changeCount
                lock.lock()
                if baselinePending {
                    baseline = count
                    baselinePending = false
                }
                lock.unlock()
                gate.unlock()
            }
            if autoPoll { queue.async { [weak self] in self?.startTimer() } }
        }
    }

    /// Keyhole wrote the pasteboard itself; that change is never offered. Called under the gate.
    public func ownWrite(changeCount: Int) {
        lock.lock()
        baseline = changeCount
        baselinePending = false
        settleAt = nil
        lock.unlock()
    }

    /// Stops watching at once (control moved, the session ended, shutdown).
    public func disarm() {
        lock.lock()
        armedFor = nil
        settleAt = nil
        baselinePending = false
        lock.unlock()
    }

    private func startTimer() {
        guard timer == nil, isArmed else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + WireLimits.clipPollInterval, repeating: WireLimits.clipPollInterval, leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.poll(now: self.clock.monotonic())
            if !self.isArmed {
                self.timer?.cancel()
                self.timer = nil
            }
        }
        timer.resume()
        self.timer = timer
    }

    // MARK: Polling (watcher queue)

    public func poll(now: TimeInterval) {
        lock.lock()
        guard let controller = armedFor, !readOutstanding else {
            lock.unlock()
            return
        }
        lock.unlock()
        // A paste or an abandoned read holds the gate: nothing is looked at this time.
        guard gate.tryLock() else { return }
        let count = pasteboard.changeCount

        lock.lock()
        guard armedFor == controller else {
            lock.unlock()
            gate.unlock()
            return
        }
        if baselinePending {
            baseline = count
            baselinePending = false
            lastSameAt = now
        }
        var evaluate = false
        var quietSince: TimeInterval = 0
        if let settle = settleAt {
            if now >= settle {
                // The writer had its time: this count is the new baseline whatever happens next.
                baseline = count
                settleAt = nil
                quietSince = lastSameAt
                lastSameAt = now
                evaluate = true
            }
        } else if count != baseline {
            settleAt = now + WireLimits.clipSettle
        } else {
            lastSameAt = now
            if now > armedUntil { armedFor = nil }
        }
        lock.unlock()

        guard evaluate else {
            gate.unlock()
            return
        }
        self.evaluate(controller, now: now, quietSince: quietSince)
    }

    private func allowOffer(for connection: ConnectionID, now: TimeInterval) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if rateConnection != connection {
            rateConnection = connection
            offerTimes = []
        }
        offerTimes.removeAll { now - $0 >= 60 }
        if let last = offerTimes.last, now - last < WireLimits.clipOfferMinInterval { return false }
        guard offerTimes.count < WireLimits.clipOffersPerMinute else { return false }
        offerTimes.append(now)
        return true
    }

    /// The gate is held on entry and given up on every path.
    private func evaluate(_ controller: ControllerRef, now: TimeInterval, quietSince: TimeInterval) {
        func drop(_ why: Drop) {
            gate.unlock()
            onDrop?(controller, why)
        }
        // 1. Still the same controller.
        guard environment.controller() == controller else {
            disarm()
            return drop(.silent("not_plausible"))
        }
        // 2. Target visible, host session ok.
        guard environment.inputPossible() else { return drop(.silent("not_plausible")) }
        // 3. Nobody touched the Mac's own keyboard or pointer since 1 s before the last quiet poll.
        guard environment.localIdle() > (now - quietSince) + WireLimits.clipLocalIdleMargin else {
            return drop(.silent("local_input"))
        }
        // 4. Markers, from the type lists alone.
        let itemTypes = pasteboard.itemTypes()
        let all = Set(pasteboard.types()).union(itemTypes.flatMap { $0 })
        guard all.isDisjoint(with: PasteboardTypes.neverOffered) else { return drop(.note(.clipConcealed)) }
        // 5. A declared source must be the target.
        if all.contains(PasteboardTypes.source) {
            let declared = pasteboard.data(type: PasteboardTypes.source).flatMap { String(data: $0, encoding: .utf8) }
            guard let declared, environment.targetBundles().contains(declared) else { return drop(.silent("source_mismatch")) }
        }
        // 6. Content may be read without asking.
        guard environment.access().allowsReading else { return drop(.note(.clipDenied)) }
        // 7. Rate.
        guard allowOffer(for: controller.connection, now: now) else { return drop(.note(.rate)) }

        // Classification, from the type lists alone: files, then text, then an image.
        let fileItems = itemTypes.indices.filter { itemTypes[$0].contains(PasteboardTypes.fileURL) }
        let kind: Int
        if !fileItems.isEmpty {
            kind = 0
        } else if all.contains(PasteboardTypes.utf8Text) || all.contains(PasteboardTypes.legacyString) {
            kind = 1
        } else if all.contains(PasteboardTypes.png) || all.contains(PasteboardTypes.tiff) {
            kind = 2
        } else {
            return drop(.note(.clipUnsupported))
        }

        // The read, under the gate, with a watchdog. A read that outlives it keeps the gate until
        // it returns, and no second read starts meanwhile.
        let slot = Locked(ReadSlot())
        let finished = DispatchSemaphore(value: 0)
        lock.lock()
        readOutstanding = true
        lock.unlock()
        let pasteboard = pasteboard
        readQueue.async { [weak self, gate] in
            let raw: Raw
            switch kind {
            case 0:
                let considered = fileItems.prefix(WireLimits.maxClipFiles)
                raw = .urls(considered.compactMap { pasteboard.data(item: $0, type: PasteboardTypes.fileURL) }, total: fileItems.count)
            case 1:
                raw = .text(pasteboard.data(type: PasteboardTypes.utf8Text) ?? pasteboard.data(type: PasteboardTypes.legacyString))
            default:
                let png = pasteboard.data(type: PasteboardTypes.png)
                let usable = png.map { ImageConvert.isPNG($0) } ?? false
                raw = .image(png: usable ? png : nil, tiff: usable ? nil : pasteboard.data(type: PasteboardTypes.tiff))
            }
            slot.withLock { if !$0.abandoned { $0.result = raw } }
            if let self {
                self.lock.lock()
                self.readOutstanding = false
                self.lock.unlock()
            }
            gate.unlock()
            finished.signal()
        }
        var raw: Raw?
        if finished.wait(timeout: .now() + readDeadline) == .timedOut {
            raw = slot.withLock { s -> Raw? in
                s.abandoned = true
                return s.result
            }
        } else {
            raw = slot.value.result
        }
        guard let raw else {
            onDrop?(controller, .note(.clipUnreadable))
            return
        }
        finish(controller, raw: raw, now: now)
    }

    /// Everything after the pasteboard read; the gate is no longer held.
    private func finish(_ controller: ControllerRef, raw: Raw, now: TimeInterval) {
        func drop(_ why: NoteReason) {
            onDrop?(controller, .note(why))
        }
        switch raw {
        case .text(let data):
            guard let data else { return drop(.clipUnreadable) }
            guard data.count <= WireLimits.maxClipTextBytes else { return drop(.clipTooLarge) }
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return drop(.clipUnsupported) }
            onOffer?(controller, .text(text))

        case .image(let png, let tiff):
            var bytes = png
            if bytes == nil {
                guard let tiff else { return drop(.clipUnreadable) }
                guard tiff.count <= WireLimits.maxTransferImageBytes else { return drop(.clipTooLarge) }
                // A compressed TIFF can decode to far more than its own size: the bitmap is
                // bounded before anything is decoded.
                switch ImageConvert.pngConversion(fromTIFF: tiff) {
                case .converted(let png): bytes = png
                case .tooLarge: return drop(.clipTooLarge)
                case .failed: bytes = nil
                }
            }
            guard let bytes else { return drop(.clipUnsupported) }
            guard bytes.count <= WireLimits.maxTransferImageBytes else { return drop(.clipTooLarge) }
            guard let file = spool(bytes) else { return drop(.clipUnreadable) }
            onOffer?(controller, .image(file: file, size: bytes.count))

        case .urls(let urls, let total):
            var accepted: [(file: HeldFile, name: String, size: Int)] = []
            var unreadable = 0, refused = 0, tooLarge = 0
            for url in urls {
                switch opener.open(urlData: url, now: now) {
                case .accepted(let file, let name, let size): accepted.append((file, name, size))
                case .unreadable: unreadable += 1
                case .refused: refused += 1
                case .tooLarge: tooLarge += 1
                case .unsupported: break
                }
            }
            if accepted.isEmpty {
                drop(unreadable > 0 ? .clipUnreadable : refused > 0 ? .clipRefused : tooLarge > 0 ? .clipTooLarge : .clipUnsupported)
            } else {
                onOffer?(controller, .files(accepted, skipped: max(0, total - accepted.count)))
            }
        }
    }

    /// Writes an offered image to a spool file that only its descriptor keeps alive.
    private func spool(_ data: Data) -> HeldFile? {
        let path = environment.spoolDirectory + "/" + Base64URL.encode(SecureRandom.bytes(16))
        let fd = open(path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        unlink(path)
        let file = HeldFile(fd: fd)
        let ok = data.withUnsafeBytes { raw -> Bool in
            var done = 0
            while done < raw.count {
                let n = write(fd, raw.baseAddress! + done, raw.count - done)
                if n > 0 {
                    done += n
                } else if n < 0, errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        return ok ? file : nil
    }
}
