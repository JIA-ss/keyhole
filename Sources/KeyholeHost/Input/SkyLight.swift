import Foundation
import CoreGraphics
import ApplicationServices
import ObjectiveC
import KeyholeCore

/// Carbon's process serial number, as the private calls expect it.
public struct PSN: Equatable, Sendable {
    public var high: UInt32
    public var low: UInt32

    public init(high: UInt32 = 0, low: UInt32 = 0) {
        self.high = high
        self.low = low
    }
}

/// The capabilities that depend on private symbols (design 9.7). Each is unavailable when **any**
/// symbol of its recipe fails to resolve; nothing links a private framework at build time.
public enum InputCapability: String, Sendable, CaseIterable, Codable {
    case bgPost = "bg.post"
    case bgWindowLocation = "bg.windowLocation"
    case bgFocusRecord = "bg.focusRecord"
    case bgAuthEnvelope = "bg.authEnvelope"
    case frontRead = "front.read"
    case frontSet = "front.set"
    case axWindowId = "ax.windowId"
    case doctorResponsible = "doctor.responsible"

    /// What Keyhole does instead when the capability is missing.
    public var whenUnavailable: String {
        switch self {
        case .bgPost: return "public CGEvent.postToPid"
        case .bgWindowLocation: return "location-only stamping"
        case .bgFocusRecord: return "no focus record (layer 2 activation events are not in this build)"
        case .bgAuthEnvelope: return "keys without envelope"
        case .frontRead: return "window-list fallback"
        case .frontSet: return "activation ladder stops at rung 2"
        case .axWindowId: return "panel guard unavailable"
        case .doctorResponsible: return "\"unknown\" in doctor"
        }
    }
}

/// Which capabilities resolved in this process.
public struct CapabilityTable: Sendable, Equatable {
    public var available: Set<InputCapability>

    public init(available: Set<InputCapability>) {
        self.available = available
    }

    public func has(_ capability: InputCapability) -> Bool {
        available.contains(capability)
    }

    /// Symbol names per capability, exactly the "Requires" column of design 9.7.
    public static let recipes: [InputCapability: [String]] = [
        .bgPost: ["SLEventPostToPid"],
        .bgWindowLocation: ["CGEventSetWindowLocation"],
        .bgFocusRecord: ["SLSMainConnectionID", "SLSGetWindowOwner", "SLSGetConnectionPSN", "SLPSPostEventRecordTo"],
        .bgAuthEnvelope: ["SLEventSetAuthenticationMessage", "SLEventGetEventRecord", "objc_msgSend"],
        .frontRead: ["_SLPSGetFrontProcess"],
        .frontSet: ["_SLPSSetFrontProcessWithOptions"],
        .axWindowId: ["_AXUIElementGetWindow"],
        .doctorResponsible: ["responsibility_get_pid_responsible_for_pid"],
    ]

    /// The pure rule: which capabilities exist given the symbols that resolved.
    ///
    /// - Parameters:
    ///   - resolved: names for which `dlsym` returned an address.
    ///   - authClassResponds: `SLSEventAuthenticationMessage` exists and answers
    ///     `messageWithEventRecord:pid:version:`.
    ///   - recordGetterAgrees: `SLEventGetEventRecord` and the structure read agree on a locally
    ///     built, never-posted event.
    public static func compute(resolved: Set<String>, authClassResponds: Bool, recordGetterAgrees: Bool) -> CapabilityTable {
        var out = Set<InputCapability>()
        for (capability, symbols) in recipes where symbols.allSatisfy(resolved.contains) {
            out.insert(capability)
        }
        if !(authClassResponds && recordGetterAgrees) { out.remove(.bgAuthEnvelope) }
        // `front.read` also needs a way to turn a pid into a PSN: GetProcessForPID or the
        // window-owner route (connection of a window -> PSN).
        let windowOwnerRoute = ["SLSMainConnectionID", "SLSGetWindowOwner", "SLSGetConnectionPSN"].allSatisfy(resolved.contains)
        if !(resolved.contains("GetProcessForPID") || windowOwnerRoute) { out.remove(.frontRead) }
        // `front.set` posts the make-key records, so it needs the focus-record recipe too.
        if !out.contains(.bgFocusRecord) { out.remove(.frontSet) }
        return CapabilityTable(available: out)
    }

    /// Lines for `doctor` and the self-test report, in a fixed order.
    public var lines: [String] {
        InputCapability.allCases.map { capability in
            has(capability) ? "\(capability.rawValue): available"
                : "\(capability.rawValue): unavailable -> \(capability.whenUnavailable)"
        }
    }

    public var json: JSONValue {
        .object(InputCapability.allCases.map { JSONMember($0.rawValue, .bool(has($0))) })
    }
}

/// The private symbol bridge (design 9.7): every symbol is looked up with `dlsym` after `dlopen` of
/// SkyLight, every one is optional, and callers ask the capability table before using a recipe.
///
/// None of these functions has been called with live events on the research host; presence only.
public final class SkyLight: @unchecked Sendable {
    public typealias Resolver = (String) -> UnsafeMutableRawPointer?

    typealias MainConnectionFn = @convention(c) () -> Int32
    typealias WindowOwnerFn = @convention(c) (Int32, UInt32, UnsafeMutablePointer<Int32>) -> Int32
    // A Swift struct cannot appear in a C function type, so PSN pointers are raw here. The layout
    // (two UInt32, high then low) is the one of Carbon's ProcessSerialNumber.
    typealias ConnectionPSNFn = @convention(c) (Int32, UnsafeMutableRawPointer) -> Int32
    typealias ConnectionPidFn = @convention(c) (Int32, UnsafeMutablePointer<pid_t>) -> Int32
    typealias PostRecordFn = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt8>) -> Int32
    typealias SetFrontFn = @convention(c) (UnsafeMutableRawPointer, UInt32, UInt32) -> Int32
    typealias GetFrontFn = @convention(c) (UnsafeMutableRawPointer) -> Int32
    typealias AXWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<UInt32>) -> Int32
    typealias ProcessForPidFn = @convention(c) (pid_t, UnsafeMutableRawPointer) -> Int32
    typealias PostToPidFn = @convention(c) (pid_t, CGEvent) -> Void
    typealias SetAuthFn = @convention(c) (CGEvent, AnyObject) -> Void
    typealias SetWindowLocationFn = @convention(c) (CGEvent, CGPoint) -> Void
    typealias SetIntegerFieldFn = @convention(c) (CGEvent, UInt32, Int64) -> Void
    /// `SLEventGetEventRecord(event, out, size)` copies the event's record into `out`. The library
    /// asserts (and aborts the process) unless `size` is exactly its record size, so the call is made
    /// only after the record found by the structure read says that its own size is `recordSize`.
    typealias GetRecordFn = @convention(c) (CGEvent, UnsafeMutableRawPointer, Int) -> Int
    /// Size of an event record, the same 0xF8 the focus records use.
    static let recordSize = 0xF8
    typealias AuthFactoryFn = @convention(c) (AnyClass, Selector, UnsafeMutableRawPointer, Int32, UInt32) -> AnyObject?
    typealias ResponsibleFn = @convention(c) (pid_t) -> pid_t

    /// `kCPSUserGenerated`: the mode yabai passes to `_SLPSSetFrontProcessWithOptions`.
    public static let userGenerated: UInt32 = 0x200

    /// Every symbol the bridge looks for.
    public static let symbolNames = [
        "SLSMainConnectionID", "SLSGetWindowOwner", "SLSGetConnectionPSN", "SLSConnectionGetPID", "SLPSPostEventRecordTo",
        "_SLPSSetFrontProcessWithOptions", "_SLPSGetFrontProcess", "_AXUIElementGetWindow", "GetProcessForPID",
        "SLEventPostToPid", "SLEventSetAuthenticationMessage", "CGEventSetWindowLocation", "SLEventSetIntegerValueField",
        "SLEventGetEventRecord", "objc_msgSend", "responsibility_get_pid_responsible_for_pid",
    ]

    static let authClassName = "SLSEventAuthenticationMessage"
    static let authSelectorName = "messageWithEventRecord:pid:version:"

    /// The bridge over the real dynamic loader.
    public static let shared = SkyLight()

    private let symbols: [String: UnsafeMutableRawPointer]
    public let resolved: Set<String>
    public let authClassResponds: Bool
    public let recordGetterAgrees: Bool
    public let capabilities: CapabilityTable

    /// - Parameter resolver: replaces `dlsym` (tests). With a custom resolver nothing is ever called
    ///   through the addresses it returns unless a caller does so explicitly.
    public init(resolver: Resolver? = nil, probeRecordGetter: Bool = true) {
        let lookup: Resolver
        if let resolver {
            lookup = resolver
        } else {
            _ = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
            lookup = { dlsym(UnsafeMutableRawPointer(bitPattern: -2), $0) }
        }
        var found: [String: UnsafeMutableRawPointer] = [:]
        for name in SkyLight.symbolNames {
            if let address = lookup(name) { found[name] = address }
        }
        symbols = found
        resolved = Set(found.keys)

        var responds = false
        if resolver == nil, let cls = NSClassFromString(SkyLight.authClassName) {
            // `sel_registerName` interns any name, so the class must be asked.
            responds = class_getClassMethod(cls, sel_registerName(SkyLight.authSelectorName)) != nil
        }
        authClassResponds = responds

        // The record is used only when the getter's copy and the structure read agree, on an event
        // that is built here and never posted.
        var agrees = false
        if resolver == nil, probeRecordGetter, let getter = found["SLEventGetEventRecord"],
           let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true) {
            agrees = SkyLight.agreedRecord(event, getter: unsafeBitCast(getter, to: GetRecordFn.self)) != nil
        }
        recordGetterAgrees = agrees
        capabilities = CapabilityTable.compute(resolved: resolved, authClassResponds: responds, recordGetterAgrees: agrees)
    }

    private func function<T>(_ name: String, _ type: T.Type) -> T? {
        symbols[name].map { unsafeBitCast($0, to: T.self) }
    }

    /// The record pointer inside a `CGEvent` object, read the way cua does: the first non-null
    /// pointer at offsets 24, 32, 16 (`{CFRuntimeBase, uint32_t, SLSEventRecord *}`). Offsets beyond
    /// the object's allocation are not read.
    static func recordByLayout(_ event: CGEvent) -> UnsafeMutableRawPointer? {
        let base = Unmanaged.passUnretained(event).toOpaque()
        let size = malloc_size(base)
        for offset in [24, 32, 16] where offset + MemoryLayout<UInt>.size <= size {
            let value = base.advanced(by: offset).loadUnaligned(as: UInt.self)
            if value != 0 { return UnsafeMutableRawPointer(bitPattern: value) }
        }
        return nil
    }

    /// The event's record when both ways of finding it agree: the structure read must point at a
    /// heap block of at least `recordSize` bytes whose size field says `recordSize`; only then is
    /// the getter called (with any other size it aborts the process), and its copy must be equal
    /// byte for byte.
    static func agreedRecord(_ event: CGEvent, getter: GetRecordFn) -> UnsafeMutableRawPointer? {
        guard let record = recordByLayout(event), malloc_size(record) >= recordSize,
              record.loadUnaligned(fromByteOffset: 4, as: UInt32.self) == UInt32(recordSize) else { return nil }
        var copy = [UInt8](repeating: 0, count: recordSize)
        let equal = copy.withUnsafeMutableBytes { raw -> Bool in
            guard let out = raw.baseAddress else { return false }
            _ = getter(event, out, recordSize)
            return memcmp(out, record, recordSize) == 0
        }
        return equal ? record : nil
    }

    // MARK: Posting

    /// `SLEventPostToPid`. Returns `false` when the symbol is missing; the caller then uses the
    /// public call.
    func postToPid(_ pid: pid_t, _ event: CGEvent) -> Bool {
        guard capabilities.has(.bgPost), let post = function("SLEventPostToPid", PostToPidFn.self) else { return false }
        post(pid, event)
        return true
    }

    /// Attaches the authentication message for `pid` to a key event. Returns whether it was attached.
    func attachAuthEnvelope(_ event: CGEvent, pid: pid_t) -> Bool {
        guard capabilities.has(.bgAuthEnvelope),
              let getter = function("SLEventGetEventRecord", GetRecordFn.self),
              let send = function("objc_msgSend", AuthFactoryFn.self),
              let attach = function("SLEventSetAuthenticationMessage", SetAuthFn.self),
              let cls = NSClassFromString(SkyLight.authClassName),
              let record = SkyLight.agreedRecord(event, getter: getter) else { return false }
        guard let message = send(cls, sel_registerName(SkyLight.authSelectorName), record, pid, 0) else { return false }
        attach(event, message)
        return true
    }

    /// `CGEventSetWindowLocation`: the window-local point of a mouse event.
    func setWindowLocation(_ event: CGEvent, _ point: CGPoint) -> Bool {
        guard capabilities.has(.bgWindowLocation),
              let set = function("CGEventSetWindowLocation", SetWindowLocationFn.self) else { return false }
        set(event, point)
        return true
    }

    // MARK: Processes and windows

    /// The PSN of the process that owns `windowId` (connection of the window -> PSN).
    func psn(ofWindow windowId: UInt32) -> PSN? {
        guard let main = function("SLSMainConnectionID", MainConnectionFn.self),
              let owner = function("SLSGetWindowOwner", WindowOwnerFn.self),
              let connectionPSN = function("SLSGetConnectionPSN", ConnectionPSNFn.self) else { return nil }
        var connection: Int32 = 0
        guard owner(main(), windowId, &connection) == 0 else { return nil }
        var psn = PSN()
        guard withUnsafeMutableBytes(of: &psn, { connectionPSN(connection, $0.baseAddress!) }) == 0 else { return nil }
        return psn
    }

    /// The pid that owns `windowId` according to WindowServer.
    func pid(ofWindow windowId: UInt32) -> pid_t? {
        guard let main = function("SLSMainConnectionID", MainConnectionFn.self),
              let owner = function("SLSGetWindowOwner", WindowOwnerFn.self),
              let connectionPid = function("SLSConnectionGetPID", ConnectionPidFn.self) else { return nil }
        var connection: Int32 = 0
        guard owner(main(), windowId, &connection) == 0 else { return nil }
        var pid: pid_t = 0
        guard connectionPid(connection, &pid) == 0, pid > 0 else { return nil }
        return pid
    }

    func psn(ofPid pid: pid_t) -> PSN? {
        guard let get = function("GetProcessForPID", ProcessForPidFn.self) else { return nil }
        var psn = PSN()
        return withUnsafeMutableBytes(of: &psn) { get(pid, $0.baseAddress!) } == 0 ? psn : nil
    }

    /// The front process as WindowServer sees it.
    func frontPSN() -> PSN? {
        guard let get = function("_SLPSGetFrontProcess", GetFrontFn.self) else { return nil }
        var psn = PSN()
        return withUnsafeMutableBytes(of: &psn) { get($0.baseAddress!) } == 0 ? psn : nil
    }

    /// Whether `pid` is the front process: `nil` when this cannot be read through SkyLight.
    func isFront(pid: pid_t, windowId: UInt32?) -> Bool? {
        guard capabilities.has(.frontRead), let front = frontPSN() else { return nil }
        if let target = psn(ofPid: pid) ?? windowId.flatMap({ psn(ofWindow: $0) }) { return front == target }
        return nil
    }

    /// Whether the process that owns `windowId` is the front process: `nil` when this cannot be read
    /// through SkyLight.
    func ownerIsFront(windowId: UInt32) -> Bool? {
        guard capabilities.has(.frontRead), let front = frontPSN(), let owner = psn(ofWindow: windowId) else { return nil }
        return front == owner
    }

    /// Posts a 0xF8-byte event record to the process that owns `windowId`.
    func postRecord(_ bytes: [UInt8], toWindow windowId: UInt32) -> Bool {
        guard capabilities.has(.bgFocusRecord), bytes.count == EventFactory.recordLength,
              let post = function("SLPSPostEventRecordTo", PostRecordFn.self), var psn = psn(ofWindow: windowId) else { return false }
        var copy = bytes
        return copy.withUnsafeMutableBufferPointer { buffer in
            withUnsafeMutableBytes(of: &psn) { post($0.baseAddress!, buffer.baseAddress!) }
        } == 0
    }

    /// `_SLPSSetFrontProcessWithOptions(psn, wid, kCPSUserGenerated)`.
    func setFront(windowId: UInt32) -> Bool {
        guard capabilities.has(.frontSet), let set = function("_SLPSSetFrontProcessWithOptions", SetFrontFn.self),
              var psn = psn(ofWindow: windowId) else { return false }
        return withUnsafeMutableBytes(of: &psn) { set($0.baseAddress!, windowId, SkyLight.userGenerated) } == 0
    }

    /// `_AXUIElementGetWindow`: the CGWindowID behind an Accessibility window element.
    func windowId(of element: AXUIElement) -> UInt32? {
        guard let get = function("_AXUIElementGetWindow", AXWindowFn.self) else { return nil }
        var id: UInt32 = 0
        return get(element, &id) == 0 && id != 0 ? id : nil
    }
}
