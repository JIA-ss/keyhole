import XCTest
import KeyholeCore
@testable import KeyholeHost

extension FakeSource: WindowPreviewProviding {
    var supportsWindowPreviews: Bool { !previewCandidates.isEmpty }
    func previewWindows(completion: @escaping ([PreviewWindow]) -> Void) { completion(previewCandidates) }
    func previewStillAllowed(_ window: PreviewWindow) -> Bool {
        currentStatus.session == .ok && previewCandidates.contains(window)
    }
    func previewPicture(_ window: PreviewWindow, maxEdge: Int, completion: @escaping (PreviewCaptureResult) -> Void) {
        completion(.picture(PreviewPicture(jpeg: .init(data: Data([0x29]), width: 73, height: 49),
                                           rect: CGRect(origin: .zero, size: window.size))))
    }
}

extension RecordingBackend: PreviewGesturePosting {
    func postPreview(_ gesture: PreviewGesture, at point: ResolvedPointer, check: () -> NoteReason?) throws {
        if let why = check() { throw BackendRefusal(why) }
        switch gesture {
        case .click(let n):
            try press(point, button: .left, down: true, count: n, flags: [])
            try press(point, button: .left, down: false, count: n, flags: [])
        case .wheel(let dx, let dy):
            try scroll(point, dx: dx, dy: dy, flags: [])
        }
    }
}

private final class PreviewRecordingSink: InputSink, WindowGestureSink {
    let recorder = RecordingInputSink(allowTakeover: false)
    var status: InputSinkStatus { recorder.status }
    var onStatusChange: (() -> Void)?
    var onNote: ((NoteKind, NoteReason) -> Void)?
    func submit(_ event: InputEvent, from logId: String) -> NoteReason? { recorder.submit(event, from: logId) }
    func flush(_ reason: InputFlushReason) { recorder.flush(reason) }
    func restore() -> NoteReason? { recorder.restore() }
    func setMode(_ mode: InputMode) -> NoteReason? { recorder.setMode(mode) }

    func performPreviewGesture(_ gesture: PreviewGesture, in window: PreviewWindow, picture: CGRect,
        x: Double, y: Double, authorized: @escaping () -> Bool, completion: @escaping (NoteReason?) -> Void) {
        guard authorized() else { completion(.notController); return }
        switch gesture {
        case .click(let count):
            _ = submit(.button(g: window.id, x: x, y: y, button: 0, down: true, count: count, mods: []), from: "fixture")
            completion(submit(.button(g: window.id, x: x, y: y, button: 0, down: false, count: count, mods: []), from: "fixture"))
        case .wheel(let dx, let dy):
            completion(submit(.wheel(g: window.id, x: x, y: y, dx: Int(dx), dy: Int(dy), mods: []), from: "fixture"))
        }
    }
}

final class WindowPreviewTests: XCTestCase {
    func testPreviewGesturesUseTheFrozenChildRectangleAndRefuseCoveredOrReclassifiedPoints() {
        let h = RouterHarness()
        let main = RouterHarness.window
        let child = WindowRect(id: 98, pid: main.pid, layer: 0, rect: CGRect(x: 30, y: 50, width: 200, height: 100), cls: .standard)
        let window = PreviewWindow(id: child.id, pid: child.pid, bundleID: "fixture", lockGeneration: 0, size: child.rect.size)
        func perform(_ gesture: PreviewGesture, allowed: Bool = true) -> NoteReason? {
            let done = expectation(description: "preview gesture")
            var result: NoteReason?
            h.router.performPreviewGesture(gesture, in: window, picture: child.rect, x: 0.25, y: 0.5,
                authorized: { allowed }) { result = $0; done.fulfill() }
            wait(for: [done], timeout: 2)
            return result
        }
        h.environment.live = [child]
        XCTAssertNil(perform(.click(count: 1)))
        XCTAssertEqual(h.backend.calls, [
            .press(window: 98, global: CGPoint(x: 80, y: 100), local: CGPoint(x: 50, y: 50), button: .left, down: true, count: 1, flags: 0),
            .press(window: 98, global: CGPoint(x: 80, y: 100), local: CGPoint(x: 50, y: 50), button: .left, down: false, count: 1, flags: 0)
        ])
        XCTAssertNil(perform(.wheel(dx: 0, dy: -8)))
        XCTAssertEqual(h.backend.calls.last, .scroll(window: 98, dx: 0, dy: -8))
        let cover = WindowRect(id: 99, pid: main.pid + 1, layer: 0, rect: child.rect, cls: .foreign)
        h.environment.live = [cover, child]
        XCTAssertEqual(perform(.click(count: 1)), .blockedWindow)
        h.environment.live = [child]
        h.panelGuard.classes[child.id] = .filePanel
        XCTAssertEqual(perform(.wheel(dx: 0, dy: 8)), .blockedWindow)
        h.panelGuard.classes[child.id] = .standard
        var permit = true
        h.panelGuard.onPointerClassification = { _, _ in permit = false }
        let revoked = expectation(description: "permission revoked during AX")
        h.router.performPreviewGesture(.click(count: 1), in: window, picture: child.rect, x: 0.25, y: 0.5,
            authorized: { permit }) { why in XCTAssertEqual(why, .notController); revoked.fulfill() }
        wait(for: [revoked], timeout: 2)
        h.panelGuard.onPointerClassification = { _, _ in h.environment.live = [cover, child] }
        XCTAssertEqual(perform(.click(count: 1)), .blockedWindow)
        XCTAssertEqual(perform(.click(count: 1), allowed: false), .notController)
        XCTAssertEqual(h.backend.calls.count, 3)
    }

    func testTicketRequiresItsControllerSessionAndOnlyCarriesTheSelectedFrames() throws {
        let input = PreviewRecordingSink()
        let h = HubHarness(withSink: false, inputOverride: input)
        h.source.previewCandidates = [PreviewWindow(id: 99, pid: 170, bundleID: "fixture", lockGeneration: 0,
                                                    size: CGSize(width: 73, height: 49))]
        let session = h.session(.proxiedHTTPS)
        let (parent, root) = h.connect(.proxiedHTTPS, session: session)
        h.hub.received(text: #"{"t":"act","a":"windows"}"#, from: parent)
        h.queue.sync {}
        let list = try XCTUnwrap(root.messages("windows").last?["items"] as? [[String: Any]])
        let token = try XCTUnwrap(list.first?["token"] as? String)
        XCTAssertEqual(token.count, 32)
        let hello = #"{"t":"hello","v":1,"codec":"jpeg","role":"view","dpr":1,"vw":400,"vh":300,"windowToken":"\#(token)"}"#
        let (foreign, wrong) = h.connect(.proxiedHTTPS, hello: false)
        h.hub.received(text: hello, from: foreign)
        XCTAssertNotNil(wrong.closed)
        let (child, preview) = h.connect(.proxiedHTTPS, session: session, hello: false)
        h.hub.received(text: hello, from: child)
        h.queue.sync {}
        XCTAssertEqual(preview.messages("hello").first?["role"] as? String, "view")
        XCTAssertEqual(preview.binaries.first?.last, 0x29)
        XCTAssertTrue(root.binaries.isEmpty)
        h.hub.received(text: #"{"t":"ack","seq":1}"#, from: child)
        for _ in 0..<5 {
            h.clock.advance(by: 1)
            h.hub.tick(now: h.clock.monotonic())
            h.queue.sync {}
        }
        XCTAssertEqual(child.previewPollInterval, 1)
        XCTAssertEqual(preview.binaries.count, 1, "static previews should not retransmit identical JPEGs")
        h.hub.deliver(FakeSource.jpegFrame())
        XCTAssertEqual(preview.binaries.count, 1)
        XCTAssertEqual(root.binaries.count, 1)
        let (other, replay) = h.connect(.proxiedHTTPS, session: session, hello: false)
        h.hub.received(text: hello, from: other)
        XCTAssertNotNil(replay.closed)
        h.hub.received(text: #"{"t":"ctl","a":"take"}"#, from: child)
        XCTAssertEqual(preview.messages("note").last?["why"] as? String, "view_only")
        let down = #"{"t":"b","g":1,"x":0.5,"y":0.5,"btn":0,"down":true,"n":1,"mods":0}"#
        let up = #"{"t":"b","g":1,"x":0.5,"y":0.5,"btn":0,"down":false,"n":1,"mods":0}"#
        h.hub.received(text: down, from: child)
        h.hub.received(text: up, from: child)
        XCTAssertTrue(input.recorder.entries.isEmpty)
        h.hub.received(text: #"{"t":"act","a":"windowPointer"}"#, from: child)
        XCTAssertEqual(preview.messages("state").last?["previewPointer"] as? Bool, true)
        h.hub.received(text: down, from: child)
        h.hub.received(text: up, from: child)
        h.queue.sync {}
        XCTAssertEqual(input.recorder.entries.count, 2)
        h.hub.received(text: #"{"t":"text","s":"blocked"}"#, from: child)
        XCTAssertEqual(input.recorder.entries.count, 2)
        h.hub.received(text: #"{"t":"set","paused":true}"#, from: child)
        h.hub.tick(now: h.clock.monotonic())
        h.queue.sync {}
        XCTAssertEqual(preview.binaries.count, 1)
        h.hub.received(text: #"{"t":"set","paused":false}"#, from: child)
        h.hub.tick(now: h.clock.monotonic())
        h.queue.sync {}
        XCTAssertEqual(preview.binaries.count, 2, "restoring a hidden preview should deliver its current picture")
        h.hub.detached(parent, code: 1000)
        XCTAssertNotNil(preview.closed)
        XCTAssertFalse(h.hub.isController(session: session.id))
    }
}
