import Foundation
import MagratheanStats
import Sentry

/// sentry-cocoa set up for a self-hosted GlitchTip with no identifiers: no user, no install ID, no device hash,
/// no request, no host name, no screenshots or view hierarchy, no network or UI breadcrumbs, no sessions and no
/// performance tracing. Crashes, watchdog (memory) terminations and MetricKit diagnostics are reported.
public nonisolated enum CrashReporting {
    /// Applies every option. `release` is `bundleID@version+build`.
    public static func configure(_ options: Options, dsn: String, release: String) {
        options.dsn = dsn
        options.releaseName = release
        options.sendDefaultPii = false
        // GlitchTip drops sessions, and a session carries the install ID.
        options.enableAutoSessionTracking = false
        options.enableMetricKit = true
        disableLegacyHangTracking(options)
        #if os(iOS)
        options.enableWatchdogTerminationTracking = true
        options.attachScreenshot = false
        options.attachViewHierarchy = false
        options.enableUserInteractionTracing = false
        #endif
        options.enableNetworkTracking = false
        options.enableNetworkBreadcrumbs = false
        options.enableCaptureFailedRequests = false
        options.tracesSampleRate = nil
        options.sendClientReports = false
        options.maxBreadcrumbs = 30
        options.beforeBreadcrumb = { keep($0) }
        options.beforeSend = { scrub($0) }
    }

    @available(*, deprecated, message: "Silences the deprecation of enableAppHangTracking, which MetricKit replaces.")
    private static func disableLegacyHangTracking(_ options: Options) {
        options.enableAppHangTracking = false
    }

    /// Contexts dropped whole: an NSError's userInfo ("user info"), and the locale and time zone ("culture"), which
    /// the contract says must not be sent.
    static let droppedContexts = ["user info", "culture"]

    /// The SDK's own contexts, whose values are system facts rather than app text.
    static let systemContexts: Set<String> = ["app", "device", "os", "runtime", "trace", "replay", "profile"]

    /// Breadcrumb categories that can carry screen content or addresses.
    static let droppedBreadcrumbPrefixes = ["ui.", "http", "console", "xhr", "navigation"]

    /// Drops breadcrumbs that can carry screen content or addresses and redacts the rest: the message through
    /// `TextRedactor`, data values whole when their key is sensitive (`SensitiveKeys`), else through the redactor.
    public static func keep(_ breadcrumb: Breadcrumb) -> Breadcrumb? {
        guard !droppedBreadcrumbPrefixes.contains(where: { breadcrumb.category.hasPrefix($0) }) else { return nil }
        if let message = breadcrumb.message { breadcrumb.message = TextRedactor.redact(message) }
        if let data = breadcrumb.data { breadcrumb.data = redacted(data) }
        return breadcrumb
    }

    /// A property dictionary with sensitive keys blanked and every string redacted, recursively.
    public static func redacted(_ data: [String: Any]) -> [String: Any] {
        var out: [String: Any] = [:]
        for (key, value) in data {
            if SensitiveKeys.isSensitive(key) {
                out[key] = "<redacted>"
            } else {
                out[key] = redactedValue(value)
            }
        }
        return out
    }

    private static func redactedValue(_ value: Any) -> Any {
        switch value {
        case let text as String: TextRedactor.redact(text)
        case let dictionary as [String: Any]: redacted(dictionary)
        case let array as [Any]: array.map(redactedValue)
        default: value
        }
    }

    /// The last step before an event is stored for upload: removes the identifiers sentry-cocoa adds on its own
    /// (it always sets `user.id` to a stored install ID and adds `contexts.app.device_app_hash`), the request, the
    /// host name and the device name, and redacts free text and local paths.
    public static func scrub(_ event: Event) -> Event? {
        event.user = nil
        event.request = nil
        event.serverName = nil
        if var context = event.context {
            context["app"]?.removeValue(forKey: "device_app_hash")
            context["device"]?.removeValue(forKey: "name")
            context["device"]?.removeValue(forKey: "id")
            for key in droppedContexts { context.removeValue(forKey: key) }
            // Anything else that is not the SDK's own app, device, OS or runtime context gets the redactor.
            for (key, value) in context where !systemContexts.contains(key) {
                context[key] = redacted(value)
            }
            event.context = context
        }
        if let message = event.message?.formatted {
            event.message = SentryMessage(formatted: TextRedactor.redact(message))
        }
        for exception in event.exceptions ?? [] {
            if let value = exception.value { exception.value = TextRedactor.redact(value) }
            // The SDK copies an NSError's userInfo into the mechanism's data and its description into `desc`; only
            // the mechanism type and the error's domain and code (in `meta`) stay.
            exception.mechanism?.data = nil
            exception.mechanism?.desc = nil
            for frame in exception.stacktrace?.frames ?? [] {
                if let package = frame.package { frame.package = localPathRedacted(package) }
            }
        }
        for thread in event.threads ?? [] {
            for frame in thread.stacktrace?.frames ?? [] {
                if let package = frame.package { frame.package = localPathRedacted(package) }
            }
        }
        for image in event.debugMeta ?? [] {
            if let codeFile = image.codeFile { image.codeFile = localPathRedacted(codeFile) }
        }
        event.breadcrumbs = event.breadcrumbs?.compactMap(keep)
        if let extra = event.extra { event.extra = redacted(extra) }
        if let tags = event.tags {
            event.tags = tags.reduce(into: [:]) { result, pair in
                result[pair.key] = SensitiveKeys.isSensitive(pair.key) ? "<redacted>" : TextRedactor.redact(pair.value)
            }
        }
        return event
    }

    /// Folders whose names identify a person or an installation: home folders, and app containers whose path
    /// holds a per-install UUID.
    static let privatePathPrefixes = [
        "/Users/", "/home/", "/var/mobile/", "/private/var/mobile/", "/var/containers/", "/private/var/containers/",
        "/private/var/folders/", "/var/folders/", "/Volumes/",
    ]

    /// A binary path in such a folder keeps only its file name; system paths stay whole.
    static func localPathRedacted(_ path: String) -> String {
        guard privatePathPrefixes.contains(where: { path.hasPrefix($0) }) else { return path }
        return (path as NSString).lastPathComponent
    }
}
