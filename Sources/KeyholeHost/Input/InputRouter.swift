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
public final class InputRouter: InputSink, @unchecked Sendable {
    public struct Options: Sendable {
        public var keyPolicy: KeyPolicyOptions
        public var pointer: PointerOptions
        /// `--unsafe-no-panel-guard`: classification is CG-only and file panels become operable.
        public var unsafeNoPanelGuard: Bool

        public init(keyPolicy: KeyPolicyOptions = KeyPolicyOptions(), pointer: PointerOptions = PointerOptions(),
                    unsafeNoPanelGuard: Bool = false) {
            self.keyPolicy = keyPolicy
            self.pointer = pointer
            self.unsafeNoPanelGuard = unsafeNoPanelGuard
        }

        public init(config: Config) {
            self.init(keyPolicy: config.keyPolicyOptions, pointer: config.pointerOptions,
                      unsafeNoPanelGuard: config.unsafeNoPanelGuard)
        }
    }

    /// What the router does about a detected side effect.
    public struct Reactions {
        /// Puts the real cursor back.
        public var warpCursor: (CGPoint) -> Void = { _ in }
        /// Brings the previous front process back.
        public var revertFront: (pid_t) -> Void = { _ in }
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

    enum ActionKind: Hashable {
        case pointer, wheel, key, text
    }

    private struct Shared: Sendable {
        var paused = false
        var mode = InputMode.background
        var grabActive = false
        /// The newest button message accepted at arrival was a down.
        var buttonWanted = false
        var lastStatus: InputSinkStatus?
        var stats = Stats()
    }

    private let options: Options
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
    private var timer: DispatchSourceTimer?

    // `input` queue only.
    private var grab = PointerGrab()
    private var grabPointer: ResolvedPointer?
    private var grabFlags: EventFlags = []
    private var grabCount = 1
    private var keys = KeyState()
    private var keyRoutes: [UInt16: KeyRoute] = [:]
    private var disabledKinds: Set<ActionKind> = []
    private var draining = false
    private var tickCount = 0

    public var text = TextInjector()
    public var reactions = Reactions()
    public var onStatusChange: (() -> Void)?
    /// A refusal that was decided after `submit` returned, for the controller.
    public var onNote: ((NoteKind, NoteReason) -> Void)?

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
        let drag = mode == .takeover && takeover != nil ? true : background.supportsDrag
        return InputSinkStatus(permitted: gate.permitted, state: InputGate.inputState(gate), mode: mode, hover: false, drag: drag)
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
            if profile.click != .l1 { self.disabledKinds.insert(.pointer) }
            if profile.scroll != .l1 { self.disabledKinds.insert(.wheel) }
            if profile.key != .l1 { self.disabledKinds.insert(.key) }
            if profile.text != .l1 { self.disabledKinds.insert(.text) }
        }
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
        case .move(let g, let x, let y, _, let mods):
            // Moves are forwarded only while a button is held (no hover on any path of this build).
            // Whether the down was really delivered is decided again on the `input` queue.
            guard shared.withLock({ $0.grabActive || $0.buttonWanted }) else { return nil }
            job = .move(g: g, x: x, y: y, flags: EventFlags(mods: PointerPolicy.pointerFlags(wire: mods, options: options.pointer)))
        case .wheel(let g, let x, let y, let dx, let dy, let mods):
            let flags = EventFlags(mods: PointerPolicy.wheelFlags(wire: mods, options: options.pointer))
            job = .wheel(g: g, x: x, y: y, dx: InputRouter.cgWheel(dx), dy: InputRouter.cgWheel(dy), flags: flags)
        case .key(let vk, let down, let mods, let isRepeat, let ch):
            let resolved = InputRouter.resolveKey(vk: vk, ch: ch, mods: mods, layout: layout)
            // The focus is judged again, live, immediately before the post.
            if case .deny(let why) = policy.decide(intent: resolved.intent, vk: resolved.vk, focus: .standard) { return why }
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
            return .inputOverflow
        case .accepted:
            shared.withLock { $0.stats.accepted += 1 }
            queue.async { [weak self] in self?.drain() }
            return note
        }
    }

    public func flush(_ reason: InputFlushReason) {
        let dropped = jobs.flush()
        shared.withLock {
            $0.stats.flushed += dropped
            $0.buttonWanted = false
        }
        queue.async { [weak self] in
            guard let self else { return }
            self.releaseAll()
            if reason == .shutdown || reason == .controllerChanged || reason == .controllerDisconnected || reason == .sessionEnded {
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
        NSRunningApplication(processIdentifier: pid)?.unhide()
        panelGuard?.unminimize(pid: pid)
        return nil
    }

    public func setMode(_ mode: InputMode) -> NoteReason? {
        if mode == .takeover {
            guard let takeover else { return .noPermission }
            if takeover.disabled { return .sideEffect }
        }
        let changed = shared.withLock { s -> Bool in
            guard s.mode != mode else { return false }
            s.mode = mode
            return true
        }
        if changed {
            // Held buttons belong to the backend that got the down.
            jobs.flush()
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
            case .dropped:
                shared.withLock { $0.stats.dropped += 1 }
            case .job(let job):
                process(job)
            }
        }
    }

    private func refuse(_ job: InputQueue.Job, _ why: NoteReason, notify: Bool = true) {
        shared.withLock { $0.stats.dropped += 1 }
        if notify, jobs.isCurrent(job) { onNote?(job.payload.noteKind, why) }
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
        guard stillAllowed(job) else { return }
        switch job.payload {
        case .button(let g, let x, let y, let button, let down, let count, let flags):
            if down {
                buttonDown(job, g: g, x: x, y: y, button: button, count: count, flags: flags)
            } else {
                buttonUp(job, g: g, x: x, y: y, button: button)
            }
        case .move(let g, let x, let y, let flags):
            move(job, g: g, x: x, y: y, flags: flags)
        case .wheel(let g, let x, let y, let dx, let dy, let flags):
            wheel(job, g: g, x: x, y: y, dx: dx, dy: dy, flags: flags)
        case .key(let vk, let down, let intent, let flags, let isRepeat):
            key(job, vk: vk, down: down, intent: intent, flags: flags, isRepeat: isRepeat)
        case .text(let plan):
            text(job, plan: plan)
        }
    }

    /// Runs one backend call under the side-effect monitor.
    private func deliver(_ kind: ActionKind, job: InputQueue.Job?, _ body: () throws -> Void) -> Bool {
        if disabledKinds.contains(kind) {
            if let job { refuse(job, .sideEffect) }
            return false
        }
        let watching = shared.value.mode == .background ? monitor : nil
        let before = watching?.sample()
        do {
            try body()
        } catch let refusal as BackendRefusal {
            if let job { refuse(job, refusal.reason) } else { shared.withLock { $0.stats.dropped += 1 } }
            return false
        } catch {
            if let job { refuse(job, .noPermission) }
            return false
        }
        shared.withLock { $0.stats.delivered += 1 }
        if let watching, let before {
            for delay in SideEffectMonitor.checkDelays {
                queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.handle(watching.check(since: before), kind: kind)
                }
            }
        }
        return true
    }

    private func handle(_ effects: [SideEffect], kind: ActionKind) {
        guard shared.value.mode == .background else { return }
        for effect in effects {
            shared.withLock { $0.stats.sideEffects += 1 }
            switch effect {
            case .cursorMoved(let from, _):
                // The cursor moved while nobody touched the Mac: Keyhole's primer did it.
                reactions.warpCursor(from)
                reactions.primerLeaked()
                log.warn("side effect: the real cursor moved; the primer move is now off")
            case .frontChanged(let from, _):
                guard !disabledKinds.contains(kind) else { continue }
                reactions.revertFront(from)
                disabledKinds.insert(kind)
                onNote?(kind == .key ? .key : (kind == .text ? .text : .pointer), .sideEffect)
                log.warn("side effect: the front application changed; this kind of input is now off")
            }
        }
    }

    // MARK: Pointer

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
            let cls = panelGuard.classifyNow(windowId: window.id, pid: window.pid)
            live = environment.snapshotNow()
            if !cls.allowsPointer, let index = live.target.firstIndex(where: { $0.id == window.id }),
               live.target[index].cls.allowsPointer {
                // The verdict of this very moment wins over a class that was published earlier.
                live.target[index].cls = WindowClass.worst(cls, live.target[index].cls)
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
        guard deliver(.pointer, job: job, { try backend.press(pointer, button: button, down: true, count: count, flags: CGEventFlags(flags)) }) else { return }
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
        _ = deliver(.pointer, job: job) { try backend.press(pointer, button: button, down: false, count: count, flags: CGEventFlags(flags)) }
    }

    private func move(_ job: InputQueue.Job, g: UInt32, x: Double, y: Double, flags: EventFlags) {
        guard case .drag(let current) = grab.route(hoverEnabled: false) else {
            shared.withLock { $0.stats.dropped += 1 }
            return
        }
        guard let pointer = grabbedPoint(g: g, x: x, y: y, current: current) else { return }
        let backend = activePointerBackend
        if deliver(.pointer, job: job, { try backend.drag(pointer, button: current.button, flags: CGEventFlags(flags)) }) {
            grab.moved(to: pointer.global)
            grabPointer = pointer
        }
    }

    private func wheel(_ job: InputQueue.Job, g: UInt32, x: Double, y: Double, dx: Int32, dy: Int32, flags: EventFlags) {
        switch resolveLatest(g: g, x: x, y: y) {
        case .failure(let drop):
            dropPointer(job, drop)
        case .success(let point):
            let pointer = ResolvedPointer(point)
            let backend = activePointerBackend
            _ = deliver(.wheel, job: job) { try backend.scroll(pointer, dx: dx, dy: dy, flags: CGEventFlags(flags)) }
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
            _ = deliver(.key, job: job) { try backend.key(vk: vk, down: false, flags: CGEventFlags(pressed.flags), route: route, repeat: false) }
            return
        }
        guard let focus = focus() else {
            refuse(job, .outsideTarget)
            return
        }
        let kind: KeyRouteKind
        switch policy.decide(intent: intent, vk: vk, focus: focus.cls) {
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
        // The focus verdict was an Accessibility round trip: gate A once more.
        guard stillAllowed(job) else {
            _ = keys.up(vk: vk)
            return
        }
        let route = focus.route(kind)
        let backend = activePointerBackend
        if deliver(.key, job: job, { try backend.key(vk: vk, down: true, flags: CGEventFlags(flags), route: route, repeat: repeated) }) {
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
            guard deliver(.text, job: job, { try injector.deliver(chunk: chunk, route: route, backend: backend) }) else { return }
        }
    }

    // MARK: Release

    /// Posts the ups for everything that is held (design 9.1): after a flush, on `act release`, when
    /// the controller changes or falls silent.
    private func releaseAll(mode: InputMode? = nil) {
        let backend: InputBackend
        switch mode ?? shared.value.mode {
        case .takeover: backend = takeover ?? background
        case .background: backend = background
        }
        for pressed in keys.releaseAll() {
            guard let route = keyRoutes.removeValue(forKey: pressed.vk) else { continue }
            _ = deliver(.key, job: nil) { try backend.key(vk: pressed.vk, down: false, flags: CGEventFlags(pressed.flags), route: route, repeat: false) }
        }
        keyRoutes.removeAll()
        if let held = grab.releaseAll(), var pointer = grabPointer {
            pointer.global = held.lastPoint
            pointer.local = CGPoint(x: held.lastPoint.x - pointer.windowRect.minX, y: held.lastPoint.y - pointer.windowRect.minY)
            let count = grabCount
            let flags = grabFlags
            _ = deliver(.pointer, job: nil) { try backend.press(pointer, button: held.button, down: false, count: count, flags: CGEventFlags(flags)) }
        }
        grabPointer = nil
        shared.withLock { $0.grabActive = false }
    }
}
