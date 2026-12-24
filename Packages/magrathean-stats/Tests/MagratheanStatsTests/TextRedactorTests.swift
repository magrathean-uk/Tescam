import Foundation
import Testing
@testable import MagratheanStats

@Suite("Text redactor")
struct TextRedactorTests {
    @Test func everyPatternCompiles() {
        #expect(TextRedactor.allRulesCompiled)
    }

    @Test func removesPersonalDetails() {
        // Built at run time, so secret scanners do not take the fixture for a real token.
        let opaque = String(repeating: "q7Kp", count: 9)
        let text = """
            open ssh://alice.private@nas-7f3q.local:22/srv failed for user=UsrK9 at /Users/alice/Documents/Taxes-2026.pdf \
            via 10.20.30.40:8443 and fe80::1c2b:3a4d (a4:83:e7:12:34:56) on build.example.com \
            password=hunter2pass token \(opaque)
            Authorization: Bearer eyJhbGciOiJIUzI1NiJ9abc
            Cookie: sid=Cr4sH9; theme=dark
            """
        let redacted = TextRedactor.redact(text)
        for secret in ["alice", "nas-7f3q", "UsrK9", "Taxes-2026", "10.20.30.40", "fe80::1c2b", "a4:83:e7",
                       "build.example.com", "hunter2pass", opaque, "eyJhbGci", "Cr4sH9"] {
            #expect(!redacted.contains(secret), "\(secret) leaked: \(redacted)")
        }
    }

    /// Two paths are put together here, because an app's own check may refuse a local path in a file.
    @Test func pathsWithSpacesGoWhole() {
        let cases = [
            ("open /Users/alice/Library/Application Support/Nodex/prod-db.json", "open <redacted-path>"),
            ("no \"/Volumes/\("Alice Example")/projects/plan.txt\", code 5", "no \"<redacted-path>\", code 5"),
            ("no '/Users/alice/Alice's Taxes/a.pdf' (2)", "no '<redacted-path>' (2)"),
            ("no “~/\("Client Work")/plan.txt” here", "no “<redacted-path>” here"),
            ("read /private/var/mobile/My Files/a b.txt\nnext line", "read <redacted-path>\nnext line"),
        ]
        for (text, expected) in cases { #expect(TextRedactor.redact(text) == expected) }
    }

    @Test func namedTokensAndAccountIdentifiers() {
        let text = TextRedactor.redact(
            "refresh_token=abc1 id_token: def2 user_code=ABCD-EFGH account_id=acc3 for org-a1B2c3D4e5F6g7H8 {\"access_token\":\"ghi4\"}")
        for secret in ["abc1", "def2", "ABCD-EFGH", "acc3", "a1B2c3D4", "ghi4"] {
            #expect(!text.contains(secret), "\(secret) leaked: \(text)")
        }
    }

    @Test func leavesOrdinaryTextAlone() {
        let text = "Namespace SPRINGBOARD, Code 0x8badf00d at 12:30:45; -[NSArray objectAtIndex:]: index 5 beyond bounds"
        #expect(TextRedactor.redact(text) == text)
    }
}

@Suite("Redaction lifted from Tesatlas")
struct TesatlasRedactionCasesTests {
    @Test func connectionMaterial() {
        let text = TextRedactor.redact("password=hunter2 host=teslamate.home user=teslamate database=teslamate")
        #expect(text.contains("password=<redacted>"))
        #expect(!text.contains("hunter2"))
        #expect(!text.contains("teslamate"))
    }

    @Test func coordinatesButNotTimings() {
        let text = TextRedactor.redact(
            "duration=0.245409 took 0.2454s and 12.3456 ms; parked at 52.520008 pair 51.501234,-0.120456")
        #expect(text.contains("0.2454s"))
        #expect(text.contains("12.3456 ms"))
        #expect(!text.contains("52.520008"))
        #expect(!text.contains("51.501234"))
        #expect(!text.contains("0.120456"))
    }

    @Test func jsonScalarLocationFields() {
        let text = TextRedactor.redact(#"{"latitude":51.501234,"longitude":-0.120456,"speed":12}"#)
        #expect(text == #"{"latitude":"<redacted>","longitude":"<redacted>","speed":12}"#)
    }

    @Test func vehicleIdentificationNumbers() {
        #expect(TextRedactor.redact("car 1M8GDM9AXKP042788 parked") == "car <redacted-vin> parked")
    }

    @Test func sensitiveKeysMatchWholeWords() {
        for key in ["userName", "remote_host", "accessToken", "api_key", "latitude", "routeAddress", "IP", "clientSecret",
                    "hosts", "accessTokens", "remoteAddresses", "IPAddress", "HTTPHost", "hostIPs", "code_verifier"] {
            #expect(SensitiveKeys.isSensitive(key), "\(key)")
        }
        for key in ["latency", "platform", "description", "duration", "name", "category", "times"] {
            #expect(!SensitiveKeys.isSensitive(key), "\(key)")
        }
    }
}

#if DEBUG
@Suite("Stall monitor")
struct StallMonitorTests {
    @Test func bucketsMatchTheThresholds() {
        let monitor = DevMainThreadStallMonitor()
        #expect(monitor.bucket(forDelayMs: 100) == nil)
        #expect(monitor.bucket(forDelayMs: 250) == "gt250")
        #expect(monitor.bucket(forDelayMs: 1200) == "gt1000")
    }

    @Test func startsAndStopsPerClient() {
        let monitor = DevMainThreadStallMonitor(interval: 10)
        monitor.start(client: "a")
        monitor.start(client: "b")
        #expect(monitor.isRunning)
        monitor.stop(client: "a")
        #expect(monitor.isRunning)
        monitor.stop(client: "b")
        #expect(!monitor.isRunning)
    }
}
#endif
