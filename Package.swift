// swift-tools-version: 6.0
import PackageDescription

/// 语言模式仍是 5，但按 Swift 6 的规则检查并发访问。
let checked: [SwiftSetting] = [.enableExperimentalFeature("StrictConcurrency")]

let package = Package(
    name: "DNSBar",
    platforms: [.macOS("27.0")],
    targets: [
        .target(name: "Localization", swiftSettings: checked),
        .target(name: "DNSCore", dependencies: ["Localization"], swiftSettings: checked),
        .target(name: "HelperShared", dependencies: ["Localization"], swiftSettings: checked),
        .executableTarget(name: "DNSBar", dependencies: ["DNSCore", "HelperShared", "Localization"], swiftSettings: checked),
        .executableTarget(name: "DNSBarHelper", dependencies: ["HelperShared", "Localization"], swiftSettings: checked),
        .testTarget(name: "DNSCoreTests", dependencies: ["DNSCore", "HelperShared", "Localization"]),
    ],
    swiftLanguageModes: [.v5]
)
