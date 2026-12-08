import AppKit
import ApplicationServices

/// Dock badge values are reduced locally. Neither a label nor a count leaves the Mac.
enum DockBadge: Equatable {
    case clear
    case mark
    case count(Int)

    init(label: String) {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = trimmed.hasSuffix("+") ? String(trimmed.dropLast()) : trimmed
        if trimmed.isEmpty {
            self = .clear
        } else if let number = Int(digits), number >= 0 {
            self = number == 0 ? .clear : .count(number)
        } else {
            self = .mark
        }
    }
}

struct DockBadgeBaseline {
    private var previous: DockBadge?

    mutating func observe(_ current: DockBadge?) -> Bool {
        defer { previous = current }
        guard let previous, let current else { return false }
        switch (previous, current) {
        case (.clear, .count), (.clear, .mark): return true
        case (.count(let old), .count(let new)): return new > old
        default: return false
        }
    }
}

private final class DockBadgeReader {
    private var cachedItem: AXUIElement?
    private var cachedDock: pid_t?
    private var cachedURL: URL?

    private func attribute(_ element: AXUIElement, _ name: CFString) -> CFTypeRef? {
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name, &result) == .success ? result : nil
    }

    private func appURL(of element: AXUIElement) -> URL? {
        guard let url = attribute(element, kAXURLAttribute as CFString) as? URL, url.isFileURL else { return nil }
        return url.standardizedFileURL.resolvingSymlinksInPath()
    }

    private func findItem(dockPID: pid_t, url: URL) -> AXUIElement? {
        let dock = AXUIElementCreateApplication(dockPID)
        AXUIElementSetMessagingTimeout(dock, 0.25)
        guard let lists = attribute(dock, kAXChildrenAttribute as CFString) as? [AXUIElement] else { return nil }
        for list in lists where (attribute(list, kAXRoleAttribute as CFString) as? String) == (kAXListRole as String) {
            guard let items = attribute(list, kAXChildrenAttribute as CFString) as? [AXUIElement] else { continue }
            for item in items where (attribute(item, kAXSubroleAttribute as CFString) as? String) == "AXApplicationDockItem" {
                if appURL(of: item) == url { return item }
            }
        }
        return nil
    }

    /// Reads only the configured, resolved application's Dock item. No AX titles or notification
    /// content are requested. AX errors and a missing item clear the baseline.
    func read(_ target: DockBadgeMonitor.Target) -> DockBadge? {
        guard AXIsProcessTrusted(),
              let app = NSRunningApplication(processIdentifier: target.pid), !app.isTerminated,
              let bundleID = app.bundleIdentifier, bundleID == target.bundleID, let bundleURL = app.bundleURL,
              let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else {
            cachedItem = nil
            return nil
        }
        let url = bundleURL.standardizedFileURL.resolvingSymlinksInPath()
        if let previousDock = cachedDock, previousDock != dock.processIdentifier {
            cachedDock = nil
            cachedItem = nil
            return nil // baseline the next observation after the Dock restarts
        }
        if cachedURL != url || cachedDock != dock.processIdentifier || cachedItem == nil {
            cachedURL = url
            cachedDock = dock.processIdentifier
            cachedItem = findItem(dockPID: dock.processIdentifier, url: url)
        }
        guard let item = cachedItem else { return nil }
        AXUIElementSetMessagingTimeout(item, 0.25)
        guard appURL(of: item) == url else { cachedItem = nil; return nil }
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(item, "AXStatusLabel" as CFString, &value) {
        case .success: return (value as? String).map { DockBadge(label: $0) }
        case .noValue: return .clear
        case .attributeUnsupported:
            // A reachable, matched item can omit the optional status-label attribute.
            var names: CFArray?
            guard AXUIElementCopyAttributeNames(item, &names) == .success,
                  let keys = names as? [String], !keys.contains("AXStatusLabel") else { return nil }
            return .clear
        default:
            cachedItem = nil
            return nil
        }
    }
}

/// State belongs to the capture tracker. AX calls run on a separate serial queue, with at most
/// one outstanding read. Reconnecting, locking or changing the target invalidates its result.
final class DockBadgeMonitor {
    struct Target: Equatable {
        var pid: pid_t
        var bundleID: String
        var lockGeneration: UInt64
    }

    private let owner: DispatchQueue
    private let work = DispatchQueue(label: "dev.keyhole.dock-badge")
    private let reader = DockBadgeReader()
    private var baseline = DockBadgeBaseline()
    private var target: Target?
    private var generation = 0
    private var inFlight = false
    private var nextPoll: TimeInterval = 0

    init(owner: DispatchQueue) { self.owner = owner }

    func poll(_ selected: Target?, now: TimeInterval, stillEligible: @escaping () -> Bool,
              onIncrease: @escaping () -> Void) {
        if selected != target {
            target = selected
            reset()
        }
        guard let selected, !inFlight, now >= nextPoll else { return }
        inFlight = true
        nextPoll = now + 3
        let epoch = generation
        work.async {
            let result = self.reader.read(selected)
            self.owner.async {
                self.inFlight = false
                guard self.generation == epoch else { return }
                guard stillEligible() else { self.reset(); return }
                if self.baseline.observe(result) { onIncrease() }
            }
        }
    }

    func reset() {
        generation &+= 1
        nextPoll = 0
        baseline = DockBadgeBaseline()
    }
}
