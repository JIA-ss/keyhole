import Foundation
import CoreGraphics
import KeyholeCore

/// Gives the Accessibility verdict for a target window (design 9.3). The panel guard of the input
/// stage implements this; until it exists, or while Accessibility is not granted, `UnguardedClassifier`
/// stands in.
public protocol WindowClassifying: AnyObject {
    /// The class Accessibility found for the window, or `nil` when there is no verdict (yet). Called
    /// on the `capture` and `tracker` queues; must return at once.
    func verdict(windowId: UInt32, pid: pid_t, layer: Int) -> WindowClass?
}

/// The classifier of a server without a panel guard: every target window that the CoreGraphics
/// rules do not catch counts as `standard`, so it is shown unmasked. All input is off in that
/// situation (`state.input` is `no_panel_guard`, `no_permission` or `view_only`), which is why
/// showing the window is safe; see docs/deviations.md.
public final class UnguardedClassifier: WindowClassifying {
    public init() {}

    public func verdict(windowId: UInt32, pid: pid_t, layer: Int) -> WindowClass? {
        .standard
    }
}

/// One entry of the window list as CoreGraphics reports it. Titles are never read.
public struct RawWindow: Sendable, Equatable {
    public var id: UInt32
    public var pid: pid_t
    public var layer: Int
    public var rect: CGRect
    public var alpha: Double

    public init(id: UInt32, pid: pid_t, layer: Int, rect: CGRect, alpha: Double = 1) {
        self.id = id
        self.pid = pid
        self.layer = layer
        self.rect = rect
        self.alpha = alpha
    }
}

/// The on-screen windows at one moment (design section 8).
public struct WindowSnapshot: Sendable, Equatable {
    /// Monotonic seconds.
    public var takenAt: TimeInterval
    /// Every on-screen window, front to back; windows outside the target group are `foreign`.
    public var all: [WindowRect]
    /// The windows of the target group that take part in the stage and in hit-testing, front to back.
    public var target: [WindowRect]
    /// Bounds of the active displays, global points; the main display first.
    public var displays: [CGRect]

    public static let empty = WindowSnapshot(takenAt: 0, all: [], target: [], displays: [])

    /// The display that holds most of the target's window area, or the main display.
    public var targetDisplay: CGRect? {
        WindowTracker.display(holding: target.map(\.rect), displays: displays)
    }

    /// Owner pids of all on-screen windows, front to back, without repeats.
    public var ownerPids: [pid_t] {
        var seen = Set<pid_t>()
        return all.compactMap { seen.insert($0.pid).inserted ? $0.pid : nil }
    }
}

/// Callers may fetch and classify concurrently. Publish by the order in which the reads began.
struct WindowSnapshotPublication: Sendable {
    private(set) var latest = WindowSnapshot.empty
    private var group = Set<pid_t>()
    private var sequence: UInt64 = 0
    private var publishedThrough: UInt64 = 0
    private var groupChangedAt: UInt64 = 0

    mutating func setGroup(_ next: Set<pid_t>) {
        guard next != group else { return }
        group = next
        sequence += 1
        groupChangedAt = sequence
        publishedThrough = sequence
        latest = .empty
    }

    mutating func begin() -> (id: UInt64, group: Set<pid_t>) {
        sequence += 1
        return (sequence, group)
    }

    mutating func finish(_ id: UInt64, _ sample: WindowSnapshot, requiringOwnSample: Bool) -> WindowSnapshot {
        guard id > groupChangedAt else { return .empty }
        guard id > publishedThrough else { return requiringOwnSample ? sample : latest }
        publishedThrough = id
        latest = sample
        return sample
    }
}

/// `snapshotNow()` reads the window list synchronously (design section 8): per forwarded frame, per
/// button down and from a tracker timer. No permission is needed for pid, layer, bounds and alpha.
public final class WindowTracker {
    /// `kCGStatusWindowLevel`: menu-bar status items. A target's status item is not part of what is
    /// streamed; it would stretch the stage from the menu bar to the window. Overlays on this layer
    /// are kept (see `build`).
    static let statusItemLayer = 25

    private let clock: any KeyholeClock
    private let classifier: WindowClassifying
    private let publication = Locked(WindowSnapshotPublication())
    private var timer: DispatchSourceTimer?

    public init(clock: any KeyholeClock, classifier: WindowClassifying) {
        self.clock = clock
        self.classifier = classifier
    }

    /// The pids whose windows are target windows.
    public func setGroup(_ pids: [pid_t]) {
        publication.withLock { $0.setGroup(Set(pids)) }
    }

    /// The newest snapshot taken by anyone.
    public var latest: WindowSnapshot { publication.withLock { $0.latest } }

    /// A fresh window list, classified and published.
    @discardableResult
    public func snapshotNow(requiringOwnSample: Bool = false) -> WindowSnapshot {
        let (request, takenAt) = publication.withLock { ($0.begin(), clock.monotonic()) }
        let snapshot = WindowTracker.build(raw: WindowTracker.readWindowList(), group: request.group,
                                           displays: WindowTracker.activeDisplays(), classifier: classifier,
                                           now: takenAt)
        return publication.withLock { $0.finish(request.id, snapshot, requiringOwnSample: requiringOwnSample) }
    }

    /// Calls `handler` with a fresh snapshot at the specified interval on `queue`.
    public func startTimer(queue: DispatchQueue, interval: TimeInterval = 0.2, handler: @escaping (WindowSnapshot) -> Void) {
        stopTimer()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        self.timer = timer
        setTimerInterval(interval)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            handler(self.snapshotNow())
        }
        timer.resume()
    }

    /// Change the existing timer on its owning queue when viewer demand changes.
    func setTimerInterval(_ interval: TimeInterval) {
        timer?.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(20))
    }

    public func stopTimer() {
        timer?.cancel()
        timer = nil
    }

    // MARK: Pure parts

    /// The on-screen windows, front to back.
    public static func readWindowList() -> [RawWindow] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return [] }
        var out: [RawWindow] = []
        out.reserveCapacity(list.count)
        for entry in list {
            guard let id = entry[kCGWindowNumber as String] as? UInt32,
                  let pid = entry[kCGWindowOwnerPID as String] as? Int32,
                  let boundsValue = entry[kCGWindowBounds as String],
                  let rect = CGRect(dictionaryRepresentation: boundsValue as! CFDictionary) else { continue }
            let layer = entry[kCGWindowLayer as String] as? Int ?? 0
            let alpha = entry[kCGWindowAlpha as String] as? Double ?? 1
            out.append(RawWindow(id: id, pid: pid, layer: layer, rect: rect, alpha: alpha))
        }
        return out
    }

    /// Bounds of the active displays in global points, the main display first.
    public static func activeDisplays() -> [CGRect] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        let main = CGMainDisplayID()
        let ordered = ids.prefix(Int(count)).sorted { a, b in (a == main ? 0 : 1) < (b == main ? 0 : 1) }
        return ordered.map { CGDisplayBounds($0) }
    }

    /// The display holding most of the area of `rects`, or the first display.
    public static func display(holding rects: [CGRect], displays: [CGRect]) -> CGRect? {
        guard var best = displays.first else { return nil }
        var bestArea = -1.0
        for display in displays {
            let area = rects.reduce(0.0) { $0 + WindowRules.area($1.intersection(display)) }
            if area > bestArea {
                bestArea = area
                best = display
            }
        }
        return best
    }

    /// Classifies a raw window list.
    public static func build(raw: [RawWindow], group: Set<pid_t>, displays: [CGRect], classifier: WindowClassifying,
                             now: TimeInterval) -> WindowSnapshot {
        var all: [WindowRect] = []
        var target: [WindowRect] = []
        all.reserveCapacity(raw.count)
        for window in raw {
            guard group.contains(window.pid) else {
                all.append(WindowRect(id: window.id, pid: window.pid, layer: window.layer, rect: window.rect,
                                      alpha: window.alpha, cls: .foreign))
                continue
            }
            let display = WindowTracker.display(holding: [window.rect], displays: displays) ?? window.rect
            let cls = WindowRules.combinedClass(layer: window.layer, rect: window.rect, display: display,
                                                ax: classifier.verdict(windowId: window.id, pid: window.pid, layer: window.layer))
            let entry = WindowRect(id: window.id, pid: window.pid, layer: window.layer, rect: window.rect,
                                   alpha: window.alpha, cls: cls)
            all.append(entry)
            // A window on the status-item layer is left out unless it is an overlay: the layer is
            // also `NSWindow.Level.statusBar`, a usual level for "always on top" overlays such as
            // an in-app screenshot tool showing a frozen picture of the desktop. The gate masks from
            // this list, so an overlay must be in it whatever its layer; the stage planner skips
            // overlays, so it still cannot stretch the stage.
            let statusItem = window.layer == statusItemLayer && cls != .overlay
            if window.layer >= 0, !statusItem, WindowRules.isEligible(rect: window.rect, alpha: window.alpha) {
                target.append(entry)
            }
        }
        return WindowSnapshot(takenAt: now, all: all, target: target, displays: displays)
    }
}
