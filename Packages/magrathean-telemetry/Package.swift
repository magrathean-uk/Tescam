// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MagratheanTelemetry",
    platforms: [.iOS("26.0"), .macOS("26.0")],
    products: [
        // Crash reports (sentry-cocoa) on top of magrathean-stats' usage events. Apps that must not link
        // sentry-cocoa use magrathean-stats on its own.
        .library(name: "MagratheanTelemetry", targets: ["MagratheanTelemetry"]),
    ],
    dependencies: [
        .package(path: "../magrathean-stats"),
        // Exact, so each commit records the version it ships; an update is a reviewed change to this line.
        .package(url: "https://github.com/getsentry/sentry-cocoa.git", exact: "9.37.1"),
    ],
    targets: [
        .target(
            name: "MagratheanTelemetry",
            dependencies: [
                .product(name: "MagratheanStats", package: "magrathean-stats"),
                .product(name: "Sentry", package: "sentry-cocoa"),
            ]
        ),
        .testTarget(name: "MagratheanTelemetryTests", dependencies: ["MagratheanTelemetry"]),
    ],
    swiftLanguageModes: [.v6]
)
