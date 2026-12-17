import Foundation
import MagratheanStats
import Sentry

/// The app's single entry point: call `Telemetry.start` once at launch.
///
/// Order of checks before anything leaves the device: the person's choice (`TelemetryConsent`, on by default),
/// then the remote kill switch (`RemoteSwitch`). Crash reporting starts at launch only when the switch was read
/// in the last 24 hours and allowed it; otherwise it starts once the switch has been read. Turning sharing off,
/// or the switch closing, stops crash reporting and deletes reports not yet sent.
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
    public let remoteSwitch: RemoteSwitch
    /// Usage events, when the app has an Umami website. Record through the static helpers below, which check the
    /// person's choice first.
    public let usage: UsageReporter?
    public private(set) var state: RemoteSwitchState
    public private(set) var isCrashReportingRunning = false
    private var consentOffHandlers: [@MainActor () -> Void] = []
    private var observer: NSObjectProtocol?

    private init(configuration: Configuration) {
        self.configuration = configuration
        self.remoteSwitch = RemoteSwitch(app: configuration.app, url: configuration.remoteSwitchURL)
        self.usage = configuration.usage.map { UsageReporter(configuration: $0) }
        self.state = remoteSwitch.cachedState() ?? .closed
    }

    /// Starts telemetry once per process. Later calls return the running instance.
    @discardableResult
    public static func start(_ configuration: Configuration) -> Telemetry {
        if let shared { return shared }
        let telemetry = Telemetry(configuration: configuration)
        shared = telemetry
        telemetry.begin()
        return telemetry
    }

    /// True when usage data may be sent now: sharing on and the switch, read within 24 hours, allows it.
    public var isUsageAllowed: Bool {
        TelemetryConsent.isEnabled() && (remoteSwitch.cachedState()?.usage ?? false)
    }

    /// Runs when the person turns sharing off, after crash reporting stops; apps delete their own queues here.
    public func onSharingTurnedOff(_ handler: @escaping @MainActor () -> Void) {
        consentOffHandlers.append(handler)
    }

    /// Reads the kill switch again and applies it.
    public func refresh() async {
        guard TelemetryConsent.isEnabled() else { return }
        state = await remoteSwitch.refresh()
        apply()
    }

    private func begin() {
        observer = NotificationCenter.default.addObserver(
            forName: TelemetryConsent.didChange, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { Telemetry.shared?.consentChanged() }
        }
        guard TelemetryConsent.isEnabled() else {
            Self.deleteUnsentCrashReports()
            return
        }
        if state.crash { startCrashReporting() }
        usage?.recordFirstLaunch()
        sceneBecameActive()
    }

    /// Call when the app comes to the foreground: records `active` for the day and sends a due batch.
    public func sceneBecameActive() {
        guard TelemetryConsent.isEnabled() else { return }
        usage?.recordActive()
        Task {
            await refresh()
            await sendUsage()
        }
    }

    private var isSending = false

    private func sendUsage() async {
        guard let usage, !isSending, isUsageAllowed else { return }
        isSending = true
        await usage.sendDue(allowed: true)
        isSending = false
    }

    private func consentChanged() {
        if TelemetryConsent.isEnabled() {
            Task { await refresh() }
        } else {
            stopCrashReporting()
            Self.deleteUnsentCrashReports()
            usage?.deleteQueue()
            consentOffHandlers.forEach { $0() }
        }
    }

    private func apply() {
        if TelemetryConsent.isEnabled() && state.crash {
            startCrashReporting()
        } else {
            stopCrashReporting()
            Self.deleteUnsentCrashReports()
        }
    }

    private func startCrashReporting() {
        guard !isCrashReportingRunning, let dsn = configuration.crashDSN, !dsn.isEmpty else { return }
        let release = Self.releaseName()
        SentrySDK.start { options in
            CrashReporting.configure(options, dsn: dsn, release: release)
        }
        isCrashReportingRunning = true
        Self.runTestTriggerIfAsked()
    }

    private func stopCrashReporting() {
        guard isCrashReportingRunning else { return }
        SentrySDK.close()
        isCrashReportingRunning = false
    }

    // MARK: Recording usage (nothing is recorded while sharing is off)

    private static var recorder: UsageReporter? {
        TelemetryConsent.isEnabled() ? shared?.usage : nil
    }

    /// One use of a main screen (`server_list`), action (`refresh`) or error type (`connection_failed`).
    public static func count(_ kind: UsageReporter.Counted, _ name: String) {
        recorder?.count(kind, name)
    }

    /// A settings choice, reported once a day with its last value.
    public static func setting(_ key: String, _ value: String) {
        recorder?.setting(key, value)
    }

    /// An event reported once a day with the day's last value (`servers`, `setup`).
    public static func daily(_ name: String, _ data: [String: UsageValue]) {
        recorder?.daily(name, data)
    }

    /// One occurrence of an app event from the catalogue.
    public static func event(_ name: String, _ data: [String: UsageValue] = [:]) {
        recorder?.event(name, data)
    }

    /// Unsaid: one answer, 1...5, noised on the device; once per question per install.
    public static func answer(questionID: String, answer: Int) {
        recorder?.answer(questionID: questionID, answer: answer)
    }

    /// Unsaid: one skipped question, once per question per install.
    public static func skip(questionID: String) {
        recorder?.skip(questionID: questionID)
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

    /// Removes crash reports sentry-cocoa has stored but not sent (its `io.sentry` cache folder).
    nonisolated static func deleteUnsentCrashReports() {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
        try? FileManager.default.removeItem(at: caches.appendingPathComponent("io.sentry", isDirectory: true))
    }
}
