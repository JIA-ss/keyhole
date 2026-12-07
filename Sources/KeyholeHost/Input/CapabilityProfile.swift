import Foundation
import KeyholeCore

/// What the self-test learned about this Mac (design 9.5). `nil` means untested, which every user
/// of a field treats as the conservative answer. Stored in `host-profile.json`, keyed by OS build,
/// and written by `keyhole selftest --input`.
public struct HostProfile: Codable, Equatable, Sendable {
    /// The stamped `mouseMoved` primer moves the real cursor.
    public var primerMoveLeaksCursor: Bool?
    public var modifierEventsLeak: Bool?
    /// Typed keys arrive with the authentication message attached.
    public var authEnvelopeOK: Bool?
    /// The defocus record restores the target's inactive look.
    public var defocusRestores: Bool?
    /// Events posted at the HID tap reset the system's idle counters.
    public var hidPostsResetIdle: Bool?
    /// Largest Unicode chunk (UTF-16 units) a receiver accepted.
    public var unicodeUnits: Int?
    /// The activation ladder rung that worked (1-3).
    public var activationRung: Int?
    /// One lock/unlock cycle was seen by both signals.
    public var lockObserved: Bool?

    public init() {}

    /// The OS build string, for example `27A123`.
    public static func currentBuild() -> String {
        var size = 0
        guard sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0, size > 1 else { return "unknown" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.osversion", &buffer, &size, nil, 0) == 0 else { return "unknown" }
        return String(cString: buffer)
    }

    public static func path(in directory: StateDirectory) -> String {
        directory.path + "/host-profile.json"
    }

    /// The profile for `build` from the file's bytes; an empty profile when there is none or the
    /// file does not parse.
    public static func decode(_ data: Data?, build: String) -> HostProfile {
        guard let data, let all = try? JSONDecoder().decode([String: HostProfile].self, from: data) else { return HostProfile() }
        return all[build] ?? HostProfile()
    }

    /// The file's new bytes with this profile stored under `build`; other builds are kept.
    public func encode(into existing: Data?, build: String) -> Data {
        var all = (existing.flatMap { try? JSONDecoder().decode([String: HostProfile].self, from: $0) }) ?? [:]
        all[build] = self
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        return (try? encoder.encode(all)) ?? Data("{}".utf8)
    }

    public static func load(directory: StateDirectory, build: String = currentBuild()) -> HostProfile {
        decode(StateDirectory.readSmall(path(in: directory)), build: build)
    }

    public func save(directory: StateDirectory, build: String = HostProfile.currentBuild()) throws(StateDirectory.IOError) {
        try directory.ensure()
        let file = HostProfile.path(in: directory)
        try StateDirectory.writePrivate(encode(into: StateDirectory.readSmall(file), build: build), to: file)
    }
}

/// How one target takes input: the delivery layer per kind of action (design 9.5). Stored in
/// `profiles/<bundle-id>.json`; without a file the defaults of the target's kind apply.
public struct TargetProfile: Codable, Equatable, Sendable {
    public enum Layer: String, Codable, Sendable, Equatable {
        case off
        /// Background, pid-routed.
        case l1 = "L1"
        /// AppKit-synthesised events (not in this build; treated as `off`).
        case l2 = "L2"
    }

    public enum Recipe: String, Codable, Sendable, Equatable {
        /// Stamped `mouseMoved` primer, 15 ms, down, 28 ms, up.
        case appkit
        /// Subtype 3, off-window primer click, 100 ms, down/up.
        case chromium
    }

    public var click: Layer
    public var scroll: Layer
    public var key: Layer
    public var text: Layer
    public var drag: Layer
    public var recipe: Recipe

    /// appkit: everything on layer 1. chromium: layer 1 with the Chromium recipe, drag off.
    /// qt: layer 1 (layer 2 would be the user's toggle), drag off.
    public static func defaults(for kind: TargetKind) -> TargetProfile {
        switch kind {
        case .appkit:
            return TargetProfile(click: .l1, scroll: .l1, key: .l1, text: .l1, drag: .l1, recipe: .appkit)
        case .chromium:
            return TargetProfile(click: .l1, scroll: .l1, key: .l1, text: .l1, drag: .off, recipe: .chromium)
        case .qt:
            return TargetProfile(click: .l1, scroll: .l1, key: .l1, text: .l1, drag: .off, recipe: .appkit)
        }
    }

    /// File name for a bundle identifier; `nil` for identifiers that are not safe as a file name.
    public static func fileName(bundleId: String) -> String? {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_")
        guard !bundleId.isEmpty, bundleId.count <= 200, bundleId.allSatisfy(allowed.contains), !bundleId.hasPrefix(".") else { return nil }
        return bundleId + ".json"
    }

    public static func load(directory: StateDirectory, bundleId: String?, kind: TargetKind) -> TargetProfile {
        guard let bundleId, let name = fileName(bundleId: bundleId),
              let data = StateDirectory.readSmall(directory.path + "/profiles/" + name),
              let profile = try? JSONDecoder().decode(TargetProfile.self, from: data) else { return defaults(for: kind) }
        return profile
    }
}
