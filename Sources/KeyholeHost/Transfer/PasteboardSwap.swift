import Foundation
import KeyholeCore

/// Takes the pasteboard for an upload paste and gives it back afterwards (docs/transfer.md T6.3).
///
/// Every step runs under the pasteboard gate. The owner's content is saved once per "paste
/// episode": a second paste before the restore keeps the first save, so what comes back is the
/// owner's clipboard and not Keyhole's previous upload.
public final class PasteboardSwap: @unchecked Sendable {
    public enum Form {
        /// Absolute paths, one pasteboard item each.
        case files([String])
        /// The uploaded PNG bytes.
        case image(Data)
    }

    public enum RestoreOutcome: String, Sendable, Equatable {
        case restored
        case cleared
        /// Somebody else wrote the pasteboard in the meantime: nothing was touched.
        case skipped
    }

    private enum Saved {
        case pairs([[PasteboardEntry]])
        /// Nothing could be saved: the restore clears.
        case unsaved
    }

    private let pasteboard: PasteboardAccess
    private let gate: PasteboardGate
    private let access: () -> PasteboardAccessState
    private let lock = NSLock()
    private var saved: Saved?
    private var ours = 0
    private var restoreAt: TimeInterval?
    /// Counts the writes of `take`, so that a restore decided before a later paste does not undo it.
    private var takes: UInt64 = 0
    /// Keyhole wrote the pasteboard and it now has this `changeCount`. Called under the gate.
    public var onOwnWrite: ((Int) -> Void)?
    public var onRestore: ((RestoreOutcome) -> Void)?
    /// Limits of the save, replaceable in tests.
    public var saveDeadline = WireLimits.pasteboardSaveDeadline
    public var takeDeadline = WireLimits.pasteboardTakeDeadline

    public init(pasteboard: PasteboardAccess, gate: PasteboardGate, access: @escaping () -> PasteboardAccessState) {
        self.pasteboard = pasteboard
        self.gate = gate
        self.access = access
    }

    /// A paste wrote the pasteboard and its restore has not run yet.
    public var pendingRestore: Bool {
        lock.lock()
        defer { lock.unlock() }
        return saved != nil
    }

    /// Identifies the latest paste write; see `restoreNow(ifStill:)`.
    public var generation: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return takes
    }

    /// Reads every item's (type, data) pairs within the save bounds; `nil` when a bound is exceeded.
    private func readAll() -> [[PasteboardEntry]]? {
        let started = DispatchTime.now().uptimeNanoseconds
        let types = pasteboard.itemTypes()
        guard types.count <= WireLimits.pasteboardSaveMaxItems else { return nil }
        var total = 0
        var items: [[PasteboardEntry]] = []
        for (index, itemTypes) in types.enumerated() {
            guard itemTypes.count <= WireLimits.pasteboardSaveMaxTypes else { return nil }
            var entries: [PasteboardEntry] = []
            for type in itemTypes {
                guard let data = pasteboard.data(item: index, type: type) else { continue }
                total += data.count
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9
                guard total <= WireLimits.pasteboardSaveMaxBytes, elapsed <= saveDeadline else { return nil }
                entries.append(PasteboardEntry(type, data))
            }
            items.append(entries)
        }
        return items
    }

    /// Puts `form` on the pasteboard. On success returns whether the previous content was saved.
    public func take(_ form: Form, now: TimeInterval) -> Refusable<Bool> {
        guard gate.lock(timeout: takeDeadline) else { return .failure(.pasteBusy) }
        defer { gate.unlock() }

        var items: [[PasteboardEntry]]
        switch form {
        case .files(let paths):
            items = paths.map { [PasteboardEntry(PasteboardTypes.fileURL, Data(URL(fileURLWithPath: $0).absoluteString.utf8))] }
        case .image(let png):
            // Decoded before anything is written, so a picture that cannot be decoded leaves the
            // pasteboard exactly as it was. The decoded size comes from the header: a small PNG can
            // declare a bitmap of many GiB. Up to `maxImageConvertBytes` Keyhole writes the TIFF
            // itself; beyond it, up to `maxPasteImageDecodedBytes`, only the PNG (the system
            // offers the TIFF form to readers); beyond that the picture is refused.
            guard ImageConvert.isPNG(png), let decoded = ImageConvert.decodedBytes(png),
                  decoded <= WireLimits.maxPasteImageDecodedBytes else { return .failure(.badImage) }
            var entries = [PasteboardEntry(PasteboardTypes.png, png)]
            if decoded <= WireLimits.maxImageConvertBytes {
                guard case .converted(let tiff) = ImageConvert.tiffConversion(fromPNG: png) else { return .failure(.badImage) }
                entries.append(PasteboardEntry(PasteboardTypes.tiff, tiff))
            }
            items = [entries]
        }
        guard !items.isEmpty else { return .failure(.badUpload) }
        items[0].append(PasteboardEntry(PasteboardTypes.transient))
        items[0].append(PasteboardEntry(PasteboardTypes.autoGenerated))
        items[0].append(PasteboardEntry(PasteboardTypes.own))

        lock.lock()
        let waiting = saved != nil
        lock.unlock()
        var fresh: Saved?
        if !waiting {
            if access().allowsReading, let pairs = readAll() {
                fresh = .pairs(pairs)
            } else {
                fresh = .unsaved
            }
        }
        let count = pasteboard.write(items, currentHostOnly: true)
        lock.lock()
        if let fresh { saved = fresh }
        ours = count
        takes &+= 1
        // Replaced by `armRestore` once the Cmd+V went out; a paste that never gets that far is
        // still given back.
        restoreAt = now + WireLimits.pasteRestoreDelay
        let wasSaved: Bool
        if case .pairs = saved { wasSaved = true } else { wasSaved = false }
        lock.unlock()
        onOwnWrite?(count)
        return .success(wasSaved)
    }

    /// The Cmd+V was delivered at `now`: the restore runs `pasteRestoreDelay` later.
    public func armRestore(now: TimeInterval) {
        lock.lock()
        if saved != nil { restoreAt = now + WireLimits.pasteRestoreDelay }
        lock.unlock()
    }

    /// The server's tick: restores when the delay has passed. Never waits for the gate; a busy gate
    /// leaves the restore for the next tick.
    public func tick(now: TimeInterval) {
        lock.lock()
        let due = saved != nil && restoreAt.map { now >= $0 } == true
        lock.unlock()
        guard due, gate.tryLock() else { return }
        restoreLocked()
        gate.unlock()
    }

    /// Restores now when a paste is waiting: a refused key-down, a control change, shutdown.
    ///
    /// `ifStill`: restore only when no paste wrote the pasteboard after that `generation` was read.
    /// A restore that waits for the gate (a control change) can otherwise run after the next
    /// controller's paste took the pasteboard and before its Cmd+V went out, which would paste the
    /// owner's clipboard into the target. That paste keeps the saved content and restores it itself.
    public func restoreNow(wait: TimeInterval = WireLimits.pasteboardTakeDeadline, ifStill expected: UInt64? = nil) {
        guard pendingRestore, gate.lock(timeout: wait) else { return }
        defer { gate.unlock() }
        if let expected, generation != expected { return }
        restoreLocked()
    }

    /// Gate held.
    private func restoreLocked() {
        lock.lock()
        let content = saved
        let expected = ours
        saved = nil
        restoreAt = nil
        lock.unlock()
        guard let content else { return }
        guard pasteboard.changeCount == expected else {
            onRestore?(.skipped)
            return
        }
        let outcome: RestoreOutcome
        let count: Int
        switch content {
        case .pairs(var items):
            if let first = items.firstIndex(where: { !$0.isEmpty }) {
                if !items[first].contains(where: { $0.type == PasteboardTypes.restored }) {
                    items[first].append(PasteboardEntry(PasteboardTypes.restored))
                }
                count = pasteboard.write(items, currentHostOnly: false)
            } else {
                count = pasteboard.clear()
            }
            outcome = .restored
        case .unsaved:
            count = pasteboard.clear()
            outcome = .cleared
        }
        onOwnWrite?(count)
        onRestore?(outcome)
    }
}
