import Foundation
import XCTest
import KeyholeCore
@testable import KeyholeHost

final class WindowSnapshotPublicationTests: XCTestCase {
    private static let frame = CGRect(x: 10, y: 10, width: 400, height: 240)

    private static func picture(_ at: Double, _ rect: CGRect, cls: WindowClass = .standard) -> WindowSnapshot {
        let window = WindowRect(id: 8, pid: 4, layer: 0, rect: rect, cls: cls)
        return WindowSnapshot(takenAt: at, all: [window], target: [window], displays: [])
    }

    func testAPublisherFinishingLateCannotRollBackTheNewerRead() {
        let order = Locked(WindowSnapshotPublication())
        order.withLock { $0.setGroup([4]) }
        let first = order.withLock { $0.begin() }
        let second = order.withLock { $0.begin() }
        XCTAssertEqual(first.group, [4])
        let old = Self.picture(1, Self.frame)
        let new = Self.picture(2, Self.frame.offsetBy(dx: 30, dy: 0))
        let newerDone = DispatchSemaphore(value: 0)
        let both = DispatchGroup()
        let sampled = Locked(WindowSnapshot.empty)
        DispatchQueue.global().async(group: both) {
            newerDone.wait()
            sampled.set(order.withLock { $0.finish(first.id, old, requiringOwnSample: true) })
        }
        DispatchQueue.global().async(group: both) {
            _ = order.withLock { $0.finish(second.id, new, requiringOwnSample: false) }
            newerDone.signal()
        }
        XCTAssertEqual(both.wait(timeout: .now() + 3), .success)
        XCTAssertEqual(sampled.value, old)
        XCTAssertEqual(order.value.latest, new)
        // A normal caller that started before the new sample receives the newest available one.
        XCTAssertEqual(order.withLock { $0.finish(first.id, old, requiringOwnSample: false) }, new)
    }

    func testChangingGroupInvalidatesInflightReadsEvenWhenTheSamePIDsReturn() {
        var state = WindowSnapshotPublication()
        state.setGroup([4])
        let first = state.begin()
        state.setGroup([5])
        state.setGroup([4])
        let new = state.begin()
        let picture = Self.picture(2, Self.frame)
        XCTAssertEqual(state.finish(new.id, picture, requiringOwnSample: false), picture)
        XCTAssertEqual(state.finish(first.id, Self.picture(1, Self.frame), requiringOwnSample: true), .empty)
        XCTAssertEqual(state.latest, picture)
    }

    func testPreviewRequiresItsOwnObservationAndNewestKnownGeometry() {
        let rect = Self.frame
        let window = PreviewWindow(id: 8, pid: 4, bundleID: "fixture", lockGeneration: 0, size: rect.size)
        let same = Self.picture(1, rect)
        let moved = Self.picture(2, rect.offsetBy(dx: 30, dy: 0))
        let masked = Self.picture(3, rect, cls: .filePanel)
        XCTAssertEqual(PreviewGeometryCheck.evaluate(window, expected: rect, observed: same, latest: same), .confirmed)
        XCTAssertEqual(PreviewGeometryCheck.evaluate(window, expected: rect, observed: moved, latest: same), .changed)
        XCTAssertEqual(PreviewGeometryCheck.evaluate(window, expected: rect, observed: same, latest: moved), .changed)
        XCTAssertEqual(PreviewGeometryCheck.evaluate(window, expected: rect, observed: masked, latest: same), .denied)
        XCTAssertEqual(PreviewGeometryCheck.evaluate(window, expected: rect, observed: same, latest: .empty), .denied)
    }
}
