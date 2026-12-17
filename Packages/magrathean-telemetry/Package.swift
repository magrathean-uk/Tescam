// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MagratheanTelemetry",
    platforms: [.iOS("26.0"), .macOS("26.0")],
    products: [
        // Crash reports (sentry-cocoa) plus everything in MagratheanStats.
        .library(name: "MagratheanTelemetry", targets: ["MagratheanTelemetry"]),
        // Consent, the remote kill switch and randomised-response answer statistics, with no third-party code.
        .library(name: "MagratheanStats", targets: ["MagratheanStats"]),
    ],
    dependencies: [
        .package(url: "https://github.com/getsentry/sentry-cocoa.git", "9.37.0"..<"10.0.0"),
    ],
    targets: [
        .target(name: "MagratheanStats"),
        .target(
            name: "MagratheanTelemetry",
            dependencies: ["MagratheanStats", .product(name: "Sentry", package: "sentry-cocoa")]
        ),
        .testTarget(name: "MagratheanStatsTests", dependencies: ["MagratheanStats"]),
        .testTarget(name: "MagratheanTelemetryTests", dependencies: ["MagratheanTelemetry"]),
    ],
    swiftLanguageModes: [.v6]
)
