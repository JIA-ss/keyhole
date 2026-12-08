import XCTest
import KeyholeCore
@testable import KeyholeHost

extension FakeSource: WindowPreviewProviding {
    var supportsWindowPreviews: Bool { !previewCandidates.isEmpty }
    func previewWindows(completion: @escaping ([PreviewWindow]) -> Void) { completion(previewCandidates) }
    func previewStillAllowed(_ window: PreviewWindow) -> Bool {
        currentStatus.session == .ok && previewCandidates.contains(window)
    }
    func previewPicture(_ window: PreviewWindow, maxEdge: Int, completion: @escaping (JPEGEncoder.Picture?) -> Void) {
        completion(.init(data: Data([0x29]), width: 73, height: 49))
    }
}

final class WindowPreviewTests: XCTestCase {
    func testTicketRequiresItsControllerSessionAndOnlyCarriesTheSelectedFrames() throws {
        let h = HubHarness()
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
        h.hub.deliver(FakeSource.jpegFrame())
        XCTAssertEqual(preview.binaries.count, 1)
        XCTAssertEqual(root.binaries.count, 1)
        let (other, replay) = h.connect(.proxiedHTTPS, session: session, hello: false)
        h.hub.received(text: hello, from: other)
        XCTAssertNotNil(replay.closed)
        h.hub.received(text: #"{"t":"ctl","a":"take"}"#, from: child)
        XCTAssertEqual(preview.messages("note").last?["why"] as? String, "view_only")
        h.hub.received(text: #"{"t":"set","paused":true}"#, from: child)
        h.hub.tick(now: h.clock.monotonic())
        h.queue.sync {}
        XCTAssertEqual(preview.binaries.count, 1)
        h.hub.detached(parent, code: 1000)
        XCTAssertNotNil(preview.closed)
        XCTAssertFalse(h.hub.isController(session: session.id))
    }
}
