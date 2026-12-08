import Foundation
import AppKit
import CoreGraphics
import KeyholeCore

/// What the input stage reads from the capture side: the geometry a client refers to, window lists,
/// the target group and the target/session state.
public protocol InputEnvironment: AnyObject {
    /// The geometry behind a client's `g` (design 6.5); `nil` when unknown or too old.
    func geometry(for id: UInt32) -> StageGeometry?
    /// A fresh window list, classified.
    func snapshotNow() -> WindowSnapshot
    /// The newest window list anyone took.
    var latestSnapshot: WindowSnapshot { get }
    var targetGroup: TargetGroup? { get }
    var sourceStatus: SourceStatus { get }
    /// Sends the current picture again (after a `stale_geom` drop).
    func forceRefresh()
}

extension CaptureSource: InputEnvironment {
    public func snapshotNow() -> WindowSnapshot { windowTracker.snapshotNow() }
    public var latestSnapshot: WindowSnapshot { windowTracker.latest }
    public var sourceStatus: SourceStatus { status }
}

/// The facts gate A looks at (design 9.1). Role, controller and session validity are the Hub's part
/// and reach the router as the input epoch.
public struct InputGateState: Sendable, Equatable {
    public var session: HostSessionState
    public var target: TargetState
    /// `perm.input`.
    public var permitted: Bool
    /// The panel guard can give verdicts, or the owner switched it off.
    public var guardAvailable: Bool
    public var paused: Bool

    public init(session: HostSessionState, target: TargetState, permitted: Bool, guardAvailable: Bool, paused: Bool) {
        self.session = session
        self.target = target
        self.permitted = permitted
        self.guardAvailable = guardAvailable
        self.paused = paused
    }
}

public enum InputGate {
    /// Why input is refused in this state, or `nil` when it may proceed.
    public static func refusal(_ s: InputGateState) -> NoteReason? {
        if s.paused { return .viewOnly }
        if !s.permitted { return .noPermission }
        if !s.guardAvailable { return .blockedWindow }
        if s.session != .ok { return .locked }
        if s.target != .visible { return .outsideTarget }
        return nil
    }

    public static func inputState(_ s: InputGateState) -> InputState {
        if s.paused { return .paused }
        if !s.permitted { return .noPermission }
        if !s.guardAvailable { return .noPanelGuard }
        return .on
    }
}

/// A `k` message resolved under the Mac's layout (design 9.2).
public struct ResolvedKey: Sendable, Equatable {
    /// What policy is evaluated on: the character or the named key, with the wire modifiers.
    public var intent: KeyIntent
    /// The key code that is posted.
    public var vk: UInt16
    /// The event flags: wire modifiers, Shift when the Mac layout needs it for the character, and
    /// SecondaryFn/NumericPad from the key code.
    public var flags: EventFlags
}

/// The only input entry point (design 3.2): gates A-D.
///
/// `submit` runs on the `net` queue and does gate A and gate B (policy) at arrival, then queues the
/// job. The `input` queue takes jobs in order and, before every post, checks gate A again and does
/// gate C (confinement: mapping, hit-test against a live window list, window class, focus verdict)
/// and gate D (the backend, watched by the side-effect monitor).
///
/// With `--view-only` no router is constructed at all.
public final class InputRouter: InputSink, WindowGestureSink, ScopedInputNotes, @unchecked Sendable {
    public struct Options: Sendable {
        public var keyPolicy: KeyPolicyOptions
        public var pointer: PointerOptions
        /// `--unsafe-no-panel-guard`: classification is CG-only and file panels become operable.
        public var unsafeNoPanelGuard: Bool
        public var allowWindowResize = false

        public init(keyPolicy: KeyPolicyOptions = KeyPolicyOptions(), pointer: PointerOptions = PointerOptions(),
                    unsafeNoPanelGuard: Bool = false) {
            self.keyPolicy = keyPolicy
            self.pointer = pointer
            self.unsafeNoPanelGuard = unsafeNoPanelGuard
        }

        public init(config: Config) {
            self.init(keyPolicy: config.keyPolicyOptions, pointer: config.pointerOptions,
                      unsafeNoPanelGuard: config.unsafeNoPanelGuard)
            allowWindowResize = config.allowWindowResize && !config.unsafeNoPanelGuard && !config.testDryInput
        }
    }

    /// What the router does about a detected side effect.
    public struct Reactions {
        /// Puts the real cursor back.
        public var warpCursor: (CGPoint) -> Void = { _ in }
        /// Brings the previous front process back. A custom callback cannot confirm the outcome.
        public var revertFront: (pid_t) -> Void = { _ in } {
            didSet { restoreObservedFront = nil }
        }
        /// The live backend verifies the observed front PID and the result of its activation step.
        var restoreObservedFront: ((_ previous: pid_t, _ observed: pid_t) -> Activation.Outcome)?
        /// The primer moved the cursor: remember it for this host.
        public var primerLeaked: () -> Void = {}

        public init() {}
    }

    public struct Stats: Sendable, Equatable {
        public var accepted = 0
        public var delivered = 0
        public var dropped = 0
        public var flushed = 0
        public var sideEffects = 0
    }

    enum ActionKind: String, Hashable, Sendable {
        case pointer, wheel, key, text

        var noteKind: NoteKind {
            switch self {
            case .pointer: return .pointer
            case .wheel: return .wheel
            case .key: return .key
            case .text: return .text
            }
        }
    }

    private struct Shared: Sendable {
        var paused = false
        var mode = InputMode.background
        var grabActive = false
        /// The newest button message accepted at arrival was a down.
        var buttonWanted = false
        /// Key codes whose down was accepted at arrival and whose up has not arrived yet. An up for
        /// one of them is a release (`submitRelease`); an up for any other key has nothing to release.
        var keysWanted: Set<UInt16> = []
        var lastStatus: InputSinkStatus?
        var windowMatched = false
        var windowFollowing = false
        var stats = Stats()
        /// Paste jobs that are queued and not yet taken by the `input` queue.
        var pasteTickets: [UInt64: PasteWaiter] = [:]
        var nextPasteTicket: UInt64 = 0
    }

    private struct PasteWaiter: @unchecked Sendable {
        var request: PasteRequest
        var completion: (NoteReason?) -> Void
    }

    private let options: Options
    /// Owned by the input queue. The shared boolean is the net queue's read-only status.
    private var matchedWindow: MatchedWindow? {
        didSet {
            shared.withLock {
                $0.windowMatched = matchedWindow != nil
                $0.windowFollowing = matchedWindow?.following == true
            }
            if (oldValue == nil) != (matchedWindow == nil) { onStatusChange?() }
        }
    }
    private weak var environment: InputEnvironment?
    private let panelGuard: PanelGuarding?
    private let background: InputBackend
    private let takeover: TakeoverBackend?
    private let layout: LayoutMap
    private let monitor: SideEffectMonitor?
    private let permissions: () -> Bool
    private let clock: any KeyholeClock
    private let queue: DispatchQueue
    private let log: Log
    private let policy: KeyPolicy
    private let jobs = InputQueue()
    private let shared = Locked(Shared())
    private let backgroundOff = Locked<[ActionKind: NoteReason]>([:])
    private var timer: DispatchSourceTimer?

    // `input` queue only.
    private var grab = PointerGrab()
    private var grabPointer: ResolvedPointer?
    private var grabFlags: EventFlags = []
    private var grabCount = 1
    private var keys = KeyState()
    private var keyRoutes: [UInt16: KeyRoute] = [:]
    private var draining = false
    private var tickCount = 0

    // At most one confirmed restore per action kind. Each pending observation captures its
    // starting index, so only restores during that observation can affect its comparison.
    private struct ConfirmedFrontRestore {
        let before: SideEffectSample
        let hidIdle: TimeInterval
        let restoredPid: pid_t
    }
    private var frontRestores: [ConfirmedFrontRestore] = []

    public var text = TextInjector()
    /// The transfer feature (docs/transfer.md): told before input is posted, and asked to put
    /// uploads on the pasteboard. Set before the first event; `nil` when the feature is off.
    public weak var transfer: PasteEngine?
    public var reactions = Reactions()
    public var onStatusChange: (() -> Void)?
    /// A refusal that was decided after `submit` returned, for the controller.
    public var onNote: ((NoteKind, NoteReason) -> Void)?
    public var onScopedNote: ((UInt64, NoteKind, NoteReason) -> Void)?
    public var inputEpoch: UInt64 { jobs.epoch }

    public init(options: Options, environment: InputEnvironment, panelGuard: PanelGuarding?, background: InputBackend,
                takeover: TakeoverBackend? = nil, layout: LayoutMap, monitor: SideEffectMonitor? = nil,
                permissions: @escaping () -> Bool, clock: any KeyholeClock,
                queue: DispatchQueue = DispatchQueue(label: "dev.keyhole.input"), log: Log = .disabled) {
        self.options = options
        self.environment = environment
        self.panelGuard = panelGuard
        self.background = background
        self.takeover = takeover
        self.layout = layout
        self.monitor = monitor
        self.permissions = permissions
        self.clock = clock
        self.queue = queue
        self.log = log
        self.policy = KeyPolicy(options: options.keyPolicy)
        takeover?.onRestoreFailure = { [weak self] in self?.onStatusChange?() }
    }

    deinit {
        timer?.cancel()
    }

    /// Starts the housekeeping timer: backend idle work and permission changes.
    public func start() {
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25, leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
    }

    public func stop() {
        timer?.cancel()
        timer = nil
    }

    // MARK: State

    private var guardAvailable: Bool {
        options.unsafeNoPanelGuard || (panelGuard?.isAvailable ?? false)
    }

    public var gateState: InputGateState {
        let source = environment?.sourceStatus
        return InputGateState(session: source?.session ?? .unavailable, target: source?.target ?? .notRunning,
                              permitted: permissions(), guardAvailable: guardAvailable, paused: shared.value.paused)
    }

    private var activePointerBackend: InputBackend {
        if shared.value.mode == .takeover, let takeover { return takeover }
        return background
    }

    public var status: InputSinkStatus {
        let gate = gateState
        let mode = shared.value.mode
        let pointerEnabled = deliveryRefusal(.pointer, using: backendForRelease(mode: mode)) == nil
        let usingTakeover = mode == .takeover && takeover?.disabled == false
        var result = InputSinkStatus(permitted: gate.permitted, state: InputGate.inputState(gate), mode: mode,
                               hover: pointerEnabled && usingTakeover,
                               drag: pointerEnabled && (mode == .takeover ? usingTakeover : background.supportsDrag),
                               windowMatched: options.allowWindowResize && guardAvailable ? shared.value.windowMatched : nil,
                               windowFollowing: shared.value.windowFollowing)
        result.backgroundInputOff = Dictionary(uniqueKeysWithValues: backgroundOff.value.map { ($0.key.rawValue, $0.value) })
        if takeover?.disabled == true { result.takeoverOff = .takeoverRestoreFailed }
        return result
    }

    public func readTargetCursor(_ completion: @escaping (TargetCursor?) -> Void) {
        queue.async {
            let current = self.status
            guard current.state == .on, current.hover, current.mode == .takeover, let takeover = self.takeover else {
                completion(nil)
                return
            }
            let epoch = self.jobs.epoch
            takeover.readCursor(replyOn: self.queue) { shape in
                let current = self.status
                completion(self.jobs.epoch == epoch && current.state == .on && current.mode == .takeover && current.hover ? shape : nil)
            }
        }
    }

    public var stats: Stats { shared.value.stats }

    public var debugStats: JSONValue {
        let s = shared.value.stats
        return .obj(("accepted", .int(s.accepted)), ("delivered", .int(s.delivered)), ("dropped", .int(s.dropped)),
                    ("flushed", .int(s.flushed)), ("side_effects", .int(s.sideEffects)), ("pending", .int(jobs.count)),
                    ("epoch", .int(Int(jobs.epoch))), ("backend", .string(background.id.rawValue)))
    }

    /// Switches off the kinds of action the target's profile does not deliver on the background
    /// path (layer `off`, or layer 2, which this build does not have).
    public func apply(profile: TargetProfile) {
        queue.async { [weak self] in
            guard let self else { return }
            if profile.click != .l1 { self.disable(.pointer, reason: .backgroundProfileOff) }
            if profile.scroll != .l1 { self.disable(.wheel, reason: .backgroundProfileOff) }
            if profile.key != .l1 { self.disable(.key, reason: .backgroundProfileOff) }
            if profile.text != .l1 { self.disable(.text, reason: .backgroundProfileOff) }
        }
    }

    /// Switches one kind of action off for the rest of the run. What that kind still holds in the
    /// target is released first: a button or key that went down before the switch must not stay down
    /// (design 9.1), and the release path can still deliver the matching up.
    private func disable(_ kind: ActionKind, reason: NoteReason) {
        guard backgroundOff.value[kind] == nil else { return }
        switch kind {
        case .pointer: releaseButton(backend: backendForRelease())
        case .key: releaseKeys(backend: backendForRelease())
        case .wheel, .text: break
        }
        backgroundOff.withLock { $0[kind] = reason }
        onStatusChange?()
    }

    private func deliveryRefusal(_ kind: ActionKind, using backend: InputBackend) -> NoteReason? {
        if let takeover, backend === takeover {
            if takeover.disabled { return .takeoverRestoreFailed }
            // Only the pointer and scroll have a separate guarded backend. Key/text/paste
            // retain the background restrictions even when the optional HID key path is enabled.
            if kind == .pointer || kind == .wheel { return nil }
        }
        return backgroundOff.value[kind]
    }

    private func report(_ kind: NoteKind, _ why: NoteReason, epoch: UInt64) {
        if let onScopedNote { onScopedNote(epoch, kind, why) }
        else { onNote?(kind, why) }
    }

    /// "Pause input" on the Mac: nothing more is delivered, held keys and buttons are released.
    public func setPaused(_ paused: Bool) {
        let changed = shared.withLock { s -> Bool in
            guard s.paused != paused else { return false }
            s.paused = paused
            return true
        }
        guard changed else { return }
        if paused { flush(.released) }
        onStatusChange?()
    }

    private func tick() {
        tickCount += 1
        activePointerBackend.idle()
        if activePointerBackend !== background { background.idle() }
        // Permissions and the guard can change while the server runs.
        if tickCount % 8 == 0 {
            if let receipt = matchedWindow, !stillMatches(receipt) { matchedWindow = nil }
            let now = status
            let changed = shared.withLock { s -> Bool in
                defer { s.lastStatus = now }
                return s.lastStatus != nil && s.lastStatus != now
            }
            if changed { onStatusChange?() }
        }
    }

    // MARK: Gate B helpers

    /// Builds the key identity of a `k` message (design 9.2): with `ch`, the character and the key
    /// that types it on the Mac's layout (Shift added when that layout needs it); without, the
    /// character the key types here, or the named key.
    public static func resolveKey(vk: UInt16, ch: Character?, mods: Mods, layout: LayoutMap) -> ResolvedKey {
        var code = vk
        var eventMods = mods
        let key: KeyIntent.Key
        if let ch {
            key = .char(ch)
            if let entry = layout.keyCode(for: ch) {
                code = entry.vk
                if entry.shift { eventMods.insert(.shift) }
            }
        } else if let character = layout.character(for: vk) {
            key = .char(character)
        } else {
            key = .named(vk)
        }
        return ResolvedKey(intent: KeyIntent(key: key, mods: mods), vk: code, flags: cgFlags(mods: eventMods, vk: code))
    }

    /// Browser wheel deltas (positive `dy` scrolls the content down) to CoreGraphics deltas.
    static func cgWheel(_ value: Int) -> Int32 {
        Int32(clamping: 0 &- Int64(clamping: value) == Int64.min ? Int64.max : 0 &- Int64(clamping: value))
    }

    // MARK: InputSink (net queue)

    public func submit(_ event: InputEvent, from logId: String) -> NoteReason? {
        // A button up or key up is not new input: it ends something an accepted down started.
        if event.isRelease { return submitRelease(event) }
        // Gate A at arrival.
        if let why = InputGate.refusal(gateState) { return why }
        let job: InputJob
        var note: NoteReason?
        // Gate B.
        switch event {
        case .button(let g, let x, let y, let wireButton, let down, let count, let mods):
            let button: Button
            switch PointerPolicy.button(wireButton, options: options.pointer) {
            case .failure(let refusal): return refusal.note
            case .success(let b): button = b
            }
            let flags = EventFlags(mods: PointerPolicy.pointerFlags(wire: mods, options: options.pointer))
            job = .button(g: g, x: x, y: y, button: button, down: down, count: count, flags: flags)
            // A down that is still queued counts: the moves right behind it belong to its drag.
            shared.withLock { $0.buttonWanted = down }
        case .move(let g, let x, let y, let buttons, let mods):
            let state = shared.value
            let mayHover = buttons == 0 && state.mode == .takeover && takeover?.disabled == false && deliveryRefusal(.pointer, using: backendForRelease(mode: state.mode)) == nil
            guard state.grabActive || state.buttonWanted || mayHover else { return nil }
            let flags = EventFlags(mods: PointerPolicy.pointerFlags(wire: mods, options: options.pointer))
            job = .move(g: g, x: x, y: y, flags: flags, mayHover: mayHover)
        case .wheel(let g, let x, let y, let dx, let dy, let mods):
            let flags = EventFlags(mods: PointerPolicy.wheelFlags(wire: mods, options: options.pointer))
            job = .wheel(g: g, x: x, y: y, dx: InputRouter.cgWheel(dx), dy: InputRouter.cgWheel(dy), flags: flags)
        case .key(let vk, let down, let mods, let isRepeat, let ch):
            let resolved = InputRouter.resolveKey(vk: vk, ch: ch, mods: mods, layout: layout)
            // The focus is judged again, live, immediately before the post.
            if case .deny(let why) = policy.decide(intent: resolved.intent, vk: resolved.vk, focus: .standard,
                                                   eventMods: resolved.flags.mods) { return why }
            job = .key(vk: resolved.vk, down: down, intent: resolved.intent, flags: resolved.flags, isRepeat: isRepeat)
        case .text(let string):
            switch TextPlan.sanitize(string) {
            case .failure(let rejection): return rejection.note
            case .success(let plan):
                if plan.removedNewlines { note = .newlineRemoved }
                job = .text(plan)
            }
        }
        switch jobs.enqueue(job, now: clock.monotonic()) {
        case .overflow:
            if case .button(_, _, _, _, true, _, _) = job { shared.withLock { $0.buttonWanted = false } }
            return .inputOverflow
        case .accepted:
            shared.withLock {
                $0.stats.accepted += 1
                if case .key(let vk, true, _, _, _) = job { $0.keysWanted.insert(vk) }
            }
            queue.async { [weak self] in self?.drain() }
            return note
        }
    }

    /// A button up or a key up (design 9.1: an accepted down always gets its up).
    ///
    /// When the matching down was accepted at arrival, the up is queued whatever the state is now:
    /// not gate A (the target may have become invisible because of that very key), not the chord
    /// policy (it judges what a down may trigger; the modifiers held at the up say nothing), not the
    /// queue capacity and not the job lifetime. The `input` queue posts it when the down was
    /// delivered and drops it otherwise. An up without such a down has nothing to release and is
    /// dropped here, silently, as the `input` queue would.
    private func submitRelease(_ event: InputEvent) -> NoteReason? {
        let job: InputJob
        let wanted: Bool
        switch event {
        case .button(let g, let x, let y, let wireButton, _, let count, let mods):
            // The policy still names the button; a button that is not allowed never went down.
            guard case .success(let button) = PointerPolicy.button(wireButton, options: options.pointer) else {
                shared.withLock { $0.stats.dropped += 1 }
                return nil
            }
            let flags = EventFlags(mods: PointerPolicy.pointerFlags(wire: mods, options: options.pointer))
            job = .button(g: g, x: x, y: y, button: button, down: false, count: count, flags: flags)
            wanted = shared.withLock { s -> Bool in
                let wanted = s.buttonWanted || s.grabActive
                s.buttonWanted = false
                return wanted
            }
        case .key(let vk, _, let mods, _, let ch):
            let resolved = InputRouter.resolveKey(vk: vk, ch: ch, mods: mods, layout: layout)
            job = .key(vk: resolved.vk, down: false, intent: resolved.intent, flags: resolved.flags, isRepeat: false)
            wanted = shared.withLock { $0.keysWanted.remove(resolved.vk) != nil }
        case .move, .wheel, .text:
            return nil
        }
        guard wanted else {
            shared.withLock { $0.stats.dropped += 1 }
            return nil
        }
        jobs.enqueueRelease(job, now: clock.monotonic())
        shared.withLock { $0.stats.accepted += 1 }
        queue.async { [weak self] in self?.drain() }
        return nil
    }

    /// What a paste that was still queued at a flush is answered with.
    static func pasteAnswer(for reason: InputFlushReason) -> NoteReason {
        switch reason {
        case .hostLocked: return .locked
        case .controllerChanged, .controllerDisconnected, .sessionEnded: return .notController
        case .controllerSilent, .released, .shutdown: return .viewOnly
        }
    }

    private func takePasteTicket(_ id: UInt64) -> PasteWaiter? {
        shared.withLock { $0.pasteTickets.removeValue(forKey: id) }
    }

    /// Answers every paste that is still queued: the flush that follows drops their jobs.
    private func failQueuedPastes(_ why: NoteReason) {
        let waiting = shared.withLock { s -> [PasteWaiter] in
            let all = Array(s.pasteTickets.values)
            s.pasteTickets.removeAll()
            return all
        }
        for waiter in waiting { waiter.completion(why) }
    }

    public func submitPaste(_ request: PasteRequest, completion: @escaping (NoteReason?) -> Void) {
        // Gate A at arrival.
        if let why = InputGate.refusal(gateState) {
            completion(why)
            return
        }
        guard transfer != nil else {
            completion(.viewOnly)
            return
        }
        let ticket = shared.withLock { s -> UInt64 in
            s.nextPasteTicket &+= 1
            s.pasteTickets[s.nextPasteTicket] = PasteWaiter(request: request, completion: completion)
            return s.nextPasteTicket
        }
        switch jobs.enqueue(.paste(ticket: ticket), now: clock.monotonic()) {
        case .overflow:
            takePasteTicket(ticket)?.completion(.inputOverflow)
        case .accepted:
            shared.withLock { $0.stats.accepted += 1 }
            queue.async { [weak self] in self?.drain() }
        }
    }

    public func flush(_ reason: InputFlushReason) {
        let dropped = jobs.flush()
        failQueuedPastes(InputRouter.pasteAnswer(for: reason))
        shared.withLock {
            $0.stats.flushed += dropped
            $0.buttonWanted = false
            $0.keysWanted.removeAll()
        }
        queue.async { [weak self] in
            guard let self else { return }
            self.releaseAll()
            switch reason {
            case .hostLocked:
                self.matchedWindow = nil
            case .controllerChanged, .controllerDisconnected, .sessionEnded, .shutdown:
                _ = self.restoreWindow()
            case .released, .controllerSilent:
                break
            }
            if reason == .released || reason == .shutdown || reason == .controllerChanged || reason == .controllerDisconnected || reason == .sessionEnded {
                self.takeover?.finish()
            }
        }
    }

    public func restore() -> NoteReason? {
        let gate = gateState
        if gate.paused { return .viewOnly }
        if !gate.permitted { return .noPermission }
        guard let pid = environment?.targetGroup?.mainPid else { return .outsideTarget }
        // Unhide, then un-minimise the first minimised window. The app is not activated.
        let app = NSRunningApplication(processIdentifier: pid)
        app?.unhide()
        panelGuard?.unminimize(pid: pid)
        // An application whose last window was closed (it keeps running, as chat clients do) has
        // nothing to un-minimise. A background "reopen" through LaunchServices is what a click on
        // its Dock icon sends, without the activation (measured with WeChat 4.x: the main window
        // comes back and the system front application stays the same).
        if let url = app?.bundleURL {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            configuration.addsToRecentItems = false
            NSWorkspace.shared.openApplication(at: url, configuration: configuration, completionHandler: nil)
        }
        return nil
    }

    public func resizeWindow(_ request: WindowResizeRequest, completion: @escaping (NoteReason?) -> Void) {
        guard options.allowWindowResize, panelGuard?.isAvailable == true else { completion(.windowSizeUnavailable); return }
        let epoch = jobs.epoch
        queue.async { [weak self] in
            guard let self, self.jobs.epoch == epoch else { completion(.notController); return }
            if let why = InputGate.refusal(self.gateState) { completion(why); return }
            switch request {
            case .restore:
                completion(self.restoreWindow())
            case .match(let g, let width, let height):
                completion(self.matchWindow(g: g, width: width, height: height, epoch: epoch, following: false, start: true))
            case .follow(let g, let width, let height, let start):
                let why = self.matchWindow(g: g, width: width, height: height, epoch: epoch, following: true, start: start)
                if !start, let why, why != .staleGeom, self.matchedWindow?.following == true { _ = self.restoreWindow() }
                completion(why)
            }
        }
    }

    private func matchWindow(g: UInt32, width: Int, height: Int, epoch: UInt64, following: Bool, start: Bool) -> NoteReason? {
        let receipt = matchedWindow
        guard start ? receipt == nil : receipt?.following == true, let environment, let panelGuard,
              let pid = environment.targetGroup?.mainPid,
              let stamp = ProcessStamp.of(pid) else { return .windowSizeUnavailable }
        if let receipt, !stillMatches(receipt) {
            matchedWindow = nil
            return .windowSizeUnavailable
        }
        let focus = panelGuard.focusVerdict(pid: pid)
        if let receipt, focus.cls != .standard || focus.windowId != receipt.id {
            _ = restoreWindow()
            return .blockedWindow
        }
        guard let geometry = environment.geometry(for: g) else {
            if following { environment.forceRefresh(); return .staleGeom }
            return .windowSizeUnavailable
        }
        guard focus.cls == .standard, let id = focus.windowId,
              let pictured = geometry.windows.first(where: { $0.id == id && $0.pid == pid && $0.cls == .standard })
        else { return .blockedWindow }
        let snapshot = environment.snapshotNow()
        guard let live = snapshot.target.first(where: { $0.id == id && $0.pid == pid && $0.cls == .standard && $0.layer == 0 }),
              live.rect == pictured.rect else {
            if following { environment.forceRefresh() }
            return .staleGeom
        }
        guard let display = WindowTracker.display(holding: [live.rect], displays: snapshot.displays),
              let requested = MatchedWindow.size(width: width, height: height, from: live.rect, on: display)
        else { return .windowSizeUnavailable }
        if let receipt, !receipt.stillMatches(live, pid: pid, process: stamp) {
            matchedWindow = nil
            return .windowSizeUnavailable
        }
        guard let applied = panelGuard.resizeWindow(pid: pid, id: id, lookup: .focusedMain, expected: live.rect, requested: requested,
            authorized: { self.jobs.epoch == epoch && InputGate.refusal(self.gateState) == nil &&
                environment.targetGroup?.mainPid == pid && ProcessStamp.of(pid) == stamp }) else { return .windowSizeUnavailable }
        if following || applied != live.rect.size {
            matchedWindow = MatchedWindow(pid: pid, process: stamp, id: id, origin: live.rect.origin,
                                          original: receipt?.original ?? live.rect.size, applied: applied, following: following)
            if applied != live.rect.size { environment.forceRefresh() }
        }
        return nil
    }

    private func stillMatches(_ receipt: MatchedWindow) -> Bool {
        guard let environment, InputGate.refusal(gateState) == nil else { return false }
        let window = environment.snapshotNow().target.first { $0.id == receipt.id }
        return receipt.stillMatches(window, pid: environment.targetGroup?.mainPid, process: ProcessStamp.of(receipt.pid))
    }

    private func restoreWindow() -> NoteReason? {
        guard let receipt = matchedWindow else { return nil }
        defer { matchedWindow = nil }
        guard stillMatches(receipt), let panelGuard,
              panelGuard.resizeWindow(pid: receipt.pid, id: receipt.id, lookup: .recordedWindow,
                expected: CGRect(origin: receipt.origin, size: receipt.applied),
                requested: receipt.original, authorized: { InputGate.refusal(self.gateState) == nil &&
                    self.environment?.targetGroup?.mainPid == receipt.pid && ProcessStamp.of(receipt.pid) == receipt.process }) == receipt.original
        else { return .windowSizeUnavailable }
        environment?.forceRefresh()
        return nil
    }

    public func setMode(_ mode: InputMode) -> NoteReason? {
        if mode == .takeover {
            guard let takeover else { return .noPermission }
            if takeover.disabled { return .takeoverRestoreFailed }
        }
        let changed = shared.withLock { s -> Bool in
            guard s.mode != mode else { return false }
            s.mode = mode
            return true
        }
        if changed {
            // Held buttons belong to the backend that got the down.
            jobs.flush()
            failQueuedPastes(.viewOnly)
            shared.withLock {
                $0.buttonWanted = false
                $0.keysWanted.removeAll()
            }
            queue.async { [weak self] in
                self?.releaseAll(mode: mode == .takeover ? .background : .takeover)
                if mode == .background { self?.takeover?.finish() }
            }
        }
        return nil
    }

    /// Blocks until everything queued so far has been processed (tests, shutdown).
    public func waitUntilIdle() {
        queue.sync {}
    }

    // MARK: `input` queue

    private func drain() {
        guard !draining else { return }
        draining = true
        defer { draining = false }
        while true {
            switch jobs.next(now: clock.monotonic()) {
            case .empty:
                return
            case .dropped(let job, let reason):
                shared.withLock { $0.stats.dropped += 1 }
                // A paste is always answered: too old, or flushed (the flush answered it already).
                if case .paste(let ticket) = job.payload {
                    takePasteTicket(ticket)?.completion(reason == .tooOld ? .inputOverflow : .notController)
                }
            case .job(let job):
                process(job)
            }
        }
    }

    private func refuse(_ job: InputQueue.Job, _ why: NoteReason, notify: Bool = true) {
        shared.withLock { $0.stats.dropped += 1 }
        if notify, jobs.isCurrent(job) {
            if case .wheel = job.payload, why == .backgroundProfileOff || why == .backgroundFocusChanged {
                report(.wheel, why, epoch: job.epoch)
            } else { report(job.payload.noteKind, why, epoch: job.epoch) }
        }
    }

    /// Gate A, immediately before a post. `false` means the job must not be delivered.
    private func stillAllowed(_ job: InputQueue.Job) -> Bool {
        guard jobs.isCurrent(job) else {
            shared.withLock { $0.stats.dropped += 1 }
            return false
        }
        if let why = InputGate.refusal(gateState) {
            refuse(job, why)
            return false
        }
        return true
    }

    private func process(_ job: InputQueue.Job) {
        if case .paste(let ticket) = job.payload {
            // Its refusals are answers to the `paste` message, never notes.
            paste(job, ticket: ticket)
            return
        }
        if job.isRelease {
            // Only the epoch counts for a release: a flush has released everything by itself.
            guard jobs.isCurrent(job) else {
                shared.withLock { $0.stats.dropped += 1 }
                return
            }
        } else {
            guard stillAllowed(job) else { return }
        }
        switch job.payload {
        case .button(let g, let x, let y, let button, let down, let count, let flags):
            if down {
                buttonDown(job, g: g, x: x, y: y, button: button, count: count, flags: flags)
            } else {
                buttonUp(job, g: g, x: x, y: y, button: button)
            }
        case .move(let g, let x, let y, let flags, let mayHover):
            move(job, g: g, x: x, y: y, flags: flags, mayHover: mayHover)
        case .wheel(let g, let x, let y, let dx, let dy, let flags):
            wheel(job, g: g, x: x, y: y, dx: dx, dy: dy, flags: flags)
        case .key(let vk, let down, let intent, let flags, let isRepeat):
            key(job, vk: vk, down: down, intent: intent, flags: flags, isRepeat: isRepeat)
        case .text(let plan):
            text(job, plan: plan)
        case .paste:
            break
        }
    }

    // MARK: Upload paste

    /// One upload paste (docs/transfer.md T6.2): the checks of a key event, the uploads onto the
    /// pasteboard, then Cmd+V through the same backend call as an allowed Command chord. Only the
    /// `--allow-paste` policy check is bypassed: this Cmd+V pastes what Keyhole itself put there.
    private func paste(_ job: InputQueue.Job, ticket: UInt64) {
        guard let waiter = takePasteTicket(ticket) else { return }
        func answer(_ why: NoteReason?) {
            if why != nil { shared.withLock { $0.stats.dropped += 1 } }
            waiter.completion(why)
        }
        guard jobs.isCurrent(job) else { return answer(.notController) }
        if let why = InputGate.refusal(gateState) { return answer(why) }
        if let why = deliveryRefusal(.key, using: activePointerBackend) { return answer(why) }
        guard let transfer else { return answer(.viewOnly) }
        guard let focus = focus() else { return answer(.outsideTarget) }
        guard focus.cls.allowsKeys else { return answer(.blockedWindow) }

        let prepared: PasteTicket
        switch transfer.preparePaste(waiter.request) {
        case .failure(let why): return answer(why)
        case .success(let value): prepared = value
        }
        // Taking the pasteboard can wait for its lock: gate A and the epoch once more.
        guard jobs.isCurrent(job) else {
            transfer.pasteRefused(prepared, why: .notController)
            return answer(.notController)
        }
        if let why = InputGate.refusal(gateState) {
            transfer.pasteRefused(prepared, why: why)
            return answer(why)
        }

        // "v" under the Mac's layout; the ANSI position when the layout has none without Shift.
        var vk = VK.v
        if let entry = layout.keyCode(for: "v"), !entry.shift { vk = entry.vk }
        let flags = CGEventFlags(cgFlags(mods: .command, vk: vk))
        let route = focus.route(.menuShortcut)
        let backend = activePointerBackend
        if let why = attempt(.key, using: backend, { try backend.key(vk: vk, down: true, flags: flags, route: route, repeat: false) }) {
            transfer.pasteRefused(prepared, why: why)
            return answer(why)
        }
        // The up belongs to a delivered down: it is posted whatever the state is now.
        let up = attempt(.key, using: backend, isRelease: true) { try backend.key(vk: vk, down: false, flags: flags, route: route, repeat: false) }
        if let up {
            transfer.pasteRefused(prepared, why: up)
            return answer(up)
        }
        transfer.pasteDelivered(prepared)
        answer(nil)
    }

    /// One backend call under the side-effect monitor, for a caller that reports the refusal itself.
    /// Returns the reason when the call was refused.
    private func attempt(_ kind: ActionKind, using backend: InputBackend, isRelease: Bool = false, _ body: () throws -> Void) -> NoteReason? {
        if !isRelease, let why = deliveryRefusal(kind, using: backend) { return why }
        let watching = backend === background && shared.value.mode == .background ? monitor : nil
        let observedEpoch = jobs.epoch
        let before = watching?.sample()
        do {
            try body()
        } catch let refusal as BackendRefusal {
            return refusal.reason
        } catch {
            return .noPermission
        }
        shared.withLock { $0.stats.delivered += 1 }
        observe(watching, before: before, kind: kind, epoch: observedEpoch, announce: true)
        return nil
    }

    /// Runs one backend call under the side-effect monitor.
    /// - Parameter isRelease: the call posts the up of something that is held. A kind of action that
    ///   was switched off refuses new input only; what went down before must still come up.
    private func deliver(_ kind: ActionKind, using backend: InputBackend, job: InputQueue.Job?, isRelease: Bool = false, _ body: () throws -> Void) -> Bool {
        if !isRelease, let why = deliveryRefusal(kind, using: backend) {
            if let job { refuse(job, why) }
            return false
        }
        let watching = backend === background && shared.value.mode == .background ? monitor : nil
        let observedEpoch = job?.epoch ?? jobs.epoch
        let before = watching?.sample()
        do {
            try body()
        } catch let refusal as BackendRefusal {
            // A release that cannot be posted is not reported: the local state is clear either way.
            if let job, !isRelease { refuse(job, refusal.reason) } else { shared.withLock { $0.stats.dropped += 1 } }
            return false
        } catch {
            if let job, !isRelease { refuse(job, .noPermission) } else { shared.withLock { $0.stats.dropped += 1 } }
            return false
        }
        shared.withLock { $0.stats.delivered += 1 }
        observe(watching, before: before, kind: kind, epoch: observedEpoch, announce: job != nil)
        return true
    }

    private func observe(_ monitor: SideEffectMonitor?, before: SideEffectSample?, kind: ActionKind, epoch: UInt64, announce: Bool) {
        guard let monitor, let before else { return }
        let firstRestore = frontRestores.count
        for delay in SideEffectMonitor.checkDelays {
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.jobs.epoch == epoch, self.shared.value.mode == .background else { return }
                let now = monitor.reading()
                let elapsed = now.sample.at - before.at
                guard elapsed >= 0, now.hidIdle >= elapsed else { return }
                var baseline = before
                var changedBeforeRestore = false
                for restore in self.frontRestores.dropFirst(firstRestore) {
                    guard let old = baseline.frontPid, let displaced = restore.before.frontPid else { break }
                    let changes = SideEffectMonitor.evaluate(before: baseline, after: restore.before, hidIdleSeconds: restore.hidIdle)
                    if changes.contains(.frontChanged(from: old, to: displaced)) { changedBeforeRestore = true }
                    // Compare subsequent focus against the app Keyhole actually restored. Keep
                    // the original time and cursor for local HID and cursor-leak checks.
                    baseline.frontPid = restore.restoredPid
                }
                let effects = SideEffectMonitor.evaluate(before: baseline, after: now.sample, hidIdleSeconds: now.hidIdle)
                self.handle(effects, observed: now.sample, hidIdle: now.hidIdle, kind: kind, epoch: epoch, announce: announce)
                if changedBeforeRestore, now.sample.frontPid != nil, self.backgroundOff.value[kind] == nil {
                    // The overlap also saw another change before the successful restoration.
                    // Quarantine it without undoing that restoration.
                    self.shared.withLock { $0.stats.sideEffects += 1 }
                    self.quarantineFocusChange(kind, epoch: epoch, announce: announce)
                }
            }
        }
    }

    private func handle(_ effects: [SideEffect], observed: SideEffectSample, hidIdle: TimeInterval, kind: ActionKind, epoch: UInt64, announce: Bool) {
        guard jobs.epoch == epoch, shared.value.mode == .background else { return }
        for effect in effects {
            shared.withLock { $0.stats.sideEffects += 1 }
            switch effect {
            case .cursorMoved(let from, _):
                // The cursor moved while nobody touched the Mac: Keyhole's primer did it.
                reactions.warpCursor(from)
                reactions.primerLeaked()
                log.warn("side effect: the real cursor moved; the primer move is now off")
            case .frontChanged(let from, let to):
                guard backgroundOff.value[kind] == nil else { continue }
                let outcome: Activation.Outcome
                if let restore = reactions.restoreObservedFront {
                    outcome = restore(from, to)
                } else {
                    reactions.revertFront(from)
                    outcome = .failed
                }
                guard jobs.epoch == epoch, shared.value.mode == .background else { return }
                if case .activated = outcome {
                    frontRestores.append(ConfirmedFrontRestore(before: observed, hidIdle: hidIdle, restoredPid: from))
                }
                quarantineFocusChange(kind, epoch: epoch, announce: announce)
            }
        }
    }

    private func quarantineFocusChange(_ kind: ActionKind, epoch: UInt64, announce: Bool) {
        guard jobs.epoch == epoch, shared.value.mode == .background else { return }
        disable(kind, reason: .backgroundFocusChanged)
        if announce { report(kind.noteKind, .backgroundFocusChanged, epoch: epoch) }
        log.warn("front application changed after background input; background action disabled", ["kind": kind.noteKind])
    }

    // MARK: Pointer

    // Preview geometry belongs to the one captured window. Never look up a child g in the
    // main pipeline (the two picture histories have independent geometry IDs).
    func performPreviewGesture(_ gesture: PreviewGesture, in window: PreviewWindow, picture: CGRect,
        x: Double, y: Double, authorized: @escaping () -> Bool, completion: @escaping (NoteReason?) -> Void) {
        let epoch = jobs.epoch
        let submitted = clock.monotonic()
        queue.async {
            func admission() -> NoteReason? {
                guard authorized(), self.jobs.epoch == epoch else { return .notController }
                if let why = InputGate.refusal(self.gateState) { return why }
                guard self.clock.monotonic() - submitted < 1 else { return .staleGeom }
                guard self.shared.value.mode == .background, !self.grab.isActive, self.keys.isEmpty else { return .busy }
                return nil
            }
            if let why = admission() { completion(why); return }
            guard let backend = self.background as? PreviewGesturePosting,
                  let environment = self.environment, let guarder = self.panelGuard, guarder.isAvailable,
                  !self.options.unsafeNoPanelGuard, environment.targetGroup?.mainPid == window.pid,
                  x.isFinite, y.isFinite, (0..<1).contains(x), (0..<1).contains(y) else {
                completion(.blockedWindow); return
            }
            let local = CGPoint(x: x * picture.width, y: y * picture.height)
            let point = CGPoint(x: picture.minX + local.x, y: picture.minY + local.y)
            func topWindow() -> WindowRect? {
                guard let top = NativeWindowHit.front(in: environment.snapshotNow(), at: point),
                   top.id == window.id, top.pid == window.pid, top.rect == picture,
                   top.layer == 0, top.cls == .standard else { return nil }
                return top
            }
            let pointer = ResolvedPointer(pid: window.pid, windowId: window.id, windowRect: picture,
                                          global: point, local: local, windowClass: .standard)
            let kind: ActionKind
            switch gesture {
            case .wheel: kind = .wheel
            case .click: kind = .pointer
            }
            completion(self.attempt(kind, using: self.background) {
                try backend.postPreview(gesture, at: pointer, check: {
                    guard let top = topWindow(), guarder.classifyPointer(top, at: point) == .standard,
                          topWindow() != nil else { return .blockedWindow }
                    return admission()
                })
            })
        }
    }

    /// Server-side mapping of design 6.5 for a button down: the geometry the user saw, a fresh
    /// window list, a live classification of the window, then the re-anchoring rule.
    private func resolveDown(g: UInt32, x: Double, y: Double) -> Result<ResolvedPoint, PointerDrop> {
        guard let environment, let geometry = environment.geometry(for: g) else { return .failure(.staleGeom) }
        guard x.isFinite, y.isFinite, x >= 0, x <= 1, y >= 0, y <= 1,
              let hit = geometry.hitTest(geometry.mapNormalized(nx: x, ny: y)) else { return .failure(.outsideTarget) }
        var live = environment.snapshotNow()
        if let panelGuard, !options.unsafeNoPanelGuard, let window = live.target.first(where: { $0.id == hit.window.id }) {
            // Classify now: a panel or a sheet opened by the remote user's own click must be seen
            // before the next click lands.
            guard window.pid == hit.window.pid else { return .failure(.staleGeom) }
            let point = CGPoint(x: window.rect.minX + hit.local.x, y: window.rect.minY + hit.local.y)
            let cls = panelGuard.classifyPointer(window, at: point)
            live = environment.snapshotNow()
            guard let index = live.target.firstIndex(where: { $0.id == window.id }),
                  live.target[index].pid == window.pid else { return .failure(.staleGeom) }
            let current = live.target[index]
            if cls == .popup {
                // A menu hit identifies this point. Re-check its window after the AX round trip and
                // admit only this press; keep an unknown window's capture and wheel policy intact.
                guard current.layer == window.layer, current.rect == window.rect else { return .failure(.staleGeom) }
                if current.cls == .unknown, !WindowRules.needsMask(cls: .unknown, rect: current.rect, maskFilePanels: true) {
                    live.target[index].cls = .popup
                }
            } else if !cls.allowsPointer {
                live.target[index].cls = WindowClass.worst(cls, current.cls)
            }
        }
        return StageGeometry.reanchor(windowId: hit.window.id, local: hit.local, live: live.target)
    }

    /// Moves, ups and wheel events use the newest published window list.
    private func resolveLatest(g: UInt32, x: Double, y: Double) -> Result<ResolvedPoint, PointerDrop> {
        guard let environment, let geometry = environment.geometry(for: g) else { return .failure(.staleGeom) }
        return geometry.resolve(nx: x, ny: y, live: environment.latestSnapshot.target)
    }

    private func dropPointer(_ job: InputQueue.Job, _ drop: PointerDrop) {
        if drop == .staleGeom { environment?.forceRefresh() }
        refuse(job, drop.note)
    }

    private func buttonDown(_ job: InputQueue.Job, g: UInt32, x: Double, y: Double, button: Button, count: Int, flags: EventFlags) {
        let point: ResolvedPoint
        switch resolveDown(g: g, x: x, y: y) {
        case .failure(let drop):
            dropPointer(job, drop)
            return
        case .success(let p): point = p
        }
        // One button at a time.
        guard !grab.isActive else {
            refuse(job, .policyKey, notify: false)
            return
        }
        // Gate A again: resolving took a window list and possibly an Accessibility round trip.
        guard stillAllowed(job) else { return }
        let pointer = ResolvedPointer(point)
        let backend = activePointerBackend
        // The clipboard is watched from just before a down goes out (docs/transfer.md T5.1).
        transfer?.willDeliverInput()
        guard deliver(.pointer, using: backend, job: job, { try backend.press(pointer, button: button, down: true, count: count, flags: CGEventFlags(flags)) }) else { return }
        _ = grab.down(windowId: pointer.windowId, button: button, at: pointer.global)
        grabPointer = pointer
        grabFlags = flags
        grabCount = count
        shared.withLock { $0.grabActive = true }
    }

    /// The point of a move or an up while a button is held: on the grabbed window, clamped to the
    /// window inset by 1 pt.
    private func grabbedPoint(g: UInt32, x: Double, y: Double, current: PointerGrab.Grab) -> ResolvedPointer? {
        guard let environment, var pointer = grabPointer else { return nil }
        // The window as it is now; when it is gone the last delivered point is used.
        if let live = environment.latestSnapshot.target.first(where: { $0.id == current.windowId }) {
            pointer.windowRect = live.rect
            pointer.pid = live.pid
        }
        var global = current.lastPoint
        if let geometry = environment.geometry(for: g), x.isFinite, y.isFinite {
            let then = geometry.mapNormalized(nx: min(max(x, 0), 1), ny: min(max(y, 0), 1))
            // Shift by how far the window moved since that frame.
            if let old = geometry.windows.first(where: { $0.id == current.windowId }) {
                global = CGPoint(x: then.x - old.rect.minX + pointer.windowRect.minX, y: then.y - old.rect.minY + pointer.windowRect.minY)
            } else {
                global = then
            }
        }
        global = PointerGrab.clamp(global, to: pointer.windowRect)
        pointer.global = global
        pointer.local = CGPoint(x: global.x - pointer.windowRect.minX, y: global.y - pointer.windowRect.minY)
        return pointer
    }

    private func buttonUp(_ job: InputQueue.Job, g: UInt32, x: Double, y: Double, button: Button) {
        // An up without an accepted down is dropped.
        guard let ended = grab.up(button: button) else {
            shared.withLock { $0.stats.dropped += 1 }
            return
        }
        shared.withLock { $0.grabActive = false }
        let pointer = grabbedPoint(g: g, x: x, y: y, current: ended)
        let count = grabCount
        let flags = grabFlags
        grabPointer = nil
        guard let pointer else { return }
        let backend = activePointerBackend
        _ = deliver(.pointer, using: backend, job: job, isRelease: true) {
            try backend.press(pointer, button: button, down: false, count: count, flags: CGEventFlags(flags))
        }
    }

    private func move(_ job: InputQueue.Job, g: UInt32, x: Double, y: Double, flags: EventFlags, mayHover: Bool) {
        switch grab.route(hoverEnabled: mayHover && shared.value.mode == .takeover) {
        case .drop:
            shared.withLock { $0.stats.dropped += 1 }
        case .drag(let current):
            guard let pointer = grabbedPoint(g: g, x: x, y: y, current: current) else { return }
            let backend = activePointerBackend
            if deliver(.pointer, using: backend, job: job, { try backend.drag(pointer, button: current.button, flags: CGEventFlags(flags)) }) {
                grab.moved(to: pointer.global)
                grabPointer = pointer
            }
        case .hover:
            guard let takeover else { return }
            switch resolveLatest(g: g, x: x, y: y) {
            case .failure(let drop): dropPointer(job, drop)
            case .success(let point):
                guard stillAllowed(job), shared.value.mode == .takeover else { return }
                _ = deliver(.pointer, using: takeover, job: job) { try takeover.hover(ResolvedPointer(point), flags: CGEventFlags(flags)) }
            }
        }
    }

    private func wheel(_ job: InputQueue.Job, g: UInt32, x: Double, y: Double, dx: Int32, dy: Int32, flags: EventFlags) {
        switch resolveLatest(g: g, x: x, y: y) {
        case .failure(let drop):
            dropPointer(job, drop)
        case .success(let point):
            let pointer = ResolvedPointer(point)
            let backend = activePointerBackend
            _ = deliver(.wheel, using: backend, job: job) { try backend.scroll(pointer, dx: dx, dy: dy, flags: CGEventFlags(flags)) }
        }
    }

    // MARK: Keys and text

    /// The focus verdict for the next key or text chunk (design 9.3), and where it goes.
    private func focus() -> (cls: WindowClass, route: (KeyRouteKind) -> KeyRoute)? {
        guard let environment, let group = environment.targetGroup else { return nil }
        let pid = group.mainPid
        if let panelGuard, !options.unsafeNoPanelGuard {
            let verdict = panelGuard.focusVerdict(pid: pid)
            return (verdict.cls, { KeyRoute(pid: pid, windowId: verdict.windowId, kind: $0) })
        }
        // No guard by the owner's choice: CoreGraphics rules only. An overlay still blocks.
        let windows = environment.latestSnapshot.target
        let cls: WindowClass = windows.contains { $0.cls == .overlay } ? .overlay : .standard
        let front = windows.first { $0.pid == pid && $0.layer == 0 } ?? windows.first { $0.pid == pid }
        return (cls, { KeyRoute(pid: pid, windowId: front?.id, kind: $0) })
    }

    private func key(_ job: InputQueue.Job, vk: UInt16, down: Bool, intent: KeyIntent, flags: EventFlags, isRepeat: Bool) {
        guard down else {
            // An up without an accepted down is dropped; an accepted down always gets its up.
            guard let pressed = keys.up(vk: vk), let route = keyRoutes.removeValue(forKey: vk) else {
                shared.withLock { $0.stats.dropped += 1 }
                return
            }
            let backend = activePointerBackend
            _ = deliver(.key, using: backend, job: job, isRelease: true) {
                try backend.key(vk: vk, down: false, flags: CGEventFlags(pressed.flags), route: route, repeat: false)
            }
            return
        }
        guard let focus = focus() else {
            refuse(job, .outsideTarget)
            return
        }
        let kind: KeyRouteKind
        switch policy.decide(intent: intent, vk: vk, focus: focus.cls, eventMods: flags.mods) {
        case .deny(let why):
            refuse(job, why)
            return
        case .allow(let route):
            kind = route
        }
        var repeated = isRepeat
        switch keys.down(vk: vk, flags: flags, route: kind) {
        case .refused:
            refuse(job, .policyKey, notify: false)
            return
        case .repeated:
            repeated = true
        case .pressed:
            repeated = false
        }
        // The focus verdict was an Accessibility round trip: gate A once more. A repeat that loses
        // the gate leaves the key as it is: its down was delivered, and the flush that closed the
        // gate (or the key's own up) releases it.
        guard stillAllowed(job) else {
            if !repeated { _ = keys.up(vk: vk) }
            return
        }
        let route = focus.route(kind)
        let backend = activePointerBackend
        transfer?.willDeliverInput()
        if deliver(.key, using: backend, job: job, { try backend.key(vk: vk, down: true, flags: CGEventFlags(flags), route: route, repeat: repeated) }) {
            keyRoutes[vk] = route
        } else if !repeated {
            _ = keys.up(vk: vk)
        }
    }

    private func text(_ job: InputQueue.Job, plan: TextPlan) {
        let backend = activePointerBackend
        for chunk in plan.chunks {
            // Gate A and the focus verdict before every chunk.
            guard stillAllowed(job) else { return }
            guard let focus = focus() else {
                refuse(job, .outsideTarget)
                return
            }
            guard focus.cls.allowsKeys else {
                refuse(job, .blockedWindow)
                return
            }
            let route = focus.route(.typed)
            let injector = text
            transfer?.willDeliverInput()
            guard deliver(.text, using: backend, job: job, { try injector.deliver(chunk: chunk, route: route, backend: backend) }) else { return }
        }
    }

    // MARK: Release

    private func backendForRelease(mode: InputMode? = nil) -> InputBackend {
        switch mode ?? shared.value.mode {
        case .takeover: return takeover ?? background
        case .background: return background
        }
    }

    private func releaseKeys(backend: InputBackend) {
        for pressed in keys.releaseAll() {
            guard let route = keyRoutes.removeValue(forKey: pressed.vk) else { continue }
            _ = deliver(.key, using: backend, job: nil, isRelease: true) {
                try backend.key(vk: pressed.vk, down: false, flags: CGEventFlags(pressed.flags), route: route, repeat: false)
            }
        }
        keyRoutes.removeAll()
    }

    private func releaseButton(backend: InputBackend) {
        if let held = grab.releaseAll(), var pointer = grabPointer {
            pointer.global = held.lastPoint
            pointer.local = CGPoint(x: held.lastPoint.x - pointer.windowRect.minX, y: held.lastPoint.y - pointer.windowRect.minY)
            let count = grabCount
            let flags = grabFlags
            _ = deliver(.pointer, using: backend, job: nil, isRelease: true) {
                try backend.press(pointer, button: held.button, down: false, count: count, flags: CGEventFlags(flags))
            }
        }
        grabPointer = nil
        shared.withLock { $0.grabActive = false }
    }

    /// Posts the ups for everything that is held (design 9.1): after a flush, on `act release`, when
    /// the controller changes or falls silent. Matching releases remain deliverable after a route is disabled.
    private func releaseAll(mode: InputMode? = nil) {
        let backend = backendForRelease(mode: mode)
        releaseKeys(backend: backend)
        releaseButton(backend: backend)
    }
}
