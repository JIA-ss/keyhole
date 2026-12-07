import XCTest
import CoreGraphics
@testable import KeyholeCore

private func win(_ id: UInt32, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat,
                 cls: WindowClass = .standard, layer: Int = 0, alpha: Double = 1) -> WindowRect {
    WindowRect(id: id, pid: 100, layer: layer, rect: CGRect(x: x, y: y, width: w, height: h), alpha: alpha, cls: cls)
}

final class StageGeometryTests: XCTestCase {
    func testMapNormalizedCorners() {
        let g = StageGeometry(stage: CGRect(x: 100, y: 50, width: 800, height: 600), k: 1, windows: [])
        XCTAssertEqual(g.mapNormalized(nx: 0, ny: 0), CGPoint(x: 100, y: 50))
        XCTAssertEqual(g.mapNormalized(nx: 1, ny: 1), CGPoint(x: 900, y: 650))
        XCTAssertEqual(g.mapNormalized(nx: 0.5, ny: 0.25), CGPoint(x: 500, y: 200))
    }

    func testMappingIsIndependentOfTheOutputScale() {
        // Normalised coordinates address the stage in points. A Retina (k = 2) or downscaled
        // (k = 0.75) picture of the same stage maps identically.
        let stage = CGRect(x: 40, y: 60, width: 640, height: 400)
        let points = [(0.0, 0.0), (0.1, 0.9), (0.5, 0.5), (0.999, 0.001)]
        let reference = points.map { StageGeometry(stage: stage, k: 1, windows: []).mapNormalized(nx: $0.0, ny: $0.1) }
        for k in [2.0, 1.5, 0.75] {
            let g = StageGeometry(stage: stage, k: k, windows: [])
            XCTAssertEqual(points.map { g.mapNormalized(nx: $0.0, ny: $0.1) }, reference, "k = \(k)")
        }
    }

    func testRetinaPixelToPointRoundTrip() {
        // The client sees a 1600x1000 px picture of an 800x500 pt stage (k = 2). A click on output
        // pixel (px, py) is sent as (px + 0.5) / width; it must land on the point px / k.
        let stage = CGRect(x: 200, y: 100, width: 800, height: 500)
        let g = StageGeometry(stage: stage, k: 2, windows: [])
        for (px, py) in [(0, 0), (1, 1), (799, 499), (800, 500), (1599, 999)] {
            let p = g.mapNormalized(nx: (Double(px) + 0.5) / 1600, ny: (Double(py) + 0.5) / 1000)
            XCTAssertEqual(Double(p.x), 200 + (Double(px) + 0.5) / 2, accuracy: 1e-9)
            XCTAssertEqual(Double(p.y), 100 + (Double(py) + 0.5) / 2, accuracy: 1e-9)
        }
    }

    func testCroppedStageOnASecondaryDisplay() {
        // Display at global (-1920, 0); the stage is the crop (300, 200, 640, 480) of that display.
        let frame = StageGeometry.fromFrame(displayOrigin: CGPoint(x: -1920, y: 0), screenRect: CGRect(x: 300, y: 200, width: 640, height: 480),
                                            scaleFactor: 2, contentScale: 1, outputWidth: 1280)
        XCTAssertEqual(frame.stage, CGRect(x: -1620, y: 200, width: 640, height: 480))
        XCTAssertEqual(frame.k, 2)
        let window = win(1, -1600, 220, 400, 300)
        let g = StageGeometry(stage: frame.stage, k: frame.k, windows: [window])
        // Stage centre.
        XCTAssertEqual(g.mapNormalized(nx: 0.5, ny: 0.5), CGPoint(x: -1300, y: 440))
        guard case .success(let hit) = g.resolve(nx: 0.5, ny: 0.5, live: [window]) else { return XCTFail() }
        XCTAssertEqual(hit.global, CGPoint(x: -1300, y: 440))
        XCTAssertEqual(hit.local, CGPoint(x: 300, y: 220))
        // The strip of the stage left of the window is not the target.
        XCTAssertEqual(g.resolve(nx: 0.01, ny: 0.5, live: [window]), .failure(.outsideTarget))
    }

    func testFromFrameScale() {
        let rect = CGRect(x: 0, y: 0, width: 800, height: 600)
        XCTAssertEqual(StageGeometry.fromFrame(displayOrigin: .zero, screenRect: rect, scaleFactor: 2, contentScale: 1, outputWidth: 1600).k, 2)
        XCTAssertEqual(StageGeometry.fromFrame(displayOrigin: .zero, screenRect: rect, scaleFactor: 2, contentScale: 0.5, outputWidth: 800).k, 1)
        XCTAssertEqual(StageGeometry.fromFrame(displayOrigin: .zero, screenRect: rect, scaleFactor: 1, contentScale: 1, outputWidth: 800).k, 1)
        XCTAssertEqual(StageGeometry.fromFrame(displayOrigin: .zero, screenRect: rect, scaleFactor: 2, contentScale: 0.75, outputWidth: 1200).k, 1.5)
        // Attachments that disagree with the real buffer by more than 2 %: the buffer wins.
        XCTAssertEqual(StageGeometry.fromFrame(displayOrigin: .zero, screenRect: rect, scaleFactor: 2, contentScale: 1, outputWidth: 800).k, 1)
        // Missing or absurd attachments.
        XCTAssertEqual(StageGeometry.fromFrame(displayOrigin: .zero, screenRect: rect, scaleFactor: 0, contentScale: 0, outputWidth: 1600).k, 2)
        XCTAssertEqual(StageGeometry.fromFrame(displayOrigin: .zero, screenRect: rect, scaleFactor: .nan, contentScale: 1, outputWidth: 1600).k, 2)
        XCTAssertEqual(StageGeometry.fromFrame(displayOrigin: .zero, screenRect: .zero, scaleFactor: 0, contentScale: 0, outputWidth: 0).k, 1)
        // Even-rounding of the output (801 pt wide stage, 800 px output) keeps the declared scale.
        XCTAssertEqual(StageGeometry.fromFrame(displayOrigin: .zero, screenRect: CGRect(x: 0, y: 0, width: 801, height: 601),
                                               scaleFactor: 1, contentScale: 1, outputWidth: 800).k, 1)
    }

    func testHitTestUsesFrontToBackOrder() {
        let back = win(1, 0, 0, 400, 300)
        let front = win(2, 100, 100, 100, 100, cls: .popup, layer: 101)
        let g = StageGeometry(stage: CGRect(x: 0, y: 0, width: 400, height: 300), k: 1, windows: [front, back])
        XCTAssertEqual(g.hitTest(CGPoint(x: 150, y: 150))?.window.id, 2)
        XCTAssertEqual(g.hitTest(CGPoint(x: 150, y: 150))?.local, CGPoint(x: 50, y: 50))
        XCTAssertEqual(g.hitTest(CGPoint(x: 50, y: 50))?.window.id, 1)
        XCTAssertEqual(g.hitTest(CGPoint(x: 50, y: 50))?.local, CGPoint(x: 50, y: 50))
        XCTAssertNil(g.hitTest(CGPoint(x: 500, y: 50)))
    }

    func testWindowEdgesAreHalfOpen() {
        let w = win(1, 10, 20, 100, 50)
        XCTAssertTrue(w.contains(CGPoint(x: 10, y: 20)))
        XCTAssertTrue(w.contains(CGPoint(x: 109.999, y: 69.999)))
        XCTAssertFalse(w.contains(CGPoint(x: 110, y: 20)))
        XCTAssertFalse(w.contains(CGPoint(x: 10, y: 70)))
        XCTAssertFalse(w.contains(CGPoint(x: 9.999, y: 20)))
        // Two windows side by side: the shared edge belongs to exactly one.
        let left = win(1, 0, 0, 100, 100), right = win(2, 100, 0, 100, 100)
        XCTAssertEqual(StageGeometry.hitTest(CGPoint(x: 100, y: 50), in: [left, right])?.window.id, 2)
    }

    func testResolveRejectsCoordinatesOutsideTheUnitSquare() {
        let w = win(1, 0, 0, 400, 300)
        let g = StageGeometry(stage: CGRect(x: 0, y: 0, width: 400, height: 300), k: 1, windows: [w])
        for (nx, ny) in [(-0.001, 0.5), (1.001, 0.5), (0.5, -0.1), (0.5, 1.5), (Double.nan, 0.5), (0.5, Double.infinity), (-Double.infinity, 0)] {
            XCTAssertEqual(g.resolve(nx: nx, ny: ny, live: [w]), .failure(.outsideTarget), "\(nx), \(ny)")
        }
        XCTAssertNotNil(try? g.resolve(nx: 0, ny: 0, live: [w]).get())
        XCTAssertEqual(g.resolve(nx: 1, ny: 1, live: [w]), .failure(.outsideTarget), "the far edge is outside the half-open window")
    }

    func testResolveOnBackgroundBetweenWindowsIsOutsideTarget() {
        let a = win(1, 0, 0, 100, 100), b = win(2, 300, 0, 100, 100)
        let g = StageGeometry(stage: CGRect(x: 0, y: 0, width: 400, height: 100), k: 1, windows: [a, b])
        XCTAssertEqual(g.resolve(nx: 0.5, ny: 0.5, live: [a, b]), .failure(.outsideTarget))
        XCTAssertEqual(try? g.resolve(nx: 0.1, ny: 0.5, live: [a, b]).get().window.id, 1)
        XCTAssertEqual(try? g.resolve(nx: 0.9, ny: 0.5, live: [a, b]).get().window.id, 2)
    }

    func testReanchorFollowsAWindowThatMoved() {
        // The frame showed the window at (100, 100); by the time the click arrives it is at (160, 130).
        let shown = win(1, 100, 100, 400, 300)
        let g = StageGeometry(stage: CGRect(x: 0, y: 0, width: 800, height: 600), k: 1, windows: [shown])
        let live = [win(1, 160, 130, 400, 300)]
        guard case .success(let r) = g.resolve(nx: 0.25, ny: 0.25, live: live) else { return XCTFail() }
        XCTAssertEqual(r.local, CGPoint(x: 100, y: 50), "the same spot inside the window")
        XCTAssertEqual(r.global, CGPoint(x: 260, y: 180), "at the window's present position")
        XCTAssertEqual(r.window.rect.origin, CGPoint(x: 160, y: 130))
    }

    func testReanchorDropsWhenTheWindowIsGone() {
        let shown = win(1, 100, 100, 400, 300)
        let g = StageGeometry(stage: CGRect(x: 0, y: 0, width: 800, height: 600), k: 1, windows: [shown])
        XCTAssertEqual(g.resolve(nx: 0.25, ny: 0.25, live: []), .failure(.staleGeom))
        XCTAssertEqual(g.resolve(nx: 0.25, ny: 0.25, live: [win(2, 100, 100, 400, 300)]), .failure(.staleGeom))
    }

    func testReanchorDropsWhenTheWindowShrankAwayFromThePoint() {
        let shown = win(1, 0, 0, 400, 300)
        let g = StageGeometry(stage: CGRect(x: 0, y: 0, width: 400, height: 300), k: 1, windows: [shown])
        XCTAssertEqual(g.resolve(nx: 0.9, ny: 0.9, live: [win(1, 0, 0, 200, 150)]), .failure(.staleGeom))
        XCTAssertNotNil(try? g.resolve(nx: 0.1, ny: 0.1, live: [win(1, 0, 0, 200, 150)]).get())
    }

    func testReanchorDropsWhenAnotherWindowNowCoversThePoint() {
        // A sheet or popup opened over the spot after the frame was captured: the click was aimed
        // at what the user saw, not at the new window.
        let shown = win(1, 0, 0, 400, 300)
        let g = StageGeometry(stage: CGRect(x: 0, y: 0, width: 400, height: 300), k: 1, windows: [shown])
        let live = [win(9, 150, 100, 100, 100, cls: .popup, layer: 101), win(1, 0, 0, 400, 300)]
        XCTAssertEqual(g.resolve(nx: 0.5, ny: 0.5, live: live), .failure(.staleGeom))
        XCTAssertNotNil(try? g.resolve(nx: 0.1, ny: 0.1, live: live).get())
    }

    func testBlockedWindowClassesRefuseThePointer() {
        for cls in [WindowClass.filePanel, .overlay, .unknown, .foreign] {
            let w = win(1, 0, 0, 400, 300, cls: cls)
            let g = StageGeometry(stage: CGRect(x: 0, y: 0, width: 400, height: 300), k: 1, windows: [w])
            XCTAssertEqual(g.resolve(nx: 0.5, ny: 0.5, live: [w]), .failure(.blockedWindow), "\(cls)")
        }
        for cls in [WindowClass.standard, .popup] {
            let w = win(1, 0, 0, 400, 300, cls: cls)
            let g = StageGeometry(stage: CGRect(x: 0, y: 0, width: 400, height: 300), k: 1, windows: [w])
            XCTAssertNotNil(try? g.resolve(nx: 0.5, ny: 0.5, live: [w]).get(), "\(cls)")
        }
    }

    func testTheLiveClassDecidesNotTheClassInTheFrame() {
        // Shown as a standard window, since classified as a file panel: refuse.
        let g = StageGeometry(stage: CGRect(x: 0, y: 0, width: 400, height: 300), k: 1, windows: [win(1, 0, 0, 400, 300)])
        XCTAssertEqual(g.resolve(nx: 0.5, ny: 0.5, live: [win(1, 0, 0, 400, 300, cls: .filePanel)]), .failure(.blockedWindow))
        // Shown while still unknown, since classified standard: allowed.
        let h = StageGeometry(stage: CGRect(x: 0, y: 0, width: 400, height: 300), k: 1, windows: [win(1, 0, 0, 400, 300, cls: .unknown)])
        XCTAssertNotNil(try? h.resolve(nx: 0.5, ny: 0.5, live: [win(1, 0, 0, 400, 300)]).get())
    }

    func testABlockedWindowInFrontShadowsTheWindowBehind() {
        let panel = win(5, 100, 50, 200, 200, cls: .filePanel)
        let main = win(1, 0, 0, 400, 300)
        let g = StageGeometry(stage: CGRect(x: 0, y: 0, width: 400, height: 300), k: 1, windows: [panel, main])
        XCTAssertEqual(g.resolve(nx: 0.5, ny: 0.5, live: [panel, main]), .failure(.blockedWindow))
        XCTAssertEqual(try? g.resolve(nx: 0.05, ny: 0.05, live: [panel, main]).get().window.id, 1)
    }

    func testPointerDropNotes() {
        XCTAssertEqual(PointerDrop.outsideTarget.note, .outsideTarget)
        XCTAssertEqual(PointerDrop.staleGeom.note, .staleGeom)
        XCTAssertEqual(PointerDrop.blockedWindow.note, .blockedWindow)
    }

    func testGeomMessage() {
        let g = StageGeometry(stage: CGRect(x: 108, y: 64, width: 800, height: 600), k: 2, windows: [])
        XCTAssertEqual(g.message(id: 7, firstStageOrigin: CGPoint(x: 100, y: 80)).json(),
                       #"{"t":"geom","g":7,"w":800,"h":600,"k":2,"ox":8,"oy":-16}"#)
    }

    func testWindowClassOrdering() {
        XCTAssertEqual(WindowClass.worst(.standard, .popup), .popup)
        XCTAssertEqual(WindowClass.worst(.filePanel, .unknown), .filePanel)
        XCTAssertEqual(WindowClass.worst(.overlay, .filePanel), .overlay)
        XCTAssertEqual(WindowClass.worst(of: [.standard, .unknown, .popup]), .unknown)
        XCTAssertEqual(WindowClass.worst(of: []), .standard)
        XCTAssertEqual(WindowClass.allCases.filter(\.allowsPointer), [.standard, .popup])
        XCTAssertEqual(WindowClass.allCases.filter(\.allowsKeys), [.standard, .popup])
    }
}

final class GeomKeyTests: XCTestCase {
    private let stage = CGRect(x: 0, y: 0, width: 800, height: 600)

    func testEqualInputsGiveEqualKeys() {
        let a = GeomKey(stage: stage, k: 2, windows: [win(1, 0, 0, 800, 600), win(2, 10, 10, 50, 50, cls: .popup)])
        let b = GeomKey(stage: stage, k: 2, windows: [win(1, 0, 0, 800, 600), win(2, 10, 10, 50, 50, cls: .popup)])
        XCTAssertEqual(a, b)
        XCTAssertEqual(a.hashValue, b.hashValue)
    }

    func testEveryComponentMatters() {
        let base = GeomKey(stage: stage, k: 1, windows: [win(1, 0, 0, 800, 600), win(2, 10, 10, 50, 50)])
        XCTAssertNotEqual(base, GeomKey(stage: stage.offsetBy(dx: 1, dy: 0), k: 1, windows: [win(1, 0, 0, 800, 600), win(2, 10, 10, 50, 50)]))
        XCTAssertNotEqual(base, GeomKey(stage: CGRect(x: 0, y: 0, width: 808, height: 600), k: 1, windows: [win(1, 0, 0, 800, 600), win(2, 10, 10, 50, 50)]))
        XCTAssertNotEqual(base, GeomKey(stage: stage, k: 2, windows: [win(1, 0, 0, 800, 600), win(2, 10, 10, 50, 50)]))
        XCTAssertNotEqual(base, GeomKey(stage: stage, k: 1, windows: [win(2, 10, 10, 50, 50), win(1, 0, 0, 800, 600)]), "z-order")
        XCTAssertNotEqual(base, GeomKey(stage: stage, k: 1, windows: [win(1, 0, 0, 800, 600), win(2, 11, 10, 50, 50)]), "a popup moved")
        XCTAssertNotEqual(base, GeomKey(stage: stage, k: 1, windows: [win(1, 0, 0, 800, 600), win(2, 10, 10, 50, 50, cls: .filePanel)]), "class")
        XCTAssertNotEqual(base, GeomKey(stage: stage, k: 1, windows: [win(1, 0, 0, 800, 600)]), "a popup closed")
        XCTAssertNotEqual(base, GeomKey(stage: stage, k: 1, windows: [win(1, 0, 0, 800, 600), win(3, 10, 10, 50, 50)]), "window id")
    }

    func testAlphaAndLayerAreNotPartOfTheKey() {
        let a = GeomKey(stage: stage, k: 1, windows: [win(1, 0, 0, 800, 600, layer: 0, alpha: 1)])
        let b = GeomKey(stage: stage, k: 1, windows: [win(1, 0, 0, 800, 600, layer: 3, alpha: 0.5)])
        XCTAssertEqual(a, b, "the key is (stage, k, ordered [(wid, rect, class)])")
    }
}

final class GeometryHistoryTests: XCTestCase {
    private func geometry(_ x: CGFloat, k: Double = 1) -> StageGeometry {
        StageGeometry(stage: CGRect(x: x, y: 0, width: 800, height: 600), k: k, windows: [win(1, x, 0, 800, 600)])
    }

    func testSameGeometryKeepsItsId() {
        var history = GeometryHistory()
        let first = history.record(geometry(0))
        XCTAssertEqual(first.id, 1)
        XCTAssertTrue(first.isNew)
        let again = history.record(geometry(0))
        XCTAssertEqual(again.id, 1)
        XCTAssertFalse(again.isNew)
        XCTAssertEqual(history.currentId, 1)
    }

    func testAChangeAllocatesANewId() {
        var history = GeometryHistory()
        XCTAssertEqual(history.record(geometry(0)).id, 1)
        let moved = history.record(geometry(8))
        XCTAssertEqual(moved.id, 2)
        XCTAssertTrue(moved.isNew)
        // Going back to an earlier geometry is still a change: ids never repeat.
        XCTAssertEqual(history.record(geometry(0)).id, 3)
        XCTAssertEqual(history.record(geometry(0, k: 2)).id, 4)
        XCTAssertEqual(history.lookup(1)?.stage.minX, 0)
        XCTAssertEqual(history.lookup(2)?.stage.minX, 8)
        XCTAssertEqual(history.lookup(4)?.k, 2)
        XCTAssertEqual(history.current?.k, 2)
    }

    func testKeepsTheLast64() {
        var history = GeometryHistory()
        XCTAssertEqual(history.capacity, 64)
        for i in 0..<100 { _ = history.record(geometry(CGFloat(i * 8))) }
        XCTAssertEqual(history.currentId, 100)
        XCTAssertNil(history.lookup(36), "older than 64 entries: the pointer event is dropped as stale")
        XCTAssertNotNil(history.lookup(37))
        XCTAssertEqual(history.lookup(37)?.stage.minX, 36 * 8)
        XCTAssertEqual(history.lookup(100)?.stage.minX, 99 * 8)
        XCTAssertNil(history.lookup(101))
        XCTAssertNil(history.lookup(0))
    }

    func testEmpty() {
        let history = GeometryHistory()
        XCTAssertNil(history.currentId)
        XCTAssertNil(history.current)
        XCTAssertNil(history.lookup(1))
    }

    func testIdWrapsPastZero() {
        var history = GeometryHistory(capacity: 4, firstId: UInt32.max - 1)
        XCTAssertEqual(history.record(geometry(0)).id, UInt32.max - 1)
        XCTAssertEqual(history.record(geometry(8)).id, UInt32.max)
        XCTAssertEqual(history.record(geometry(16)).id, 1, "0 is never used")
        XCTAssertEqual(history.lookup(UInt32.max)?.stage.minX, 8)
    }
}

final class WindowRulesTests: XCTestCase {
    private let display = CGRect(x: 0, y: 0, width: 1920, height: 1080)

    func testCoverage() {
        XCTAssertEqual(WindowRules.coverage(of: display, in: display), 1)
        XCTAssertEqual(WindowRules.coverage(of: CGRect(x: 0, y: 0, width: 960, height: 1080), in: display), 0.5)
        XCTAssertEqual(WindowRules.coverage(of: CGRect(x: -960, y: 0, width: 1920, height: 1080), in: display), 0.5, "only the part on the display counts")
        XCTAssertEqual(WindowRules.coverage(of: CGRect(x: 5000, y: 0, width: 10, height: 10), in: display), 0)
        XCTAssertEqual(WindowRules.coverage(of: display, in: .zero), 0)
    }

    func testOverlayRule() {
        // Layer 0 is a normal window however large; another layer covering 60 % or more is an overlay.
        XCTAssertFalse(WindowRules.isOverlay(layer: 0, rect: display, display: display))
        XCTAssertTrue(WindowRules.isOverlay(layer: 25, rect: display, display: display))
        XCTAssertTrue(WindowRules.isOverlay(layer: 3, rect: CGRect(x: 0, y: 0, width: 1920, height: 648), display: display), "exactly 60 %")
        XCTAssertFalse(WindowRules.isOverlay(layer: 3, rect: CGRect(x: 0, y: 0, width: 1920, height: 640), display: display))
        XCTAssertTrue(WindowRules.isOverlay(layer: -1, rect: display, display: display))
        XCTAssertTrue(WindowRules.isOverlay(layer: 101, rect: display, display: display), "a full-screen 'popup' is an overlay")
    }

    func testCGClass() {
        XCTAssertEqual(WindowRules.cgClass(layer: 101, rect: CGRect(x: 10, y: 10, width: 200, height: 300), display: display), .popup)
        XCTAssertEqual(WindowRules.cgClass(layer: 0, rect: CGRect(x: 10, y: 10, width: 800, height: 600), display: display), .unknown,
                       "a layer-0 window needs the AX verdict")
        XCTAssertEqual(WindowRules.cgClass(layer: 8, rect: display, display: display), .overlay)
        XCTAssertEqual(WindowRules.cgClass(layer: 8, rect: CGRect(x: 0, y: 0, width: 100, height: 100), display: display), .unknown)
    }

    func testCombinedClass() {
        let small = CGRect(x: 10, y: 10, width: 800, height: 600)
        XCTAssertEqual(WindowRules.combinedClass(layer: 0, rect: small, display: display, ax: nil), .unknown, "not classified yet")
        XCTAssertEqual(WindowRules.combinedClass(layer: 0, rect: small, display: display, ax: .standard), .standard)
        XCTAssertEqual(WindowRules.combinedClass(layer: 0, rect: small, display: display, ax: .filePanel), .filePanel)
        XCTAssertEqual(WindowRules.combinedClass(layer: 101, rect: small, display: display, ax: nil), .popup)
        XCTAssertEqual(WindowRules.combinedClass(layer: 101, rect: small, display: display, ax: .filePanel), .filePanel, "AX can only make it stricter")
        XCTAssertEqual(WindowRules.combinedClass(layer: 101, rect: small, display: display, ax: .standard), .popup)
        XCTAssertEqual(WindowRules.combinedClass(layer: 25, rect: display, display: display, ax: .standard), .overlay, "the CG overlay rule cannot be overruled")
        XCTAssertEqual(WindowRules.combinedClass(layer: 0, rect: small, display: display, ax: .foreign), .foreign)
        XCTAssertEqual(WindowRules.combinedClass(layer: 0, rect: small, display: display, ax: .unknown), .unknown)
    }

    func testEligibility() {
        XCTAssertTrue(WindowRules.isEligible(rect: CGRect(x: 0, y: 0, width: 2, height: 2), alpha: 0.01))
        XCTAssertFalse(WindowRules.isEligible(rect: CGRect(x: 0, y: 0, width: 1.9, height: 500), alpha: 1))
        XCTAssertFalse(WindowRules.isEligible(rect: CGRect(x: 0, y: 0, width: 500, height: 1), alpha: 1))
        XCTAssertFalse(WindowRules.isEligible(rect: CGRect(x: 0, y: 0, width: 500, height: 500), alpha: 0))
    }

    func testMaskRule() {
        let big = CGRect(x: 0, y: 0, width: 900, height: 700), small = CGRect(x: 0, y: 0, width: 300, height: 200)
        XCTAssertTrue(WindowRules.needsMask(cls: .overlay, rect: small, maskFilePanels: false))
        XCTAssertTrue(WindowRules.needsMask(cls: .filePanel, rect: small, maskFilePanels: true))
        XCTAssertFalse(WindowRules.needsMask(cls: .filePanel, rect: big, maskFilePanels: false))
        XCTAssertTrue(WindowRules.needsMask(cls: .unknown, rect: big, maskFilePanels: false), "an unclassified large window is hidden until it is known")
        XCTAssertFalse(WindowRules.needsMask(cls: .unknown, rect: small, maskFilePanels: false))
        XCTAssertTrue(WindowRules.needsMask(cls: .unknown, rect: CGRect(x: 0, y: 0, width: 481, height: 10), maskFilePanels: false))
        XCTAssertTrue(WindowRules.needsMask(cls: .unknown, rect: CGRect(x: 0, y: 0, width: 10, height: 641), maskFilePanels: false))
        XCTAssertFalse(WindowRules.needsMask(cls: .standard, rect: big, maskFilePanels: true))
        XCTAssertFalse(WindowRules.needsMask(cls: .popup, rect: big, maskFilePanels: true))
    }

    func testUnionCoverage() {
        let c = CGRect(x: 0, y: 0, width: 100, height: 100)
        XCTAssertEqual(WindowRules.unionCoverage(of: [], in: c), 0)
        XCTAssertEqual(WindowRules.unionCoverage(of: [c], in: c), 1)
        XCTAssertEqual(WindowRules.unionCoverage(of: [CGRect(x: 0, y: 0, width: 50, height: 100)], in: c), 0.5, accuracy: 1e-12)
        // Overlapping rectangles are not counted twice.
        XCTAssertEqual(WindowRules.unionCoverage(of: [CGRect(x: 0, y: 0, width: 60, height: 100), CGRect(x: 40, y: 0, width: 60, height: 100)], in: c), 1, accuracy: 1e-12)
        XCTAssertEqual(WindowRules.unionCoverage(of: [CGRect(x: 0, y: 0, width: 50, height: 50), CGRect(x: 25, y: 25, width: 50, height: 50)], in: c), 0.4375, accuracy: 1e-12)
        // Parts outside the container do not count.
        XCTAssertEqual(WindowRules.unionCoverage(of: [CGRect(x: -50, y: -50, width: 100, height: 100)], in: c), 0.25, accuracy: 1e-12)
        XCTAssertEqual(WindowRules.unionCoverage(of: [CGRect(x: 500, y: 500, width: 10, height: 10)], in: c), 0)
        XCTAssertGreaterThanOrEqual(WindowRules.unionCoverage(of: [CGRect(x: 0, y: 0, width: 100, height: 96)], in: c), WindowRules.fullMaskCoverage)
    }
}

final class StagePlannerTests: XCTestCase {
    private let display = CGRect(x: 0, y: 0, width: 1920, height: 1080)

    func testDesiredStageIsTheQuantisedUnion() {
        let stage = StagePlanner.desiredStage(windows: [win(1, 100.5, 200.2, 333.1, 222.7)], display: display)
        // Origin floored to whole points; size ceiled to 8 pt and still covering the window.
        XCTAssertEqual(stage, CGRect(x: 100, y: 200, width: 336, height: 224))
        let two = StagePlanner.desiredStage(windows: [win(1, 100, 100, 400, 300), win(2, 450, 350, 200, 200, cls: .popup, layer: 101)], display: display)
        XCTAssertEqual(two, CGRect(x: 100, y: 100, width: 552, height: 456))
    }

    func testStageAlwaysCoversEveryWindow() {
        var seed: UInt64 = 42
        func next(_ n: Int) -> CGFloat { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return CGFloat((seed >> 33) % UInt64(n)) + CGFloat((seed >> 20) % 10) / 10 }
        for _ in 0..<300 {
            let windows = [win(1, next(1500), next(800), 2 + next(400), 2 + next(250)), win(2, next(1500), next(800), 2 + next(400), 2 + next(250))]
            guard let stage = StagePlanner.desiredStage(windows: windows, display: display) else { return XCTFail() }
            for w in windows { XCTAssertTrue(stage.insetBy(dx: -0.001, dy: -0.001).contains(w.rect.intersection(display)), "\(stage) \(w.rect)") }
            XCTAssertTrue(display.contains(stage), "\(stage)")
            XCTAssertEqual(stage.width.truncatingRemainder(dividingBy: 8), 0)
            XCTAssertEqual(stage.height.truncatingRemainder(dividingBy: 8), 0)
            XCTAssertEqual(stage.minX, stage.minX.rounded())
            XCTAssertGreaterThanOrEqual(stage.width, 64)
            XCTAssertGreaterThanOrEqual(stage.height, 64)
        }
    }

    func testMinimumStage() {
        XCTAssertEqual(StagePlanner.desiredStage(windows: [win(1, 500, 500, 10, 10)], display: display)?.size, CGSize(width: 64, height: 64))
    }

    func testOverlayForeignAndIneligibleWindowsDoNotShapeTheStage() {
        let main = win(1, 100, 100, 400, 304)
        let overlay = win(2, 0, 0, 1920, 1080, cls: .overlay, layer: 25)
        let foreign = win(3, 900, 900, 100, 100, cls: .foreign)
        let invisible = win(4, 1500, 100, 200, 200, alpha: 0)
        let sliver = win(5, 1700, 100, 1, 300)
        XCTAssertEqual(StagePlanner.desiredStage(windows: [overlay, main, foreign, invisible, sliver], display: display),
                       CGRect(x: 100, y: 100, width: 400, height: 304))
        XCTAssertNil(StagePlanner.desiredStage(windows: [overlay], display: display))
        XCTAssertNil(StagePlanner.desiredStage(windows: [], display: display))
    }

    func testUnknownAndFilePanelWindowsStillShapeTheStage() {
        // They are masked or blocked, not cropped away: cropping would move every coordinate.
        let stage = StagePlanner.desiredStage(windows: [win(1, 100, 100, 400, 304), win(2, 600, 100, 200, 304, cls: .unknown), win(3, 100, 500, 400, 104, cls: .filePanel)], display: display)
        XCTAssertEqual(stage, CGRect(x: 100, y: 100, width: 704, height: 504))
    }

    func testWindowsAreClippedToTheDisplay() {
        let stage = StagePlanner.desiredStage(windows: [win(1, 1700, 900, 600, 500)], display: display)
        XCTAssertEqual(stage, CGRect(x: 1696, y: 896, width: 224, height: 184))
        XCTAssertNil(StagePlanner.desiredStage(windows: [win(1, 3000, 3000, 600, 500)], display: display), "entirely on another display")
        let left = StagePlanner.desiredStage(windows: [win(1, -300, -100, 600, 500)], display: display)
        XCTAssertEqual(left, CGRect(x: 0, y: 0, width: 304, height: 400))
    }

    func testFullScreenWindowOnADisplayThatIsNotAMultipleOfEight() {
        let odd = CGRect(x: 0, y: 0, width: 1470, height: 956)
        let stage = StagePlanner.desiredStage(windows: [win(1, 0, 0, 1470, 956)], display: odd)
        XCTAssertEqual(stage, CGRect(x: 0, y: 0, width: 1464, height: 952), "clipped to the display, floored to the quantum")
    }

    func testFirstStageIsTakenAtOnce() {
        var planner = StagePlanner()
        XCTAssertNil(planner.stage)
        XCTAssertEqual(planner.update(desired: CGRect(x: 0, y: 0, width: 800, height: 600), now: 0), CGRect(x: 0, y: 0, width: 800, height: 600))
    }

    func testSameSizeTranslatesImmediatelyAndWithoutLimit() {
        var planner = StagePlanner()
        _ = planner.update(desired: CGRect(x: 0, y: 0, width: 800, height: 600), now: 0)
        // A window drag: 100 moves within one second, all applied.
        for i in 1...100 {
            let d = CGRect(x: CGFloat(i * 3), y: CGFloat(i), width: 800, height: 600)
            XCTAssertEqual(planner.update(desired: d, now: Double(i) * 0.01), d)
        }
    }

    func testGrowsNow() {
        var planner = StagePlanner()
        _ = planner.update(desired: CGRect(x: 100, y: 100, width: 800, height: 600), now: 0)
        let bigger = CGRect(x: 100, y: 100, width: 1000, height: 600)
        XCTAssertEqual(planner.update(desired: bigger, now: 0.5), bigger)
        // Not contained (sticks out on one side although it is smaller): also now.
        let shifted = CGRect(x: 50, y: 100, width: 400, height: 304)
        XCTAssertEqual(planner.update(desired: shifted, now: 0.8), shifted)
    }

    func testShrinksOnlyAfterOneSecondOfStability() {
        var planner = StagePlanner()
        let big = CGRect(x: 0, y: 0, width: 800, height: 600), small = CGRect(x: 100, y: 100, width: 400, height: 304)
        _ = planner.update(desired: big, now: 0)
        XCTAssertEqual(planner.update(desired: small, now: 5.0), big)
        XCTAssertEqual(planner.update(desired: small, now: 5.5), big)
        XCTAssertEqual(planner.update(desired: small, now: 5.99), big)
        XCTAssertEqual(planner.update(desired: small, now: 6.0), small)
    }

    func testShrinkTimerRestartsWhenTheCandidateChanges() {
        var planner = StagePlanner()
        let big = CGRect(x: 0, y: 0, width: 800, height: 600)
        _ = planner.update(desired: big, now: 0)
        // A popup menu opening and closing: the desired stage keeps changing, no shrink happens.
        XCTAssertEqual(planner.update(desired: CGRect(x: 0, y: 0, width: 400, height: 304), now: 5.0), big)
        XCTAssertEqual(planner.update(desired: CGRect(x: 0, y: 0, width: 408, height: 304), now: 5.8), big)
        XCTAssertEqual(planner.update(desired: CGRect(x: 0, y: 0, width: 408, height: 304), now: 6.5), big, "only 0.7 s stable")
        XCTAssertEqual(planner.update(desired: big, now: 6.6), big, "back to the old size: the candidate is forgotten")
        XCTAssertEqual(planner.update(desired: CGRect(x: 0, y: 0, width: 408, height: 304), now: 6.7), big)
        XCTAssertEqual(planner.update(desired: CGRect(x: 0, y: 0, width: 408, height: 304), now: 7.6), big)
        XCTAssertEqual(planner.update(desired: CGRect(x: 0, y: 0, width: 408, height: 304), now: 7.7), CGRect(x: 0, y: 0, width: 408, height: 304))
    }

    func testAtMostFourSizeChangesPerSecond() {
        var planner = StagePlanner()
        _ = planner.update(desired: CGRect(x: 0, y: 0, width: 400, height: 304), now: 0)   // change 1
        var applied = 1
        // A live resize: the window grows by 8 pt every 20 ms.
        var last = planner.stage
        for i in 1...45 {
            let d = CGRect(x: 0, y: 0, width: 400 + CGFloat(i * 8), height: 304)
            let s = planner.update(desired: d, now: Double(i) * 0.02)
            if s != last { applied += 1; last = s }
        }
        XCTAssertEqual(applied, 4, "0.9 s of resizing: four size changes, the rest wait")
        // After the window slides on, the latest size is taken.
        let final = CGRect(x: 0, y: 0, width: 400 + 46 * 8, height: 304)
        XCTAssertEqual(planner.update(desired: final, now: 1.05), final)
    }

    func testNoWindowsKeepsTheStage() {
        var planner = StagePlanner()
        let stage = CGRect(x: 0, y: 0, width: 800, height: 600)
        _ = planner.update(desired: stage, now: 0)
        XCTAssertEqual(planner.update(desired: nil, now: 1), stage, "a hidden app keeps its last stage; no encoder restart")
        planner.reset()
        XCTAssertNil(planner.stage)
        XCTAssertNil(planner.update(desired: nil, now: 2))
    }

    // MARK: Output size

    func testAutoPicksTwoOnlyWhenTheViewerHasThePixels() {
        let stage = CGSize(width: 800, height: 600)
        // A Retina laptop showing the stage at full size.
        XCTAssertEqual(StagePlanner.outputSize(stage: stage, scaleMode: .auto, viewport: Viewport(vw: 1440, vh: 800, dpr: 2)),
                       OutputSize(width: 1600, height: 1200, k: 2))
        // A 1x Windows display that is no larger than the k = 1 picture does not get 4x the pixels.
        XCTAssertEqual(StagePlanner.outputSize(stage: stage, scaleMode: .auto, viewport: Viewport(vw: 800, vh: 600, dpr: 1)),
                       OutputSize(width: 800, height: 600, k: 1))
        XCTAssertEqual(StagePlanner.outputSize(stage: stage, scaleMode: .auto, viewport: Viewport(vw: 640, vh: 400, dpr: 1.25)),
                       OutputSize(width: 800, height: 600, k: 1))
        // Either dimension exceeding is enough.
        XCTAssertEqual(StagePlanner.outputSize(stage: stage, scaleMode: .auto, viewport: Viewport(vw: 700, vh: 601, dpr: 1)).k, 2)
        // No viewport known yet: 1.
        XCTAssertEqual(StagePlanner.outputSize(stage: stage, scaleMode: .auto, viewport: nil).k, 1)
    }

    func testAutoLimits() {
        let viewer = Viewport(vw: 3000, vh: 2000, dpr: 2)
        // 1440x900 * 4 = 5,184,000 px exceeds the 5,000,000 px budget.
        XCTAssertEqual(StagePlanner.outputSize(stage: CGSize(width: 1440, height: 900), scaleMode: .auto, viewport: viewer),
                       OutputSize(width: 1440, height: 900, k: 1))
        // 1280x800 * 4 = 4,096,000 px fits.
        XCTAssertEqual(StagePlanner.outputSize(stage: CGSize(width: 1280, height: 800), scaleMode: .auto, viewport: viewer),
                       OutputSize(width: 2560, height: 1600, k: 2))
        // Sw * 2 beyond 3840.
        XCTAssertEqual(StagePlanner.outputSize(stage: CGSize(width: 2000, height: 400), scaleMode: .auto, viewport: viewer).k, 1)
        // Sh * 2 beyond 2160.
        XCTAssertEqual(StagePlanner.outputSize(stage: CGSize(width: 400, height: 1096), scaleMode: .auto, viewport: viewer).k, 1)
        // The owner's --max-scale 1 wins.
        XCTAssertEqual(StagePlanner.outputSize(stage: CGSize(width: 800, height: 600), scaleMode: .auto, viewport: viewer, ceilings: OutputCeilings(maxScale: 1)).k, 1)
    }

    func testFixedScale() {
        let stage = CGSize(width: 800, height: 600)
        XCTAssertEqual(StagePlanner.outputSize(stage: stage, scaleMode: .fixed(2), viewport: nil), OutputSize(width: 1600, height: 1200, k: 2))
        XCTAssertEqual(StagePlanner.outputSize(stage: stage, scaleMode: .fixed(1), viewport: Viewport(vw: 4000, vh: 4000, dpr: 3)), OutputSize(width: 800, height: 600, k: 1))
        XCTAssertEqual(StagePlanner.outputSize(stage: stage, scaleMode: .fixed(2), viewport: nil, ceilings: OutputCeilings(maxScale: 1)).k, 1)
        XCTAssertEqual(StagePlanner.outputSize(stage: stage, scaleMode: .fixed(7), viewport: nil).k, 2)
        XCTAssertEqual(StagePlanner.outputSize(stage: stage, scaleMode: .fixed(0), viewport: nil).k, 1)
        // Fixed 2 on a large stage is still held to 3840x2160.
        let large = StagePlanner.outputSize(stage: CGSize(width: 2560, height: 1440), scaleMode: .fixed(2), viewport: nil)
        XCTAssertEqual(large, OutputSize(width: 3840, height: 2160, k: 1.5))
    }

    func testStageLargerThanTheOutputCeilingIsScaledDown() {
        let ultrawide = StagePlanner.outputSize(stage: CGSize(width: 5120, height: 1440), scaleMode: .auto, viewport: nil)
        XCTAssertEqual(ultrawide, OutputSize(width: 3840, height: 1080, k: 0.75))
        let tall = StagePlanner.outputSize(stage: CGSize(width: 1440, height: 2880), scaleMode: .fixed(1), viewport: nil)
        XCTAssertEqual(tall, OutputSize(width: 1080, height: 2160, k: 0.75))
    }

    func testOutputDimensionsAreEven() {
        XCTAssertEqual(StagePlanner.outputSize(stage: CGSize(width: 801, height: 601), scaleMode: .fixed(1), viewport: nil), OutputSize(width: 800, height: 600, k: 1))
        XCTAssertEqual(StagePlanner.outputSize(stage: CGSize(width: 1, height: 1), scaleMode: .fixed(1), viewport: nil), OutputSize(width: 2, height: 2, k: 1))
        for w in stride(from: 64, through: 5000, by: 37) {
            for mode in [ScaleMode.auto, .fixed(1), .fixed(2)] {
                let out = StagePlanner.outputSize(stage: CGSize(width: w, height: w * 3 / 4 + 1), scaleMode: mode, viewport: Viewport(vw: 2560, vh: 1440, dpr: 2))
                XCTAssertEqual(out.width % 2, 0)
                XCTAssertEqual(out.height % 2, 0)
                XCTAssertLessThanOrEqual(out.width, 3840)
                XCTAssertLessThanOrEqual(out.height, 2160)
                XCTAssertGreaterThanOrEqual(out.width, 2)
            }
        }
    }

    func testScaleModeFromWire() {
        XCTAssertEqual(ScaleMode(wire: 0), .auto)
        XCTAssertEqual(ScaleMode(wire: 1), .fixed(1))
        XCTAssertEqual(ScaleMode(wire: 2), .fixed(2))
        XCTAssertNil(ScaleMode(wire: 3))
        XCTAssertNil(ScaleMode(wire: -1))
    }
}
