// swift-tools-version: 6.0
//
// Fuzz-only package for the Tescam MP4 telemetry parser. It never ships; nothing in the app depends on it.
// The parser is the unchanged product package Packages/TescamTelemetry (the same source the app links).
// Build with hostman-build.sh, which adds -sanitize=fuzzer,address to every Swift module.
import PackageDescription

let harnessSettings: [SwiftSetting] = [.unsafeFlags(["-parse-as-library"])]
let telemetry: Target.Dependency = .product(name: "TescamTelemetry", package: "TescamTelemetry")

let package = Package(
    name: "TescamFuzz",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "mp4_telemetry", targets: ["mp4_telemetry"]),
        .executable(name: "mp4_dump", targets: ["mp4_dump"]),
    ],
    dependencies: [
        .package(path: "../Packages/TescamTelemetry"),
    ],
    targets: [
        // libFuzzer entry point (LLVMFuzzerTestOneInput).
        .executableTarget(name: "mp4_telemetry", dependencies: [telemetry], swiftSettings: harnessSettings),
        // Not a fuzzer: prints the parsed timeline of every file given, for fuzz/differential.py. Built without the
        // sanitizers' fuzzer runtime in mind; it works under any build mode.
        .executableTarget(name: "mp4_dump", dependencies: [telemetry]),
    ]
)
