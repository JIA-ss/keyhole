/// A recognized standard system cursor. Nil means the viewer uses its own default.
public enum TargetCursor: String, Sendable, CaseIterable {
    case text, pointer, crosshair, grab, grabbing
    case horizontalResize = "ew-resize"
    case verticalResize = "ns-resize"
    case notAllowed = "not-allowed"
}
