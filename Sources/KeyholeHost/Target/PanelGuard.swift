import Foundation
import ApplicationServices
import CoreGraphics
import KeyholeCore

/// What Accessibility says about one element, reduced to the fields the panel rules read.
public struct AXNode: Sendable, Equatable {
    public var role: String
    public var subrole: String?
    public var identifier: String?
    public var children: [AXNode]

    public init(role: String, subrole: String? = nil, identifier: String? = nil, children: [AXNode] = []) {
        self.role = role
        self.subrole = subrole
        self.identifier = identifier
        self.children = children
    }
}

/// The file-panel rules of design 9.3, on plain values so they can be tested without Accessibility.
///
/// The identifiers and roles are from general macOS knowledge and have not been checked against a
/// live open panel on the research host (uncertainty register, item 13).
public enum PanelRules {
    public static let maxDepth = 6
    public static let maxNodes = 400
    static let panelIdentifiers: Set<String> = ["open-panel", "save-panel"]
    static let listRoles: Set<String> = ["AXBrowser", "AXOutline"]
    static let fieldRoles: Set<String> = ["AXTextField", "AXSearchField", "AXComboBox"]
    static let popupRoles: Set<String> = ["AXMenu", "AXPopover", "AXHelpTag"]

    /// Whether the element is, by itself, an open or save panel: its identifier, the system-dialog
    /// subrole, or a subtree that holds a file browser or outline together with a path or search
    /// field (searched to depth 6 and 400 nodes).
    public static func isFilePanel(_ node: AXNode) -> Bool {
        if let identifier = node.identifier, panelIdentifiers.contains(identifier) { return true }
        if node.subrole == "AXSystemDialog" { return true }
        var visited = 0
        var hasList = false
        var hasField = false
        func walk(_ n: AXNode, depth: Int) {
            guard visited < maxNodes, !(hasList && hasField) else { return }
            visited += 1
            if listRoles.contains(n.role) { hasList = true }
            if fieldRoles.contains(n.role) { hasField = true }
            guard depth < maxDepth else { return }
            for child in n.children { walk(child, depth: depth + 1) }
        }
        walk(node, depth: 0)
        return hasList && hasField
    }

    /// The class of a window element (or of a sheet element that has its own window).
    public static func classify(_ window: AXNode) -> WindowClass {
        if isFilePanel(window) { return .filePanel }
        // A window with a sheet child that is a file panel.
        if window.children.contains(where: { $0.role == "AXSheet" && isFilePanel($0) }) { return .filePanel }
        if window.role == "AXWindow" || window.role == "AXSheet" { return .standard }
        if popupRoles.contains(window.role) { return .popup }
        return .unknown
    }

    /// The hit and the menu must belong to the same process and have evidence for the intended
    /// window before crossing into an owning window. Never cross a sheet or the menu bar.
    static func matchesMenuHit<Element>(_ hit: Element, pid: pid_t, windowId: UInt32,
        read: (Element) -> (pid: pid_t, role: String, id: UInt32?, protected: Bool)?,
        parent: (Element) -> Element?) -> Bool {
        var element = hit
        var hasMenuRole = false
        var matchesWindow = false
        for _ in 0...maxDepth {
            guard let item = read(element), item.pid == pid, !item.protected,
                  item.role != "AXSheet", item.role != "AXMenuBar" else { return false }
            if item.role == "AXApplication" { return hasMenuRole && matchesWindow }
            if let id = item.id {
                if id != windowId { return hasMenuRole && matchesWindow }
                matchesWindow = true
            }
            hasMenuRole = hasMenuRole || item.role == "AXMenu" || item.role == "AXMenuItem"
            guard let next = parent(element) else { return hasMenuRole && matchesWindow }
            element = next
        }
        return false
    }

    static func allowsUnlistedMenu<Element>(layer: Int, panelServiceActive: Bool, listedWindows: [Element]?,
                                            operable: (Element) -> Bool, menuAtPoint: () -> Bool) -> Bool {
        guard !panelServiceActive, let listedWindows, !listedWindows.isEmpty,
              listedWindows.allSatisfy(operable) else { return false }
        return layer == WindowRules.popupLayer || menuAtPoint()
    }
}

/// The admission table (design 9.3): what is known about each target window id. A window that has
/// never been classified is `unknown`, which means no pointer and Escape only.
public struct AdmissionTable: Sendable, Equatable {
    struct Entry: Sendable, Equatable {
        var firstSeen: TimeInterval
        var lastSeen: TimeInterval
        var verdict: WindowClass?
        var pending = false
        var lastAttempt: TimeInterval
    }

    /// Ids that were not seen for this long are forgotten.
    public static let retention: TimeInterval = 2
    /// A window without a verdict is classified again at most this often.
    public static let retryInterval: TimeInterval = 0.5

    private var entries: [UInt32: Entry] = [:]

    public init() {}

    public var count: Int { entries.count }

    /// Notes that `id` is on screen. Returns `true` when a classification should be started for it
    /// (the id is new, or its earlier classification gave no verdict, none is running and the last
    /// attempt is at least half a second old).
    public mutating func seen(_ id: UInt32, now: TimeInterval) -> Bool {
        if var entry = entries[id] {
            entry.lastSeen = now
            let start = entry.verdict == nil && !entry.pending && now - entry.lastAttempt >= AdmissionTable.retryInterval
            if start {
                entry.pending = true
                entry.lastAttempt = now
            }
            entries[id] = entry
            return start
        }
        entries[id] = Entry(firstSeen: now, lastSeen: now, verdict: nil, pending: true, lastAttempt: now)
        return true
    }

    /// Stores the result of a classification; `nil` means it failed or timed out.
    public mutating func record(_ id: UInt32, verdict: WindowClass?, now: TimeInterval) {
        guard var entry = entries[id] else {
            entries[id] = Entry(firstSeen: now, lastSeen: now, verdict: verdict, pending: false, lastAttempt: now)
            return
        }
        entry.verdict = verdict
        entry.pending = false
        entries[id] = entry
    }

    /// The Accessibility verdict for `id`, or `nil` for "unknown". While a file-panel service of
    /// the target is running, every window first seen since it started is held unknown, whatever
    /// Accessibility says (the second, AX-independent signal).
    public func verdict(_ id: UInt32, panelServiceSince: TimeInterval?) -> WindowClass? {
        guard let entry = entries[id] else { return nil }
        if let since = panelServiceSince, entry.firstSeen >= since { return nil }
        return entry.verdict
    }

    /// Forgets windows that have not been on screen lately.
    public mutating func prune(now: TimeInterval) {
        entries = entries.filter { now - $0.value.lastSeen <= AdmissionTable.retention }
    }

    public mutating func removeAll() {
        entries.removeAll()
    }
}

public enum WindowResizeLookup: Sendable, Equatable {
    case focusedMain
    case recordedWindow
}

/// What the input router needs from the guard. `PanelGuard` is the real one.
public protocol PanelGuarding: AnyObject {
    /// `false` while the guard cannot give verdicts: `state.input` is then `no_panel_guard` and all
    /// input is off.
    var isAvailable: Bool { get }
    /// Classifies `windowId` now, on the `ax` queue, bounded by the messaging timeout, including a
    /// live look at the window's sheets. Called for every button down.
    func classifyNow(windowId: UInt32, pid: pid_t) -> WindowClass
    /// Classifies the window under a button down, with its current screen position for an AX hit test.
    func classifyPointer(_ window: WindowRect, at point: CGPoint) -> WindowClass
    /// The verdict for the next key event or text chunk: the worst of the focused window, its
    /// sheets, and the window that holds the focused element. Also names the focused window.
    func focusVerdict(pid: pid_t) -> (cls: WindowClass, windowId: UInt32?)
    /// `act restore`: un-minimise the first minimised window of the target. No activation.
    func unminimize(pid: pid_t)
    /// Check the identified window's live bounds, change only its size, then read the size back.
    func resizeWindow(pid: pid_t, id: UInt32, lookup: WindowResizeLookup, expected: CGRect, requested: CGSize,
                      authorized: () -> Bool) -> CGSize?
}

public extension PanelGuarding {
    func resizeWindow(pid: pid_t, id: UInt32, lookup: WindowResizeLookup, expected: CGRect, requested: CGSize,
                      authorized: () -> Bool) -> CGSize? { nil }
    func classifyPointer(_ window: WindowRect, at point: CGPoint) -> WindowClass {
        classifyNow(windowId: window.id, pid: window.pid)
    }
}

/// The file-panel guard (design 9.3): classifies the target's windows through Accessibility, keeps
/// the admission table, and answers the per-event focus question. Fail closed: no verdict means no
/// input.
///
/// Every Accessibility call runs on the serial `ax` queue with a 0.25 s messaging timeout. After
/// one timeout the target counts as unresponsive for 1 s and every verdict in that second is
/// `unknown` without waiting.
///
/// None of the Accessibility paths could be run on the research host (no grant); the rules are unit
/// tested on `AXNode` values and the live behaviour is what tier 3 checks.
public final class PanelGuard: WindowClassifying, PanelGuarding, @unchecked Sendable {
    public static let messagingTimeout: Float = 0.25
    static let unresponsiveHold: TimeInterval = 1
    static let panelServiceName = "com.apple.appkit.xpc.openAndSavePanelService"
    static let panelServicePoll: TimeInterval = 0.5

    private struct State: Sendable {
        var table = AdmissionTable()
        var group: Set<pid_t> = []
        var timeoutSet: Set<pid_t> = []
        var unresponsiveUntil: TimeInterval = 0
        /// The target shows windows but Accessibility lists none.
        var exposesNoWindows = false
        var panelServiceSince: TimeInterval?
        var panelServiceCheckedAt: TimeInterval = -1
        var lastPrune: TimeInterval = 0
        /// What a window is by itself (full subtree scan, done once per window id). The sheets of
        /// a window are looked at afresh on every classification.
        var base: [UInt32: WindowClass] = [:]
    }

    private let ax = DispatchQueue(label: "dev.keyhole.ax")
    private let clock: any KeyholeClock
    private let skylight: SkyLight
    private let trusted: () -> Bool
    private let state = Locked(State())
    /// Called (on any queue) when `isAvailable` may have changed.
    public var onAvailabilityChange: (() -> Void)?

    public init(clock: any KeyholeClock, skylight: SkyLight = .shared, trusted: @escaping () -> Bool = { AXIsProcessTrusted() }) {
        self.clock = clock
        self.skylight = skylight
        self.trusted = trusted
    }

    /// The pids of the target group; a change forgets everything.
    public func setGroup(_ pids: [pid_t]) {
        let new = Set(pids)
        state.withLock {
            guard $0.group != new else { return }
            $0.group = new
            $0.table.removeAll()
            $0.base = [:]
            $0.timeoutSet = []
            $0.exposesNoWindows = false
            $0.panelServiceSince = nil
        }
    }

    public var isAvailable: Bool {
        trusted() && skylight.capabilities.has(.axWindowId) && !state.value.exposesNoWindows
    }

    // MARK: WindowClassifying (capture and tracker queues; returns at once)

    public func verdict(windowId: UInt32, pid: pid_t, layer: Int) -> WindowClass? {
        // Without a working guard all input is off, so every window can be shown as it is.
        guard isAvailable else { return .standard }
        let now = clock.monotonic()
        let (start, verdict, checkService) = state.withLock { s -> (Bool, WindowClass?, Bool) in
            let start = s.table.seen(windowId, now: now)
            if now - s.lastPrune > 1 {
                s.lastPrune = now
                s.table.prune(now: now)
            }
            let check = now - s.panelServiceCheckedAt >= PanelGuard.panelServicePoll
            if check { s.panelServiceCheckedAt = now }
            return (start, s.table.verdict(windowId, panelServiceSince: s.panelServiceSince), check)
        }
        if start || checkService {
            ax.async { [weak self] in
                guard let self else { return }
                if checkService { self.refreshPanelService() }
                if start { _ = self.classifyOnQueue(windowId: windowId, pid: pid) }
            }
        }
        return verdict
    }

    // MARK: PanelGuarding

    public func classifyNow(windowId: UInt32, pid: pid_t) -> WindowClass {
        guard isAvailable else { return .unknown }
        return ax.sync {
            refreshPanelService()
            _ = classifyOnQueue(windowId: windowId, pid: pid)
            // Through the table, so that the panel-service hold applies.
            let s = state.value
            return s.table.verdict(windowId, panelServiceSince: s.panelServiceSince) ?? .unknown
        }
    }

    public func classifyPointer(_ window: WindowRect, at point: CGPoint) -> WindowClass {
        guard isAvailable, window.contains(point) else { return .unknown }
        return ax.sync {
            refreshPanelService()
            let lookup = classifyOnQueue(windowId: window.id, pid: window.pid)
            let s = state.value
            guard isAvailable, !unresponsive, s.group.contains(window.pid) else { return .unknown }
            if let cls = s.table.verdict(window.id, panelServiceSince: s.panelServiceSince) { return cls }
            // A tracking menu need not be in AXWindows. Only consider that case after a successful
            // enumeration, while no panel service is showing and the app's listed windows are operable.
            let allowed = PanelRules.allowsUnlistedMenu(layer: window.layer, panelServiceActive: s.panelServiceSince != nil,
                listedWindows: lookup.unlistedAmong, operable: { window in
                      guard let id = skylight.windowId(of: window) else { return false }
                      return classifyElement(window, windowId: id).verdict?.allowsPointer == true
                }, menuAtPoint: {
                    guard let app = application(window.pid) else { return false }
                    return menu(at: point, in: app, window: window)
                })
            return allowed && !unresponsive && isAvailable && state.value.group.contains(window.pid) ? .popup : .unknown
        }
    }

    public func focusVerdict(pid: pid_t) -> (cls: WindowClass, windowId: UInt32?) {
        guard isAvailable else { return (.unknown, nil) }
        return ax.sync { focusOnQueue(pid: pid) }
    }

    public func resizeWindow(pid: pid_t, id: UInt32, lookup: WindowResizeLookup, expected: CGRect, requested: CGSize,
                             authorized: () -> Bool) -> CGSize? {
        ax.sync {
            guard isAvailable, state.value.group.contains(pid), authorized(), let app = application(pid) else { return nil }
            let window: AXUIElement
            switch lookup {
            case .focusedMain:
                guard let main = attribute(app, kAXMainWindowAttribute as String),
                      CFGetTypeID(main) == AXUIElementGetTypeID() else { return nil }
                window = main as! AXUIElement
                let focus = focusOnQueue(pid: pid)
                guard focus.cls == .standard, focus.windowId == id else { return nil }
            case .recordedWindow:
                refreshPanelService()
                guard let found = windows(of: app).first(where: { skylight.windowId(of: $0) == id }) else { return nil }
                window = found
            }
            var owner: pid_t = 0
            let admission = state.value
            guard AXUIElementGetPid(window, &owner) == .success, owner == pid, skylight.windowId(of: window) == id,
                  admission.table.verdict(id, panelServiceSince: admission.panelServiceSince) == .standard,
                  classifyElement(window, windowId: id).verdict == .standard,
                  string(window, kAXSubroleAttribute as String) == kAXStandardWindowSubrole as String,
                  (attribute(window, "AXFullScreen") as? Bool) != true,
                  (attribute(window, kAXMinimizedAttribute as String) as? Bool) == false,
                  let children = attribute(window, kAXChildrenAttribute as String) as? [AXUIElement],
                  !children.contains(where: { string($0, kAXRoleAttribute as String) == "AXSheet" }),
                  elements(window, "AXSheets").isEmpty else { return nil }
            func readSize() -> CGSize? {
                guard let value = attribute(window, kAXSizeAttribute as String),
                      CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
                var size = CGSize.zero
                return AXValueGetValue(value as! AXValue, .cgSize, &size) ? size : nil
            }
            var settable = DarwinBoolean(false)
            var size = requested
            var origin = CGPoint.zero
            guard AXUIElementIsAttributeSettable(window, kAXSizeAttribute as CFString, &settable) == .success,
                  settable.boolValue, let pos = attribute(window, kAXPositionAttribute as String),
                  CFGetTypeID(pos) == AXValueGetTypeID(), AXValueGetValue(pos as! AXValue, .cgPoint, &origin),
                  origin == expected.origin, readSize() == expected.size, !unresponsive, authorized(),
                  let value = AXValueCreate(.cgSize, &size) else { return nil }
            let error = AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value)
            noteResult(error)
            guard error == .success else { return nil }
            return readSize()
        }
    }

    public func unminimize(pid: pid_t) {
        guard trusted() else { return }
        ax.async { [weak self] in
            guard let self, let app = self.application(pid) else { return }
            for window in self.windows(of: app) {
                var value: CFTypeRef?
                guard AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &value) == .success,
                      (value as? Bool) == true else { continue }
                AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                break
            }
        }
    }

    /// The Accessibility rung of the activation ladder: frontmost on the app, raise on the window.
    public func raise(pid: pid_t, windowId: UInt32?) {
        guard trusted() else { return }
        ax.sync {
            guard let app = application(pid) else { return }
            AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            guard let windowId else { return }
            for window in windows(of: app) where skylight.windowId(of: window) == windowId {
                AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                break
            }
        }
    }

    /// The Accessibility text path (design 9.4): replaces the selection of the target's focused
    /// element. Refused when the focused window is not operable, when the element is a secure text
    /// field, or while Secure Input is on anywhere.
    public func insertText(_ text: String, pid: pid_t) -> NoteReason? {
        guard isAvailable else { return .blockedWindow }
        if SecureInput.isEnabled { return .secureInput }
        return ax.sync { () -> NoteReason? in
            guard focusOnQueue(pid: pid).cls.allowsKeys else { return .blockedWindow }
            guard let app = application(pid),
                  let value = attribute(app, kAXFocusedUIElementAttribute as String),
                  CFGetTypeID(value) == AXUIElementGetTypeID() else { return .outsideTarget }
            let element = value as! AXUIElement
            var owner: pid_t = 0
            guard AXUIElementGetPid(element, &owner) == .success, state.value.group.contains(owner) || owner == pid else {
                return .outsideTarget
            }
            if string(element, kAXSubroleAttribute as String) == (kAXSecureTextFieldSubrole as String) { return .secureInput }
            let error = AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString)
            noteResult(error)
            return error == .success ? nil : .blockedWindow
        }
    }

    // MARK: `ax` queue

    private var unresponsive: Bool {
        clock.monotonic() < state.value.unresponsiveUntil
    }

    private func noteResult(_ error: AXError) {
        if error == .cannotComplete {
            let until = clock.monotonic() + PanelGuard.unresponsiveHold
            state.withLock { $0.unresponsiveUntil = until }
        }
    }

    private func application(_ pid: pid_t) -> AXUIElement? {
        guard !unresponsive else { return nil }
        let app = AXUIElementCreateApplication(pid)
        let needsTimeout = state.withLock { $0.timeoutSet.insert(pid).inserted }
        if needsTimeout { AXUIElementSetMessagingTimeout(app, PanelGuard.messagingTimeout) }
        return app
    }

    private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        noteResult(error)
        return error == .success ? value : nil
    }

    private func string(_ element: AXUIElement, _ name: String) -> String? {
        attribute(element, name) as? String
    }

    private func elements(_ element: AXUIElement, _ name: String) -> [AXUIElement] {
        (attribute(element, name) as? [AXUIElement]) ?? []
    }

    private func windows(of app: AXUIElement) -> [AXUIElement] {
        elements(app, kAXWindowsAttribute as String)
    }

    /// Reads an element and its subtree, bounded like the rules that will look at it.
    private func node(_ element: AXUIElement, depth: Int, budget: inout Int) -> AXNode {
        budget -= 1
        var out = AXNode(role: string(element, kAXRoleAttribute as String) ?? "",
                         subrole: string(element, kAXSubroleAttribute as String),
                         identifier: string(element, kAXIdentifierAttribute as String))
        guard depth < PanelRules.maxDepth, budget > 0, !unresponsive else { return out }
        for child in elements(element, kAXChildrenAttribute as String) {
            guard budget > 0, !unresponsive else { break }
            out.children.append(node(child, depth: depth + 1, budget: &budget))
        }
        return out
    }

    /// Finds the Accessibility element whose window is `windowId`: a window of the app, or a sheet
    /// of one of its windows.
    private func element(for windowId: UInt32, app: AXUIElement)
        -> (element: AXUIElement?, windowCount: Int?, unlistedAmong: [AXUIElement]?) {
        guard let all = attribute(app, kAXWindowsAttribute as String) as? [AXUIElement] else {
            return (nil, nil, nil)
        }
        var complete = !all.isEmpty
        for window in all {
            guard let id = skylight.windowId(of: window) else { complete = false; continue }
            if id == windowId { return (window, all.count, nil) }
        }
        for window in all {
            guard let children = attribute(window, kAXChildrenAttribute as String) as? [AXUIElement] else {
                complete = false
                continue
            }
            for child in children {
                guard let role = string(child, kAXRoleAttribute as String) else { complete = false; continue }
                if role == "AXSheet" {
                    guard let id = skylight.windowId(of: child) else { complete = false; continue }
                    if id == windowId { return (child, all.count, nil) }
                }
            }
        }
        return (nil, all.count, complete && !unresponsive ? all : nil)
    }

    /// Match a menu at the actual click to its owning process and CG window. A menu item can be
    /// returned directly, or the hit can be a child with the menu and its window higher in the tree.
    private func menu(at point: CGPoint, in app: AXUIElement, window: WindowRect) -> Bool {
        var hit: AXUIElement?
        let error = AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit)
        noteResult(error)
        guard error == .success else { return false }
        guard let hit else { return false }
        return PanelRules.matchesMenuHit(hit, pid: window.pid, windowId: window.id, read: { current in
            var owner: pid_t = 0
            guard !unresponsive, AXUIElementGetPid(current, &owner) == .success,
                  let role = string(current, kAXRoleAttribute as String) else { return nil }
            let id = skylight.windowId(of: current)
            if role == "AXWindow" {
                guard let id else { return nil }
                let verdict = classifyElement(current, windowId: id).verdict
                return (owner, role, id, verdict?.allowsPointer != true)
            }
            return (owner, role, id, false)
        }, parent: { current in
            guard let parent = attribute(current, kAXParentAttribute as String),
                  CFGetTypeID(parent) == AXUIElementGetTypeID() else { return nil }
            return (parent as! AXUIElement)
        })
    }

    private func classifyElement(_ element: AXUIElement, windowId: UInt32)
        -> (base: WindowClass?, verdict: WindowClass?) {
        var base = state.value.base[windowId]
        if base == nil {
            var budget = PanelRules.maxNodes
            let tree = node(element, depth: 0, budget: &budget)
            base = unresponsive ? nil : PanelRules.classify(tree)
        }
        var verdict = base
        if base == .standard {
            // Live: a sheet of this window that is a file panel blocks the whole window.
            for child in elements(element, kAXChildrenAttribute as String)
            where string(child, kAXRoleAttribute as String) == "AXSheet" {
                var budget = PanelRules.maxNodes
                if PanelRules.isFilePanel(node(child, depth: 0, budget: &budget)) { verdict = .filePanel }
            }
        }
        return (base, unresponsive ? nil : verdict)
    }

    private func classifyOnQueue(windowId: UInt32, pid: pid_t)
        -> (verdict: WindowClass?, unlistedAmong: [AXUIElement]?) {
        let now = clock.monotonic()
        guard trusted(), let app = application(pid) else {
            state.withLock { $0.table.record(windowId, verdict: nil, now: now) }
            return (nil, nil)
        }
        let found = element(for: windowId, app: app)
        let result = found.element.map { classifyElement($0, windowId: windowId) }
        let verdict = result?.verdict
        let before = isAvailable
        state.withLock { s in
            if s.base.count > 512 { s.base = [:] }
            if let base = result?.base { s.base[windowId] = base }
            s.table.record(windowId, verdict: verdict, now: now)
            // The target has windows on screen (this one), yet Accessibility lists none at all.
            if found.windowCount == 0, !unresponsiveNow(s, now) { s.exposesNoWindows = true }
            if let count = found.windowCount, count > 0 { s.exposesNoWindows = false }
        }
        if before != isAvailable { onAvailabilityChange?() }
        return (verdict, found.unlistedAmong)
    }

    private func unresponsiveNow(_ s: State, _ now: TimeInterval) -> Bool {
        now < s.unresponsiveUntil
    }

    private func focusOnQueue(pid: pid_t) -> (cls: WindowClass, windowId: UInt32?) {
        refreshPanelService()
        guard let app = application(pid), let focused = attribute(app, kAXFocusedWindowAttribute as String) else {
            return (.unknown, nil)
        }
        let window = focused as! AXUIElement
        guard let windowId = skylight.windowId(of: window) else { return (.unknown, nil) }
        var classes = [classifyOnQueue(windowId: windowId, pid: pid).verdict ?? .unknown]
        // The window that contains the focused element, when it is another one (a sheet, a panel).
        if let element = attribute(app, kAXFocusedUIElementAttribute as String),
           let holder = attribute(element as! AXUIElement, kAXWindowAttribute as String),
           let holderId = skylight.windowId(of: holder as! AXUIElement), holderId != windowId {
            classes.append(classifyOnQueue(windowId: holderId, pid: pid).verdict ?? .unknown)
        }
        let since = state.value.panelServiceSince
        if state.value.table.verdict(windowId, panelServiceSince: since) == nil { classes.append(.unknown) }
        if unresponsive { classes.append(.unknown) }
        return (WindowClass.worst(of: classes), windowId)
    }

    // MARK: Panel service signal

    /// The second, Accessibility-independent signal: a running open/save panel service whose
    /// responsible process is in the target group.
    private func refreshPanelService() {
        let group = state.value.group
        guard !group.isEmpty else { return }
        let running = PanelGuard.panelServiceRunning(for: group)
        let now = clock.monotonic()
        state.withLock { s in
            if running {
                if s.panelServiceSince == nil { s.panelServiceSince = PanelGuard.panelServiceStart(detectedAt: now) }
            } else {
                s.panelServiceSince = nil
            }
        }
    }

    /// The service is noticed by a poll, after it started, and its window may have been recorded
    /// before the poll saw the service (the service starts first, the window appears, the poll runs
    /// up to half a second later). So the windows first seen within this margin before the
    /// detection are held unknown too.
    static let panelServiceMargin: TimeInterval = 2

    /// The time from which windows count as "first seen since the panel service started".
    static func panelServiceStart(detectedAt now: TimeInterval) -> TimeInterval {
        now - panelServiceMargin
    }

    static func panelServiceRunning(for group: Set<pid_t>) -> Bool {
        let capacity = proc_listallpids(nil, 0)
        guard capacity > 0 else { return false }
        var pids = [pid_t](repeating: 0, count: Int(capacity) + 32)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard count > 0 else { return false }
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        var services: Set<pid_t> = []
        for pid in pids.prefix(Int(count)) where pid > 0 {
            let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
            guard length > 0 else { continue }
            let path = buffer.withUnsafeBufferPointer {
                String(decoding: UnsafeRawBufferPointer(start: $0.baseAddress, count: Int(length)), as: UTF8.self)
            }
            guard path.contains(panelServiceName) else { continue }
            if let responsible = SystemState.responsiblePid(for: pid), group.contains(responsible) { services.insert(pid) }
        }
        guard !services.isEmpty else { return false }
        return services.contains(where: onScreenOwners().contains)
    }

    /// The pids that own at least one on-screen window. The panel service outlives its panel: after
    /// the panel closes the process can stay for hours with only an off-screen window, and counting
    /// it then would hold every newly seen target window `unknown`, which blocks all input to the
    /// target (measured with WeChat 4.x on macOS 27). Only a service that shows a window counts.
    static func onScreenOwners() -> Set<pid_t> {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return [] }
        return Set(list.compactMap { ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value })
    }
}
