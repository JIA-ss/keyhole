import Foundation
import CoreGraphics

/// Class of a window for input and masking purposes (design 9.3).
public enum WindowClass: String, Sendable, Equatable, Hashable, CaseIterable {
    /// Target window found in AX, role AXWindow, not a file panel.
    case standard
    /// Pop-up menu, popover or tooltip-like window of the target.
    case popup
    /// Open/save panel or system dialog: no pointer, Escape only.
    case filePanel
    /// Target-owned window covering most of the display on a non-zero layer: masked, Escape only.
    case overlay
    /// Not classified yet, or classification failed: no pointer, Escape only.
    case unknown
    /// Not in the target group.
    case foreign

    public var allowsPointer: Bool {
        self == .standard || self == .popup
    }

    /// `false` means only Escape may pass and all text is denied.
    public var allowsKeys: Bool {
        self == .standard || self == .popup
    }

    private var severity: Int {
        switch self {
        case .standard: return 0
        case .popup: return 1
        case .unknown: return 2
        case .filePanel: return 3
        case .overlay: return 4
        case .foreign: return 5
        }
    }

    /// The more restrictive of two classes; used for the per-event focus verdict.
    public static func worst(_ a: WindowClass, _ b: WindowClass) -> WindowClass {
        a.severity >= b.severity ? a : b
    }

    public static func worst<S: Sequence>(of classes: S) -> WindowClass where S.Element == WindowClass {
        classes.reduce(.standard, worst)
    }
}

/// One on-screen window as seen in a window-list snapshot. Coordinates are CoreGraphics global
/// points, origin at the top-left of the main display.
public struct WindowRect: Sendable, Equatable {
    /// CGWindowID.
    public var id: UInt32
    public var pid: Int32
    public var layer: Int
    public var rect: CGRect
    public var alpha: Double
    public var cls: WindowClass

    public init(id: UInt32, pid: Int32, layer: Int, rect: CGRect, alpha: Double = 1, cls: WindowClass) {
        self.id = id; self.pid = pid; self.layer = layer; self.rect = rect; self.alpha = alpha; self.cls = cls
    }

    /// Half-open containment: the right and bottom edges belong to the neighbour.
    public func contains(_ p: CGPoint) -> Bool {
        p.x >= rect.minX && p.x < rect.maxX && p.y >= rect.minY && p.y < rect.maxY
    }
}

/// Identity of a geometry: stage, scale and the ordered target windows with their classes.
/// A different key means a new `geomId` (design 6.4, step 6).
public struct GeomKey: Sendable, Hashable {
    struct Window: Sendable, Hashable {
        var id: UInt32
        var x: Double, y: Double, w: Double, h: Double
        var cls: WindowClass
    }

    let sx: Double, sy: Double, sw: Double, sh: Double
    let k: Double
    let windows: [Window]

    public init(stage: CGRect, k: Double, windows: [WindowRect]) {
        sx = Double(stage.minX); sy = Double(stage.minY); sw = Double(stage.width); sh = Double(stage.height)
        self.k = k
        self.windows = windows.map {
            Window(id: $0.id, x: Double($0.rect.minX), y: Double($0.rect.minY), w: Double($0.rect.width),
                   h: Double($0.rect.height), cls: $0.cls)
        }
    }
}

/// Why a pointer event could not be resolved to a point in a target window.
public enum PointerDrop: Error, Sendable, Equatable {
    /// The point is on the stage background or the geometry is unknown.
    case outsideTarget
    /// The window moved, closed, shrank or is covered by another target window since the frame the
    /// user saw. Force a refresh frame.
    case staleGeom
    /// The window's class does not accept pointer input.
    case blockedWindow

    public var note: NoteReason {
        switch self {
        case .outsideTarget: return .outsideTarget
        case .staleGeom: return .staleGeom
        case .blockedWindow: return .blockedWindow
        }
    }
}

/// A pointer position resolved against the live window list.
public struct ResolvedPoint: Sendable, Equatable {
    /// The window that receives the event, as it is now.
    public var window: WindowRect
    /// Position in global points, now.
    public var global: CGPoint
    /// Position relative to the window's top-left corner, points.
    public var local: CGPoint
}

/// What one frame showed: the stage, the output scale and the target windows front to back
/// (design 6.5).
public struct StageGeometry: Sendable, Equatable {
    /// Stage rectangle in global points.
    public var stage: CGRect
    /// Output pixels per point.
    public var k: Double
    /// Windows of the target group that intersect the stage, front to back.
    public var windows: [WindowRect]

    public init(stage: CGRect, k: Double, windows: [WindowRect]) {
        self.stage = stage
        self.k = k
        self.windows = windows
    }

    public var key: GeomKey {
        GeomKey(stage: stage, k: k, windows: windows)
    }

    /// Derives stage and scale from what ScreenCaptureKit reported for a frame.
    ///
    /// `stage = display.origin + frame.screenRect`; `k = scaleFactor * contentScale`, cross-checked as
    /// `outputWidth / stage.width` (the two must agree within 2%, else the measured ratio wins).
    /// The behaviour of `screenRect` on a second display is unverified; this is the single place to fix.
    public static func fromFrame(displayOrigin: CGPoint, screenRect: CGRect, scaleFactor: Double,
                                 contentScale: Double, outputWidth: Int) -> (stage: CGRect, k: Double) {
        let stage = CGRect(x: displayOrigin.x + screenRect.minX, y: displayOrigin.y + screenRect.minY,
                           width: screenRect.width, height: screenRect.height)
        var k = scaleFactor * contentScale
        if stage.width > 0, outputWidth > 0 {
            let measured = Double(outputWidth) / Double(stage.width)
            if !(k.isFinite && k > 0) || abs(measured - k) / measured > 0.02 { k = measured }
        }
        if !(k.isFinite && k > 0) { k = 1 }
        return (stage, k)
    }

    /// `P = stage.origin + (nx, ny) * stage.size`
    public func mapNormalized(nx: Double, ny: Double) -> CGPoint {
        CGPoint(x: Double(stage.minX) + nx * Double(stage.width), y: Double(stage.minY) + ny * Double(stage.height))
    }

    /// The first window, front to back, containing `point`, and the point relative to its origin.
    public func hitTest(_ point: CGPoint) -> (window: WindowRect, local: CGPoint)? {
        StageGeometry.hitTest(point, in: windows)
    }

    public static func hitTest(_ point: CGPoint, in windows: [WindowRect]) -> (window: WindowRect, local: CGPoint)? {
        for w in windows where w.contains(point) {
            return (w, CGPoint(x: point.x - w.rect.minX, y: point.y - w.rect.minY))
        }
        return nil
    }

    /// Re-anchors a hit from the frame the user saw onto the live window list.
    ///
    /// `P_now = live[wid].origin + local` (window gone, or `local` outside it: stale). The first
    /// **target** window in `live` containing `P_now` must be the same window, which covers a popup
    /// that opened, or a z-order change, after that frame. Finally the window's current class must
    /// allow pointer input.
    ///
    /// - Parameter live: target-group windows of a fresh snapshot, front to back.
    public static func reanchor(windowId: UInt32, local: CGPoint, live: [WindowRect]) -> Result<ResolvedPoint, PointerDrop> {
        guard let now = live.first(where: { $0.id == windowId }) else { return .failure(.staleGeom) }
        guard local.x >= 0, local.y >= 0, local.x < now.rect.width, local.y < now.rect.height else {
            return .failure(.staleGeom)
        }
        let global = CGPoint(x: now.rect.minX + local.x, y: now.rect.minY + local.y)
        guard let front = hitTest(global, in: live), front.window.id == windowId else { return .failure(.staleGeom) }
        guard now.cls.allowsPointer else { return .failure(.blockedWindow) }
        return .success(ResolvedPoint(window: now, global: global, local: local))
    }

    /// The whole server-side mapping of 6.5 for a normalised point of this geometry.
    public func resolve(nx: Double, ny: Double, live: [WindowRect]) -> Result<ResolvedPoint, PointerDrop> {
        guard nx.isFinite, ny.isFinite, nx >= 0, nx <= 1, ny >= 0, ny <= 1 else { return .failure(.outsideTarget) }
        guard let hit = hitTest(mapNormalized(nx: nx, ny: ny)) else { return .failure(.outsideTarget) }
        return StageGeometry.reanchor(windowId: hit.window.id, local: hit.local, live: live)
    }

    /// The `geom` message for this geometry. `firstStageOrigin` is the origin of the first stage this
    /// connection was told about; the absolute position on the Mac is never sent.
    public func message(id: UInt32, firstStageOrigin: CGPoint) -> ServerMessage {
        .geom(ServerMessage.Geom(g: id, w: Double(stage.width), h: Double(stage.height), k: k,
                                 ox: Double(stage.minX - firstStageOrigin.x),
                                 oy: Double(stage.minY - firstStageOrigin.y)))
    }
}

/// Allocates `geomId`s and remembers the last 64 geometries, so pointer events can be mapped against
/// the frame the user was looking at.
public struct GeometryHistory: Sendable {
    public let capacity: Int
    private var entries: [(id: UInt32, geometry: StageGeometry)] = []
    private var lastKey: GeomKey?
    private var nextId: UInt32

    public init(capacity: Int = WireLimits.geometryHistory, firstId: UInt32 = 1) {
        self.capacity = max(1, capacity)
        self.nextId = firstId
    }

    /// The id of the most recent geometry.
    public var currentId: UInt32? { entries.last?.id }
    public var current: StageGeometry? { entries.last?.geometry }

    /// Returns the id for `geometry`: the previous id when its key equals the previous frame's key,
    /// otherwise a new one.
    public mutating func record(_ geometry: StageGeometry) -> (id: UInt32, isNew: Bool) {
        let key = geometry.key
        if key == lastKey, let last = entries.last { return (last.id, false) }
        let id = nextId
        nextId = nextId == UInt32.max ? 1 : nextId + 1
        entries.append((id, geometry))
        if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
        lastKey = key
        return (id, true)
    }

    /// The geometry a client refers to, or `nil` when it is unknown or too old (`stale_geom`).
    public func lookup(_ id: UInt32) -> StageGeometry? {
        entries.last(where: { $0.id == id })?.geometry
    }
}
