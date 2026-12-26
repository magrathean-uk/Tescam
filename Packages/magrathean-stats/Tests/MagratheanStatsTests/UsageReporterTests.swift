import Foundation
import Testing
@testable import MagratheanStats

@Suite("Usage reporter (Umami)")
struct UsageReporterTests {
    /// 2026-12-17 10:00 UTC.
    private static let day1 = Date(timeIntervalSince1970: 1_797_465_600 + 10 * 3600)
    private static let nextDayLate = Date(timeIntervalSince1970: 1_797_465_600 + 86_400 + 8 * 3600)

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var requests: [URLRequest] = []
        var status = 200
        func record(_ request: URLRequest) -> Int { lock.withLock { requests.append(request); return status } }
        var all: [URLRequest] { lock.withLock { requests } }
    }

    private func reporter(_ recorder: Recorder, pause: @escaping UsageReporter.Pause = { _ in }) -> (UsageReporter, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("UsageReporterTests-\(UUID().uuidString)", isDirectory: true)
        let configuration = UsageReporter.Configuration(
            app: "unsaid", appName: "Unsaid", websiteID: "5fc99277-6023-4dd8-b8eb-978f207076e4",
            appVersion: "2027.1.0", directory: directory)
        let reporter = UsageReporter(configuration: configuration, send: { request in
            let status = recorder.record(request)
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }, pause: pause)
        return (reporter, directory)
    }

    private func payload(_ request: URLRequest) throws -> [String: Any] {
        let bodyData = try #require(request.httpBody)
        let object = try #require(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        #expect(Set(object.keys) == ["type", "payload"])
        #expect(object["type"] as? String == "event")
        return try #require(object["payload"] as? [String: Any])
    }

    @Test func requestsCarryOnlyTheContractFields() async throws {
        let recorder = Recorder()
        let (usage, directory) = reporter(recorder)
        defer { try? FileManager.default.removeItem(at: directory) }
        usage.recordActive(now: Self.day1, os: "iOS 27", device: "iphone", locale: Locale(identifier: "en_GB"))
        #expect(await usage.sendDue(now: Self.nextDayLate, allowed: true) == 1)

        let request = try #require(recorder.all.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://data.magrathean.uk/api/send")
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "Unsaid/2027.1.0")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
        let body = try payload(request)
        #expect(Set(body.keys) == ["website", "hostname", "url", "name", "data"])
        #expect(body["website"] as? String == "5fc99277-6023-4dd8-b8eb-978f207076e4")
        #expect(body["hostname"] as? String == "data.magrathean.uk")
        #expect(body["url"] as? String == "/unsaid")
        #expect(body["name"] as? String == "active")
        let data = try #require(body["data"] as? [String: Any])
        #expect(data["v"] as? String == "2027.1.0")
        #expect(data["os"] as? String == "iOS 27")
        #expect(data["device"] as? String == "iphone")
        #expect(data["lang"] as? String == "en")
        #expect(data["region"] as? String == "GB")
        for forbidden in ["ip", "id", "userAgent", "language", "screen", "referrer", "title", "tag", "salt",
                          "timestamp", "browser"] {
            #expect(body[forbidden] == nil, "\(forbidden)")
        }
    }

    @Test func activeIsOncePerDayAndNothingGoesSameDay() async {
        let recorder = Recorder()
        let (usage, directory) = reporter(recorder)
        defer { try? FileManager.default.removeItem(at: directory) }
        usage.recordActive(now: Self.day1)
        usage.recordActive(now: Self.day1.addingTimeInterval(3600))
        #expect(usage.pendingCount == 1)
        #expect(await usage.sendDue(now: Self.day1.addingTimeInterval(7200), allowed: true) == 0)
        #expect(await usage.sendDue(now: Self.nextDayLate, allowed: false) == 0)
        #expect(recorder.all.isEmpty)
    }

    @Test func countsBecomeOneBucketedEventPerNamePerDay() async throws {
        let recorder = Recorder()
        let (usage, directory) = reporter(recorder)
        defer { try? FileManager.default.removeItem(at: directory) }
        for _ in 0..<7 { usage.count(.screen, "server_list", now: Self.day1) }
        usage.count(.error, "connection_failed", now: Self.day1)
        usage.count(.action, "Bad Name", now: Self.day1)
        usage.setting("appearance", "dark", now: Self.day1)
        usage.setting("appearance", "light", now: Self.day1)
        usage.daily("servers", ["count": "2-5", "auth": "key"], now: Self.day1)
        usage.daily("servers", ["count": "6-20", "auth": "mixed"], now: Self.day1)
        #expect(await usage.sendDue(now: Self.nextDayLate, allowed: true) == 4)

        var seen: [String: [String: Any]] = [:]
        for request in recorder.all {
            let body = try payload(request)
            seen[body["name"] as? String ?? ""] = body["data"] as? [String: Any]
        }
        #expect(seen["screen"]?["name"] as? String == "server_list")
        #expect(seen["screen"]?["times"] as? String == "6-20")
        #expect(seen["error"]?["type"] as? String == "connection_failed")
        #expect(seen["error"]?["times"] as? String == "1")
        #expect(seen["setting"]?["value"] as? String == "light")
        #expect(seen["servers"]?["count"] as? String == "6-20")
        #expect(seen["action"] == nil)
    }

    @Test func freeTextNeverReachesTheQueue() async throws {
        let recorder = Recorder()
        let (usage, directory) = reporter(recorder)
        defer { try? FileManager.default.removeItem(at: directory) }
        usage.event("export", ["cameras": "4", "note": "drive to /Users/alice/home", "result": "ok", "Bad": "x",
                               "why": "Connection refused by nas", "name": "Alice Example", "at": "build.example.com",
                               "ip": "10.20.30.40", "id": "0F1E2D3C-AAAA-BBBB-CCCC-DDDDEEEEFFFF",
                               "org": "org-a1B2c3D4e5F6g7H8", "v": "2027.1.0", "clip": "<1m"],
                    now: Self.day1)
        #expect(await usage.sendDue(now: Self.nextDayLate, allowed: true) == 1)
        let first = try #require(recorder.all.first)
        let data = try #require(try payload(first)["data"] as? [String: Any])
        #expect(Set(data.keys) == ["cameras", "result", "v", "clip"])
    }

    /// The noised random sample of a round is gone (G, 18 December 2026): nothing records it, and a sample an older
    /// build left in the queue is dropped instead of sent.
    @Test func theRoundSampleIsGoneAndOldSamplesAreDropped() async throws {
        let recorder = Recorder()
        let (usage, directory) = reporter(recorder)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let old = """
        {"queue":[
          {"day":"2026-12-16","name":"answer_sample","data":{"cv":{"string":{"_0":"unsaid.discovery.7"}},"i":{"int":{"_0":3}},"a":{"int":{"_0":4}},"eps":{"int":{"_0":2}}}},
          {"day":"2026-12-16","name":"topic_sample","data":{"cv":{"string":{"_0":"unsaid.discovery.7"}},"i":{"int":{"_0":1}},"b":{"int":{"_0":1}},"eps":{"int":{"_0":2}}}},
          {"day":"2026-12-16","name":"round_finished","data":{}}],
         "counters":{},"settings":{},"daily":{},"activeDays":[],"firstLaunchRecorded":true,
         "reported":[],"nextSendAfter":null,"roundReportDays":["2026-12-16"]}
        """
        try Data(old.utf8).write(to: directory.appendingPathComponent("usage-unsaid.json"))
        // Only the usage event survives, and a key an older state file still holds is ignored.
        #expect(usage.pendingCount == 1)
        usage.event("round_finished", [:], now: Self.day1)
        _ = await usage.sendDue(now: Self.nextDayLate, allowed: true)
        let names = try recorder.all.map { try payload($0)["name"] as? String ?? "" }
        #expect(!names.contains("answer_sample") && !names.contains("topic_sample"))
        #expect(names.filter { $0 == "round_finished" }.count == 2)
    }

    @Test func stateFilesFromBeforeTheCapStillDecode() async throws {
        let recorder = Recorder()
        let (usage, directory) = reporter(recorder)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let old = """
        {"queue":[{"day":"2026-12-17","name":"topics","data":{"cv":{"string":{"_0":"unsaid.discovery.6"}}}}],
         "counters":{},"settings":{},"daily":{},"activeDays":["2026-12-17"],"firstLaunchRecorded":true,
         "reported":[],"nextSendAfter":null}
        """
        try Data(old.utf8).write(to: directory.appendingPathComponent("usage-unsaid.json"))
        #expect(usage.pendingCount == 1)
    }

    @Test func batchesAreCappedAtFiftyAndPaced() async {
        let recorder = Recorder()
        let pauses = Recorder()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("UsageReporterTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let usage = UsageReporter(configuration: .init(app: "nodex", appName: "Nodex", websiteID: "w",
                                                       appVersion: "2027.1.0", directory: directory),
                                  send: { request in
                                      _ = recorder.record(request)
                                      return (Data(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                                  }, pause: { duration in
                                      #expect(duration >= .seconds(1))
                                      _ = pauses.record(URLRequest(url: URL(string: "https://pause")!))
                                  })
        for _ in 0..<60 { usage.event("action_test", now: Self.day1) }
        #expect(await usage.sendDue(now: Self.nextDayLate, allowed: true) == 50)
        #expect(pauses.all.count == 49)
        #expect(usage.pendingCount == 10)
        // The rest waits for the next day's moment.
        #expect(await usage.sendDue(now: Self.nextDayLate.addingTimeInterval(60), allowed: true) == 0)
    }

    @Test func expiryDuringPacingHoldsTheRemainingEvents() async {
        let recorder = Recorder()
        let pauses = Recorder()
        let remote = RemoteSwitch(app: "nodex", defaults: UserDefaults(suiteName: UUID().uuidString)!) { request in
            let doc = #"{"schema":1,"usage":true,"apps":{"nodex":{"usage":true}}}"#
            return (Data(doc.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        await remote.refresh(now: Self.nextDayLate.addingTimeInterval(-86_399))
        let (usage, directory) = reporter(recorder, pause: { _ in
            _ = pauses.record(URLRequest(url: RemoteSwitch.defaultURL))
        })
        defer { try? FileManager.default.removeItem(at: directory) }
        for _ in 0..<3 { usage.event("export", now: Self.day1) }
        let allowed: @Sendable () -> Bool = {
            let now = Self.nextDayLate.addingTimeInterval(Double(pauses.all.count))
            return remote.cachedState(now: now)?.usage == true
        }
        #expect(await usage.sendDue(now: Self.nextDayLate, whileAllowed: allowed) == 1)
        #expect(recorder.all.count == 1)
        #expect(usage.pendingCount == 2)
        // An interruption leaves the original next-day schedule in place.
        #expect(await usage.sendDue(now: Self.nextDayLate.addingTimeInterval(60), allowed: true) == 0)
        #expect(await usage.sendDue(now: Self.nextDayLate.addingTimeInterval(86_400), allowed: true) == 2)
    }

    @Test func deletingTheQueueStopsTheBatchAlreadyInMemory() async {
        let recorder = Recorder()
        actor Holder {
            weak var usage: UsageReporter?
            func set(_ reporter: UsageReporter) { usage = reporter }
            func clear() { usage?.deleteQueue() }
        }
        let holder = Holder()
        let (usage, directory) = reporter(recorder, pause: { _ in await holder.clear() })
        await holder.set(usage)
        defer { try? FileManager.default.removeItem(at: directory) }
        for _ in 0..<3 { usage.event("export", now: Self.day1) }
        #expect(await usage.sendDue(now: Self.nextDayLate, allowed: true) == 1)
        #expect(recorder.all.count == 1)
        #expect(usage.pendingCount == 0)
    }

    @Test func cancellationDuringPacingDoesNotStartAnotherRequest() async {
        let recorder = Recorder()
        let (usage, directory) = reporter(recorder, pause: { _ in
            withUnsafeCurrentTask { $0?.cancel() }
        })
        defer { try? FileManager.default.removeItem(at: directory) }
        for _ in 0..<3 { usage.event("export", now: Self.day1) }
        let task = Task { await usage.sendDue(now: Self.nextDayLate, allowed: true) }
        #expect(await task.value == 1)
        #expect(recorder.all.count == 1)
        #expect(usage.pendingCount == 2)
    }

    @Test func serverErrorsKeepTheBatchAndOldEventsAreDropped() async {
        let recorder = Recorder()
        recorder.status = 503
        let (usage, directory) = reporter(recorder)
        defer { try? FileManager.default.removeItem(at: directory) }
        usage.event("round_finished", now: Self.day1)
        usage.event("round_finished", now: Self.day1)
        #expect(await usage.sendDue(now: Self.nextDayLate, allowed: true) == 0)
        #expect(recorder.all.count == 1)
        #expect(usage.pendingCount == 2)
        #expect(await usage.sendDue(now: Self.day1.addingTimeInterval(9 * 86_400), allowed: true) == 0)
        #expect(usage.pendingCount == 0)
    }

    @Test func notFoundDropsTheBatch() async {
        let recorder = Recorder()
        recorder.status = 404
        let (usage, directory) = reporter(recorder)
        defer { try? FileManager.default.removeItem(at: directory) }
        usage.event("round_finished", now: Self.day1)
        usage.event("compare_completed", now: Self.day1)
        #expect(await usage.sendDue(now: Self.nextDayLate, allowed: true) == 0)
        #expect(recorder.all.count == 1)
        #expect(usage.pendingCount == 0)
    }

    /// The app ends after the second answer: a new reporter on the same file repeats nothing.
    @Test func aBatchThatIsCutOffIsNotSentTwice() async throws {
        let recorder = Recorder()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("UsageReporterTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let configuration = UsageReporter.Configuration(app: "nodex", appName: "Nodex", websiteID: "w",
                                                        appVersion: "2027.1.0", directory: directory)
        let send: UsageReporter.Send = { request in
            _ = recorder.record(request)
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let restarted = UsageReporter(configuration: configuration, send: send, pause: { _ in })
        let first = UsageReporter(configuration: configuration, send: send, pause: { _ in
            // Read from disk between two requests, as the next launch would.
            if recorder.all.count == 2 {
                #expect(restarted.pendingCount == 2)
                #expect(await restarted.sendDue(now: Self.nextDayLate.addingTimeInterval(60), allowed: true) == 0)
            }
        })
        for name in ["one", "two", "three", "four"] { first.event(name, now: Self.day1) }
        #expect(await first.sendDue(now: Self.nextDayLate, allowed: true) == 4)
        let names = try recorder.all.map { try payload($0)["name"] as? String ?? "" }
        #expect(names == ["one", "two", "three", "four"])
    }

    /// The switch stays closed for a month: the file keeps a week, and the first launch.
    @Test func theQueueStaysSmallWhileNothingMayBeSent() async throws {
        let recorder = Recorder()
        let (usage, directory) = reporter(recorder)
        defer { try? FileManager.default.removeItem(at: directory) }
        usage.recordFirstLaunch(now: Self.day1)
        for day in 0..<30 {
            let now = Self.day1.addingTimeInterval(Double(day) * 86_400)
            usage.recordActive(now: now)
            usage.count(.screen, "server_list", now: now)
            usage.setting("appearance", "dark", now: now)
            #expect(await usage.sendDue(now: now, allowed: false) == 0)
        }
        // Today and the seven days before it, and first_launch.
        #expect(usage.pendingCount == 9)
        let file = directory.appendingPathComponent("usage-unsaid.json")
        let state = try JSONDecoder().decode(UsageReporter.State.self, from: Data(contentsOf: file))
        #expect(state.counters.count == 8)
        #expect(state.settings.count == 8)

        for _ in 0..<500 { usage.event("connection", now: Self.day1.addingTimeInterval(29 * 86_400)) }
        #expect(usage.pendingCount == UsageReporter.maxQueued)
        _ = await usage.sendDue(now: Self.nextDayLate.addingTimeInterval(29 * 86_400), allowed: true)
        let names = try recorder.all.map { try payload($0)["name"] as? String ?? "" }
        #expect(names.first == "first_launch")
    }

    /// An app that erases its data removes the folder, and nothing recorded before that may bring it back.
    @Test func nothingIsWrittenAfterFinishWriting() async throws {
        let (usage, directory) = reporter(Recorder())
        for _ in 0..<50 { usage.recordActive(now: Self.day1) }
        await usage.finishWriting()
        #expect(FileManager.default.fileExists(atPath: directory.path))
        try FileManager.default.removeItem(at: directory)
        try await Task.sleep(for: .milliseconds(100))
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    @Test func deleteQueueDropsEverythingButFirstLaunch() async throws {
        let recorder = Recorder()
        let (usage, directory) = reporter(recorder)
        defer { try? FileManager.default.removeItem(at: directory) }
        usage.recordFirstLaunch(now: Self.day1)
        usage.event("round_finished", [:], now: Self.day1)
        usage.deleteQueue()
        #expect(usage.pendingCount == 1)
        usage.recordFirstLaunch(now: Self.day1)
        #expect(usage.pendingCount == 1)
        #expect(await usage.sendDue(now: Self.nextDayLate, allowed: true) == 1)
        let request = try #require(recorder.all.first)
        #expect(try payload(request)["name"] as? String == "first_launch")
    }

    @Test func buckets() {
        #expect(UsageReporter.bucket(1) == "1")
        #expect(UsageReporter.bucket(5) == "2-5")
        #expect(UsageReporter.bucket(20) == "6-20")
        #expect(UsageReporter.bucket(21) == "21+")
        #expect(UsageReporter.sizeBucket(0) == "0")
        #expect(UsageReporter.sizeBucket(1) == "1")
        #expect(UsageReporter.sizeBucket(3) == "2-5")
    }
}
