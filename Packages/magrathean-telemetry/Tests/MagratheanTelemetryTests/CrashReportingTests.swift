import Foundation
import Sentry
import Testing
@testable import MagratheanTelemetry

@Suite("Crash event strip")
struct CrashReportingTests {
    private func makeEvent() -> Event {
        let event = Event(level: .fatal)
        let user = User(userId: "install-id-1234")
        user.ipAddress = "{{auto}}"
        event.user = user
        event.serverName = "Alices-MacBook-Pro"
        event.request = SentryRequest()
        event.request?.url = "https://nas.example.com/path"
        event.context = [
            "app": ["device_app_hash": "f3a9c0ffee", "app_version": "2027.1.0"],
            "device": ["name": "Alice's iPhone", "model": "iPhone18,2"],
            "os": ["version": "27.2"],
        ]
        event.message = SentryMessage(formatted: "failed at /Users/alice/Documents/x.txt")
        let exception = Exception(value: "open ssh://alice@nas.local/ failed", type: "NSInvalidArgumentException")
        let frame = Frame()
        frame.package = "/private/var/containers/Bundle/Application/0F1E2D3C-AAAA-BBBB-CCCC-DDDDEEEEFFFF/Nodex.app/Nodex"
        exception.stacktrace = SentryStacktrace(frames: [frame], registers: [:])
        event.exceptions = [exception]
        let image = DebugMeta()
        image.codeFile = "/private/var/containers/Bundle/Application/0F1E2D3C-AAAA-BBBB-CCCC-DDDDEEEEFFFF/Nodex.app/Nodex"
        image.debugID = "70B89F27-1634-3580-A695-57CDB41D7743"
        let system = DebugMeta()
        system.codeFile = "/System/Library/Frameworks/UIKit.framework/UIKit"
        event.debugMeta = [image, system]
        event.breadcrumbs = [
            Breadcrumb(level: .info, category: "ui.lifecycle"),
            Breadcrumb(level: .info, category: "http"),
            Breadcrumb(level: .info, category: "app.lifecycle"),
        ]
        return event
    }

    @Test func removesIdentifiersAndKeepsSymbolication() throws {
        let event = try #require(CrashReporting.scrub(makeEvent()))
        #expect(event.user == nil)
        #expect(event.request == nil)
        #expect(event.serverName == nil)
        #expect(event.context?["app"]?["device_app_hash"] == nil)
        #expect(event.context?["app"]?["app_version"] as? String == "2027.1.0")
        #expect(event.context?["device"]?["name"] == nil)
        #expect(event.context?["device"]?["model"] as? String == "iPhone18,2")
        #expect(event.message?.formatted.contains("alice") == false)
        #expect(event.exceptions?.first?.value?.contains("alice") == false)
        #expect(event.exceptions?.first?.type == "NSInvalidArgumentException")
        #expect(event.exceptions?.first?.stacktrace?.frames.first?.package == "Nodex")
        #expect(event.debugMeta?.first?.codeFile == "Nodex")
        #expect(event.debugMeta?.first?.debugID == "70B89F27-1634-3580-A695-57CDB41D7743")
        #expect(event.debugMeta?.last?.codeFile == "/System/Library/Frameworks/UIKit.framework/UIKit")
        #expect(event.breadcrumbs?.map(\.category) == ["app.lifecycle"])
    }

    @Test func serialisedEventHasNoUserHashOrAddress() throws {
        let event = try #require(CrashReporting.scrub(makeEvent()))
        let data = try JSONSerialization.data(withJSONObject: event.serialize())
        let text = String(bytes: data, encoding: .utf8) ?? ""
        for leak in ["install-id-1234", "device_app_hash", "f3a9c0ffee", "ip_address", "{{auto}}", "Alice",
                     "0F1E2D3C-AAAA", "nas.example.com", "\"user\""] {
            #expect(!text.contains(leak), "\(leak) in \(text)")
        }
    }

    @Test func breadcrumbsAndExtrasAreRedacted() throws {
        let crumb = Breadcrumb(level: .info, category: "app.lifecycle")
        crumb.message = "opened /Users/alice/notes.txt"
        crumb.data = ["remoteHost": "nas.local", "latency": "12", "detail": "user=alice"]
        let kept = try #require(CrashReporting.keep(crumb))
        #expect(kept.message?.contains("alice") == false)
        #expect(kept.data?["remoteHost"] as? String == "<redacted>")
        #expect(kept.data?["latency"] as? String == "12")
        #expect((kept.data?["detail"] as? String)?.contains("alice") == false)

        let event = makeEvent()
        event.extra = ["userEmail": "a@example.com", "count": 3]
        event.tags = ["host": "nas.local", "screen": "settings"]
        let scrubbed = try #require(CrashReporting.scrub(event))
        #expect(scrubbed.extra?["userEmail"] as? String == "<redacted>")
        #expect(scrubbed.extra?["count"] as? Int == 3)
        #expect(scrubbed.tags?["host"] == "<redacted>")
        #expect(scrubbed.tags?["screen"] == "settings")
    }

    @Test func optionsSendNothingExtra() {
        let options = Options()
        CrashReporting.configure(options, dsn: "https://key@crash.data.magrathean.uk/1", release: "com.example@1.0+1")
        #expect(options.dsn == "https://key@crash.data.magrathean.uk/1")
        #expect(options.releaseName == "com.example@1.0+1")
        #expect(!options.sendDefaultPii)
        #expect(!options.enableAutoSessionTracking)
        #expect(options.enableMetricKit)
        #expect(!options.enableNetworkTracking)
        #expect(!options.enableNetworkBreadcrumbs)
        #expect(!options.enableCaptureFailedRequests)
        #expect(options.tracesSampleRate == nil)
        #expect(options.maxBreadcrumbs == 30)
        #expect(options.beforeSend != nil)
        #expect(options.beforeBreadcrumb != nil)
    }

    @Test func releaseNameUsesBundleVersionAndBuild() {
        #expect(Telemetry.releaseName().contains("@"))
        #expect(Telemetry.releaseName().contains("+"))
    }
}
