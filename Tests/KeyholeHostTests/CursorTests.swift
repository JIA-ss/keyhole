import XCTest
import KeyholeCore
@testable import KeyholeHost

final class CursorTests: XCTestCase {
    private final class Sink: InputSink {
        var status = InputSinkStatus(permitted: true, state: .on, mode: .background, hover: true)
        var onStatusChange: (() -> Void)?
        var onNote: ((NoteKind, NoteReason) -> Void)?
        var pending: ((TargetCursor?) -> Void)?
        func submit(_ event: InputEvent, from logId: String) -> NoteReason? { nil }
        func flush(_ reason: InputFlushReason) {}
        func restore() -> NoteReason? { nil }
        func setMode(_ mode: InputMode) -> NoteReason? { status.mode = mode; return nil }
        func readTargetCursor(_ completion: @escaping (TargetCursor?) -> Void) { pending = completion }
    }

    func testCursorObservationOnlyReachesItsLiveTakeoverController() throws {
        let sink = Sink()
        let h = HubHarness(["--allow-takeover"], inputOverride: sink)
        let (owner, first) = h.connect()
        let (other, second) = h.connect()
        func sample() throws -> (TargetCursor?) -> Void {
            sink.pending = nil
            h.hub.tick(now: h.clock.monotonic())
            return try XCTUnwrap(sink.pending)
        }
        h.hub.tick(now: h.clock.monotonic())
        XCTAssertNil(sink.pending)
        h.hub.received(text: #"{"t":"set","mode":"takeover"}"#, from: owner)
        try sample()(.text)
        h.queue.sync {}
        XCTAssertEqual(first.messages("state").last?["cursor"] as? String, "text")
        XCTAssertNil(second.messages("state").last?["cursor"])
        let stale = try sample()
        h.hub.received(text: #"{"t":"ctl","a":"take"}"#, from: other)
        stale(.pointer)
        h.queue.sync {}
        XCTAssertNil(first.messages("state").last?["cursor"])
        XCTAssertNil(second.messages("state").last?["cursor"])
        h.hub.received(text: #"{"t":"set","mode":"takeover"}"#, from: other)
        let locked = try sample()
        h.source.currentStatus.session = .locked
        locked(.crosshair)
        h.queue.sync {}
        XCTAssertNil(second.messages("state").last?["cursor"])
    }

    func testOnlyTheLastDeliveredUnobscuredWindowAtTheRealPointerIsEligible() {
        let rect = CGRect(x: 0, y: 0, width: 100, height: 90)
        let position = CGPoint(x: 20, y: 30)
        let pointer = ResolvedPointer(pid: 12, windowId: 7, windowRect: rect, global: position, local: position)
        let target = WindowRect(id: 7, pid: 12, layer: 0, rect: rect, cls: .standard)
        var windows = WindowSnapshot(takenAt: 0, all: [target], target: [target], displays: [rect])
        let rawHit: (WindowSnapshot, CGPoint) -> WindowRect? = { TakeoverCheck.topmost(at: $1, in: $0.all) }
        XCTAssertTrue(TakeoverCheck.ownsCursorWindow(pointer, at: position, in: windows, hitTest: rawHit))
        XCTAssertFalse(TakeoverCheck.ownsCursorWindow(pointer, at: CGPoint(x: 30, y: 30), in: windows, hitTest: rawHit))
        for front in [WindowRect(id: 8, pid: 13, layer: 0, rect: rect, cls: .foreign),
                      WindowRect(id: 9, pid: 12, layer: 0, rect: rect, cls: .standard),
                      WindowRect(id: 7, pid: 12, layer: 0, rect: rect, cls: .filePanel)] {
            windows.all = [front, target]
            XCTAssertFalse(TakeoverCheck.ownsCursorWindow(pointer, at: position, in: windows, hitTest: rawHit))
        }
        let dock = WindowRect(id: 10, pid: 13, layer: 20, rect: rect, cls: .foreign)
        windows.all = [dock, target]
        XCTAssertTrue(TakeoverCheck.ownsCursorWindow(pointer, at: position, in: windows, hitTest: { _, _ in target }))
        XCTAssertFalse(TakeoverCheck.ownsCursorWindow(pointer, at: position, in: windows, hitTest: { _, _ in dock }))
        XCTAssertFalse(TakeoverCheck.ownsCursorWindow(pointer, at: position, in: windows, hitTest: { _, _ in nil }))
    }
}
