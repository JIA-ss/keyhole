import Foundation
import AppKit
import CoreGraphics
import KeyholeCore

/// The synchronous check before every HID pointer post under takeover (design 9.4, step 4).
public enum TakeoverCheck {
    public enum Failure: Sendable, Equatable {
        /// Another application was activated since the burst began.
        case aborted
        /// The local keyboard or mouse was used.
        case localActivity
        /// The target is not the front process.
        case notFront
        /// The topmost window at the point does not belong to the target group.
        case covered
        /// The topmost window is a target window that must not receive pointer input.
        case blocked
        /// The real cursor is not where Keyhole put it.
        case cursorMoved

        public var note: NoteReason {
            switch self {
            case .aborted, .localActivity, .cursorMoved: return .localUserActive
            case .notFront: return .takeoverNotFront
            case .covered: return .outsideTarget
            case .blocked: return .blockedWindow
            }
        }
    }

    public static let cursorTolerance: CGFloat = 2

    /// The topmost window of **any** application that contains `point`. `all` is front to back.
    public static func topmost(at point: CGPoint, in all: [WindowRect]) -> WindowRect? {
        all.first { $0.contains(point) }
    }

    static func ownsCursorWindow(_ pointer: ResolvedPointer, at position: CGPoint, in windows: WindowSnapshot,
                                 hitTest: (WindowSnapshot, CGPoint) -> WindowRect? = NativeWindowHit.front(in:at:)) -> Bool {
        guard !cursorMoved(position, since: pointer.global), let top = hitTest(windows, position) else { return false }
        return top.id == pointer.windowId && top.pid == pointer.pid && top.cls.allowsPointer && windows.target.contains(top)
    }

    /// Whether the local user did something since Keyhole's own last HID post. Written so that it
    /// holds whether or not HID posts reset the idle counter (unverified): when they do, the idle
    /// time is about the time since that post and never clearly below it.
    public static func localActivity(hidIdleSeconds: TimeInterval, sinceOwnPost: TimeInterval) -> Bool {
        hidIdleSeconds + 0.05 < sinceOwnPost
    }

    static func cursorMoved(_ cursor: CGPoint?, since lastWarp: CGPoint?) -> Bool {
        guard let cursor, let lastWarp else { return false }
        return abs(cursor.x - lastWarp.x) > cursorTolerance || abs(cursor.y - lastWarp.y) > cursorTolerance
    }

    public static func evaluate(abort: Bool, localActivity: Bool, frontIsTarget: Bool, topmost: WindowRect?,
                                group: Set<pid_t>, cursor: CGPoint?, lastWarp: CGPoint?) -> Failure? {
        if abort { return .aborted }
        if localActivity { return .localActivity }
        if !frontIsTarget { return .notFront }
        guard let topmost, group.contains(topmost.pid) else { return .covered }
        guard topmost.cls.allowsPointer else { return .blocked }
        if cursorMoved(cursor, since: lastWarp) { return .cursorMoved }
        return nil
    }
}

/// Sets the abort flag when any application other than the target becomes active
/// (`NSWorkspace.didActivateApplicationNotification`). Started and stopped on the main thread.
public final class TakeoverAbortWatch {
    public let flag = Locked(false)
    private let group: () -> Set<pid_t>
    private var observer: NSObjectProtocol?

    public init(group: @escaping () -> Set<pid_t>) {
        self.group = group
    }

    public func start() {
        guard observer == nil else { return }
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil) { [weak self] notification in
            guard let self else { return }
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            if let pid = app?.processIdentifier, !self.group().contains(pid) { self.flag.set(true) }
        }
    }

    public func stop() {
        if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        observer = nil
    }
}

/// Layer 3 (design 9.4): the visible fallback. The target is activated, the real cursor is warped
/// and pointer events go through the HID tap, each after a synchronous check. Keys and text stay on
/// the pid-routed path, so a focus change cannot redirect typing into another application.
///
/// Only constructed with `--allow-takeover`, only used while the controller chose mode `takeover`.
/// Confinement here is best effort: between the check and the post a window can appear under the
/// point. Queue-confined (`input`).
public final class TakeoverBackend: InputBackend {
    public struct Options: Sendable, Equatable {
        /// Local idle time required before a burst may start.
        public var idleSeconds: TimeInterval
        /// `--unsafe-takeover-hid-keys`.
        public var hidKeys: Bool
        /// A burst ends after this long without remote input.
        public var burstIdle: TimeInterval = 2

        public init(idleSeconds: TimeInterval = 3, hidKeys: Bool = false) {
            self.idleSeconds = idleSeconds
            self.hidKeys = hidKeys
        }
    }

    private struct Held {
        var button: Button
        var point: CGPoint
        var flags: CGEventFlags
        var count: Int
    }

    private struct Burst {
        var savedCursor: CGPoint?
        var previousPid: pid_t?
        var lastWarp: CGPoint?
        var lastPointer: ResolvedPointer? = nil
        var lastRemote: TimeInterval
        var lastOwnPost: TimeInterval
        var held: Held?
    }

    private let background: InputBackend
    private let poster: EventPoster
    private let factory: EventFactory
    private let activation: Activation
    private let probe: SystemProbe
    private let abortFlag: Locked<Bool>
    /// A fresh snapshot of every on-screen window, front to back.
    private let snapshot: () -> WindowSnapshot
    private let hitTest: (WindowSnapshot, CGPoint, CGWindowID?) -> WindowRect?
    private let panelGuard: PanelGuarding?
    private let group: () -> Set<pid_t>
    private let options: Options
    private let clock: any KeyholeClock
    private let log: Log
    private var burst: Burst?
    /// Set when restoring the previous application failed: takeover stays off for this run.
    private let restoreFailed = Locked(false)
    public var disabled: Bool { restoreFailed.value }
    /// `true` while a burst is active (the status item would turn red).
    public var onActiveChange: ((Bool) -> Void)?
    var onRestoreFailure: (() -> Void)?

    public init(background: InputBackend, poster: EventPoster, factory: EventFactory, activation: Activation, probe: SystemProbe,
                abortFlag: Locked<Bool>, snapshot: @escaping () -> WindowSnapshot, group: @escaping () -> Set<pid_t>,
                options: Options, clock: any KeyholeClock, log: Log = .disabled, panelGuard: PanelGuarding? = nil,
                hitTest: ((WindowSnapshot, CGPoint, CGWindowID?) -> WindowRect?)? = nil) {
        self.background = background
        self.poster = poster
        self.factory = factory
        self.activation = activation
        self.probe = probe
        self.abortFlag = abortFlag
        self.snapshot = snapshot
        self.hitTest = hitTest ?? NativeWindowHit.front(in:at:provenPopupID:)
        self.panelGuard = panelGuard
        self.group = group
        self.options = options
        self.clock = clock
        self.log = log
    }

    public var id: BackendID { .takeover }
    public var supportsDrag: Bool { true }
    public var isActive: Bool { burst != nil }

    // MARK: Burst

    /// When Keyhole last posted at the HID tap, in any burst.
    private var lastOwnHIDPost: TimeInterval?
    /// The moment since which the local keyboard and mouse are known to be untouched.
    private var localIdleSince: TimeInterval?

    /// How long the local user has been idle, not counting Keyhole's own HID posts. Whether such a
    /// post resets the system's idle counter is unverified, so both readings are covered: when the
    /// counter shows no local activity since our last post (`TakeoverCheck.localActivity`), the idle
    /// period that was established before that post simply continues. Otherwise two takeover clicks
    /// two to three seconds apart would refuse each other as "local user active".
    private func localIdle(now: TimeInterval) -> TimeInterval {
        let hid = probe.hidIdleSeconds()
        if let own = lastOwnHIDPost, let since = localIdleSince,
           !TakeoverCheck.localActivity(hidIdleSeconds: hid, sinceOwnPost: now - own) {
            return max(hid, now - since)
        }
        localIdleSince = now - hid
        return hid
    }

    private func begin(_ p: ResolvedPointer) throws {
        guard burst == nil else { return }
        guard !disabled else { throw BackendRefusal(.takeoverRestoreFailed, "takeover is off after a failed restore") }
        // Step 1: never while someone is using the Mac.
        let now = clock.monotonic()
        guard localIdle(now: now) >= options.idleSeconds else { throw BackendRefusal(.localUserActive) }
        // Step 2: what to put back afterwards.
        guard let previousPid = probe.frontPid() else {
            throw BackendRefusal(.takeoverNotFront, "the current front application could not be verified")
        }
        let saved = Burst(savedCursor: probe.cursorPosition(), previousPid: previousPid, lastWarp: nil,
                          lastRemote: now, lastOwnPost: now, held: nil)
        abortFlag.set(false)
        // Step 3: the activation ladder.
        if activation.activate(pid: p.pid, windowId: p.windowId) == .failed {
            throw BackendRefusal(.takeoverNotFront, "the target could not be activated")
        }
        burst = saved
        burst?.lastOwnPost = clock.monotonic()
        onActiveChange?(true)
        log.info("takeover burst started")
    }

    /// Step 4: the check before every HID post.
    private func check(_ p: ResolvedPointer) -> TakeoverCheck.Failure? {
        guard let burst else { return .aborted }
        func evaluate(_ top: WindowRect?, onMissing: TakeoverCheck.Failure = .covered) -> TakeoverCheck.Failure? {
            let members = group()
            let verdict = TakeoverCheck.evaluate(
                abort: abortFlag.value,
                localActivity: TakeoverCheck.localActivity(hidIdleSeconds: probe.hidIdleSeconds(),
                                                          sinceOwnPost: clock.monotonic() - burst.lastOwnPost),
                frontIsTarget: probe.frontPid().map(members.contains) ?? false,
                topmost: top, group: members, cursor: probe.cursorPosition(), lastWarp: burst.lastWarp)
            return verdict == .covered ? onMissing : verdict
        }
        var live = snapshot()
        var provenPopupID: CGWindowID?
        if p.windowClass == .popup, let menu = live.target.first(where: {
            $0.pid == p.pid && $0.id == p.windowId && $0.cls == .unknown && $0.contains(p.global)
        }) {
            guard !WindowRules.needsMask(cls: .unknown, rect: menu.rect, maskFilePanels: true),
                  panelGuard?.classifyPointer(menu, at: p.global) == .popup else { return evaluate(nil, onMissing: .blocked) }
            live = snapshot()
            guard live.target.contains(menu) else { return evaluate(nil) }
            provenPopupID = menu.id
        }
        var top = hitTest(live, p.global, provenPopupID)
        if let hit = top {
            guard hit.pid == p.pid, hit.id == p.windowId, live.target.contains(hit) else { return evaluate(nil) }
            if TakeoverCheck.topmost(at: p.global, in: live.all) != hit {
                // Looking through a system surface can require a main-thread hit test. Re-read
                // the stack before the HID post, including any new covering or protected window.
                let fresh = snapshot()
                guard fresh.target.contains(hit), hitTest(fresh, p.global, provenPopupID) == hit else { return evaluate(nil) }
            }
            if hit.cls == .unknown, hit.id == provenPopupID { top?.cls = .popup }
        }
        return evaluate(top)
    }

    /// Step 5: warp, then post at the HID tap.
    private func post(_ built: BuiltEvent?, at pointer: ResolvedPointer) throws {
        let point = pointer.global
        guard let built else { throw BackendRefusal(.noPermission, "event could not be built") }
        poster.warpCursor(to: point)
        poster.postHID(built)
        let now = clock.monotonic()
        burst?.lastWarp = point
        burst?.lastPointer = pointer
        burst?.lastOwnPost = now
        lastOwnHIDPost = now
        burst?.lastRemote = now
    }

    /// Step 6: release what is held, put the cursor back, restore the previous application.
    private func end(localUserActive: Bool) {
        guard let ended = burst else { return }
        burst = nil
        if let held = ended.held, let up = factory.hidMouse(.mouseUp, at: held.point, button: held.button, clickState: held.count, flags: held.flags) {
            // At the last in-target position, without warping. Whether WindowServer routes this up
            // to the window that got the down is unverified.
            poster.postHID(up)
            lastOwnHIDPost = clock.monotonic()
        }
        // The cursor is not pulled away from a user who has just taken the mouse.
        if !localUserActive, let cursor = ended.savedCursor { poster.warpCursor(to: cursor) }
        if !localUserActive, let previous = ended.previousPid, !group().contains(previous) {
            if activation.activate(pid: previous, windowId: nil) == .failed {
                restoreFailed.set(true)
                onRestoreFailure?()
                log.warn("takeover: the previous application could not be restored; takeover is off for this run")
            }
        }
        onActiveChange?(false)
        log.info("takeover burst ended", ["local_user": localUserActive])
    }

    private func guarded(_ p: ResolvedPointer) throws {
        if let failure = check(p) {
            end(localUserActive: failure == .localActivity || failure == .cursorMoved || failure == .aborted || failure == .notFront ||
                burst.map { localUserTookOver($0, now: clock.monotonic()) } == true)
            throw BackendRefusal(failure.note, "takeover check failed")
        }
    }

    /// Capture only the cursor at this burst's last delivered, unobscured target window.
    /// AppKit returns a global cursor, so check current OS facts immediately before and after.
    func readCursor(replyOn input: DispatchQueue, _ completion: @escaping (TargetCursor?) -> Void) {
        let now = clock.monotonic()
        guard let burst, let pointer = burst.lastPointer, now - burst.lastRemote < options.burstIdle,
              localIdle(now: now) >= options.idleSeconds, !localUserTookOver(burst, now: now) else {
            completion(nil)
            return
        }
        let lastPost = burst.lastOwnPost
        DispatchQueue.main.async { [group, snapshot, hitTest, probe, clock, abortFlag] in
            func ownsPointer() -> Bool {
                let members = group()
                guard !abortFlag.value, !probe.secureInputEnabled(),
                      let front = NSWorkspace.shared.frontmostApplication?.processIdentifier, members.contains(front),
                      members.contains(pointer.pid), let position = probe.cursorPosition(),
                      !TakeoverCheck.localActivity(hidIdleSeconds: probe.hidIdleSeconds(), sinceOwnPost: clock.monotonic() - lastPost)
                else { return false }
                return TakeoverCheck.ownsCursorWindow(pointer, at: position, in: snapshot()) { hitTest($0, $1, nil) }
            }
            var shape: TargetCursor?
            if ownsPointer(), let recognized = SystemCursorShape.recognized(), ownsPointer() {
                shape = recognized
            }
            let result = shape
            input.async {
                completion(self.burst?.lastPointer == pointer && self.burst?.lastOwnPost == lastPost ? result : nil)
            }
        }
    }

    // MARK: InputBackend

    public func press(_ p: ResolvedPointer, button: Button, down: Bool, count: Int, flags: CGEventFlags) throws {
        if down {
            try begin(p)
            try guarded(p)
            try post(factory.hidMouse(.mouseDown, at: p.global, button: button, clickState: count, flags: flags), at: p)
            burst?.held = Held(button: button, point: p.global, flags: flags, count: count)
        } else {
            // An up without a burst has nothing to release.
            guard burst != nil else { return }
            try guarded(p)
            try post(factory.hidMouse(.mouseUp, at: p.global, button: button, clickState: count, flags: flags), at: p)
            burst?.held = nil
        }
    }

    public func drag(_ p: ResolvedPointer, button: Button, flags: CGEventFlags) throws {
        guard burst != nil else { return }
        try guarded(p)
        try post(factory.hidMouse(.mouseDragged, at: p.global, button: button, clickState: 1, flags: flags), at: p)
        burst?.held?.point = p.global
    }

    /// A real tracking-area move while the controller has explicitly chosen takeover.
    public func hover(_ p: ResolvedPointer, flags: CGEventFlags) throws {
        try begin(p)
        try guarded(p)
        try post(factory.hidMouse(.mouseMoved, at: p.global, button: .left, clickState: 0, flags: flags), at: p)
    }

    public func scroll(_ p: ResolvedPointer, dx: Int32, dy: Int32, flags: CGEventFlags) throws {
        try begin(p)
        try guarded(p)
        try post(factory.hidScroll(at: p.global, dx: dx, dy: dy, flags: flags), at: p)
    }

    public func key(vk: UInt16, down: Bool, flags: CGEventFlags, route: KeyRoute, repeat isRepeat: Bool) throws {
        burst?.lastRemote = clock.monotonic()
        guard options.hidKeys, burst != nil else {
            // The default: keys stay pid-routed, also under takeover.
            try background.key(vk: vk, down: down, flags: flags, route: route, repeat: isRepeat)
            return
        }
        // --unsafe-takeover-hid-keys: checks (a) and (b) and Secure Input before each key. A focus
        // change between this check and the post types into another application.
        if probe.secureInputEnabled() { throw BackendRefusal(.secureInput) }
        if abortFlag.value {
            end(localUserActive: true)
            throw BackendRefusal(.localUserActive)
        }
        guard probe.frontPid().map(group().contains) ?? false else {
            end(localUserActive: true)
            throw BackendRefusal(.takeoverNotFront, "the target is not frontmost")
        }
        guard let built = factory.key(vk: vk, down: down, flags: flags, isRepeat: isRepeat, pid: route.pid) else {
            throw BackendRefusal(.noPermission, "event could not be built")
        }
        poster.postHID(built)
        lastOwnHIDPost = clock.monotonic()
        burst?.lastOwnPost = clock.monotonic()
    }

    public func text(chunk: [UInt16], route: KeyRoute) throws {
        burst?.lastRemote = clock.monotonic()
        try background.text(chunk: chunk, route: route)
    }

    public func idle() {
        background.idle()
        guard let burst else { return }
        let now = clock.monotonic()
        if localUserTookOver(burst, now: now) {
            end(localUserActive: true)
        } else if now - burst.lastRemote >= options.burstIdle {
            end(localUserActive: false)
        }
    }

    /// Ends a burst at once (mode change, flush, shutdown).
    public func finish() {
        guard let burst else { return }
        end(localUserActive: localUserTookOver(burst, now: clock.monotonic()))
    }

    private func localUserTookOver(_ burst: Burst, now: TimeInterval) -> Bool {
        abortFlag.value || TakeoverCheck.localActivity(hidIdleSeconds: probe.hidIdleSeconds(), sinceOwnPost: now - burst.lastOwnPost)
            || TakeoverCheck.cursorMoved(probe.cursorPosition(), since: burst.lastWarp)
    }
}
