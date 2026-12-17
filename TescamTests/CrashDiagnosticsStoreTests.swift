import Foundation
import Testing
@testable import Tescam

/// Synthetic MetricKit payloads only: every host, account, path and token below is made up.
@Suite("Crash diagnostics store")
struct CrashDiagnosticsStoreTests {
    private func makeStore(maxReports: Int = 20, policy: CrashDiagnosticsRedactor.Policy = .standard)
        -> (CrashDiagnosticsStore, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CrashDiagnosticsStoreTests-\(UUID().uuidString)", isDirectory: true)
        let store = CrashDiagnosticsStore(configuration: .init(
            appName: "Test App", supportAddress: "support@example.invalid", directory: directory,
            maxReports: maxReports, redaction: policy))
        return (store, directory)
    }

    private func json(_ object: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    }

    private func crashPayload(pid: Int = 1, message: String = "plain message") -> [String: Any] {
        [
            "timeStampBegin": "2026-12-16 10:00:00",
            "timeStampEnd": "2026-12-16 10:00:00",
            "crashDiagnostics": [[
                "version": "1.0.0",
                "callStackTree": [
                    "callStackPerThread": true,
                    "callStacks": [[
                        "threadAttributed": true,
                        "callStackRootFrames": [[
                            "binaryUUID": "70B89F27-1634-3580-A695-57CDB41D7743",
                            "offsetIntoBinaryTextSegment": 123_456,
                            "sampleCount": 1,
                            "binaryName": "TestApp",
                            "address": 74_565
                        ]]
                    ]]
                ],
                "diagnosticMetaData": [
                    "appBuildVersion": "5",
                    "appVersion": "2027.1.0",
                    "bundleIdentifier": "com.example.TestApp",
                    "deviceType": "iPhone18,2",
                    "exceptionType": 1,
                    "signal": 11,
                    "pid": pid,
                    "osVersion": "iPhone OS 27.2 (25C55)",
                    "exceptionReason": [
                        "composedMessage": message,
                        "formatString": "*** %@ failed",
                        "arguments": [message],
                        "exceptionName": "NSInvalidArgumentException",
                        "className": "NSException"
                    ]
                ]
            ]]
        ]
    }

    private func exitPayload(memoryLimit: Int, pressure: Int = 0, normal: Int = 4) -> [String: Any] {
        [
            "timeStampBegin": "2026-12-15 00:00:00",
            "timeStampEnd": "2026-12-16 00:00:00",
            "appVersion": "2027.1.0",
            "metaData": ["deviceType": "iPhone18,2", "osVersion": "iPhone OS 27.2 (25C55)"],
            "cellularConditionMetrics": ["histogrammedCellularConditionTime": [:]],
            "memoryMetrics": ["peakMemoryUsage": "812 MB"],
            "applicationExitMetrics": [
                "foregroundExitData": [
                    "cumulativeNormalAppExitCount": normal,
                    "cumulativeMemoryResourceLimitExitCount": memoryLimit,
                    "cumulativeAppWatchdogExitCount": 0
                ],
                "backgroundExitData": [
                    "cumulativeNormalAppExitCount": normal,
                    "cumulativeMemoryPressureExitCount": pressure,
                    "cumulativeMemoryResourceLimitExitCount": 0
                ]
            ]
        ]
    }

    private func storedText(_ store: CrashDiagnosticsStore) -> String {
        String(bytes: store.exportData(), encoding: .utf8) ?? ""
    }

    @Test func recordsADiagnosticPayloadWithASummary() throws {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(store.reportCount == 0)

        #expect(store.recordDiagnosticPayload(try json(crashPayload())))

        let reports = store.reports()
        #expect(reports.count == 1)
        #expect(reports.first?["kind"] as? String == "diagnostic")
        #expect((reports.first?["summary"] as? [String: Int])?["crashes"] == 1)
        // A second store on the same folder sees the saved report, as the app does on its next launch.
        let reopened = CrashDiagnosticsStore(configuration: store.configuration)
        #expect(reopened.reportCount == 1)
    }

    @Test func rejectsUnreadableJSON() {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(!store.recordDiagnosticPayload(Data("not json".utf8)))
        #expect(store.reportCount == 0)
    }

    @Test func keepsTheTwentyNewestReports() throws {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        for pid in 1...25 {
            store.recordDiagnosticPayload(try json(crashPayload(pid: pid)))
        }
        let pids = store.reports().compactMap { report -> Int? in
            let payload = report["payload"] as? [String: Any]
            let crash = (payload?["crashDiagnostics"] as? [[String: Any]])?.first
            return (crash?["diagnosticMetaData"] as? [String: Any])?["pid"] as? Int
        }
        #expect(store.reportCount == 20)
        #expect(pids == Array(6...25))
    }

    @Test func dropsExitReportsBeforeCrashReportsWhenFull() throws {
        let (store, directory) = makeStore(maxReports: 3)
        defer { try? FileManager.default.removeItem(at: directory) }
        store.recordDiagnosticPayload(try json(crashPayload(pid: 1)))
        store.recordMetricPayload(try json(exitPayload(memoryLimit: 1)))
        store.recordDiagnosticPayload(try json(crashPayload(pid: 2)))
        store.recordDiagnosticPayload(try json(crashPayload(pid: 3)))

        let kinds = store.reports().compactMap { $0["kind"] as? String }
        #expect(kinds == ["diagnostic", "diagnostic", "diagnostic"])
    }

    @Test func keepsMetricPayloadsOnlyForAbnormalExits() throws {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        #expect(!store.recordMetricPayload(try json(exitPayload(memoryLimit: 0))))
        #expect(!store.recordMetricPayload(try json(exitPayload(memoryLimit: 0, pressure: 3))))
        #expect(store.recordMetricPayload(try json(exitPayload(memoryLimit: 2, pressure: 1))))

        let report = try #require(store.reports().first)
        #expect(store.reportCount == 1)
        #expect(report["kind"] as? String == "exits")
        let summary = try #require(report["summary"] as? [String: Int])
        #expect(summary["MemoryResourceLimit"] == 2)
        #expect(summary["MemoryPressure"] == 1)
        #expect(summary["NormalApp"] == nil)
        let payload = try #require(report["payload"] as? [String: Any])
        #expect(payload["memoryMetrics"] != nil)
        #expect(payload["cellularConditionMetrics"] == nil)
    }

    @Test func clearRemovesEveryReport() throws {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        store.recordDiagnosticPayload(try json(crashPayload()))
        store.recordMetricPayload(try json(exitPayload(memoryLimit: 1)))
        #expect(store.reportCount == 2)

        store.clear()

        #expect(store.reportCount == 0)
        #expect(CrashDiagnosticsStore(configuration: store.configuration).reportCount == 0)
        let document = try #require(
            JSONSerialization.jsonObject(with: store.exportData()) as? [String: Any])
        #expect(document["reportCount"] as? Int == 0)
    }

    @Test func redactsHostsAccountsPathsAndTokens() throws {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        // Built at run time, so secret scanners do not take the fixture for a real token.
        let opaque = String(repeating: "q7Kp", count: 9)
        let secrets = [
            "nas-7f3q.local", "build.example.com", "10.20.30.40", "fe80::1c2b:3a4d", "a4:83:e7:12:34:56",
            "alice.private", "/Users/alice", "Documents/Taxes-2026", "/var/mobile/Containers/Data/Application",
            "hunter2pass", opaque, "eyJhbGciOiJIUzI1NiJ9abc",
            "sid=Cr4sH9", "UsrK9", "PrivBody0123"
        ]
        let message = """
            open ssh://alice.private@nas-7f3q.local:22/srv failed for user=UsrK9 at /Users/alice/Documents/Taxes-2026.pdf \
            via 10.20.30.40:8443 and fe80::1c2b:3a4d (a4:83:e7:12:34:56) on build.example.com \
            password=hunter2pass token \(opaque) \
            Authorization: Bearer eyJhbGciOiJIUzI1NiJ9abc
            Cookie: sid=Cr4sH9; theme=dark
            /var/mobile/Containers/Data/Application/0F1E2D3C/Library/Caches/x.db
            -----BEGIN OPENSSH PRIVATE KEY-----
            PrivBody0123
            -----END OPENSSH PRIVATE KEY-----
            """
        store.recordDiagnosticPayload(try json(crashPayload(message: message)))

        let text = storedText(store)
        for secret in secrets {
            #expect(!text.contains(secret), "\(secret) leaked")
        }
        // What symbolication and triage need survives.
        #expect(text.contains("70B89F27-1634-3580-A695-57CDB41D7743"))
        #expect(text.contains("com.example.TestApp"))
        #expect(text.contains("iPhone OS 27.2 (25C55)"))
        #expect(text.contains("NSInvalidArgumentException"))
        #expect(text.contains("*** %@ failed"))
        let report = try #require(store.reports().first)
        let payload = try #require(report["payload"] as? [String: Any])
        let crash = try #require((payload["crashDiagnostics"] as? [[String: Any]])?.first)
        let tree = try #require(crash["callStackTree"] as? [String: Any])
        let frame = try #require(
            ((tree["callStacks"] as? [[String: Any]])?.first?["callStackRootFrames"] as? [[String: Any]])?.first)
        #expect(frame["address"] as? Int == 74_565)
        #expect(frame["offsetIntoBinaryTextSegment"] as? Int == 123_456)
    }

    @Test func everyRedactionPatternCompiles() {
        #expect(CrashDiagnosticsRedactor.allRulesCompiled)
    }

    @Test func redactsSensitiveKeysWhole() {
        let redacted = CrashDiagnosticsRedactor.redact(
            ["hostName": "plainbox", "userName": "plainuser", "filePath": "relative/thing", "count": 2],
            policy: .standard) as? [String: Any]
        #expect(redacted?["hostName"] as? String == "<redacted>")
        #expect(redacted?["userName"] as? String == "<redacted>")
        #expect(redacted?["filePath"] as? String == "<redacted>")
        #expect(redacted?["count"] as? Int == 2)
    }

    @Test func leavesOrdinaryTextAlone() {
        let text = "Namespace SPRINGBOARD, Code 0x8badf00d at 12:30:45; -[NSArray objectAtIndex:]: index 5 beyond bounds"
        #expect(CrashDiagnosticsRedactor.redact(text) == text)
    }

    @Test func strictPolicyDropsRuntimeExceptionText() throws {
        let (store, directory) = makeStore(policy: .strict)
        defer { try? FileManager.default.removeItem(at: directory) }
        store.recordDiagnosticPayload(try json(crashPayload(message: "the answer was SharedPrivateWord")))

        let text = storedText(store)
        #expect(!text.contains("SharedPrivateWord"))
        #expect(!text.contains("composedMessage"))
        #expect(text.contains("*** %@ failed"))
        #expect(text.contains("NSInvalidArgumentException"))
    }

    @Test func writesAnExportFileThatParses() throws {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        store.recordDiagnosticPayload(try json(crashPayload()))

        let url = try store.writeExportFile(generatedAt: Date(timeIntervalSince1970: 1_797_465_600))
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(url.lastPathComponent == "Test-App-diagnostics-2026-12-17.json")
        let document = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        #expect(document["app"] as? String == "Test App")
        #expect(document["reportCount"] as? Int == 1)
        #expect((document["reports"] as? [Any])?.count == 1)
    }
}
