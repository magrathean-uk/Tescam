import Foundation
import Sentry
import Testing
@testable import MagratheanTelemetry

/// The running SDK adds facts about the device to each event that a bare client does not. This starts it with the
/// package's options, as an app does, and checks what `beforeSend` would let go.
@Suite("Events of the running SDK", .serialized)
struct RunningSDKTests {
    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var value: [String: Any]?
        var event: [String: Any]? {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    @Test @MainActor func onlyAllowedFactsAboutTheDeviceRemain() async throws {
        let box = Box()
        let cache = FileManager.default.temporaryDirectory
            .appendingPathComponent("RunningSDKTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cache) }
        SentrySDK.start { options in
            CrashReporting.configure(options, dsn: "https://key@localhost.invalid/1", release: "test@1.0+1")
            options.cacheDirectoryPath = cache.path
            options.enableMetricKit = false
            options.beforeSend = { event in
                if let scrubbed = CrashReporting.scrub(event) { box.event = scrubbed.serialize() }
                return nil
            }
        }
        defer { SentrySDK.close() }
        SentrySDK.capture(error: NSError(domain: "MagratheanTelemetryTest", code: 1))
        let deadline = Date().addingTimeInterval(5)
        while box.event == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }

        let contexts = try #require(box.event?["contexts"] as? [String: [String: Any]])
        let device = try #require(contexts["device"])
        #expect(!device.isEmpty)
        for (name, allowed) in CrashReporting.allowedContextKeys {
            #expect(Set((contexts[name] ?? [:]).keys).isSubset(of: allowed), "\(name)")
        }
        #expect(contexts["culture"] == nil)
    }
}

/// Reports stay on the device until the kill switch allows them.
@Suite("Hold on crash uploads", .serialized)
struct CrashUploadHoldTests {
    @Test func requestsFailLikeAMissingConnectionUntilAllowed() async throws {
        let request = URLRequest(url: try #require(URL(string: "https://localhost.invalid/api/1/envelope/")))
        let held = CrashUploadHold.session { false }
        let error = await #expect(throws: URLError.self) { _ = try await held.data(for: request) }
        #expect(error?.code == .notConnectedToInternet)
        #expect(CrashUploadHold.canInit(with: request))
        // Allowed: the request goes its usual way.
        _ = CrashUploadHold.session { true }
        #expect(!CrashUploadHold.canInit(with: request))
    }
}
