import Foundation
import MagratheanTelemetry

/// Tescam's crash reports and usage statistics (magrathean-telemetry). Nothing is sent unless "Share anonymous
/// usage and crash data" is on in Settings and the remote kill switch allows it.
enum TescamTelemetry {
    /// GlitchTip project `tescam` on crash.magrathean.uk. A DSN is a public client key: it only lets the app submit.
    static let crashDSN = "https://e75d9d0ded1c45f4ba45f2e7ed2d5092@crash.magrathean.uk/4"

    /// The Umami website for `tescam` on data.magrathean.uk.
    static let websiteID = "6dbca73d-352b-4776-a711-986fdedc390d"

    @MainActor
    static func start() {
        removeRetiredCrashStore()
        Telemetry.start(.init(
            app: "tescam", crashDSN: crashDSN,
            usage: .init(app: "tescam", appName: "Tescam", websiteID: websiteID)))
    }

    /// Call when the app comes to the foreground: counts the day's `active` and sends a due batch.
    @MainActor
    static func sceneBecameActive() {
        Telemetry.shared?.sceneBecameActive()
    }

    // MARK: Usage events (catalogue: stats-collector/catalogue.yaml)

    /// One export's settings and result. Never footage, places, times or car details; demo exports do not count.
    @MainActor
    static func recordExport(_ request: ExportRequest, ok: Bool) {
        guard !request.isPreviewSample else { return }
        var data: [String: UsageValue] = [
            "cameras": request.useSixCam ? "6" : "4",
            "overlay": .bool(request.overlayOptions.telemetryHUD),
            "result": ok ? "ok" : "failed",
        ]
        switch request.preset {
        case .maxQualityH264: data["codec"] = "h264"
        case .maxQualityHEVC, .fastHEVC, .socialShareHEVC, .proxyHEVC: data["codec"] = "hevc"
        case .editFriendlyProRes: data["codec"] = "prores"
        case .originalTracksMOV: break
        }
        let seconds = max(0, request.trimEndSeconds - request.trimStartSeconds)
        data["clip"] = switch seconds {
        case ..<60: "<1m"
        case ..<300: "1-5m"
        case ..<900: "5-15m"
        default: ">15m"
        }
        Telemetry.event("export", data)
        if !ok { Telemetry.count(.error, "export_failed") }
    }

    /// Before the crash backend, development builds kept MetricKit payloads in Application Support. Nothing reads
    /// them any more, so they are deleted once.
    private static func removeRetiredCrashStore() {
        let flag = "magrathean.telemetry.retiredCrashStoreRemoved"
        guard !UserDefaults.standard.bool(forKey: flag) else { return }
        if let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            try? FileManager.default.removeItem(at: support.appendingPathComponent("CrashDiagnostics", isDirectory: true))
        }
    }
}
