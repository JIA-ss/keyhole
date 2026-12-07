// swift-tools-version: 6.0
import PackageDescription

// Keyhole: zero third-party dependencies. Language mode is stated per target (docs/design.md, section 2).
let package = Package(
    name: "keyhole",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "KeyholeCore", targets: ["KeyholeCore"]),
        .library(name: "KeyholeHost", targets: ["KeyholeHost"]),
        .executable(name: "keyhole", targets: ["keyhole"]),
        .executable(name: "KeyholeFixture", targets: ["KeyholeFixture"]),
    ],
    targets: [
        // Pure logic: Foundation, CryptoKit, CommonCrypto, Security, plus CoreGraphics value types
        // (CGRect/CGPoint) and os (unfair lock). No AppKit, no permissions.
        .target(
            name: "KeyholeCore",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // macOS frameworks; state is queue-confined (design section 4).
        .target(
            name: "KeyholeHost",
            dependencies: ["KeyholeCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "keyhole",
            dependencies: ["KeyholeHost"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // Self-made test window app. AppKit only, no dependency on Core/Host.
        .executableTarget(
            name: "KeyholeFixture",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "KeyholeCoreTests",
            dependencies: ["KeyholeCore"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "KeyholeHostTests",
            dependencies: ["KeyholeHost", "KeyholeCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
