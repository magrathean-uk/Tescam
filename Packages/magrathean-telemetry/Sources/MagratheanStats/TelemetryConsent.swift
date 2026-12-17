import Foundation

/// The person's "Share anonymous usage and crash data" choice. On by default; turning it off stops every
/// upload and deletes whatever is queued.
public nonisolated enum TelemetryConsent {
    public static let defaultsKey = "magrathean.telemetry.shareAnonymousData"

    /// Posted on the main queue after the choice changes.
    public static let didChange = Notification.Name("MagratheanTelemetry.consentDidChange")

    public static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: defaultsKey) as? Bool ?? true
    }

    public static func setEnabled(_ enabled: Bool, in defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: defaultsKey)
        DispatchQueue.main.async { NotificationCenter.default.post(name: didChange, object: nil) }
    }
}
