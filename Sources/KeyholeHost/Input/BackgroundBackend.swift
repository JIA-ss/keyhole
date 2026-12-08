import Foundation
import CoreGraphics
import KeyholeCore

/// Layer 1 (design 9.4): pid-routed events with window stamping. No cursor movement and no
/// activation are intended; whether the events are delivered is unverified on the research host and
/// is what `keyhole selftest --input` measures.
///
/// Queue-confined: every method runs on the `input` queue.
protocol PreviewGesturePosting {
    func postPreview(_ gesture: PreviewGesture, at point: ResolvedPointer, check: () -> NoteReason?) throws
}

public final class BackgroundBackend: InputBackend, PreviewGesturePosting {
    public struct Options: Sendable, Equatable {
        public var recipe: TargetProfile.Recipe
        /// Send the stamped `mouseMoved` before a button down. Switched off when the self-test or
        /// the side-effect monitor found that it moves the real cursor.
        public var primer: Bool
        /// Attach the authentication message to typed keys when the capability exists.
        public var authEnvelope: Bool
        public var drag: Bool

        public init(recipe: TargetProfile.Recipe = .appkit, primer: Bool = true, authEnvelope: Bool = true, drag: Bool = true) {
            self.recipe = recipe
            self.primer = primer
            self.authEnvelope = authEnvelope
            self.drag = drag
        }

        public init(target: TargetProfile, host: HostProfile) {
            self.init(recipe: target.recipe, primer: host.primerMoveLeaksCursor != true,
                      authEnvelope: host.authEnvelopeOK != false, drag: target.drag == .l1)
        }
    }

    static let primerSettle: TimeInterval = 0.015
    static let clickGap: TimeInterval = 0.028
    static let chromiumPrimerGap: TimeInterval = 0.1
    static let textGap: TimeInterval = 0.002

    private let poster: EventPoster
    private let factory: EventFactory
    private let focus: FocusSession
    private let clock: any KeyholeClock
    private let sleeper: Sleeper
    public var options: Options
    private var clickGroup = EventFactory.newClickGroup()
    private var lastDownAt: TimeInterval?

    public init(poster: EventPoster, factory: EventFactory, focus: FocusSession, options: Options = Options(),
                clock: any KeyholeClock = SystemClock(), sleeper: @escaping Sleeper = { Thread.sleep(forTimeInterval: $0) }) {
        self.poster = poster
        self.factory = factory
        self.focus = focus
        self.options = options
        self.clock = clock
        self.sleeper = sleeper
    }

    public var id: BackendID { poster.transport }
    public var supportsDrag: Bool { options.drag }

    private var subtype: Int? { options.recipe == .chromium ? 3 : nil }

    private func post(_ built: BuiltEvent?, pid: pid_t, auth: Bool = false) throws {
        guard let built else { throw BackendRefusal(.noPermission, "event could not be built") }
        poster.post(built, toPid: pid, authEnvelope: auth)
        focus.touch()
    }

    public func press(_ p: ResolvedPointer, button: Button, down: Bool, count: Int, flags: CGEventFlags) throws {
        let count = min(max(count, 1), 3)
        if down {
            // A transient menu belongs to the current focus session. Defocusing its owner
            // or clicking outside the menu can dismiss it before the item receives the down.
            let isPopup = p.windowClass == .popup
            if !isPopup { focus.ensureFocus(windowId: p.windowId) }
            if count == 1 { clickGroup = EventFactory.newClickGroup() }
            if options.primer {
                try post(factory.mouse(.mouseMoved, at: p, button: button, clickState: 0, flags: flags, clickGroup: clickGroup,
                                       subtype: subtype), pid: p.pid)
                sleeper(BackgroundBackend.primerSettle)
            }
            if options.recipe == .chromium, count == 1, !isPopup {
                // An off-window click first: it satisfies Chromium's user-activation gate.
                var off = p
                off.global = CGPoint(x: -1, y: -1)
                off.local = CGPoint(x: -1, y: -1)
                try post(factory.mouse(.mouseDown, at: off, button: .left, clickState: 1, flags: [], clickGroup: clickGroup, subtype: 3), pid: p.pid)
                try post(factory.mouse(.mouseUp, at: off, button: .left, clickState: 1, flags: [], clickGroup: clickGroup, subtype: 3), pid: p.pid)
                sleeper(BackgroundBackend.chromiumPrimerGap)
            }
            try post(factory.mouse(.mouseDown, at: p, button: button, clickState: count, flags: flags, clickGroup: clickGroup,
                                   subtype: subtype), pid: p.pid)
            lastDownAt = clock.monotonic()
        } else {
            // A click needs its down and up at least 28 ms apart.
            if let downAt = lastDownAt {
                let since = clock.monotonic() - downAt
                if since >= 0, since < BackgroundBackend.clickGap { sleeper(BackgroundBackend.clickGap - since) }
            }
            lastDownAt = nil
            try post(factory.mouse(.mouseUp, at: p, button: button, clickState: count, flags: flags, clickGroup: clickGroup,
                                   subtype: subtype), pid: p.pid)
        }
    }

    public func drag(_ p: ResolvedPointer, button: Button, flags: CGEventFlags) throws {
        guard options.drag else { throw BackendRefusal(.dragUnsupported) }
        try post(factory.mouse(.mouseDragged, at: p, button: button, clickState: 1, flags: flags, clickGroup: clickGroup,
                               subtype: subtype), pid: p.pid)
    }

    public func scroll(_ p: ResolvedPointer, dx: Int32, dy: Int32, flags: CGEventFlags) throws {
        try post(factory.scroll(at: p, dx: dx, dy: dy, flags: flags), pid: p.pid)
    }

    // Ask for target-only key focus before a preview click, then revalidate its scope.
    // The preview never posts an off-window click or moves the real cursor.
    func postPreview(_ gesture: PreviewGesture, at point: ResolvedPointer, check: () -> NoteReason?) throws {
        switch gesture {
        case .wheel(let dx, let dy):
            guard let wheel = factory.scroll(at: point, dx: dx, dy: dy, flags: []) else { throw BackendRefusal(.noPermission) }
            if let why = check() { throw BackendRefusal(why) }
            poster.post(wheel, toPid: point.pid, authEnvelope: false)
        case .click(let count):
            if count == 1 { clickGroup = EventFactory.newClickGroup() }
            guard let down = factory.mouse(.mouseDown, at: point, button: .left, clickState: count, flags: [],
                                           clickGroup: clickGroup, subtype: subtype),
                  let up = factory.mouse(.mouseUp, at: point, button: .left, clickState: count, flags: [],
                                         clickGroup: clickGroup, subtype: subtype) else { throw BackendRefusal(.noPermission) }
            if let why = check() { throw BackendRefusal(why) }
            focus.ensureFocus(windowId: point.windowId)
            if let why = check() { throw BackendRefusal(why) }
            poster.post(down, toPid: point.pid, authEnvelope: false)
            sleeper(BackgroundBackend.clickGap)
            poster.post(up, toPid: point.pid, authEnvelope: false)
        }
    }

    public func key(vk: UInt16, down: Bool, flags: CGEventFlags, route: KeyRoute, repeat isRepeat: Bool) throws {
        if down, let window = route.windowId { focus.ensureFocus(windowId: window) }
        // `typed` keys carry the authentication message; menu shortcuts go without it.
        let auth = route.kind == .typed && options.authEnvelope
        // A pid-routed key up goes without Command. A Mac Catalyst application that is not frontmost
        // drops a pid-routed key up that carries Command; UIKit then believes the key is still down
        // and repeats the key command until the next keyboard event (recorded by the reference
        // implementation, cua `pid_key_press`; not measured here). The other modifiers stay.
        var posted = flags
        if !down { posted.remove(.maskCommand) }
        try post(factory.key(vk: vk, down: down, flags: posted, isRepeat: isRepeat, pid: route.pid), pid: route.pid, auth: auth)
    }

    public func text(chunk: [UInt16], route: KeyRoute) throws {
        if let window = route.windowId { focus.ensureFocus(windowId: window) }
        // Text chunks are keyboard events of the `typed` route and carry the authentication message
        // like typed keys do (the reference attaches it to every text key event; Chromium-class
        // targets are reported to ignore keyboard events without it).
        let auth = options.authEnvelope
        try post(factory.text(chunk: chunk, down: true, pid: route.pid), pid: route.pid, auth: auth)
        sleeper(BackgroundBackend.textGap)
        try post(factory.text(chunk: chunk, down: false, pid: route.pid), pid: route.pid, auth: auth)
        sleeper(BackgroundBackend.textGap)
    }

    public func idle() {
        focus.idle()
    }

    /// The target process is gone or was replaced.
    public func targetChanged() {
        focus.reset()
        lastDownAt = nil
    }
}
