import Foundation
import Sentry
import Testing
@testable import MagratheanTelemetry

/// The SDK copies an NSError's userInfo into `exception.mechanism.data` and `contexts["user info"]`; GlitchTip
/// showed both on a test event. These tests run that exact error through the real SDK pipeline.
@Suite("NSError userInfo does not leave the device", .serialized)
struct NSErrorLeakTests {
    static let testError = NSError(domain: "MagratheanTelemetryTest", code: 1, userInfo: [
        NSLocalizedDescriptionKey: "Test error from /Users/alice/Documents with token=abc123secret at nas.local",
    ])

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var value = ""
        var json: String {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    /// Captures one error through an SDK client with the package's options, keeps the scrubbed event and sends
    /// nothing.
    private func capturedJSON(_ error: NSError) throws -> String {
        let box = Box()
        let options = Options()
        CrashReporting.configure(options, dsn: "https://key@localhost.invalid/1", release: "test@1.0+1")
        options.enableMetricKit = false
        options.beforeSend = { event in
            if let scrubbed = CrashReporting.scrub(event),
               let data = try? JSONSerialization.data(withJSONObject: scrubbed.serialize()) {
                box.json = String(bytes: data, encoding: .utf8) ?? ""
            }
            return nil
        }
        let client = try #require(SentryClient(options: options))
        client.capture(error: error, scope: Scope())
        let deadline = Date().addingTimeInterval(5)
        while box.json.isEmpty, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        return box.json
    }

    @Test func userInfoMechanismDataAndCultureAreGone() throws {
        let json = try capturedJSON(Self.testError)
        #expect(!json.isEmpty)
        for leak in ["alice", "abc123secret", "nas.local", "NSLocalizedDescription", "user info", "\"culture\"",
                     "device_app_hash", "\"user\"", "timezone"] {
            #expect(!json.contains(leak), "\(leak) in \(json)")
        }
        // Domain and code stay, so the error can be told apart.
        #expect(json.contains("MagratheanTelemetryTest"))
        #expect(json.contains("\"code\":1"))
    }

    @Test func scrubDropsInjectedUserInfoAndCulture() throws {
        let event = Event(level: .error)
        event.context = [
            "user info": ["NSLocalizedDescription": "secret text"],
            "culture": ["locale": "en_GB", "timezone": "Europe/London"],
            "custom": ["detail": "host=nas.local"],
            "os": ["version": "27.2"],
        ]
        let exception = Exception(value: "ok", type: "NSError")
        let mechanism = Mechanism(type: "NSError")
        mechanism.data = ["NSLocalizedDescription": "secret text"]
        mechanism.desc = "from /Users/alice"
        exception.mechanism = mechanism
        event.exceptions = [exception]
        let scrubbed = try #require(CrashReporting.scrub(event))
        #expect(scrubbed.context?["user info"] == nil)
        #expect(scrubbed.context?["culture"] == nil)
        #expect((scrubbed.context?["custom"]?["detail"] as? String)?.contains("nas.local") == false)
        #expect(scrubbed.context?["os"]?["version"] as? String == "27.2")
        #expect(scrubbed.exceptions?.first?.mechanism?.data == nil)
        #expect(scrubbed.exceptions?.first?.mechanism?.desc == nil)
    }
}
