import Foundation
import MagratheanStats
import Sentry

/// The app's single entry point: call `Telemetry.start` once at launch and `sceneBecameActive()` each time the app comes
/// to the foreground.
///
/// Always on and anonymous: there is no setting in the app. Usage events and the kill switch come from
/// magrathean-stats' `UsageTelemetry`; this adds crash reports. Crash reporting starts at launch, so a crash while
/// launching is caught too, but nothing is sent unless the switch was read in the last 24 hours and allowed it
/// (`CrashUploadHold`). When the server says no, crash reporting stops and reports not yet sent are deleted; it then
/// stays off until the server says yes. When the switch cannot be read, reports only wait.
@MainActor
public final class Telemetry {
    public struct Configuration: Sendable {
        /// Lower-case app slug: `nodex`, `termex`, `codexex`, `tescam`, `trackex`, `unsaid`.
        public var app: String
        /// The GlitchTip DSN; nil or empty leaves crash reporting off.
        public var crashDSN: String?
        /// The Umami website; nil leaves usage events off.
        public var usage: UsageReporter.Configuration?
        public var remoteSwitchURL: URL

        public init(
            app: String,
            crashDSN: String?,
            usage: UsageReporter.Configuration? = nil,
            remoteSwitchURL: URL = RemoteSwitch.defaultURL
        ) {
            self.app = app
            self.crashDSN = crashDSN
            self.usage = usage
            self.remoteSwitchURL = remoteSwitchURL
        }
    }

    public private(set) static var shared: Telemetry?

    public let configuration: Configuration
    /// Usage events and the kill switch.
    public let usageTelemetry: UsageTelemetry
    public private(set) var isCrashReportingRunning = false
    /// Reports may be waiting, because the switch gave no answer since crash reporting started.
    private var holdsReports = false

    public var remoteSwitch: RemoteSwitch { usageTelemetry.remoteSwitch }
    /// Usage events, when the app has an Umami website. Record through the static helpers below.
    public var usage: UsageReporter? { usageTelemetry.usage }
    public var state: RemoteSwitchState { usageTelemetry.state }

    private init(configuration: Configuration, usageTelemetry: UsageTelemetry) {
        self.configuration = configuration
        self.usageTelemetry = usageTelemetry
    }

    /// Starts telemetry once per process. Later calls return the running instance.
    @discardableResult
    public static func start(_ configuration: Configuration) -> Telemetry {
        if let shared { return shared }
        // UsageTelemetry reads the switch in a task, so the handlers begin() registers see the first read.
        let telemetry = Telemetry(configuration: configuration, usageTelemetry: UsageTelemetry.start(.init(
            app: configuration.app, usage: configuration.usage, remoteSwitchURL: configuration.remoteSwitchURL)))
        shared = telemetry
        telemetry.begin()
        return telemetry
    }

    /// True when usage data may be sent now: the switch, read within 24 hours, allows it.
    public var isUsageAllowed: Bool { usageTelemetry.isUsageAllowed }

    /// Reads the kill switch again and applies it.
    public func refresh() async {
        await usageTelemetry.refresh()
    }

    /// Call when the app comes to the foreground: records `active` for the day and sends a due batch.
    public func sceneBecameActive() {
        usageTelemetry.sceneBecameActive()
    }

    private func begin() {
        usageTelemetry.onSwitchChanged { _ in Telemetry.shared?.apply() }
        Self.adoptEarlierReports()
        if remoteSwitch.lastKnownState()?.crash != false { startCrashReporting() }
    }

    private func apply() {
        switch remoteSwitch.cachedState()?.crash {
        case true?:
            startCrashReporting()
            sendHeldReports()
        case false?:
            stopCrashReporting()
            Self.deleteUnsentCrashReports()
        case nil:
            holdsReports = isCrashReportingRunning
        }
    }

    private func startCrashReporting() {
        guard !isCrashReportingRunning, let dsn = configuration.crashDSN, !dsn.isEmpty else { return }
        let release = Self.releaseName()
        let session = CrashUploadHold.session { [remoteSwitch] in remoteSwitch.cachedState()?.crash ?? false }
        try? FileManager.default.createDirectory(at: CrashReporting.cacheFolder(), withIntermediateDirectories: true)
        SentrySDK.start { options in
            CrashReporting.configure(options, dsn: dsn, release: release)
            options.urlSession = session
        }
        isCrashReportingRunning = true
        holdsReports = remoteSwitch.cachedState()?.crash != true
        Self.runTestTriggerIfAsked()
    }

    private func stopCrashReporting() {
        guard isCrashReportingRunning else { return }
        SentrySDK.close()
        isCrashReportingRunning = false
        holdsReports = false
    }

    /// Makes the SDK try again what it could not send while the switch had given no answer.
    private func sendHeldReports() {
        guard holdsReports else { return }
        holdsReports = false
        // `flush` blocks its thread until the reports are sent or the time is up.
        DispatchQueue.global(qos: .utility).async { SentrySDK.flush(timeout: 10) }
    }

    // MARK: Recording usage

    /// One use of a main screen (`server_list`), action (`refresh`) or error type (`connection_failed`).
    public static func count(_ kind: UsageReporter.Counted, _ name: String) {
        UsageTelemetry.count(kind, name)
    }

    /// A settings choice, reported once a day with its last value.
    public static func setting(_ key: String, _ value: String) {
        UsageTelemetry.setting(key, value)
    }

    /// An event reported once a day with the day's last value (`servers`, `setup`).
    public static func daily(_ name: String, _ data: [String: UsageValue]) {
        UsageTelemetry.daily(name, data)
    }

    /// One occurrence of an app event from the catalogue.
    public static func event(_ name: String, _ data: [String: UsageValue] = [:]) {
        UsageTelemetry.event(name, data)
    }

    /// Reports a handled error by its domain and code only. The error's description and userInfo, which can hold
    /// anything the app was handling, never leave the device.
    public static func captureError(_ error: Error) {
        guard shared?.isCrashReportingRunning == true else { return }
        let nsError = error as NSError
        SentrySDK.capture(error: NSError(domain: TextRedactor.redact(nsError.domain), code: nsError.code))
    }

    /// End-to-end check for developers: launched with the environment variable `MAGRATHEAN_TELEMETRY_TEST` set to
    /// `crash` (crash two seconds after crash reporting starts) or `error` (send one non-fatal error). The App Store
    /// gives no way to set an app's environment, so this only runs from Xcode or `simctl launch`.
    private static func runTestTriggerIfAsked() {
        switch ProcessInfo.processInfo.environment["MAGRATHEAN_TELEMETRY_TEST"] {
        case "crash":
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { SentrySDK.crash() }
        case "error":
            SentrySDK.capture(error: NSError(domain: "MagratheanTelemetryTest", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Test error from /Users/alice/Documents with token=abc123secret at nas.local",
            ]))
        default:
            break
        }
    }

    /// `bundleID@version+build`, as the dSYM upload and GlitchTip expect.
    nonisolated static func releaseName(bundle: Bundle = .main) -> String {
        let info = bundle.infoDictionary ?? [:]
        let id = bundle.bundleIdentifier ?? "unknown"
        let version = info["CFBundleShortVersionString"] as? String ?? "0"
        let build = info["CFBundleVersion"] as? String ?? "0"
        return "\(id)@\(version)+\(build)"
    }

    /// Removes the crash reports that sentry-cocoa has stored but not sent, raw and prepared. Only when the server said
    /// no, and after crash reporting has stopped.
    nonisolated static func deleteUnsentCrashReports(in folder: URL = CrashReporting.cacheFolder()) {
        try? FileManager.default.removeItem(at: folder)
    }

    /// Up to 0.7.0 the SDK used `io.sentry` and `SentryCrash` in the Caches folder itself. What waits there moves to this
    /// app's own folder, so it is sent or deleted like the rest. A Mac app without a sandbox leaves them alone, because
    /// other programs may use the same two folders.
    nonisolated static func adoptEarlierReports(
        from caches: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
        to folder: URL = CrashReporting.cacheFolder(),
        isSandboxed: Bool = NSHomeDirectory().contains("/Containers/")
    ) {
        let files = FileManager.default
        guard let caches, isSandboxed else { return }
        for name in ["io.sentry", "SentryCrash"] {
            let earlier = caches.appendingPathComponent(name, isDirectory: true)
            guard files.fileExists(atPath: earlier.path) else { continue }
            try? files.createDirectory(at: folder, withIntermediateDirectories: true)
            try? files.moveItem(at: earlier, to: folder.appendingPathComponent(name, isDirectory: true))
        }
    }
}
