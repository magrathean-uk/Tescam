import MagratheanStats
import SwiftUI

/// The Settings row every app shows: "Share anonymous usage and crash data", on by default.
public struct TelemetrySettingsSection: View {
    private let appName: String
    @AppStorage(TelemetryConsent.defaultsKey) private var enabled = true

    public init(appName: String) {
        self.appName = appName
    }

    public var body: some View {
        Section {
            Toggle("Share anonymous usage and crash data", isOn: Binding(
                get: { enabled },
                set: { TelemetryConsent.setEnabled($0) }
            ))
            .accessibilityIdentifier("telemetry.share")
        } footer: {
            Text("Crash reports and usage counts help fix and improve \(appName). They carry no name, account, "
                + "device or advertising ID and no IP address, and nothing you type or store. Turning this off "
                + "deletes anything not yet sent.")
        }
    }
}
