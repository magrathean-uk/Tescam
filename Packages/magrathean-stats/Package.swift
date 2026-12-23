// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "MagratheanStats",
    platforms: [.iOS("26.0"), .macOS("26.0")],
    products: [
        // The remote kill switch, anonymous usage events.
        // No third-party code, so apps that must not ship crash reporting can use it alone.
        .library(name: "MagratheanStats", targets: ["MagratheanStats"]),
    ],
    targets: [
        .target(name: "MagratheanStats", resources: [.process("PrivacyInfo.xcprivacy")]),
        .testTarget(name: "MagratheanStatsTests", dependencies: ["MagratheanStats"]),
    ],
    swiftLanguageModes: [.v6]
)
