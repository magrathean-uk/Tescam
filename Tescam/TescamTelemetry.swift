import Foundation
import MagratheanTelemetry

/// Tescam's crash reports and usage statistics (magrathean-telemetry). Always on and anonymous; only Magrathean's
/// remote server switch can stop them (G, 17 December 2026).
enum TescamTelemetry {
    /// GlitchTip project `tescam` on crash.magrathean.uk. A DSN is a public client key: it only lets the app submit.
    static let crashDSN = "https://e75d9d0ded1c45f4ba45f2e7ed2d5092@crash.magrathean.uk/4"

    /// The Umami website for `tescam` on data.magrathean.uk.
    static let websiteID = "6dbca73d-352b-4776-a711-986fdedc390d"

    @MainActor
    static func start() {
        removeRetiredCrashStore()
        // Development builds and test runs are not use of the app.
        #if !DEBUG
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        Telemetry.start(.init(
            app: "tescam", crashDSN: crashDSN,
            usage: .init(app: "tescam", appName: "Tescam", websiteID: websiteID)))
        #endif
    }

    /// Call each time the app comes to the foreground, the first time after launch included: counts the day's `active`
    /// and sends a due batch. Nothing else counts the app as opened.
    @MainActor
    static func sceneBecameActive() {
        Telemetry.shared?.sceneBecameActive()
    }

    // MARK: Usage events (catalogue: stats-collector/catalogue.yaml)

    /// The error type of an export that did not finish.
    static let exportFailed = "export_failed"

    /// What became of the evidence files of an export.
    enum EvidenceResult: String, CaseIterable {
        case off, ok, cancelled, failed
    }

    /// One export's settings and result. Never footage, places, times or car details; demo exports do not count.
    @MainActor
    static func recordExport(_ request: ExportRequest, ok: Bool, evidence: EvidenceResult) {
        Telemetry.event("export", exportData(request, ok: ok, evidence: evidence))
        if !ok { Telemetry.count(.error, exportFailed) }
    }

    /// The values of an `export` event. Each is one short token without a space or a dot: the package drops any other
    /// without a word. `evidence` counts only when the request asked for evidence files; otherwise they are off.
    static func exportData(_ request: ExportRequest, ok: Bool, evidence: EvidenceResult) -> [String: UsageValue] {
        var data: [String: UsageValue] = [
            "cameras": .string(String(cameraCount(in: request))),
            "overlay": .bool(request.overlayOptions.telemetryHUD),
            "result": ok ? "ok" : "failed",
            "evidence": .string((request.evidenceFiles ? evidence : .off).rawValue),
        ]
        switch request.preset {
        case .maxQualityH264: data["codec"] = "h264"
        case .maxQualityHEVC: data["codec"] = "hevc"
        }
        let seconds = max(0, request.trimEndSeconds - request.trimStartSeconds)
        data["clip"] = switch seconds {
        case ..<60: "<1m"
        case ..<300: "1-5m"
        case ..<900: "5-15m"
        default: ">15m"
        }
        return data
    }

    /// Cameras the movie shows, by the rule of `ExportPlan`: recorded in the exported clips, with a cell in their grid,
    /// and switched on, or all of those when none is switched on. Reads no file.
    static func cameraCount(in request: ExportRequest) -> Int {
        let recorded = Set(request.sets.flatMap { $0.files.keys })
        let layout = CameraLayoutPlan.build(
            requestedProfile: .auto, detectedCameras: recorded, enabledCameras: [], naturalSizes: [:])
        return CameraControlPlan.make(layout: layout, recorded: recorded, selected: request.enabledCameras).exported.count
    }

    /// Before the crash backend, development builds kept MetricKit payloads in Application Support. Nothing reads
    /// them any more, so they are deleted once.
    private static func removeRetiredCrashStore() {
        let flag = "magrathean.telemetry.retiredCrashStoreRemoved"
        guard !UserDefaults.standard.bool(forKey: flag),
              let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return }
        let store = support.appendingPathComponent("CrashDiagnostics", isDirectory: true)
        try? FileManager.default.removeItem(at: store)
        // A folder that could not be deleted is tried again at the next launch.
        if !FileManager.default.fileExists(atPath: store.path) {
            UserDefaults.standard.set(true, forKey: flag)
        }
    }
}
