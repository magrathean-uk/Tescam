// swift-tools-version: 6.0
//
// Dashcam MP4 telemetry (SEI) parser, shared by the Tescam macOS and iOS targets and by the fuzz harness in
// fuzz/. Foundation only, so it also builds and tests on Linux. The parser source is the one that
// used to live in Tescam/TelemetryParser.swift.
import PackageDescription

let package = Package(
    name: "TescamTelemetry",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "TescamTelemetry", targets: ["TescamTelemetry"]),
    ],
    targets: [
        .target(name: "TescamTelemetry"),
        .testTarget(
            name: "TescamTelemetryTests",
            dependencies: ["TescamTelemetry"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
