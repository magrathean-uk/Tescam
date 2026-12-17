import Foundation
import Testing
@testable import MagratheanStats

@Suite("Remote kill switch")
struct RemoteSwitchTests {
    private func defaults() -> UserDefaults {
        let name = "RemoteSwitchTests-\(UUID().uuidString)"
        return UserDefaults(suiteName: name) ?? .standard
    }

    private func response(_ status: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: RemoteSwitch.defaultURL, statusCode: status, httpVersion: nil, headerFields: nil)!
    }

    private func json(_ text: String) -> Data { Data(text.utf8) }

    @Test func globalAndAppEntriesCombine() {
        let doc = json(#"{"schema":1,"crash":true,"usage":true,"apps":{"nodex":{"usage":false}}}"#)
        #expect(RemoteSwitch.parse(doc, app: "nodex") == RemoteSwitchState(crash: true, usage: false))
        #expect(RemoteSwitch.parse(doc, app: "termex") == RemoteSwitchState(crash: true, usage: true))
    }

    @Test func globalOffWinsOverAppOn() {
        let doc = json(#"{"schema":1,"crash":false,"usage":true,"apps":{"nodex":{"crash":true}}}"#)
        #expect(RemoteSwitch.parse(doc, app: "nodex") == RemoteSwitchState(crash: false, usage: true))
    }

    @Test func missingKeysCountAsOn() {
        #expect(RemoteSwitch.parse(json(#"{"schema":1}"#), app: "unsaid") == RemoteSwitchState(crash: true, usage: true))
    }

    @Test func malformedDocumentsDoNotParse() {
        for text in [
            #"{"schema":2,"crash":true}"#,
            #"{"schema":true}"#,
            #"{"crash":true}"#,
            #"{"schema":1,"crash":"yes"}"#,
            #"{"schema":1,"crash":1}"#,
            #"{"schema":1,"apps":[]}"#,
            #"{"schema":1,"apps":{"nodex":false}}"#,
            #"[1]"#,
            "not json",
        ] {
            #expect(RemoteSwitch.parse(json(text), app: "nodex") == nil, "\(text)")
        }
    }

    @Test func refreshCachesTheAnswer() async {
        let store = defaults()
        let remote = RemoteSwitch(app: "nodex", defaults: store) { _ in
            (Data(#"{"schema":1,"crash":true,"usage":false}"#.utf8),
             HTTPURLResponse(url: RemoteSwitch.defaultURL, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(remote.cachedState(now: now) == nil)
        #expect(await remote.refresh(now: now) == RemoteSwitchState(crash: true, usage: false))
        #expect(remote.cachedState(now: now.addingTimeInterval(3600)) == RemoteSwitchState(crash: true, usage: false))
        // Older than a day no longer counts.
        #expect(remote.cachedState(now: now.addingTimeInterval(25 * 3600)) == nil)
    }

    @Test func unreachableServerFailsClosed() async {
        struct Offline: Error {}
        let remote = RemoteSwitch(app: "nodex", defaults: defaults()) { _ in throw Offline() }
        #expect(await remote.refresh() == .closed)
    }

    @Test func serverErrorFailsClosedWithoutCache() async {
        let remote = RemoteSwitch(app: "nodex", defaults: defaults()) { _ in
            (Data(), HTTPURLResponse(url: RemoteSwitch.defaultURL, statusCode: 503, httpVersion: nil, headerFields: nil)!)
        }
        #expect(await remote.refresh() == .closed)
    }

    @Test func unreachableServerKeepsAFreshCache() async {
        let store = defaults()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let online = RemoteSwitch(app: "nodex", defaults: store) { _ in
            (Data(#"{"schema":1}"#.utf8),
             HTTPURLResponse(url: RemoteSwitch.defaultURL, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        await online.refresh(now: now)
        struct Offline: Error {}
        let offline = RemoteSwitch(app: "nodex", defaults: store) { _ in throw Offline() }
        #expect(await offline.refresh(now: now.addingTimeInterval(60)) == RemoteSwitchState(crash: true, usage: true))
        #expect(await offline.refresh(now: now.addingTimeInterval(30 * 3600)) == .closed)
    }

    @Test func aBrokenDocumentClosesAndIsCached() async {
        let store = defaults()
        let remote = RemoteSwitch(app: "nodex", defaults: store) { _ in
            (Data("<html>".utf8),
             HTTPURLResponse(url: RemoteSwitch.defaultURL, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        #expect(await remote.refresh() == .closed)
        #expect(remote.cachedState() == .closed)
    }

    @Test func consentIsOnByDefault() {
        let store = defaults()
        #expect(TelemetryConsent.isEnabled(in: store))
        TelemetryConsent.setEnabled(false, in: store)
        #expect(!TelemetryConsent.isEnabled(in: store))
    }
}
