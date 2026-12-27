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
        let doc = json(#"{"schema":1,"crash":true,"usage":true,"apps":{"nodex":{"crash":true,"usage":false},"tescam":{"crash":true,"usage":true}}}"#)
        #expect(RemoteSwitch.parse(doc, app: "nodex") == RemoteSwitchState(crash: true, usage: false))
        #expect(RemoteSwitch.parse(doc, app: "tescam") == RemoteSwitchState(crash: true, usage: true))
        // An app without an entry is closed.
        #expect(RemoteSwitch.parse(doc, app: "termex") == .closed)
    }

    @Test func globalOffWinsOverAppOn() {
        let doc = json(#"{"schema":1,"crash":false,"usage":true,"apps":{"nodex":{"crash":true,"usage":true}}}"#)
        #expect(RemoteSwitch.parse(doc, app: "nodex") == RemoteSwitchState(crash: false, usage: true))
    }

    @Test func missingKeysCountAsOff() {
        #expect(RemoteSwitch.parse(json(#"{"schema":1}"#), app: "unsaid") == .closed)
        let noGlobal = json(#"{"schema":1,"usage":true,"apps":{"unsaid":{"crash":true,"usage":true}}}"#)
        #expect(RemoteSwitch.parse(noGlobal, app: "unsaid") == RemoteSwitchState(crash: false, usage: true))
        let noOwn = json(#"{"schema":1,"crash":true,"usage":true,"apps":{"unsaid":{"crash":true}}}"#)
        #expect(RemoteSwitch.parse(noOwn, app: "unsaid") == RemoteSwitchState(crash: true, usage: false))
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
            (Data(#"{"schema":1,"crash":true,"usage":false,"apps":{"nodex":{"crash":true,"usage":true}}}"#.utf8),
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
        // Closed, but not by the server: nothing may be deleted.
        #expect(remote.cachedState() == nil)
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
            (Data(Self.open.utf8),
             HTTPURLResponse(url: RemoteSwitch.defaultURL, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        await online.refresh(now: now)
        struct Offline: Error {}
        let offline = RemoteSwitch(app: "nodex", defaults: store) { _ in throw Offline() }
        #expect(await offline.refresh(now: now.addingTimeInterval(2 * 3600)) == RemoteSwitchState(crash: true, usage: true))
        let late = now.addingTimeInterval(30 * 3600)
        #expect(await offline.refresh(now: late) == .closed)
        #expect(offline.cachedState(now: late) == nil)
        #expect(offline.lastKnownState() == RemoteSwitchState(crash: true, usage: true))
    }

    @Test func aBrokenDocumentClosesButIsNoAnswer() async {
        let store = defaults()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let valid = RemoteSwitch(app: "nodex", defaults: store) { _ in (Data(Self.open.utf8), Self.ok) }
        await valid.refresh(now: now)
        let broken = RemoteSwitch(app: "nodex", defaults: store) { _ in (Data("<html>".utf8), Self.ok) }
        let later = now.addingTimeInterval(2 * 3600)
        #expect(await broken.refresh(now: later) == .closed)
        #expect(broken.cachedState(now: later) == nil)
        #expect(broken.lastKnownState() == RemoteSwitchState(crash: true, usage: true))
    }

    @Test func expiryCannotBeExtendedByThePollingInterval() async {
        let requests = Requests()
        let remote = RemoteSwitch(app: "nodex", maxAge: 60, minInterval: 120, defaults: defaults()) { request in
            requests.add(request)
            return (Data(Self.open.utf8), Self.ok)
        }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        await remote.refresh(now: now)
        #expect(await remote.refresh(now: now.addingTimeInterval(59)).usage)
        #expect(await remote.refresh(now: now.addingTimeInterval(60)) == .closed)
        #expect(requests.all.count == 1)
        #expect(await remote.refresh(now: now.addingTimeInterval(120)).usage)
        #expect(requests.all.count == 2)
    }

    @Test func requestTellsNothingAboutTheDeviceAndIsMadeOnceAnHour() async {
        let requests = Requests()
        let remote = RemoteSwitch(app: "nodex", userAgent: "Nodex/2027.1.0", defaults: defaults()) { request in
            requests.add(request)
            return (Data(Self.open.utf8), Self.ok)
        }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        await remote.refresh(now: now)
        #expect(requests.all.first?.value(forHTTPHeaderField: "User-Agent") == "Nodex/2027.1.0")
        #expect(requests.all.first?.value(forHTTPHeaderField: "Accept-Language") == "*")
        #expect(await remote.refresh(now: now.addingTimeInterval(59 * 60)) == RemoteSwitchState(crash: true, usage: true))
        #expect(requests.all.count == 1)
        await remote.refresh(now: now.addingTimeInterval(61 * 60))
        #expect(requests.all.count == 2)
    }

    private static let open = #"{"schema":1,"crash":true,"usage":true,"apps":{"nodex":{"crash":true,"usage":true}}}"#
    private static let ok = HTTPURLResponse(url: RemoteSwitch.defaultURL, statusCode: 200, httpVersion: nil, headerFields: nil)!

    private final class Requests: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [URLRequest] = []
        func add(_ request: URLRequest) { lock.withLock { stored.append(request) } }
        var all: [URLRequest] { lock.withLock { stored } }
    }

    /// SwiftUI observes the defaults and may wait for the main thread inside that notification. The main thread asks
    /// for the state meanwhile, so an answer that waits for the end of the write never comes.
    @Test func theStateCanBeReadWhileAWriteIsAnnounced() async {
        let store = defaults()
        let remote = RemoteSwitch(app: "nodex", defaults: store) { _ in
            (Data(#"{"schema":1,"crash":true,"usage":true,"apps":{"nodex":{"crash":true,"usage":true}}}"#.utf8),
             HTTPURLResponse(url: RemoteSwitch.defaultURL, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let reads = Reads()
        let observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: store, queue: nil
        ) { _ in
            let done = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                _ = remote.cachedState()
                done.signal()
            }
            reads.add(done.wait(timeout: .now() + 5) == .success)
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        await remote.refresh()
        remote.clearCache()
        #expect(reads.all == [true, true])
    }

    private final class Reads: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [Bool] = []
        func add(_ answered: Bool) { lock.withLock { stored.append(answered) } }
        var all: [Bool] { lock.withLock { stored } }
    }
}
