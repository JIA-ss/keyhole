import AppKit
import CoreGraphics
import KeyholeCore

enum NativeWindowHit {
    static func front(in snapshot: WindowSnapshot, at point: CGPoint) -> WindowRect? {
        front(in: snapshot, at: point, provenPopupID: nil)
    }

    // Takeover can already hold point-specific AX proof that an unlisted tracking menu
    // belongs to a particular window. Other callers have no such evidence.
    static func front(in snapshot: WindowSnapshot, at point: CGPoint, provenPopupID: CGWindowID?) -> WindowRect? {
        front(in: snapshot, at: point, provenPopupID: provenPopupID, isSystemDock: systemDock, mouseWindow: mouseDownWindow)
    }

    static func front(in snapshot: WindowSnapshot, at point: CGPoint, provenPopupID: CGWindowID? = nil, isSystemDock: (pid_t) -> Bool,
                      mouseWindow: (CGPoint) -> CGWindowID?) -> WindowRect? {
        let hits = snapshot.all.lazy.filter { $0.layer >= 0 && WindowRules.isEligible(rect: $0.rect, alpha: $0.alpha) && $0.contains(point) }
        var rows = hits.makeIterator()
        guard let first = rows.next() else { return nil }
        guard first.cls == .foreign, first.layer == 20, snapshot.displays.contains(first.rect), isSystemDock(first.pid) else {
            return first
        }
        // Only the single known full-display Dock surface can be passed. A second
        // intervening surface remains an occluder even when it ignores mouse input.
        guard let under = rows.next() else { return nil }
        let provenMenu = under.cls == .unknown && provenPopupID == under.id &&
            !WindowRules.needsMask(cls: .unknown, rect: under.rect, maskFilePanels: true)
        guard under.cls == .standard || under.cls == .popup || provenMenu,
              snapshot.target.contains(under), mouseWindow(point) == under.id else { return nil }
        return under
    }

    private static func systemDock(_ pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated,
              app.bundleIdentifier == "com.apple.dock" else { return false }
        return app.executableURL?.standardizedFileURL.path == "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock"
    }

    // CG uses a top-left origin. All AppKit screens share the bottom-left origin of
    // the primary display; a secondary screen can have negative global coordinates.
    static func appKitPoint(_ point: CGPoint, primaryHeight: CGFloat) -> NSPoint {
        NSPoint(x: point.x, y: primaryHeight - point.y)
    }

    @MainActor private static func readMouseWindow(_ point: CGPoint) -> CGWindowID? {
        let p = appKitPoint(point, primaryHeight: CGDisplayBounds(CGMainDisplayID()).height)
        let id = NSWindow.windowNumber(at: p, belowWindowWithWindowNumber: 0)
        return id > 0 ? CGWindowID(exactly: id) : nil
    }

    static func mouseDownWindow(_ point: CGPoint) -> CGWindowID? {
        if Thread.isMainThread { return MainActor.assumeIsolated { readMouseWindow(point) } }
        let answer = Locked<CGWindowID?>(nil)
        let ready = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            answer.set(readMouseWindow(point))
            ready.signal()
        }
        // The main thread can itself be waiting for the input queue during shutdown or
        // a test. A busy main thread supplies no evidence for crossing the Dock surface.
        return ready.wait(timeout: .now() + .milliseconds(100)) == .success ? answer.value : nil
    }
}
