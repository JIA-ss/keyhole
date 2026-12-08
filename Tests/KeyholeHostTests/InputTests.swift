import XCTest
import CoreGraphics
import KeyholeCore
@testable import KeyholeHost

// Everything in this file builds events and looks at them, or drives the router with a recording
// backend. Nothing is posted to any application: the only poster used is `RecordingPoster`.

// MARK: Stand-ins

/// A backend that remembers what it was asked to deliver.
final class RecordingBackend: InputBackend {
    enum Call: Equatable {
        case press(window: UInt32, global: CGPoint, local: CGPoint, button: Button, down: Bool, count: Int, flags: UInt64)
        case drag(global: CGPoint, flags: UInt64)
        case scroll(window: UInt32, dx: Int32, dy: Int32)
        case key(vk: UInt16, down: Bool, flags: UInt64, kind: KeyRouteKind, window: UInt32?, isRepeat: Bool)
        case text(String)
    }

    private let lock = NSLock()
    private var stored: [Call] = []
    var id: BackendID = .bgSkyLight
    var supportsDrag = true
    var refusal: BackendRefusal?
    /// Runs before a call is recorded (to change the world in the middle of a job).
    var before: ((Call) -> Void)?
    var idles = 0

    var calls: [Call] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    private func add(_ call: Call) throws {
        before?(call)
        if let refusal { throw refusal }
        lock.lock()
        stored.append(call)
        lock.unlock()
    }

    func press(_ p: ResolvedPointer, button: Button, down: Bool, count: Int, flags: CGEventFlags) throws {
        try add(.press(window: p.windowId, global: p.global, local: p.local, button: button, down: down, count: count, flags: flags.rawValue))
    }
    func drag(_ p: ResolvedPointer, button: Button, flags: CGEventFlags) throws {
        try add(.drag(global: p.global, flags: flags.rawValue))
    }
    func scroll(_ p: ResolvedPointer, dx: Int32, dy: Int32, flags: CGEventFlags) throws {
        try add(.scroll(window: p.windowId, dx: dx, dy: dy))
    }
    func key(vk: UInt16, down: Bool, flags: CGEventFlags, route: KeyRoute, repeat isRepeat: Bool) throws {
        try add(.key(vk: vk, down: down, flags: flags.rawValue, kind: route.kind, window: route.windowId, isRepeat: isRepeat))
    }
    func text(chunk: [UInt16], route: KeyRoute) throws {
        try add(.text(String(decoding: chunk, as: UTF16.self)))
    }
    func idle() { idles += 1 }
}

final class FakeEnvironment: InputEnvironment {
    var geometries: [UInt32: StageGeometry] = [:]
    var live: [WindowRect] = []
    var group: TargetGroup? = TargetGroup(mainPid: 500, pids: [500], name: "Fixture", bundleId: "dev.keyhole.fixture", kind: .appkit, hidden: false)
    var status = SourceStatus(target: .visible, session: .ok, capturePermitted: true, capture: .running)
    var refreshes = 0
    var snapshots = 0

    func geometry(for id: UInt32) -> StageGeometry? { geometries[id] }
    func snapshotNow() -> WindowSnapshot {
        snapshots += 1
        return WindowSnapshot(takenAt: 0, all: live, target: live, displays: [CGRect(x: 0, y: 0, width: 2560, height: 1440)])
    }
    var latestSnapshot: WindowSnapshot {
        WindowSnapshot(takenAt: 0, all: live, target: live, displays: [CGRect(x: 0, y: 0, width: 2560, height: 1440)])
    }
    var targetGroup: TargetGroup? { group }
    var sourceStatus: SourceStatus { status }
    func forceRefresh() { refreshes += 1 }
}

final class FakeGuard: PanelGuarding {
    var isAvailable = true
    var classes: [UInt32: WindowClass] = [:]
    var focus: (cls: WindowClass, windowId: UInt32?) = (.standard, 7)
    var classified: [UInt32] = []
    var onPointerClassification: ((WindowRect, CGPoint) -> Void)?
    var onResize: ((pid_t, UInt32, CGRect, CGSize) -> CGSize?)?
    var unminimized: [pid_t] = []

    func classifyNow(windowId: UInt32, pid: pid_t) -> WindowClass {
        classified.append(windowId)
        return classes[windowId] ?? .standard
    }
    func classifyPointer(_ window: WindowRect, at point: CGPoint) -> WindowClass {
        onPointerClassification?(window, point)
        return classifyNow(windowId: window.id, pid: window.pid)
    }
    func focusVerdict(pid: pid_t) -> (cls: WindowClass, windowId: UInt32?) { focus }
    func unminimize(pid: pid_t) { unminimized.append(pid) }
    func resizeWindow(pid: pid_t, id: UInt32, lookup: WindowResizeLookup, expected: CGRect, requested: CGSize,
                      authorized: () -> Bool) -> CGSize? {
        guard authorized(), (classes[id] ?? .standard) == .standard else { return nil }
        if lookup == .focusedMain, focus.cls != .standard || focus.windowId != id { return nil }
        return onResize?(pid, id, expected, requested)
    }
}

final class FakeProbe: SystemProbe {
    var cursor: CGPoint? = CGPoint(x: 10, y: 10)
    var front: pid_t? = 900
    var idle: TimeInterval = 100
    var secure = false
    func cursorPosition() -> CGPoint? { cursor }
    func frontPid() -> pid_t? { front }
    func hidIdleSeconds() -> TimeInterval { idle }
    func secureInputEnabled() -> Bool { secure }
}

/// A router over fakes: one 640 x 480 target window (id 7, pid 500) at (100, 200), geometry id 1.
final class RouterHarness {
    let clock = ManualClock()
    let environment = FakeEnvironment()
    let panelGuard = FakeGuard()
    let backend = RecordingBackend()
    let queue = DispatchQueue(label: "dev.keyhole.test.input")
    var permitted = true
    var notes: [(NoteKind, NoteReason)] = []
    private let notesLock = NSLock()
    let router: InputRouter
    static let window = WindowRect(id: 7, pid: 500, layer: 0, rect: CGRect(x: 100, y: 200, width: 640, height: 480), cls: .standard)

    init(_ arguments: [String] = [], unguarded: Bool = false, takeover: TakeoverBackend? = nil, monitor: SideEffectMonitor? = nil,
         layout: LayoutMap = LayoutMap(tables: LayoutMap.usTables())) {
        let config = Fixtures.config(arguments + (unguarded ? ["--unsafe-no-panel-guard"] : []))
        environment.live = [RouterHarness.window]
        environment.geometries[1] = StageGeometry(stage: RouterHarness.window.rect, k: 2, windows: [RouterHarness.window])
        var permission: () -> Bool = { true }
        router = InputRouter(options: InputRouter.Options(config: config), environment: environment,
                             panelGuard: unguarded ? nil : panelGuard, background: backend, takeover: takeover, layout: layout,
                             monitor: monitor, permissions: { permission() }, clock: clock, queue: queue)
        permission = { [weak self] in self?.permitted ?? false }
        router.onNote = { [weak self] kind, why in
            guard let self else { return }
            self.notesLock.lock()
            self.notes.append((kind, why))
            self.notesLock.unlock()
        }
    }

    var reasons: [NoteReason] {
        notesLock.lock()
        defer { notesLock.unlock() }
        return notes.map(\.1)
    }

    /// Normalised coordinates of a window-local point of geometry 1.
    func at(_ x: Double, _ y: Double) -> (Double, Double) { (x / 640, y / 480) }

    @discardableResult
    func button(_ x: Double, _ y: Double, down: Bool, button: Int = 0, count: Int = 1, g: UInt32 = 1, mods: Mods = []) -> NoteReason? {
        let p = at(x, y)
        let result = router.submit(.button(g: g, x: p.0, y: p.1, button: button, down: down, count: count, mods: mods), from: "t")
        router.waitUntilIdle()
        return result
    }

    @discardableResult
    func key(_ vk: UInt16, down: Bool, mods: Mods = [], ch: Character? = nil, isRepeat: Bool = false) -> NoteReason? {
        let result = router.submit(.key(vk: vk, down: down, mods: mods, isRepeat: isRepeat, ch: ch), from: "t")
        router.waitUntilIdle()
        return result
    }
}

// MARK: Capabilities and the private bridge

final class CapabilityTableTests: XCTestCase {
    private let everything = Set(CapabilityTable.recipes.values.flatMap { $0 } + ["GetProcessForPID"])

    func testEverySymbolPresentMeansEveryCapability() {
        let table = CapabilityTable.compute(resolved: everything, authClassResponds: true, recordGetterAgrees: true)
        XCTAssertEqual(table.available, Set(InputCapability.allCases))
        XCTAssertEqual(table.lines.count, InputCapability.allCases.count)
        XCTAssertTrue(table.lines.allSatisfy { $0.hasSuffix(": available") })
    }

    func testOneMissingSymbolRemovesExactlyTheCapabilitiesThatNeedIt() {
        for (capability, symbols) in CapabilityTable.recipes {
            for symbol in symbols {
                var resolved = everything
                resolved.remove(symbol)
                let table = CapabilityTable.compute(resolved: resolved, authClassResponds: true, recordGetterAgrees: true)
                XCTAssertFalse(table.has(capability), "\(capability.rawValue) without \(symbol)")
                for (other, otherSymbols) in CapabilityTable.recipes where !otherSymbols.contains(symbol) {
                    // front.set also needs the focus-record recipe (it posts the make-key records).
                    if other == .frontSet, capability == .bgFocusRecord { continue }
                    XCTAssertTrue(table.has(other), "\(other.rawValue) must survive the loss of \(symbol)")
                }
            }
        }
    }

    func testTheEnvelopeNeedsTheClassAndTheRecordAgreement() {
        XCTAssertFalse(CapabilityTable.compute(resolved: everything, authClassResponds: false, recordGetterAgrees: true).has(.bgAuthEnvelope))
        XCTAssertFalse(CapabilityTable.compute(resolved: everything, authClassResponds: true, recordGetterAgrees: false).has(.bgAuthEnvelope))
    }

    func testFrontReadNeedsAWayFromPidToPSN() {
        var resolved = everything
        resolved.remove("GetProcessForPID")
        XCTAssertTrue(CapabilityTable.compute(resolved: resolved, authClassResponds: true, recordGetterAgrees: true).has(.frontRead),
                      "the window-owner route is enough")
        resolved.remove("SLSGetConnectionPSN")
        XCTAssertFalse(CapabilityTable.compute(resolved: resolved, authClassResponds: true, recordGetterAgrees: true).has(.frontRead))
    }

    func testNothingResolvedMeansNothingAvailableAndEveryCallDeclines() {
        let skylight = SkyLight(resolver: { _ in nil })
        XCTAssertTrue(skylight.capabilities.available.isEmpty)
        XCTAssertTrue(skylight.capabilities.lines.allSatisfy { $0.contains("unavailable -> ") })
        let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)!
        XCTAssertFalse(skylight.postToPid(1, event))
        XCTAssertFalse(skylight.attachAuthEnvelope(event, pid: 1))
        XCTAssertFalse(skylight.setWindowLocation(event, .zero))
        XCTAssertFalse(skylight.postRecord(EventFactory.focusRecord(windowId: 1, focus: true), toWindow: 1))
        XCTAssertFalse(skylight.setFront(windowId: 1))
        XCTAssertNil(skylight.frontPSN())
        XCTAssertNil(skylight.psn(ofWindow: 1))
    }

    /// Tier 1 "record-getter agreement": on this Mac, when the getter resolves, its copy of the
    /// record and the structure read agree for events of several kinds (built here, never posted).
    func testTheRecordGetterAgreesWithTheStructureReadOnThisSystem() throws {
        let skylight = SkyLight.shared
        guard skylight.resolved.contains("SLEventGetEventRecord") else { throw XCTSkip("SLEventGetEventRecord does not resolve here") }
        guard skylight.recordGetterAgrees else {
            // Allowed: the capability is then off and typed keys go without the envelope.
            XCTAssertFalse(skylight.capabilities.has(.bgAuthEnvelope))
            return
        }
        let key = CGEvent(keyboardEventSource: nil, virtualKey: 12, keyDown: true)!
        let record = try XCTUnwrap(SkyLight.recordByLayout(key))
        XCTAssertGreaterThanOrEqual(malloc_size(record), SkyLight.recordSize)
        XCTAssertEqual(record.loadUnaligned(fromByteOffset: 4, as: UInt32.self), UInt32(SkyLight.recordSize))
        // The record of a key-down event says so: type 10 at offset 8.
        XCTAssertEqual(record.loadUnaligned(fromByteOffset: 8, as: UInt32.self), CGEventType.keyDown.rawValue)
    }
}

// MARK: Event construction

final class EventFactoryTests: XCTestCase {
    private let factory = EventFactory(skylight: SkyLight(resolver: { _ in nil }))
    private let pointer = ResolvedPointer(pid: 4321, windowId: 77, windowRect: CGRect(x: 100, y: 200, width: 640, height: 480),
                                          global: CGPoint(x: 150, y: 260), local: CGPoint(x: 50, y: 60))

    func testAMouseDownCarriesEveryStamp() throws {
        let flags: CGEventFlags = [.maskShift]
        let built = try XCTUnwrap(factory.mouse(.mouseDown, at: pointer, button: .left, clickState: 2, flags: flags, clickGroup: 99))
        let e = built.event
        XCTAssertEqual(e.type, .leftMouseDown)
        XCTAssertEqual(e.location, pointer.global)
        XCTAssertEqual(e.flags.intersection([.maskShift, .maskCommand, .maskControl, .maskAlternate]), flags)
        XCTAssertEqual(e.getIntegerValueField(.mouseEventClickState), 2)
        XCTAssertEqual(e.getIntegerValueField(.mouseEventButtonNumber), 0)
        XCTAssertEqual(e.getIntegerValueField(.eventTargetUnixProcessID), 4321)
        XCTAssertEqual(e.getIntegerValueField(.eventSourceUserData), EventFactory.marker)
        XCTAssertEqual(EventFactory.marker, 0x4B45_5948)
        XCTAssertEqual(e.getIntegerValueField(.mouseEventWindowUnderMousePointer), 77)
        XCTAssertEqual(e.getIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent), 77)
        XCTAssertEqual(e.getIntegerValueField(CGEventField(rawValue: 51)!), 77, "the window number AppKit reads")
        XCTAssertEqual(e.getIntegerValueField(CGEventField(rawValue: 58)!), 99, "the click group")
        XCTAssertEqual(built.info.kind, .mouseDown)
        XCTAssertEqual(built.info.windowId, 77)
        XCTAssertEqual(built.info.local, pointer.local)
        XCTAssertEqual(built.info.clickState, 2)
    }

    func testButtonsMovesAndTheChromiumSubtype() throws {
        let right = try XCTUnwrap(factory.mouse(.mouseUp, at: pointer, button: .right, clickState: 1, flags: [], clickGroup: 1))
        XCTAssertEqual(right.event.type, .rightMouseUp)
        XCTAssertEqual(right.event.getIntegerValueField(.mouseEventButtonNumber), 1)
        let move = try XCTUnwrap(factory.mouse(.mouseMoved, at: pointer, button: .left, clickState: 0, flags: [], clickGroup: 1, subtype: 3))
        XCTAssertEqual(move.event.type, .mouseMoved)
        XCTAssertEqual(move.event.getIntegerValueField(.mouseEventSubtype), 3)
        XCTAssertEqual(move.info.subtype, 3)
        let drag = try XCTUnwrap(factory.mouse(.mouseDragged, at: pointer, button: .left, clickState: 1, flags: [], clickGroup: 1))
        XCTAssertEqual(drag.event.type, .leftMouseDragged)
        XCTAssertNil(factory.mouse(.keyDown, at: pointer, button: .left, clickState: 1, flags: [], clickGroup: 1))
    }

    func testAModifierThatIsPhysicallyHeldIsNotInherited() throws {
        // Flags are set explicitly, also to "none".
        let built = try XCTUnwrap(factory.mouse(.mouseDown, at: pointer, button: .left, clickState: 1, flags: [], clickGroup: 1))
        XCTAssertTrue(built.event.flags.intersection([.maskShift, .maskCommand, .maskControl, .maskAlternate]).isEmpty)
        XCTAssertEqual(built.info.flags, 0)
    }

    func testAScrollEventHasItsOwnLocationAndPixelDeltas() throws {
        let built = try XCTUnwrap(factory.scroll(at: pointer, dx: -3, dy: 40, flags: []))
        XCTAssertEqual(built.event.type, .scrollWheel)
        XCTAssertEqual(built.event.location, pointer.global, "not the real cursor position")
        XCTAssertEqual(built.event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1), 40)
        XCTAssertEqual(built.event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2), -3)
        XCTAssertEqual(built.event.getIntegerValueField(.eventTargetUnixProcessID), 4321)
        XCTAssertEqual(built.event.getIntegerValueField(.eventSourceUserData), EventFactory.marker)
        // The window-under-pointer fields are written as the design says, but a scroll event does
        // not keep them on this system (they read back as 0), so only the description is checked.
        XCTAssertEqual(built.info.windowId, 77)
        XCTAssertEqual(built.info.dy, 40)
        XCTAssertEqual(built.info.dx, -3)
    }

    func testKeysCarryExplicitFlagsAndTheRepeatBit() throws {
        let down = try XCTUnwrap(factory.key(vk: 35, down: true, flags: [.maskCommand, .maskShift], isRepeat: true, pid: 9))
        XCTAssertEqual(down.event.type, .keyDown)
        XCTAssertEqual(down.event.getIntegerValueField(.keyboardEventKeycode), 35)
        XCTAssertEqual(down.event.getIntegerValueField(.keyboardEventAutorepeat), 1)
        XCTAssertEqual(down.event.flags.intersection([.maskShift, .maskCommand, .maskControl, .maskAlternate]), [.maskCommand, .maskShift])
        XCTAssertEqual(down.event.getIntegerValueField(.eventSourceUserData), EventFactory.marker)
        let up = try XCTUnwrap(factory.key(vk: 35, down: false, flags: [], isRepeat: true, pid: 9))
        XCTAssertEqual(up.event.type, .keyUp)
        XCTAssertEqual(up.event.getIntegerValueField(.keyboardEventAutorepeat), 0)
        XCTAssertFalse(up.info.isRepeat)
    }

    func testTextIsKeyCodeZeroWithTheUnicodeString() throws {
        let units = Array("世界👍🏽".utf16)
        let built = try XCTUnwrap(factory.text(chunk: units, down: true, pid: 9))
        XCTAssertEqual(built.event.getIntegerValueField(.keyboardEventKeycode), 0)
        XCTAssertTrue(built.event.flags.intersection([.maskShift, .maskCommand, .maskControl, .maskAlternate]).isEmpty)
        var length = 0
        var buffer = [UniChar](repeating: 0, count: 32)
        built.event.keyboardGetUnicodeString(maxStringLength: 32, actualStringLength: &length, unicodeString: &buffer)
        XCTAssertEqual(Array(buffer[0..<length]), units)
        XCTAssertEqual(built.info.units, units)
        XCTAssertNil(factory.text(chunk: [], down: true, pid: 9))
    }

    func testHIDEventsCarryNoPidAndNoWindowStamp() throws {
        let built = try XCTUnwrap(factory.hidMouse(.mouseDown, at: CGPoint(x: 5, y: 6), button: .left, clickState: 1, flags: []))
        XCTAssertEqual(built.event.getIntegerValueField(.eventTargetUnixProcessID), 0)
        XCTAssertEqual(built.event.getIntegerValueField(.eventSourceUserData), EventFactory.marker)
        XCTAssertNil(built.info.windowId)
        let scroll = try XCTUnwrap(factory.hidScroll(at: CGPoint(x: 5, y: 6), dx: 1, dy: 2, flags: []))
        XCTAssertEqual(scroll.event.location, CGPoint(x: 5, y: 6))
    }

    func testTheFocusRecordBytes() {
        let focus = EventFactory.focusRecord(windowId: 0x0102_0304, focus: true)
        XCTAssertEqual(focus.count, 0xF8)
        XCTAssertEqual(focus[0x04], 0xF8)
        XCTAssertEqual(focus[0x08], 0x0D)
        XCTAssertEqual(focus[0x8A], 0x01)
        XCTAssertEqual(Array(focus[0x3C..<0x40]), [0x04, 0x03, 0x02, 0x01], "window id, little endian")
        let defocus = EventFactory.focusRecord(windowId: 0x0102_0304, focus: false)
        XCTAssertEqual(defocus[0x8A], 0x02)
        var rest = focus
        for i in [0x04, 0x08, 0x8A, 0x3C, 0x3D, 0x3E, 0x3F] { rest[i] = 0 }
        XCTAssertTrue(rest.allSatisfy { $0 == 0 }, "every other byte is zero")
    }

    func testTheMakeKeyRecords() {
        let records = EventFactory.makeKeyRecords(windowId: 9)
        XCTAssertEqual(records.count, 2)
        XCTAssertEqual(records[0][0x08], 0x01)
        XCTAssertEqual(records[1][0x08], 0x02)
        for record in records {
            XCTAssertEqual(record.count, 0xF8)
            XCTAssertEqual(record[0x04], 0xF8)
            XCTAssertEqual(record[0x3A], 0x10)
            XCTAssertEqual(record[0x3C], 9)
            for offset in [0x14, 0x1C, 0x24, 0x2C] {
                XCTAssertEqual(Array(record[offset..<offset + 4]), [0x80, 0x84, 0x2E, 0xC1])
            }
        }
    }
}

// MARK: Background backend

final class BackgroundBackendTests: XCTestCase {
    private let pointer = ResolvedPointer(pid: 500, windowId: 7, windowRect: CGRect(x: 100, y: 200, width: 640, height: 480),
                                          global: CGPoint(x: 150, y: 260), local: CGPoint(x: 50, y: 60))

    private func make(_ options: BackgroundBackend.Options = .init(), focus: Bool = true)
        -> (BackgroundBackend, RecordingPoster, ManualClock, () -> [TimeInterval]) {
        let poster = RecordingPoster()
        let clock = ManualClock()
        var sleeps: [TimeInterval] = []
        let sleeper: Sleeper = { seconds in
            sleeps.append(seconds)
            clock.advance(by: seconds)
        }
        let session = FocusSession(poster: poster, clock: clock, enabled: focus, sleeper: sleeper)
        let backend = BackgroundBackend(poster: poster, factory: EventFactory(skylight: nil), focus: session, options: options,
                                        clock: clock, sleeper: sleeper)
        return (backend, poster, clock, { sleeps })
    }

    func testTheAppKitClickRecipe() throws {
        let (backend, poster, _, sleeps) = make()
        try backend.press(pointer, button: .left, down: true, count: 1, flags: [])
        try backend.press(pointer, button: .left, down: false, count: 1, flags: [])
        XCTAssertEqual(poster.entries.first, .record(focus: true, windowId: 7))
        XCTAssertEqual(poster.events.map(\.kind), [.mouseMoved, .mouseDown, .mouseUp])
        XCTAssertTrue(poster.events.allSatisfy { $0.pid == 500 && $0.windowId == 7 && $0.local == CGPoint(x: 50, y: 60) })
        XCTAssertEqual(poster.events.map(\.clickState), [0, 1, 1])
        // 15 ms after the primer, and the up at least 28 ms after the down.
        XCTAssertEqual(sleeps(), [0.015, 0.028])
        XCTAssertEqual(backend.id, .bgSkyLight)
    }

    func testScopedChromiumClickNeverPrimesOutsideTheWindowOrChangesFocus() throws {
        let (backend, poster, _, sleeps) = make(.init(recipe: .chromium, primer: true))
        XCTAssertThrowsError(try backend.postPreview(.click(count: 1), at: pointer, check: { .notController }))
        XCTAssertTrue(poster.entries.isEmpty)
        try backend.postPreview(.click(count: 1), at: pointer, check: { nil })
        XCTAssertEqual(poster.entries.count, 2)
        XCTAssertEqual(poster.events.map(\.kind), [.mouseDown, .mouseUp])
        XCTAssertTrue(poster.events.allSatisfy { $0.pid == 500 && $0.windowId == 7 && $0.local == pointer.local })
        XCTAssertEqual(sleeps(), [BackgroundBackend.clickGap])
    }

    func testAnUpThatComesLateIsNotDelayed() throws {
        let (backend, _, clock, sleeps) = make()
        try backend.press(pointer, button: .left, down: true, count: 1, flags: [])
        clock.advance(by: 0.5)
        try backend.press(pointer, button: .left, down: false, count: 1, flags: [])
        XCTAssertEqual(sleeps(), [0.015])
    }

    func testAMultiClickKeepsItsClickGroupAndTheCountIsCappedAtThree() throws {
        let (backend, poster, _, _) = make(.init(primer: false))
        for n in [1, 2, 9] {
            try backend.press(pointer, button: .left, down: true, count: n, flags: [])
            try backend.press(pointer, button: .left, down: false, count: n, flags: [])
        }
        XCTAssertEqual(poster.events.map(\.kind), [.mouseDown, .mouseUp, .mouseDown, .mouseUp, .mouseDown, .mouseUp], "no primer")
        XCTAssertEqual(poster.events.compactMap(\.clickState), [1, 1, 2, 2, 3, 3])
    }

    func testTheChromiumRecipe() throws {
        let (backend, poster, _, sleeps) = make(.init(recipe: .chromium))
        try backend.press(pointer, button: .left, down: true, count: 1, flags: [])
        let events = poster.events
        XCTAssertEqual(events.map(\.kind), [.mouseMoved, .mouseDown, .mouseUp, .mouseDown])
        XCTAssertTrue(events.allSatisfy { $0.subtype == 3 })
        // The off-window primer click.
        XCTAssertEqual(events[1].global, CGPoint(x: -1, y: -1))
        XCTAssertEqual(events[2].global, CGPoint(x: -1, y: -1))
        XCTAssertEqual(events[3].global, pointer.global)
        XCTAssertEqual(sleeps(), [0.015, 0.1])
        // The second click of a double click has no primer click.
        poster.removeAll()
        try backend.press(pointer, button: .left, down: true, count: 2, flags: [])
        XCTAssertEqual(poster.events.map(\.kind), [.mouseMoved, .mouseDown])
    }

    func testPopupItemClicksKeepOwnerFocusAndStayInsideTheMenu() throws {
        let menu = WindowRect(id: 8, pid: pointer.pid, layer: 101,
                              rect: CGRect(x: 375, y: 470, width: 200, height: 180), cls: .popup)
        let item = ResolvedPointer(try StageGeometry.reanchor(windowId: menu.id, local: CGPoint(x: 34, y: 78),
                                                              live: [menu]).get())
        for recipe in [TargetProfile.Recipe.appkit, .chromium] {
            let (backend, poster, clock, _) = make(.init(recipe: recipe))
            try backend.press(pointer, button: .right, down: true, count: 1, flags: [])
            try backend.press(pointer, button: .right, down: false, count: 1, flags: [])
            XCTAssertEqual(poster.entries.first, .record(focus: true, windowId: pointer.windowId))
            poster.removeAll()

            try backend.press(item, button: .left, down: true, count: 1, flags: [])
            try backend.press(item, button: .left, down: false, count: 1, flags: [])
            let events = poster.events
            XCTAssertEqual(poster.entries, events.map { .pid($0, auth: false) })
            XCTAssertEqual(events.map(\.kind), [.mouseMoved, .mouseDown, .mouseUp])
            XCTAssertTrue(events.allSatisfy { $0.windowId == menu.id && $0.pid == menu.pid &&
                $0.global == CGPoint(x: 409, y: 548) && $0.local == CGPoint(x: 34, y: 78) })

            clock.advance(by: FocusSession.idleSeconds + 1)
            backend.idle()
            XCTAssertEqual(poster.entries.last, .record(focus: false, windowId: pointer.windowId))
        }
    }

    func testOnlyTypedKeysAskForTheEnvelope() throws {
        let (backend, poster, _, _) = make()
        try backend.key(vk: 0, down: true, flags: [], route: KeyRoute(pid: 500, windowId: 7, kind: .typed), repeat: false)
        try backend.key(vk: 0, down: true, flags: [.maskCommand], route: KeyRoute(pid: 500, windowId: 7, kind: .menuShortcut), repeat: false)
        let auth = poster.entries.compactMap { entry -> Bool? in
            if case .pid(_, let auth) = entry { return auth }
            return nil
        }
        XCTAssertEqual(auth, [true, false])
        let (plain, plainPoster, _, _) = make(.init(authEnvelope: false))
        try plain.key(vk: 0, down: true, flags: [], route: KeyRoute(pid: 500, windowId: nil, kind: .typed), repeat: false)
        XCTAssertEqual(plainPoster.entries, [.pid(plainPoster.events[0], auth: false)], "no window known: no focus record either")
    }

    func testTextIsADownAndAnUpPerChunkWithASmallGap() throws {
        let (backend, poster, _, sleeps) = make()
        try backend.text(chunk: Array("你好".utf16), route: KeyRoute(pid: 500, windowId: 7, kind: .typed))
        XCTAssertEqual(poster.events.map(\.kind), [.text, .text])
        XCTAssertEqual(poster.events[0].units, Array("你好".utf16))
        XCTAssertEqual(sleeps(), [0.002, 0.002])
    }

    func testDragIsRefusedWhereTheProfileSaysSo() throws {
        let (backend, _, _, _) = make(.init(drag: false))
        XCTAssertFalse(backend.supportsDrag)
        XCTAssertThrowsError(try backend.drag(pointer, button: .left, flags: [])) { error in
            XCTAssertEqual((error as? BackendRefusal)?.reason, .dragUnsupported)
        }
        XCTAssertEqual(BackgroundBackend.Options(target: .defaults(for: .chromium), host: HostProfile()).drag, false)
        XCTAssertEqual(BackgroundBackend.Options(target: .defaults(for: .chromium), host: HostProfile()).recipe, .chromium)
        var host = HostProfile()
        host.primerMoveLeaksCursor = true
        host.authEnvelopeOK = false
        let options = BackgroundBackend.Options(target: .defaults(for: .appkit), host: host)
        XCTAssertFalse(options.primer)
        XCTAssertFalse(options.authEnvelope)
    }

    func testTheFocusSession() {
        let poster = RecordingPoster()
        let clock = ManualClock()
        var sleeps: [TimeInterval] = []
        let session = FocusSession(poster: poster, clock: clock, enabled: true, sleeper: { sleeps.append($0) })
        session.ensureFocus(windowId: 7)
        session.ensureFocus(windowId: 7)
        XCTAssertEqual(poster.entries, [.record(focus: true, windowId: 7)], "once per window")
        session.ensureFocus(windowId: 8)
        XCTAssertEqual(poster.entries, [.record(focus: true, windowId: 7), .record(focus: false, windowId: 7), .record(focus: true, windowId: 8)])
        XCTAssertEqual(sleeps, [0.04])
        clock.advance(by: 4.9)
        session.idle()
        XCTAssertEqual(poster.entries.count, 3)
        session.touch()
        clock.advance(by: 4.9)
        session.idle()
        XCTAssertEqual(poster.entries.count, 3, "a delivered event keeps the burst alive")
        clock.advance(by: 0.2)
        session.idle()
        XCTAssertEqual(poster.entries.last, .record(focus: false, windowId: 8), "defocus after 5 s of silence")
        XCTAssertNil(session.focusedWindow)

        let off = RecordingPoster()
        let disabled = FocusSession(poster: off, clock: clock, enabled: false)
        disabled.ensureFocus(windowId: 7)
        XCTAssertTrue(off.entries.isEmpty, "without the capability no record is posted")
    }
}

// MARK: Layout

final class LayoutMapTests: XCTestCase {
    func testTablesAreBuiltFromATranslation() {
        // An AZERTY-like corner: key 12 (US q) types "a", key 0 (US a) types "q", digits need Shift.
        let tables = LayoutMap.build(keys: [0, 12, 18]) { vk, shift in
            switch (vk, shift) {
            case (0, false): return "q"
            case (12, false): return "a"
            case (18, false): return "&"
            case (18, true): return "1"
            case (0, true): return "Q"
            case (12, true): return "A"
            default: return nil
            }
        }
        let map = LayoutMap(tables: tables)
        XCTAssertEqual(map.keyCode(for: "a"), LayoutMap.Entry(vk: 12, shift: false))
        XCTAssertEqual(map.keyCode(for: "q"), LayoutMap.Entry(vk: 0, shift: false))
        XCTAssertEqual(map.keyCode(for: "1"), LayoutMap.Entry(vk: 18, shift: true))
        XCTAssertEqual(map.keyCode(for: "&"), LayoutMap.Entry(vk: 18, shift: false))
        XCTAssertEqual(map.character(for: 12), "a")
        XCTAssertEqual(map.character(for: 18, shift: true), "1")
    }

    func testTheUSTables() {
        let map = LayoutMap(tables: LayoutMap.usTables())
        XCTAssertEqual(map.keyCode(for: "a"), LayoutMap.Entry(vk: 0, shift: false))
        XCTAssertEqual(map.keyCode(for: "!"), LayoutMap.Entry(vk: 18, shift: true))
        XCTAssertEqual(map.character(for: 35), "p")
        XCTAssertNil(map.character(for: VK.return))
        XCTAssertNil(map.keyCode(for: "世"))
    }

    func testResolveKey() {
        let us = LayoutMap(tables: LayoutMap.usTables())
        // With `ch`: the character decides the key code, whatever position the browser reported.
        let a = InputRouter.resolveKey(vk: 12, ch: "a", mods: [], layout: us)
        XCTAssertEqual(a.intent, KeyIntent(key: .char("a"), mods: []))
        XCTAssertEqual(a.vk, 0)
        XCTAssertEqual(a.flags, [])
        // A character that needs Shift on the Mac's layout gets it in the event, not in the intent.
        let bang = InputRouter.resolveKey(vk: 18, ch: "!", mods: [], layout: us)
        XCTAssertEqual(bang.intent, KeyIntent(key: .char("!"), mods: []))
        XCTAssertEqual(bang.vk, 18)
        XCTAssertTrue(bang.flags.contains(.shift))
        // Without `ch`: the character the key types here, or the named key.
        let p = InputRouter.resolveKey(vk: 35, ch: nil, mods: [.command, .shift], layout: us)
        XCTAssertEqual(p.intent, KeyIntent(key: .char("p"), mods: [.command, .shift]))
        XCTAssertTrue(p.flags.contains(.command) && p.flags.contains(.shift))
        let enter = InputRouter.resolveKey(vk: VK.return, ch: nil, mods: [], layout: us)
        XCTAssertEqual(enter.intent.key, .named(VK.return))
        let left = InputRouter.resolveKey(vk: VK.left, ch: nil, mods: [], layout: us)
        XCTAssertEqual(left.intent.key, .named(VK.left))
        XCTAssertEqual(left.flags, cgFlags(mods: [], vk: VK.left), "arrows carry the Fn and numeric-pad bits")
        // A character the Mac's layout cannot type keeps the reported key code.
        let unknown = InputRouter.resolveKey(vk: 40, ch: "ж", mods: [], layout: us)
        XCTAssertEqual(unknown.vk, 40)
        XCTAssertEqual(unknown.intent.key, .char("ж"))
    }

    func testTheLiveLayoutCanBeLoaded() {
        // Reads the current keyboard layout (main thread); never fails, falls back to US.
        let map = LayoutMap()
        map.reload()
        XCTAssertNotNil(map.keyCode(for: "a") ?? map.keyCode(for: "q"))
    }

    func testWheelDeltasAreNegated() {
        XCTAssertEqual(InputRouter.cgWheel(40), -40)
        XCTAssertEqual(InputRouter.cgWheel(-3), 3)
        XCTAssertEqual(InputRouter.cgWheel(Int.min), Int32.max)
    }
}

// MARK: Panel guard rules

final class PanelRulesTests: XCTestCase {
    private func window(_ children: [AXNode] = [], subrole: String? = "AXStandardWindow", identifier: String? = nil) -> AXNode {
        AXNode(role: "AXWindow", subrole: subrole, identifier: identifier, children: children)
    }

    func testFilePanelsAreRecognisedByIdentifierSubroleAndShape() {
        XCTAssertEqual(PanelRules.classify(window(identifier: "open-panel")), .filePanel)
        XCTAssertEqual(PanelRules.classify(window(identifier: "save-panel")), .filePanel)
        XCTAssertEqual(PanelRules.classify(window(subrole: "AXSystemDialog")), .filePanel)
        let browser = AXNode(role: "AXSplitGroup", children: [AXNode(role: "AXScrollArea", children: [AXNode(role: "AXOutline")])])
        let field = AXNode(role: "AXGroup", children: [AXNode(role: "AXTextField")])
        XCTAssertEqual(PanelRules.classify(window([browser, field])), .filePanel)
        XCTAssertEqual(PanelRules.classify(window([browser])), .standard, "a list alone is an ordinary window")
        XCTAssertEqual(PanelRules.classify(window([field])), .standard)
    }

    func testASheetThatIsAFilePanelBlocksItsWindow() {
        let sheet = AXNode(role: "AXSheet", identifier: "save-panel")
        XCTAssertEqual(PanelRules.classify(window([sheet])), .filePanel)
        XCTAssertEqual(PanelRules.classify(window([AXNode(role: "AXSheet")])), .standard)
    }

    func testUnlistedMenusRequireHealthyEnumerationAndNoProtectedWindow() {
        func allows(layer: Int = 101, windows: [WindowClass]? = [.standard], service: Bool = false, menuHit: Bool = false) -> Bool {
            PanelRules.allowsUnlistedMenu(layer: layer, panelServiceActive: service, listedWindows: windows,
                                          operable: { $0.allowsPointer }, menuAtPoint: { menuHit })
        }
        XCTAssertTrue(allows())
        XCTAssertFalse(allows(layer: 3))
        XCTAssertTrue(allows(layer: 3, menuHit: true))
        XCTAssertFalse(allows(windows: nil, menuHit: true))
        XCTAssertFalse(allows(windows: []))
        XCTAssertFalse(allows(windows: [.standard, .filePanel], menuHit: true))
        XCTAssertFalse(allows(windows: [.unknown]))
        XCTAssertFalse(allows(service: true, menuHit: true))
    }

    func testAXMenuHitMustBelongToTheClickedWindowAndProcess() {
        typealias Item = (pid: pid_t, role: String, id: UInt32?, protected: Bool)
        func matches(_ items: [Item]) -> Bool {
            PanelRules.matchesMenuHit(0, pid: 500, windowId: 8, read: { items[$0] },
                                      parent: { $0 + 1 < items.count ? $0 + 1 : nil })
        }
        XCTAssertTrue(matches([(500, "AXStaticText", nil, false), (500, "AXMenuItem", nil, false), (500, "AXMenu", 8, false)]))
        XCTAssertTrue(matches([(500, "AXMenu", 8, false), (500, "AXWindow", 7, false)]))
        XCTAssertFalse(matches([(500, "AXMenuItem", nil, false), (500, "AXWindow", 7, false)]))
        XCTAssertFalse(matches([(501, "AXMenuItem", 8, false)]))
        XCTAssertFalse(matches([(500, "AXMenuItem", 8, false), (500, "AXWindow", 7, true)]))
        XCTAssertFalse(matches([(500, "AXMenuItem", 8, false), (500, "AXSheet", 7, false)]))
        XCTAssertFalse(matches([(500, "AXMenuItem", 8, false), (500, "AXMenuBar", nil, false)]))
        XCTAssertFalse(matches([(500, "AXButton", 8, false)]))
        XCTAssertFalse(matches(Array(repeating: (500, "AXGroup", nil, false), count: PanelRules.maxDepth + 1)
                               + [(500, "AXMenu", 8, false)]))
    }

    func testOtherRoles() {
        XCTAssertEqual(PanelRules.classify(AXNode(role: "AXMenu")), .popup)
        XCTAssertEqual(PanelRules.classify(AXNode(role: "AXPopover")), .popup)
        XCTAssertEqual(PanelRules.classify(AXNode(role: "AXSheet")), .standard)
        XCTAssertEqual(PanelRules.classify(AXNode(role: "AXSomethingNew")), .unknown)
        XCTAssertEqual(PanelRules.classify(AXNode(role: "")), .unknown)
    }

    func testTheSearchIsBounded() {
        // A text field below depth 6 is not found.
        var deep = AXNode(role: "AXTextField")
        for _ in 0..<7 { deep = AXNode(role: "AXGroup", children: [deep]) }
        XCTAssertFalse(PanelRules.isFilePanel(window([AXNode(role: "AXBrowser"), deep])))
        // Nor one behind more than 400 nodes.
        let crowd = (0..<450).map { _ in AXNode(role: "AXGroup") }
        XCTAssertFalse(PanelRules.isFilePanel(window(crowd + [AXNode(role: "AXBrowser"), AXNode(role: "AXTextField")])))
        XCTAssertTrue(PanelRules.isFilePanel(window([AXNode(role: "AXBrowser"), AXNode(role: "AXTextField")] + crowd)))
    }

    func testTheAdmissionTableFailsClosed() {
        var table = AdmissionTable()
        XCTAssertNil(table.verdict(5, panelServiceSince: nil), "never seen: unknown")
        XCTAssertTrue(table.seen(5, now: 10), "a new id starts a classification")
        XCTAssertFalse(table.seen(5, now: 10.1), "one at a time")
        XCTAssertNil(table.verdict(5, panelServiceSince: nil), "seen but not classified: unknown")
        table.record(5, verdict: .standard, now: 10.2)
        XCTAssertEqual(table.verdict(5, panelServiceSince: nil), .standard)
        XCTAssertFalse(table.seen(5, now: 11), "a verdict is kept")
    }

    func testAFailedClassificationIsRetriedAfterHalfASecond() {
        var table = AdmissionTable()
        XCTAssertTrue(table.seen(5, now: 10))
        table.record(5, verdict: nil, now: 10.1)
        XCTAssertFalse(table.seen(5, now: 10.3))
        XCTAssertTrue(table.seen(5, now: 10.5))
        XCTAssertFalse(table.seen(5, now: 10.6), "the retry is running")
    }

    func testThePanelServiceHoldsNewWindowsUnknown() {
        var table = AdmissionTable()
        _ = table.seen(1, now: 10)
        table.record(1, verdict: .standard, now: 10)
        _ = table.seen(2, now: 20)
        table.record(2, verdict: .standard, now: 20)
        // The service started at 15: window 2 appeared after it and is held, whatever AX said.
        XCTAssertEqual(table.verdict(1, panelServiceSince: 15), .standard)
        XCTAssertNil(table.verdict(2, panelServiceSince: 15))
        XCTAssertEqual(table.verdict(2, panelServiceSince: nil), .standard)
    }

    func testWindowsThatLeftTheScreenAreForgotten() {
        var table = AdmissionTable()
        _ = table.seen(1, now: 10)
        _ = table.seen(2, now: 10)
        _ = table.seen(2, now: 12.5)
        table.prune(now: 12.5)
        XCTAssertEqual(table.count, 1)
        XCTAssertTrue(table.seen(1, now: 13), "a window id that comes back is classified again")
    }

    func testAGuardWithoutAccessibilityIsUnavailableAndDoesNotMaskAnything() {
        let panelGuard = PanelGuard(clock: ManualClock(), trusted: { false })
        XCTAssertFalse(panelGuard.isAvailable)
        // Capture: nothing is masked (all input is off anyway). Input: every verdict is "unknown".
        XCTAssertEqual(panelGuard.verdict(windowId: 1, pid: 1, layer: 0), .standard)
        XCTAssertEqual(panelGuard.classifyNow(windowId: 1, pid: 1), .unknown)
        XCTAssertEqual(panelGuard.focusVerdict(pid: 1).cls, .unknown)
        XCTAssertEqual(panelGuard.insertText("x", pid: 1), .blockedWindow)
    }
}

// MARK: Gate A

final class InputGateTests: XCTestCase {
    private func state(session: HostSessionState = .ok, target: TargetState = .visible, permitted: Bool = true,
                       guardAvailable: Bool = true, paused: Bool = false) -> InputGateState {
        InputGateState(session: session, target: target, permitted: permitted, guardAvailable: guardAvailable, paused: paused)
    }

    func testRefusals() {
        XCTAssertNil(InputGate.refusal(state()))
        XCTAssertEqual(InputGate.refusal(state(paused: true)), .viewOnly)
        XCTAssertEqual(InputGate.refusal(state(permitted: false)), .noPermission)
        XCTAssertEqual(InputGate.refusal(state(guardAvailable: false)), .blockedWindow)
        XCTAssertEqual(InputGate.refusal(state(session: .locked)), .locked)
        XCTAssertEqual(InputGate.refusal(state(target: .hidden)), .outsideTarget)
        XCTAssertEqual(InputGate.refusal(state(target: .notRunning)), .outsideTarget)
        // The owner's pause wins over everything else.
        XCTAssertEqual(InputGate.refusal(state(session: .locked, permitted: false, paused: true)), .viewOnly)
    }

    func testTheStateShownToClients() {
        XCTAssertEqual(InputGate.inputState(state()), .on)
        XCTAssertEqual(InputGate.inputState(state(paused: true)), .paused)
        XCTAssertEqual(InputGate.inputState(state(permitted: false)), .noPermission)
        XCTAssertEqual(InputGate.inputState(state(guardAvailable: false)), .noPanelGuard)
        XCTAssertEqual(InputGate.inputState(state(session: .locked)), .on, "the lock is reported through state.session")
    }
}

// MARK: Router

final class InputRouterTests: XCTestCase {
    func testAClickIsResolvedAgainstTheLiveWindowAndDelivered() {
        let h = RouterHarness()
        XCTAssertNil(h.button(50, 60, down: true))
        XCTAssertNil(h.button(50, 60, down: false))
        XCTAssertEqual(h.backend.calls, [
            .press(window: 7, global: CGPoint(x: 150, y: 260), local: CGPoint(x: 50, y: 60), button: .left, down: true, count: 1, flags: 0),
            .press(window: 7, global: CGPoint(x: 150, y: 260), local: CGPoint(x: 50, y: 60), button: .left, down: false, count: 1, flags: 0),
        ])
        XCTAssertEqual(h.panelGuard.classified, [7], "the window is classified at the moment of the click")
        XCTAssertGreaterThanOrEqual(h.environment.snapshots, 1, "a fresh window list per button down")
        XCTAssertTrue(h.reasons.isEmpty)
        XCTAssertEqual(h.router.stats.delivered, 2)
    }

    func testAWindowThatMovedSinceTheFrameIsFollowed() {
        let h = RouterHarness()
        h.environment.live = [WindowRect(id: 7, pid: 500, layer: 0, rect: CGRect(x: 300, y: 250, width: 640, height: 480), cls: .standard)]
        h.button(50, 60, down: true)
        XCTAssertEqual(h.backend.calls, [.press(window: 7, global: CGPoint(x: 350, y: 310), local: CGPoint(x: 50, y: 60),
                                                button: .left, down: true, count: 1, flags: 0)])
    }

    func testAnUnknownGeometryIsStaleAndAsksForARefresh() {
        let h = RouterHarness()
        XCTAssertNil(h.button(50, 60, down: true, g: 99), "accepted at arrival; the refusal comes from the input queue")
        XCTAssertEqual(h.reasons, [.staleGeom])
        XCTAssertEqual(h.environment.refreshes, 1)
        XCTAssertTrue(h.backend.calls.isEmpty)
    }

    func testAWindowThatIsGoneOrCoveredByAnotherTargetWindowIsStale() {
        let h = RouterHarness()
        h.environment.live = []
        h.button(50, 60, down: true)
        XCTAssertEqual(h.reasons, [.staleGeom])
        // A popup of the target opened over the point after the frame the user saw.
        let popup = WindowRect(id: 8, pid: 500, layer: 101, rect: CGRect(x: 120, y: 220, width: 200, height: 200), cls: .popup)
        h.environment.live = [popup, RouterHarness.window]
        h.button(50, 60, down: true)
        XCTAssertEqual(h.reasons, [.staleGeom, .staleGeom])
        XCTAssertTrue(h.backend.calls.isEmpty)
    }

    func testAPointOnTheStageBackgroundIsOutsideTheTarget() {
        let h = RouterHarness()
        let second = WindowRect(id: 9, pid: 500, layer: 0, rect: CGRect(x: 800, y: 200, width: 200, height: 100), cls: .standard)
        h.environment.geometries[2] = StageGeometry(stage: CGRect(x: 100, y: 200, width: 900, height: 480), k: 2,
                                                    windows: [RouterHarness.window, second])
        h.environment.live = [RouterHarness.window, second]
        // x = 660 of 900 is the gap between the windows.
        _ = h.router.submit(.button(g: 2, x: 660.0 / 900, y: 0.5, button: 0, down: true, count: 1, mods: []), from: "t")
        h.router.waitUntilIdle()
        XCTAssertEqual(h.reasons, [.outsideTarget])
        XCTAssertTrue(h.backend.calls.isEmpty)
    }

    func testBlockedWindowsTakeNoPointerInput() {
        for cls in [WindowClass.filePanel, .overlay, .unknown] {
            let h = RouterHarness()
            var window = RouterHarness.window
            window.cls = cls
            h.environment.live = [window]
            h.button(50, 60, down: true)
            XCTAssertEqual(h.reasons, [.blockedWindow], "\(cls)")
            XCTAssertTrue(h.backend.calls.isEmpty)
        }
    }

    func testThePanelVerdictOfThisMomentWinsOverThePublishedClass() {
        let h = RouterHarness()
        // The tracker still says "standard"; Accessibility, asked now, sees a save sheet.
        h.panelGuard.classes[7] = .filePanel
        h.button(50, 60, down: true)
        XCTAssertEqual(h.reasons, [.blockedWindow])
        XCTAssertTrue(h.backend.calls.isEmpty)
    }

    func testMenuPointProofAppliesOnlyToTheSameUnmaskedWindow() {
        let h = RouterHarness()
        var menu = WindowRect(id: 8, pid: 500, layer: 3, rect: CGRect(x: 120, y: 220, width: 160, height: 120), cls: .unknown)
        h.environment.geometries[1] = StageGeometry(stage: RouterHarness.window.rect, k: 2, windows: [menu, RouterHarness.window])
        menu.rect.origin.x += 10
        h.environment.live = [menu, RouterHarness.window]
        h.panelGuard.classes[8] = .popup
        h.panelGuard.onPointerClassification = { window, point in
            XCTAssertEqual(window, menu)
            XCTAssertEqual(point, CGPoint(x: 160, y: 260))
        }
        h.button(50, 60, down: true)
        h.button(50, 60, down: false)
        XCTAssertEqual(h.backend.calls.count, 2)
        XCTAssertTrue(h.reasons.isEmpty)
        XCTAssertEqual(h.environment.live.first?.cls, .unknown)

        h.panelGuard.onPointerClassification = { _, _ in h.environment.live[0].rect.origin.y += 1 }
        h.button(50, 60, down: true)
        XCTAssertEqual(h.reasons, [.staleGeom])
        h.panelGuard.onPointerClassification = nil
        h.environment.live[0].rect.size.height = WindowRules.unknownUnmaskedMaxSize.height + 1
        h.button(50, 60, down: true)
        XCTAssertEqual(h.reasons.last, .blockedWindow)
        for cls in [WindowClass.filePanel, .overlay] {
            h.environment.live[0].cls = cls
            h.button(50, 60, down: true)
            XCTAssertEqual(h.reasons.last, .blockedWindow)
        }
        XCTAssertEqual(h.backend.calls.count, 2)
    }

    func testAnUpWithoutAnAcceptedDownIsDropped() {
        let h = RouterHarness()
        h.button(50, 60, down: false)
        XCTAssertTrue(h.backend.calls.isEmpty)
        XCTAssertTrue(h.reasons.isEmpty)
        // A refused down gets no up either.
        h.panelGuard.classes[7] = .filePanel
        h.button(50, 60, down: true)
        h.button(50, 60, down: false)
        XCTAssertTrue(h.backend.calls.isEmpty)
    }

    func testADragStaysOnItsWindowAndIsClamped() {
        let h = RouterHarness()
        h.button(50, 60, down: true)
        // Moves before any button are not even queued; these belong to the drag.
        let far = h.at(5000, 70)
        _ = h.router.submit(.move(g: 1, x: 0.5, y: 0.5, buttons: 1, mods: []), from: "t")
        _ = h.router.submit(.move(g: 1, x: min(far.0, 1), y: far.1, buttons: 1, mods: []), from: "t")
        h.router.waitUntilIdle()
        h.button(640, 480, down: false)
        guard h.backend.calls.count == 4 else { return XCTFail("calls: \(h.backend.calls)") }
        XCTAssertEqual(h.backend.calls[1], .drag(global: CGPoint(x: 420, y: 440), flags: 0))
        // The right edge, inset by 1 pt.
        XCTAssertEqual(h.backend.calls[2], .drag(global: CGPoint(x: 739, y: 270), flags: 0))
        XCTAssertEqual(h.backend.calls[3], .press(window: 7, global: CGPoint(x: 739, y: 679), local: CGPoint(x: 639, y: 479),
                                                  button: .left, down: false, count: 1, flags: 0))
    }

    func testAMoveWithoutAButtonIsDroppedSilently() {
        let h = RouterHarness()
        XCTAssertNil(h.router.submit(.move(g: 1, x: 0.5, y: 0.5, buttons: 0, mods: []), from: "t"))
        h.router.waitUntilIdle()
        XCTAssertTrue(h.backend.calls.isEmpty)
        XCTAssertEqual(h.router.stats.accepted, 0)
        XCTAssertEqual(h.router.status.hover, false)
    }

    func testTheWheelIsInvertedAndNeedsNoButton() {
        let h = RouterHarness()
        _ = h.router.submit(.wheel(g: 1, x: 0.5, y: 0.5, dx: 3, dy: 40, mods: []), from: "t")
        h.router.waitUntilIdle()
        XCTAssertEqual(h.backend.calls, [.scroll(window: 7, dx: -3, dy: -40)])
    }

    func testRightClickNeedsTheOwnersSwitch() {
        let off = RouterHarness()
        XCTAssertEqual(off.button(50, 60, down: true, button: 2), .rightClickOff)
        XCTAssertTrue(off.backend.calls.isEmpty)
        let on = RouterHarness(["--allow-right-click"])
        XCTAssertNil(on.button(50, 60, down: true, button: 2))
        XCTAssertEqual(on.backend.calls, [.press(window: 7, global: CGPoint(x: 150, y: 260), local: CGPoint(x: 50, y: 60),
                                                 button: .right, down: true, count: 1, flags: 0)])
    }

    func testTypedKeysAndChords() {
        let h = RouterHarness(["--allow-chord", "Cmd+Shift+P"])
        XCTAssertNil(h.key(12, down: true, ch: "a"))
        XCTAssertNil(h.key(12, down: false, ch: "a"))
        XCTAssertNil(h.key(35, down: true, mods: [.command, .shift], ch: "p"))
        XCTAssertNil(h.key(35, down: false, mods: [.command, .shift], ch: "p"))
        let chord = (EventFlags.command.union(.shift)).rawValue
        XCTAssertEqual(h.backend.calls, [
            .key(vk: 0, down: true, flags: 0, kind: .typed, window: 7, isRepeat: false),
            .key(vk: 0, down: false, flags: 0, kind: .typed, window: 7, isRepeat: false),
            .key(vk: 35, down: true, flags: chord, kind: .menuShortcut, window: 7, isRepeat: false),
            .key(vk: 35, down: false, flags: chord, kind: .menuShortcut, window: 7, isRepeat: false),
        ])
        // Policy refusals are decided at arrival.
        XCTAssertEqual(h.key(VK.tab, down: true, mods: [.command]), .policyChord)
        XCTAssertEqual(h.key(12, down: true, mods: [.command], ch: "q"), .policyChord)
        XCTAssertEqual(h.backend.calls.count, 4)
    }

    func testABlockedFocusLetsOnlyEscapeThrough() {
        let h = RouterHarness()
        h.panelGuard.focus = (.filePanel, 7)
        XCTAssertNil(h.key(0, down: true, ch: "a"), "plain typing passes policy at arrival")
        XCTAssertEqual(h.reasons, [.blockedWindow], "and is refused by the live focus verdict")
        XCTAssertNil(h.key(VK.escape, down: true))
        XCTAssertNil(h.key(VK.escape, down: false))
        XCTAssertEqual(h.backend.calls, [
            .key(vk: VK.escape, down: true, flags: 0, kind: .typed, window: 7, isRepeat: false),
            .key(vk: VK.escape, down: false, flags: 0, kind: .typed, window: 7, isRepeat: false),
        ])
        _ = h.router.submit(.text("secret path"), from: "t")
        h.router.waitUntilIdle()
        XCTAssertEqual(h.reasons, [.blockedWindow, .blockedWindow])
        XCTAssertEqual(h.backend.calls.count, 2, "no text into a file panel")
    }

    func testAKeyUpWithoutItsDownIsDroppedAndARepeatIsMarked() {
        let h = RouterHarness()
        h.key(0, down: false, ch: "a")
        XCTAssertTrue(h.backend.calls.isEmpty)
        h.key(0, down: true, ch: "a")
        h.key(0, down: true, ch: "a")
        XCTAssertEqual(h.backend.calls.last, .key(vk: 0, down: true, flags: 0, kind: .typed, window: 7, isRepeat: true))
    }

    func testTextGoesOutInChunksAndANewlineIsRemovedWithANote() {
        let h = RouterHarness()
        XCTAssertEqual(h.router.submit(.text("ab\ncd"), from: "t"), .newlineRemoved)
        h.router.waitUntilIdle()
        XCTAssertEqual(h.backend.calls, [.text("abcd")])
        let long = String(repeating: "世", count: WireLimits.textChunkUnits * 2 + 3)
        XCTAssertNil(h.router.submit(.text(long), from: "t"))
        h.router.waitUntilIdle()
        XCTAssertEqual(h.backend.calls.count, 4)
        XCTAssertEqual(h.backend.calls.dropFirst().map { call -> String in
            if case .text(let s) = call { return s }
            return ""
        }.joined(), long)
        XCTAssertEqual(h.router.submit(.text("\u{F700}"), from: "t"), .textRejected)
    }

    func testGateAIsCheckedAgainBetweenTextChunks() {
        let h = RouterHarness()
        // The owner pauses input while the first chunk is on its way.
        h.backend.before = { [weak h] call in
            if case .text = call { h?.router.setPaused(true) }
        }
        _ = h.router.submit(.text(String(repeating: "a", count: WireLimits.textChunkUnits * 3)), from: "t")
        h.router.waitUntilIdle()
        h.router.waitUntilIdle()
        XCTAssertEqual(h.backend.calls.count, 1, "the chunks after the pause never reach the backend")
        XCTAssertEqual(h.router.status.state, .paused)
    }

    /// Design 16, tier 1: "pause with a full queue yields zero further backend calls".
    func testPauseWithAFullQueueYieldsZeroFurtherBackendCalls() {
        let h = RouterHarness()
        h.queue.suspend()
        for _ in 0..<WireLimits.maxPendingInputJobs {
            XCTAssertNil(h.router.submit(.wheel(g: 1, x: 0.5, y: 0.5, dx: 0, dy: 1, mods: []), from: "t"))
        }
        XCTAssertEqual(h.router.submit(.wheel(g: 1, x: 0.5, y: 0.5, dx: 0, dy: 1, mods: []), from: "t"), .inputOverflow)
        XCTAssertEqual(h.router.submit(.key(vk: 0, down: true, mods: [], isRepeat: false, ch: "a"), from: "t"), .inputOverflow)
        h.router.setPaused(true)
        h.queue.resume()
        h.router.waitUntilIdle()
        XCTAssertTrue(h.backend.calls.isEmpty)
        XCTAssertEqual(h.router.submit(.wheel(g: 1, x: 0.5, y: 0.5, dx: 0, dy: 1, mods: []), from: "t"), .viewOnly)
        h.router.setPaused(false)
        XCTAssertEqual(h.router.status.state, .on)
    }

    func testAStateChangeBetweenArrivalAndDeliveryStopsTheJob() {
        for change in ["lock", "hide", "permission", "guard"] {
            let h = RouterHarness()
            h.queue.suspend()
            XCTAssertNil(h.router.submit(.wheel(g: 1, x: 0.5, y: 0.5, dx: 0, dy: 1, mods: []), from: "t"))
            let expected: NoteReason
            switch change {
            case "lock":
                h.environment.status.session = .locked
                expected = .locked
            case "hide":
                h.environment.status.target = .hidden
                expected = .outsideTarget
            case "permission":
                h.permitted = false
                expected = .noPermission
            default:
                h.panelGuard.isAvailable = false
                expected = .blockedWindow
            }
            h.queue.resume()
            h.router.waitUntilIdle()
            XCTAssertTrue(h.backend.calls.isEmpty, change)
            XCTAssertEqual(h.reasons, [expected], change)
        }
    }

    func testJobsOlderThanTheirLifetimeAreDropped() {
        let h = RouterHarness()
        h.queue.suspend()
        _ = h.router.submit(.wheel(g: 1, x: 0.5, y: 0.5, dx: 0, dy: 1, mods: []), from: "t")
        h.clock.advance(by: 10)
        h.queue.resume()
        h.router.waitUntilIdle()
        XCTAssertTrue(h.backend.calls.isEmpty)
        XCTAssertEqual(h.router.stats.dropped, 1)
    }

    func testAFlushDropsWhatIsQueuedAndReleasesWhatIsHeld() {
        let h = RouterHarness()
        h.key(0, down: true, ch: "a")
        h.key(VK.left, down: true, mods: [.shift])
        h.button(50, 60, down: true)
        XCTAssertEqual(h.backend.calls.count, 3)
        h.queue.suspend()
        _ = h.router.submit(.wheel(g: 1, x: 0.5, y: 0.5, dx: 0, dy: 1, mods: []), from: "t")
        h.router.flush(.controllerChanged)
        h.queue.resume()
        h.router.waitUntilIdle()
        let released = Array(h.backend.calls.dropFirst(3))
        XCTAssertEqual(released.count, 3, "two key ups and one button up; the queued wheel is gone: \(released)")
        XCTAssertTrue(released.contains(.key(vk: 0, down: false, flags: 0, kind: .typed, window: 7, isRepeat: false)))
        XCTAssertTrue(released.contains { call in
            if case .key(let vk, false, _, _, _, _) = call { return vk == VK.left }
            return false
        })
        XCTAssertEqual(released.last, .press(window: 7, global: CGPoint(x: 150, y: 260), local: CGPoint(x: 50, y: 60),
                                             button: .left, down: false, count: 1, flags: 0))
        // Nothing is held any more: the late ups are dropped.
        h.key(0, down: false, ch: "a")
        h.button(50, 60, down: false)
        XCTAssertEqual(h.backend.calls.count, 6)
    }

    func testStatusFollowsPermissionsGuardAndPause() {
        let h = RouterHarness()
        XCTAssertEqual(h.router.status, InputSinkStatus(permitted: true, state: .on, mode: .background, hover: false, drag: true))
        h.panelGuard.isAvailable = false
        XCTAssertEqual(h.router.status.state, .noPanelGuard)
        XCTAssertEqual(h.button(50, 60, down: true), .blockedWindow)
        h.permitted = false
        XCTAssertEqual(h.router.status.state, .noPermission)
        XCTAssertFalse(h.router.status.permitted)
        XCTAssertEqual(h.button(50, 60, down: true), .noPermission)
        h.backend.supportsDrag = false
        XCTAssertFalse(h.router.status.drag)
    }

    func testWithoutAGuardByTheOwnersChoiceClassificationIsCoreGraphicsOnly() {
        let h = RouterHarness(unguarded: true)
        XCTAssertEqual(h.router.status.state, .on)
        h.button(50, 60, down: true)
        h.key(0, down: true, ch: "a")
        XCTAssertEqual(h.backend.calls.count, 2)
        // An overlay (a CoreGraphics rule) still blocks keys.
        var overlay = RouterHarness.window
        overlay.id = 8
        overlay.cls = .overlay
        h.environment.live = [overlay, RouterHarness.window]
        h.key(1, down: true, ch: "s")
        XCTAssertEqual(h.reasons, [.blockedWindow])
    }

    func testABackendRefusalBecomesANoteAndNothingStaysHeld() {
        let h = RouterHarness()
        h.backend.refusal = BackendRefusal(.dragUnsupported)
        h.button(50, 60, down: true)
        XCTAssertEqual(h.reasons, [.dragUnsupported])
        h.backend.refusal = nil
        h.button(50, 60, down: false)
        XCTAssertTrue(h.backend.calls.isEmpty, "the refused down left no grab behind")
    }

    func testAProfileSwitchesKindsOff() {
        let h = RouterHarness()
        var profile = TargetProfile.defaults(for: .appkit)
        profile.scroll = .off
        profile.text = .l2
        h.router.apply(profile: profile)
        _ = h.router.submit(.wheel(g: 1, x: 0.5, y: 0.5, dx: 0, dy: 1, mods: []), from: "t")
        _ = h.router.submit(.text("x"), from: "t")
        h.router.waitUntilIdle()
        XCTAssertEqual(h.reasons, [.backgroundProfileOff, .backgroundProfileOff])
        XCTAssertEqual(h.router.status.backgroundInputOff, ["wheel": .backgroundProfileOff, "text": .backgroundProfileOff])
        h.button(50, 60, down: true)
        XCTAssertEqual(h.backend.calls.count, 1, "the other kinds still work")
    }

    func testModeAndRestore() {
        let h = RouterHarness()
        XCTAssertEqual(h.router.setMode(.takeover), .noPermission, "takeover exists only with --allow-takeover")
        XCTAssertNil(h.router.setMode(.background))
        XCTAssertNil(h.router.restore())
        h.router.waitUntilIdle()
        XCTAssertEqual(h.panelGuard.unminimized, [500])
        h.permitted = false
        XCTAssertEqual(h.router.restore(), .noPermission)
        h.permitted = true
        h.environment.group = nil
        XCTAssertEqual(h.router.restore(), .outsideTarget)
    }

    func testAFrontChangeAfterAnActionIsRevertedAndTheKindIsSwitchedOff() {
        let probe = FakeProbe()
        let clock = SystemClock()
        let h = RouterHarness(monitor: SideEffectMonitor(probe: probe, clock: clock))
        var reverted: [pid_t] = []
        var warped: [CGPoint] = []
        var leaks = 0
        var reactions = InputRouter.Reactions()
        reactions.revertFront = { pid, _ in
            reverted.append(pid)
            return .failed
        }
        reactions.warpCursor = { warped.append($0) }
        reactions.primerLeaked = { leaks += 1 }
        h.router.reactions = reactions
        // The click makes the target frontmost and moves the cursor (it must not).
        h.backend.before = { _ in
            probe.front = 500
            probe.cursor = CGPoint(x: 150, y: 260)
        }
        h.button(50, 60, down: true)
        let deadline = Date().addingTimeInterval(2)
        while h.reasons.isEmpty, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        Thread.sleep(forTimeInterval: 0.3)
        h.router.waitUntilIdle()
        XCTAssertEqual(reverted, [900], "the previous front process is brought back, once")
        XCTAssertEqual(warped.first, CGPoint(x: 10, y: 10))
        XCTAssertGreaterThanOrEqual(leaks, 1)
        XCTAssertEqual(h.reasons, [.backgroundFocusChanged])
        XCTAssertEqual(h.router.status.backgroundInputOff["pointer"], .backgroundFocusChanged)
        h.backend.before = nil
        // Switching the kind off released the button the target was still holding (review finding:
        // a refused up leaves the target in a drag), so the up of the page has nothing left to do.
        XCTAssertEqual(h.backend.calls.count, 2, "calls: \(h.backend.calls)")
        h.button(50, 60, down: false)
        h.button(50, 60, down: true)
        h.router.waitUntilIdle()
        XCTAssertTrue(h.reasons.contains(.backgroundFocusChanged))
        XCTAssertEqual(h.backend.calls.count, 2, "pointer input is off for the rest of the run: \(h.backend.calls)")
    }
}

// MARK: Side effects, activation, takeover

final class SideEffectTests: XCTestCase {
    private func sample(_ x: CGFloat, _ front: pid_t, at: TimeInterval) -> SideEffectSample {
        SideEffectSample(cursor: CGPoint(x: x, y: 0), frontPid: front, at: at)
    }

    func testOnlyChangesWhileTheLocalUserWasIdleAreAttributed() {
        let before = sample(10, 1, at: 100)
        XCTAssertEqual(SideEffectMonitor.evaluate(before: before, after: sample(10.9, 1, at: 100.05), hidIdleSeconds: 9), [])
        XCTAssertEqual(SideEffectMonitor.evaluate(before: before, after: sample(12, 1, at: 100.05), hidIdleSeconds: 9),
                       [.cursorMoved(from: CGPoint(x: 10, y: 0), to: CGPoint(x: 12, y: 0))])
        XCTAssertEqual(SideEffectMonitor.evaluate(before: before, after: sample(10, 2, at: 100.2), hidIdleSeconds: 9),
                       [.frontChanged(from: 1, to: 2)])
        // The local user moved the mouse 20 ms ago: nothing is attributed to Keyhole.
        XCTAssertEqual(SideEffectMonitor.evaluate(before: before, after: sample(300, 2, at: 100.2), hidIdleSeconds: 0.02), [])
        XCTAssertEqual(SideEffectMonitor.evaluate(before: before, after: SideEffectSample(cursor: nil, frontPid: nil, at: 100.2),
                                                  hidIdleSeconds: 9), [])
    }

    func testTheMonitorSamplesItsProbe() {
        let probe = FakeProbe()
        let clock = ManualClock()
        let monitor = SideEffectMonitor(probe: probe, clock: clock)
        let before = monitor.sample()
        XCTAssertEqual(before.frontPid, 900)
        clock.advance(by: 0.05)
        probe.front = 500
        XCTAssertEqual(monitor.check(since: before), [.frontChanged(from: 900, to: 500)])
        probe.idle = 0
        XCTAssertEqual(monitor.check(since: before), [])
    }

    func testTheActivationLadder() {
        let clock = ManualClock()
        var front: pid_t = 1
        var ran: [Activation.Rung] = []
        let sleeper: Sleeper = { clock.advance(by: $0) }
        func ladder(working: Activation.Rung?) -> Activation {
            Activation(steps: [
                Activation.Step(rung: .frontProcess) { pid, _ in ran.append(.frontProcess); if working == .frontProcess { front = pid } },
                Activation.Step(rung: .cooperative) { pid, _ in ran.append(.cooperative); if working == .cooperative { front = pid } },
                Activation.Step(rung: .accessibility) { pid, _ in ran.append(.accessibility); if working == .accessibility { front = pid } },
            ], isFront: { pid, _ in front == pid }, clock: clock, sleeper: sleeper)
        }
        XCTAssertEqual(ladder(working: nil).activate(pid: 1, windowId: nil), .alreadyFront)
        XCTAssertTrue(ran.isEmpty)

        let second = ladder(working: .accessibility)
        XCTAssertEqual(second.activate(pid: 2, windowId: nil), .activated(.accessibility))
        XCTAssertEqual(ran, [.cooperative, .accessibility], "in order, stopping at the rung that worked")
        XCTAssertEqual(second.lastRung, .accessibility)

        ran = []
        front = 1
        let start = clock.monotonic()
        XCTAssertEqual(ladder(working: nil).activate(pid: 3, windowId: nil), .failed)
        XCTAssertEqual(ran, [.cooperative, .accessibility, .frontProcess])
        XCTAssertLessThanOrEqual(clock.monotonic() - start, Activation.totalBudget + 0.02, "300 ms in total")

        ran = []
        XCTAssertEqual(ladder(working: .frontProcess).activate(pid: 4, windowId: nil, maxRung: .accessibility), .failed,
                       "a revert never uses the private front-process call")
        XCTAssertEqual(ran, [.cooperative, .accessibility])
    }
}

final class TakeoverTests: XCTestCase {
    private let target = WindowRect(id: 7, pid: 500, layer: 0, rect: CGRect(x: 100, y: 200, width: 640, height: 480), cls: .standard)
    private let other = WindowRect(id: 3, pid: 42, layer: 0, rect: CGRect(x: 0, y: 0, width: 300, height: 300), cls: .foreign)

    func testThePrePostCheck() {
        let point = CGPoint(x: 400, y: 400)
        func evaluate(abort: Bool = false, local: Bool = false, front: Bool = true, all: [WindowRect]? = nil,
                      cursor: CGPoint? = nil, warp: CGPoint? = nil, at p: CGPoint? = nil) -> TakeoverCheck.Failure? {
            TakeoverCheck.evaluate(abort: abort, localActivity: local, frontIsTarget: front,
                                   topmost: TakeoverCheck.topmost(at: p ?? point, in: all ?? [other, target]),
                                   group: [500], cursor: cursor, lastWarp: warp)
        }
        XCTAssertNil(evaluate())
        XCTAssertEqual(evaluate(abort: true), .aborted)
        XCTAssertEqual(evaluate(local: true), .localActivity)
        XCTAssertEqual(evaluate(front: false), .notFront)
        // Another application's window is on top at the point.
        XCTAssertEqual(evaluate(at: CGPoint(x: 150, y: 250)), .covered)
        XCTAssertEqual(evaluate(all: []), .covered)
        var panel = target
        panel.cls = .filePanel
        XCTAssertEqual(evaluate(all: [panel]), .blocked)
        XCTAssertNil(evaluate(cursor: CGPoint(x: 401.5, y: 400), warp: point))
        XCTAssertEqual(evaluate(cursor: CGPoint(x: 403, y: 400), warp: point), .cursorMoved)
        XCTAssertEqual(TakeoverCheck.Failure.localActivity.note, .localUserActive)
        XCTAssertEqual(TakeoverCheck.Failure.covered.note, .outsideTarget)
        XCTAssertEqual(TakeoverCheck.Failure.blocked.note, .blockedWindow)
    }

    func testLocalActivityHoldsWhetherOrNotOwnPostsResetTheIdleCounter() {
        // Posts reset the counter: idle is about the time since the post.
        XCTAssertFalse(TakeoverCheck.localActivity(hidIdleSeconds: 0.30, sinceOwnPost: 0.30))
        // They do not: idle is much longer than the time since the post.
        XCTAssertFalse(TakeoverCheck.localActivity(hidIdleSeconds: 40, sinceOwnPost: 0.30))
        // The user touched the mouse after the post.
        XCTAssertTrue(TakeoverCheck.localActivity(hidIdleSeconds: 0.05, sinceOwnPost: 0.30))
    }

    private func make(idle: TimeInterval = 100, snapshot: (() -> WindowSnapshot)? = nil, panelGuard: PanelGuarding? = nil,
                      hitTest: @escaping (WindowSnapshot, CGPoint, CGWindowID?) -> WindowRect? = { rows, point, _ in
                          TakeoverCheck.topmost(at: point, in: rows.all)
                      })
        -> (TakeoverBackend, RecordingPoster, FakeProbe, ManualClock, Locked<Bool>, RecordingBackend) {
        let poster = RecordingPoster()
        let probe = FakeProbe()
        probe.idle = idle
        let clock = ManualClock()
        let abort = Locked(false)
        let background = RecordingBackend()
        // Activation that works at once: the probe then reports the requested process as front.
        let activation = Activation(steps: [Activation.Step(rung: .cooperative) { pid, _ in probe.front = pid }],
                                    isFront: { pid, _ in probe.front == pid }, clock: clock, sleeper: { clock.advance(by: $0) })
        let windows = [target]
        let backend = TakeoverBackend(
            background: background, poster: poster, factory: EventFactory(skylight: nil), activation: activation, probe: probe,
            abortFlag: abort, snapshot: snapshot ?? { WindowSnapshot(takenAt: 0, all: windows, target: windows, displays: []) },
            group: { [500] }, options: TakeoverBackend.Options(idleSeconds: 3), clock: clock, panelGuard: panelGuard, hitTest: hitTest)
        return (backend, poster, probe, clock, abort, background)
    }

    private var pointer: ResolvedPointer {
        ResolvedPointer(pid: 500, windowId: 7, windowRect: target.rect, global: CGPoint(x: 400, y: 400), local: CGPoint(x: 300, y: 200))
    }

    func testTakeoverUsesConfirmedHitThroughDockAndRejectsUnprovenOrDifferentWindows() throws {
        let expected = target
        let dock = WindowRect(id: 80, pid: 58, layer: 20, rect: expected.rect, cls: .foreign)
        let foreign = WindowRect(id: 81, pid: 600, layer: 0, rect: expected.rect, cls: .foreign)
        let sibling = WindowRect(id: 82, pid: expected.pid, layer: 0, rect: expected.rect, cls: .standard)
        let rows = WindowSnapshot(takenAt: 0, all: [dock, expected, foreign, sibling], target: [expected, sibling],
                                  displays: [expected.rect])
        let (accepted, poster, _, _, _, _) = make(snapshot: { rows }, hitTest: { _, _, _ in expected })
        try accepted.hover(pointer, flags: [])
        XCTAssertTrue(poster.entries.contains { if case .hid(let e) = $0 { return e.kind == .mouseMoved }; return false })
        for result: WindowRect? in [dock, foreign, sibling, nil] {
            let (refused, output, _, _, _, _) = make(snapshot: { rows }, hitTest: { _, _, _ in result })
            XCTAssertThrowsError(try refused.hover(pointer, flags: [])) {
                XCTAssertEqual(($0 as? BackendRefusal)?.reason, .outsideTarget)
            }
            XCTAssertFalse(output.entries.contains { if case .hid = $0 { return true }; return false })
        }
    }

    func testTakeoverRechecksAnUnlistedMenuForEachPressAndRelease() throws {
        let menu = WindowRect(id: 8, pid: 500, layer: 3, rect: CGRect(x: 350, y: 350, width: 150, height: 150), cls: .unknown)
        let window = target
        var all = [menu, window]
        let guardStub = FakeGuard()
        guardStub.classes[8] = .popup
        let (backend, poster, probe, _, _, _) = make(snapshot: {
            WindowSnapshot(takenAt: 0, all: all, target: [menu, window], displays: [])
        }, panelGuard: guardStub)
        let point = ResolvedPointer(pid: 500, windowId: 8, windowRect: menu.rect, global: CGPoint(x: 400, y: 400),
                                    local: CGPoint(x: 50, y: 50), windowClass: .popup)
        try backend.press(point, button: .left, down: true, count: 1, flags: [])
        probe.cursor = point.global
        try backend.press(point, button: .left, down: false, count: 1, flags: [])
        XCTAssertEqual(guardStub.classified, [8, 8])

        let foreign = WindowRect(id: 9, pid: 900, layer: 5, rect: menu.rect, cls: .foreign)
        guardStub.onPointerClassification = { _, _ in all.insert(foreign, at: 0) }
        XCTAssertThrowsError(try backend.press(point, button: .left, down: true, count: 1, flags: []))
        XCTAssertEqual(poster.events.map(\.kind), [.mouseDown, .mouseUp])
    }

    func testTakeoverProvidesOnlyFreshPointSpecificMenuProofWhenCrossingDock() throws {
        let menu = WindowRect(id: 8, pid: 500, layer: 3, rect: CGRect(x: 350, y: 350, width: 150, height: 150), cls: .unknown)
        let dock = WindowRect(id: 80, pid: 58, layer: 20, rect: target.rect, cls: .foreign)
        let rows = WindowSnapshot(takenAt: 0, all: [dock, menu, target], target: [menu, target], displays: [target.rect])
        let guardStub = FakeGuard()
        guardStub.classes[menu.id] = .popup
        var provided: [CGWindowID?] = []
        let (backend, poster, _, _, _, _) = make(snapshot: { rows }, panelGuard: guardStub, hitTest: { _, _, popupID in
            provided.append(popupID)
            return popupID == menu.id ? menu : nil
        })
        let point = ResolvedPointer(pid: menu.pid, windowId: menu.id, windowRect: menu.rect, global: pointer.global,
                                    local: CGPoint(x: 50, y: 50), windowClass: .popup)
        try backend.hover(point, flags: [])
        XCTAssertEqual(provided, [menu.id, menu.id])
        XCTAssertTrue(poster.entries.contains { if case .hid(let e) = $0 { return e.kind == .mouseMoved }; return false })
        guardStub.classes[menu.id] = .filePanel
        let before = poster.entries.count
        XCTAssertThrowsError(try backend.hover(point, flags: []))
        XCTAssertEqual(provided.count, 2)
        XCTAssertFalse(poster.entries.dropFirst(before).contains { if case .hid = $0 { return true }; return false })
    }

    func testOnlyAnUnpressedMoveInTakeoverCanStartAHoverBurst() {
        let (backend, poster, probe, _, _, _) = make()
        let h = RouterHarness(["--allow-takeover"], takeover: backend)
        let hover = InputEvent.move(g: 1, x: 0.5, y: 0.5, buttons: 0, mods: [])
        _ = h.router.submit(hover, from: "t")
        XCTAssertEqual(h.router.stats.accepted, 0)
        XCTAssertNil(h.router.setMode(.takeover))
        XCTAssertTrue(h.router.status.hover)
        _ = h.router.submit(.move(g: 1, x: 0.5, y: 0.5, buttons: 1, mods: []), from: "t")
        _ = h.router.submit(.move(g: 2, x: 0.5, y: 0.5, buttons: 0, mods: []), from: "t")
        h.router.waitUntilIdle()
        XCTAssertTrue(poster.entries.isEmpty)
        XCTAssertEqual(h.reasons, [.staleGeom])
        _ = h.router.submit(hover, from: "t")
        h.router.waitUntilIdle()
        let point = CGPoint(x: 420, y: 440)
        XCTAssertEqual(poster.entries.first, .warp(point))
        XCTAssertEqual(poster.events.map(\.kind), [.mouseMoved])
        XCTAssertEqual(probe.front, 500)
        probe.cursor = point
        XCTAssertNil(h.router.setMode(.background))
        h.router.waitUntilIdle()
        XCTAssertFalse(h.router.status.hover)
        XCTAssertFalse(backend.isActive)
        XCTAssertEqual(probe.front, 900)
        XCTAssertEqual(poster.entries.last, .warp(CGPoint(x: 10, y: 10)))
    }

    func testOptInTakeoverUsesItsOwnGuardedPointerButDoesNotBypassRestrictedKeysOrText() {
        let (backend, poster, probe, _, _, _) = make()
        let h = RouterHarness(["--allow-takeover"], takeover: backend)
        var profile = TargetProfile.defaults(for: .appkit)
        profile.click = .off
        profile.key = .off
        profile.text = .off
        h.router.apply(profile: profile)
        h.router.waitUntilIdle()
        h.button(50, 60, down: true)
        XCTAssertEqual(h.reasons.last, .backgroundProfileOff)
        XCTAssertTrue(poster.entries.isEmpty)
        XCTAssertNil(h.router.setMode(.takeover))
        h.button(50, 60, down: true)
        XCTAssertEqual(poster.events.last?.kind, .mouseDown)
        XCTAssertEqual(probe.front, 500)
        _ = h.router.submit(.text("x"), from: "t")
        _ = h.router.submit(.key(vk: 0, down: true, mods: [], isRepeat: false, ch: nil), from: "t")
        h.router.waitUntilIdle()
        XCTAssertEqual(Array(h.reasons.suffix(2)), [.backgroundProfileOff, .backgroundProfileOff])
        XCTAssertEqual(h.router.status.backgroundInputOff["pointer"], .backgroundProfileOff)
        XCTAssertNil(h.router.setMode(.background))
        h.router.waitUntilIdle()
        h.button(50, 60, down: true)
        XCTAssertEqual(h.reasons.last, .backgroundProfileOff)
    }

    func testUnknownFrontApplicationRefusesTakeoverWithoutMutatingTheMac() {
        let (backend, poster, probe, _, _, _) = make()
        probe.front = nil
        XCTAssertThrowsError(try backend.scroll(pointer, dx: 0, dy: 2, flags: [])) {
            XCTAssertEqual(($0 as? BackendRefusal)?.reason, .takeoverNotFront)
        }
        XCTAssertTrue(poster.entries.isEmpty)
        XCTAssertFalse(backend.disabled)
    }

    func testHoverRefusesAnActiveMacBeforeWarpOrActivation() {
        let (backend, poster, probe, _, _, _) = make(idle: 1)
        XCTAssertThrowsError(try backend.hover(pointer, flags: [])) { error in
            XCTAssertEqual((error as? BackendRefusal)?.reason, .localUserActive)
        }
        XCTAssertTrue(poster.entries.isEmpty)
        XCTAssertEqual(probe.front, 900)
    }

    func testEndingHoverAfterLocalMouseMovementLeavesTheLocalCursorAlone() throws {
        let (backend, poster, probe, _, _, _) = make()
        try backend.hover(pointer, flags: [])
        probe.cursor = CGPoint(x: 500, y: 400)
        poster.removeAll()
        backend.finish()
        XCTAssertFalse(backend.isActive)
        XCTAssertTrue(poster.entries.isEmpty)
        XCTAssertEqual(probe.front, 500)
    }

    func testABurstNeedsAnIdleMac() {
        let (backend, poster, _, _, _, _) = make(idle: 1)
        XCTAssertThrowsError(try backend.press(pointer, button: .left, down: true, count: 1, flags: [])) { error in
            XCTAssertEqual((error as? BackendRefusal)?.reason, .localUserActive)
        }
        XCTAssertTrue(poster.entries.isEmpty)
        XCTAssertFalse(backend.isActive)
    }

    func testAClickWarpsPostsAtTheHIDLevelAndTheBurstRestoresTheCursorAndTheFrontApp() throws {
        let (backend, poster, probe, clock, _, _) = make()
        try backend.press(pointer, button: .left, down: true, count: 1, flags: [])
        XCTAssertTrue(backend.isActive)
        XCTAssertEqual(probe.front, 500, "the target was activated")
        probe.cursor = CGPoint(x: 400, y: 400)   // where the warp put it
        probe.idle = 0.01
        clock.advance(by: 0.01)
        try backend.press(pointer, button: .left, down: false, count: 1, flags: [])
        XCTAssertEqual(poster.entries.count, 4)
        XCTAssertEqual(poster.entries[0], .warp(CGPoint(x: 400, y: 400)))
        guard case .hid(let down) = poster.entries[1], case .hid(let up) = poster.entries[3] else { return XCTFail("\(poster.entries)") }
        XCTAssertEqual(down.kind, .mouseDown)
        XCTAssertEqual(up.kind, .mouseUp)
        XCTAssertNil(down.windowId, "HID events carry no window stamp")
        // Two seconds without remote input end the burst.
        clock.advance(by: 2.1)
        probe.idle = 2.1
        backend.idle()
        XCTAssertFalse(backend.isActive)
        XCTAssertEqual(poster.entries.last, .warp(CGPoint(x: 10, y: 10)), "the cursor goes back where it was")
        XCTAssertEqual(probe.front, 900, "and so does the previous application")
        XCTAssertFalse(backend.disabled)
    }

    func testAnActivationOfAnotherAppAbortsWithoutPullingTheCursorBack() throws {
        let (backend, poster, probe, clock, abort, _) = make()
        try backend.press(pointer, button: .left, down: true, count: 1, flags: [])
        probe.cursor = CGPoint(x: 400, y: 400)
        clock.advance(by: 0.01)
        probe.idle = 0.01
        abort.set(true)
        poster.removeAll()
        XCTAssertThrowsError(try backend.drag(pointer, button: .left, flags: [])) { error in
            XCTAssertEqual((error as? BackendRefusal)?.reason, .localUserActive)
        }
        XCTAssertFalse(backend.isActive)
        // The held button is released at the HID level; no warp, no activation.
        XCTAssertEqual(poster.entries.count, 1)
        guard case .hid(let up) = poster.entries[0] else { return XCTFail("\(poster.entries)") }
        XCTAssertEqual(up.kind, .mouseUp)
        XCTAssertEqual(probe.front, 500)
    }

    func testKeysAndTextStayPidRoutedUnderTakeover() throws {
        let (backend, poster, _, _, _, background) = make()
        try backend.press(pointer, button: .left, down: true, count: 1, flags: [])
        try backend.key(vk: 0, down: true, flags: [], route: KeyRoute(pid: 500, windowId: 7, kind: .typed), repeat: false)
        try backend.text(chunk: Array("x".utf16), route: KeyRoute(pid: 500, windowId: 7, kind: .typed))
        XCTAssertEqual(background.calls.count, 2)
        XCTAssertEqual(poster.events.filter { $0.kind == .keyDown || $0.kind == .text }.count, 0, "nothing typed at the HID level")
        XCTAssertEqual(backend.id, .takeover)
    }

    func testAFailedRestoreSwitchesTakeoverOff() throws {
        let poster = RecordingPoster()
        let probe = FakeProbe()
        let clock = ManualClock()
        var allow = true
        let activation = Activation(steps: [Activation.Step(rung: .cooperative) { pid, _ in if allow { probe.front = pid } }],
                                    isFront: { pid, _ in probe.front == pid }, clock: clock, sleeper: { clock.advance(by: $0) })
        let windows = [target]
        let backend = TakeoverBackend(
            background: RecordingBackend(), poster: poster, factory: EventFactory(skylight: nil), activation: activation, probe: probe,
            abortFlag: Locked(false), snapshot: { WindowSnapshot(takenAt: 0, all: windows, target: windows, displays: []) },
            group: { [500] }, options: TakeoverBackend.Options(idleSeconds: 3), clock: clock)
        try backend.scroll(pointer, dx: 0, dy: 5, flags: [])
        probe.cursor = pointer.global
        allow = false
        backend.finish()
        XCTAssertTrue(backend.disabled)
        XCTAssertThrowsError(try backend.scroll(pointer, dx: 0, dy: 5, flags: [])) { error in
            XCTAssertEqual((error as? BackendRefusal)?.reason, .takeoverRestoreFailed)
        }
    }
}

// MARK: Profiles

final class ProfileTests: XCTestCase {
    func testTheHostProfileIsKeyedByBuild() {
        var profile = HostProfile()
        profile.primerMoveLeaksCursor = true
        profile.unicodeUnits = 20
        let data = profile.encode(into: nil, build: "27A1")
        XCTAssertEqual(HostProfile.decode(data, build: "27A1"), profile)
        XCTAssertEqual(HostProfile.decode(data, build: "27B2"), HostProfile(), "another OS build starts untested")
        var second = HostProfile()
        second.authEnvelopeOK = false
        let both = second.encode(into: data, build: "27B2")
        XCTAssertEqual(HostProfile.decode(both, build: "27A1"), profile, "other builds are kept")
        XCTAssertEqual(HostProfile.decode(both, build: "27B2"), second)
        XCTAssertEqual(HostProfile.decode(Data("not json".utf8), build: "27A1"), HostProfile())
        XCTAssertEqual(HostProfile.decode(nil, build: "27A1"), HostProfile())
        XCTAssertFalse(HostProfile.currentBuild().isEmpty)
    }

    func testTheHostProfileOnDisk() throws {
        let directory = StateDirectory(path: Fixtures.temporaryDirectory(self))
        try directory.ensure()
        XCTAssertEqual(HostProfile.load(directory: directory), HostProfile())
        var profile = HostProfile()
        profile.activationRung = 2
        try profile.save(directory: directory)
        XCTAssertEqual(HostProfile.load(directory: directory), profile)
        XCTAssertEqual(StateDirectory.mode(of: HostProfile.path(in: directory)), 0o600)
    }

    func testTargetProfileDefaultsAndFiles() throws {
        XCTAssertEqual(TargetProfile.defaults(for: .appkit).drag, .l1)
        XCTAssertEqual(TargetProfile.defaults(for: .chromium).recipe, .chromium)
        XCTAssertEqual(TargetProfile.defaults(for: .chromium).drag, .off)
        XCTAssertEqual(TargetProfile.defaults(for: .qt).drag, .off)
        XCTAssertEqual(TargetProfile.fileName(bundleId: "com.example.App"), "com.example.App.json")
        XCTAssertNil(TargetProfile.fileName(bundleId: "../etc/passwd"))
        XCTAssertNil(TargetProfile.fileName(bundleId: ".hidden"))
        XCTAssertNil(TargetProfile.fileName(bundleId: ""))

        let directory = StateDirectory(path: Fixtures.temporaryDirectory(self))
        try directory.ensure()
        XCTAssertEqual(TargetProfile.load(directory: directory, bundleId: "com.example.App", kind: .qt), .defaults(for: .qt))
        try FileManager.default.createDirectory(atPath: directory.path + "/profiles", withIntermediateDirectories: true)
        var custom = TargetProfile.defaults(for: .appkit)
        custom.scroll = .off
        try JSONEncoder().encode(custom).write(to: URL(fileURLWithPath: directory.path + "/profiles/com.example.App.json"))
        XCTAssertEqual(TargetProfile.load(directory: directory, bundleId: "com.example.App", kind: .qt), custom)
        XCTAssertEqual(TargetProfile.load(directory: directory, bundleId: nil, kind: .appkit), .defaults(for: .appkit))
    }
}

// MARK: Hub integration

/// A sink whose answers the test chooses.
final class StubSink: InputSink {
    var answer: NoteReason?
    var flushes: [InputFlushReason] = []
    var status = InputSinkStatus(permitted: true, state: .on, drag: true)
    var onStatusChange: (() -> Void)?
    var onNote: ((NoteKind, NoteReason) -> Void)?
    func submit(_ event: InputEvent, from logId: String) -> NoteReason? { answer }
    func flush(_ reason: InputFlushReason) { flushes.append(reason) }
    func restore() -> NoteReason? { nil }
    func setMode(_ mode: InputMode) -> NoteReason? { nil }
}

final class HubInputTests: XCTestCase {
    private func make() -> (Hub, StubSink, FakeSource, ManualClock, DispatchQueue, (String) -> (ClientSession, FakeTransport)) {
        let config = Fixtures.config()
        let clock = ManualClock()
        let queue = DispatchQueue(label: "dev.keyhole.test.net")
        let source = FakeSource()
        let sink = StubSink()
        let auth = AuthState(auth: Fixtures.auth(), sessions: config.sessionStore(),
                             deviceKey: [UInt8](repeating: 7, count: DeviceCookie.keyBytes))
        let hub = Hub(config: config, queue: queue, clock: clock, auth: auth, source: source, sink: sink, log: .disabled,
                      audit: AuditLog(sink: MemorySink(), clock: clock), target: ServerMessage.Target(name: "Fixture", bundle: "dev.keyhole.fixture"))
        hub.start()
        var next: ConnectionID = 1
        let connect: (String) -> (ClientSession, FakeTransport) = { role in
            let transport = FakeTransport(id: next)
            next += 1
            let session = auth.sessions.create(requestClass: .loopback, clientKey: ClientKey(PeerAddress("127.0.0.1")!), now: clock.monotonic()).session
            let client = hub.attach(transport: transport, session: session, requestClass: .loopback, host: "127.0.0.1:8787")
            hub.received(text: #"{"t":"hello","v":1,"codec":"jpeg","role":"\#(role)","dpr":2,"vw":800,"vh":600}"#, from: client)
            return (client, transport)
        }
        return (hub, sink, source, clock, queue, connect)
    }

    func testTheThirdQueueOverflowInTenSecondsClosesTheConnection() {
        let (hub, sink, _, clock, _, connect) = make()
        let (client, transport) = connect("control")
        hub.received(text: #"{"t":"ctl","a":"take"}"#, from: client)
        sink.answer = .inputOverflow
        for _ in 0..<2 {
            hub.received(text: #"{"t":"k","vk":0,"down":true,"ch":"a"}"#, from: client)
            clock.advance(by: 1)
        }
        XCTAssertNil(transport.closed)
        hub.received(text: #"{"t":"k","vk":0,"down":true,"ch":"a"}"#, from: client)
        XCTAssertEqual(transport.closed?.code, WSCloseCode.policyViolation)
        XCTAssertEqual(sink.flushes.last, .controllerDisconnected)
    }

    func testOverflowsFarApartDoNotClose() {
        let (hub, sink, _, clock, _, connect) = make()
        let (client, transport) = connect("control")
        hub.received(text: #"{"t":"ctl","a":"take"}"#, from: client)
        sink.answer = .inputOverflow
        for _ in 0..<5 {
            hub.received(text: #"{"t":"k","vk":0,"down":true,"ch":"a"}"#, from: client)
            clock.advance(by: 6)
        }
        XCTAssertNil(transport.closed)
    }

    func testALockFlushesTheSinkOnce() {
        let (hub, sink, source, _, queue, connect) = make()
        _ = connect("control")
        source.currentStatus.session = .locked
        hub.frameSourceStatusDidChange(source)
        hub.frameSourceStatusDidChange(source)
        queue.sync {}
        XCTAssertEqual(sink.flushes, [.hostLocked])
        source.currentStatus.session = .ok
        hub.frameSourceStatusDidChange(source)
        queue.sync {}
        source.currentStatus.session = .locked
        hub.frameSourceStatusDidChange(source)
        queue.sync {}
        XCTAssertEqual(sink.flushes, [.hostLocked, .hostLocked])
    }

    func testALateRefusalFromTheSinkReachesTheController() {
        let (hub, sink, _, _, queue, connect) = make()
        let (viewer, viewerTransport) = connect("view")
        let (client, transport) = connect("control")
        hub.received(text: #"{"t":"ctl","a":"take"}"#, from: client)
        _ = viewer
        sink.onNote?(.pointer, .staleGeom)
        queue.sync {}
        XCTAssertTrue(transport.messages("note").contains { ($0["why"] as? String) == "stale_geom" })
        XCTAssertFalse(viewerTransport.texts.contains { $0.contains("stale_geom") })
    }
}

// MARK: Commands and flags

final class InputCommandTests: XCTestCase {
    func testTheDryAndDeliverFlagsNeedTheTestHooks() throws {
        XCTAssertThrowsError(try ArgParser.parse(["serve", "--target", "dev.keyhole.fixture", "--test-dry-input"]).flags
            .resolvedForTest())
        let dry = Fixtures.config(["--test-hooks", "--test-dry-input"])
        XCTAssertTrue(dry.testDryInput)
        XCTAssertTrue(dry.riskFlags.contains("test-dry-input"))
        XCTAssertThrowsError(try ArgParser.parse(["serve", "--target", "x.y", "--test-hooks", "--test-dry-input", "--test-deliver-input"])
            .flags.resolvedForTest())
        XCTAssertThrowsError(try ArgParser.parse(["serve", "--target", "x.y", "--test-hooks", "--test-pattern", "--test-dry-input"])
            .flags.resolvedForTest())
    }

    func testServeRefusesTheTestInputFlagsInsideABundleAndUnderLaunchd() throws {
        let parsed = try ArgParser.parse(["serve", "--target", "dev.keyhole.fixture", "--test-hooks", "--test-dry-input"])
        let environment = ["KEYHOLE_STATE_DIR": Fixtures.temporaryDirectory(self)]
        for (bundle, launchd) in [(true, false), (false, true)] {
            switch ServeCommand.plan(flags: parsed.flags, environment: environment, insideAppBundle: bundle, underLaunchd: launchd) {
            case .success: XCTFail("accepted")
            case .failure(let failure):
                XCTAssertTrue(failure.message.contains("--test-dry-input"), failure.message)
                XCTAssertEqual(failure.code, CLI.exitConfig)
            }
        }
    }

    func testSelftestOptionsTravelInTheFlags() throws {
        let parsed = try ArgParser.parse(["selftest", "--input", "--request-permissions", "--fixture", "/some/KeyholeFixture"])
        XCTAssertEqual(parsed.command, .selftest(capture: false, input: true, takeover: false, report: nil))
        XCTAssertEqual(parsed.flags["request-permissions"], .bool(true))
        XCTAssertEqual(parsed.flags["fixture"], .scalar("/some/KeyholeFixture"))
        let setup = try ArgParser.parse(["setup", "--request-permissions"])
        XCTAssertEqual(setup.command, .setup)
        XCTAssertEqual(setup.flags["request-permissions"], .bool(true))
        XCTAssertNil(try ArgParser.parse(["setup"]).flags["request-permissions"])
    }

    func testSelftestRunsAgainstTheFixtureOnly() throws {
        let directory = Fixtures.temporaryDirectory(self)
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let fixture = directory + "/KeyholeFixture"
        FileManager.default.createFile(atPath: fixture, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
        XCTAssertEqual(try SelfTestCommand.fixturePath(option: fixture, executable: nil).get(), fixture)
        XCTAssertEqual(try SelfTestCommand.fixturePath(option: nil, executable: directory + "/keyhole").get(), fixture)
        for refused in ["/bin/ls", "/Applications/Safari.app/Contents/MacOS/Safari", directory + "/missing/KeyholeFixture"] {
            switch SelfTestCommand.fixturePath(option: refused, executable: nil) {
            case .success: XCTFail("\(refused) accepted")
            case .failure(let failure): XCTAssertEqual(failure.code, CLI.exitConfig)
            }
        }
        if case .success = SelfTestCommand.fixturePath(option: nil, executable: nil) { XCTFail("no path accepted") }
    }

    func testPermissionPromptsOnlyFromTheBundleOrOnRequest() {
        XCTAssertFalse(SelfTestCommand.mayRequest(option: false, insideAppBundle: false))
        XCTAssertTrue(SelfTestCommand.mayRequest(option: true, insideAppBundle: false))
        XCTAssertTrue(SelfTestCommand.mayRequest(option: false, insideAppBundle: true))
        XCTAssertEqual(SelfTestCommand.skipCode, 77)
        XCTAssertEqual(SelfTestCommand.skipAccessibility, "SKIPPED: Accessibility not granted")
    }

    func testAReportRow() {
        let row = SelfTestCommand.Row(action: "click", transport: "bg.skylight", delivered: true, cursorMoved: true,
                                      frontChanged: false, detail: "")
        XCTAssertTrue(row.line.hasPrefix("[ok  ] click"))
        XCTAssertTrue(row.line.contains("real cursor moved"))
        XCTAssertFalse(row.line.contains("frontmost"))
        XCTAssertEqual(row.json.serialized(),
                       #"{"action":"click","transport":"bg.skylight","delivered":true,"cursor_moved":true,"front_changed":false,"detail":""}"#)
    }

    func testTheRecordingPosterDescribesWhatWouldHaveBeenPosted() throws {
        let poster = RecordingPoster()
        let factory = EventFactory(skylight: nil)
        let key = try XCTUnwrap(factory.key(vk: 35, down: true, flags: [.maskCommand], isRepeat: false, pid: 1))
        poster.post(key, toPid: 500, authEnvelope: false)
        poster.postRecord(EventFactory.focusRecord(windowId: 7, focus: true), toWindow: 7)
        poster.postRecord([1, 2, 3], toWindow: 7)
        poster.warpCursor(to: CGPoint(x: 1, y: 2))
        XCTAssertEqual(poster.entries.count, 4)
        XCTAssertEqual(poster.events.first?.pid, 500, "the pid the event was posted to")
        XCTAssertEqual(poster.entries[2], .record(focus: nil, windowId: 7))
        let json = poster.jsonEntries.map { $0.serialized() }
        XCTAssertTrue(json[0].contains(#""path":"pid""#) && json[0].contains(#""vk":35"#) && json[0].contains(#""kind":"keyDown""#))
        XCTAssertEqual(json[1], #"{"path":"record","focus":true,"window":7}"#)
        XCTAssertEqual(json[3], #"{"path":"warp","gx":1,"gy":2}"#)
        poster.removeAll()
        XCTAssertTrue(poster.entries.isEmpty)
        XCTAssertEqual(poster.transport, .bgSkyLight)
    }
}

private extension ConfigLayer {
    /// Resolves the layer the way `serve` does, without files.
    @discardableResult
    func resolvedForTest() throws -> Config {
        try Config.load(flags: self, environment: [:]) { _ in nil }
    }
}
