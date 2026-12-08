import XCTest
import KeyholeCore
@testable import KeyholeHost

final class NativeWindowHitTests: XCTestCase {
    let display = CGRect(x: -1024, y: 0, width: 1024, height: 768)
    let point = CGPoint(x: -550, y: 250)

    func testDockSurfaceRequiresPositiveMouseHitOnImmediatelyUnderlyingTarget() {
        let dock = WindowRect(id: 11, pid: 33, layer: 20, rect: display, cls: .foreign)
        let target = WindowRect(id: 21, pid: 44, layer: 0, rect: CGRect(x: -600, y: 200, width: 200, height: 100), cls: .standard)
        let other = WindowRect(id: 31, pid: 55, layer: 0, rect: target.rect, cls: .foreign)
        func hit(_ all: [WindowRect], window: UInt32?, group: [WindowRect]? = nil) -> WindowRect? {
            let snapshot = WindowSnapshot(takenAt: 0, all: all, target: group ?? [target], displays: [display])
            return NativeWindowHit.front(in: snapshot, at: point, isSystemDock: { $0 == 33 }, mouseWindow: { _ in window })
        }
        XCTAssertEqual(hit([dock, target], window: target.id), target)
        XCTAssertNil(hit([dock, target], window: dock.id))
        XCTAssertNil(hit([dock, target], window: nil))
        XCTAssertNil(hit([dock, other, target], window: target.id))
        XCTAssertNil(hit([dock, target], window: target.id, group: []))
        var wrongOwner = dock
        wrongOwner.pid = other.pid
        XCTAssertEqual(hit([wrongOwner, target], window: target.id), wrongOwner)
        var wrongLayer = dock
        wrongLayer.layer = 19
        XCTAssertEqual(hit([wrongLayer, target], window: target.id), wrongLayer)
        var dockStrip = dock
        dockStrip.rect = target.rect
        XCTAssertEqual(hit([dockStrip, target], window: target.id), dockStrip)
        XCTAssertEqual(hit([other, target], window: target.id), other)
        var panel = target
        panel.cls = .filePanel
        XCTAssertNil(hit([dock, panel], window: panel.id, group: [panel]))
        var unlisted = target
        unlisted.cls = .unknown
        let menu = WindowSnapshot(takenAt: 0, all: [dock, unlisted], target: [unlisted], displays: [display])
        XCTAssertNil(NativeWindowHit.front(in: menu, at: point, isSystemDock: { _ in true }, mouseWindow: { _ in unlisted.id }))
        XCTAssertNil(NativeWindowHit.front(in: menu, at: point, provenPopupID: 999, isSystemDock: { _ in true }, mouseWindow: { _ in unlisted.id }))
        XCTAssertEqual(NativeWindowHit.front(in: menu, at: point, provenPopupID: unlisted.id, isSystemDock: { _ in true },
                                             mouseWindow: { _ in unlisted.id }), unlisted)
    }

    func testAppKitCoordinatesUseTheSameGlobalOriginOnSecondaryScreens() {
        XCTAssertEqual(NativeWindowHit.appKitPoint(CGPoint(x: -300, y: -150), primaryHeight: 768),
                       CGPoint(x: -300, y: 918))
        XCTAssertEqual(NativeWindowHit.appKitPoint(CGPoint(x: 30, y: 1000), primaryHeight: 768),
                       CGPoint(x: 30, y: -232))
    }

    func testInputQueueRefusesWhenTheMainThreadIsWaitingForIt() async {
        await MainActor.run {
            let finished = DispatchSemaphore(value: 0)
            let hit = Locked<UInt32?>(123)
            DispatchQueue.global().async {
                hit.set(NativeWindowHit.mouseDownWindow(CGPoint(x: 17, y: 19)))
                finished.signal()
            }
            XCTAssertEqual(finished.wait(timeout: .now() + .seconds(2)), .success)
            XCTAssertNil(hit.value)
        }
    }
}
