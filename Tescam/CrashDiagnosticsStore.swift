import Foundation
#if canImport(MetricKit)
import MetricKit
#endif

/// On-device crash, hang and exit reports from MetricKit.
///
/// The system delivers MetricKit payloads on a later launch, at most about once a day. This store keeps the
/// most recent ones on the device, redacted as they arrive, and hands them out only as a JSON file that the
/// person chooses to send from Settings. Nothing here uses the network, so the privacy labels do not change.
///
/// Stored per report: what kind it is, when it arrived, a small count summary and the redacted payload.
/// Diagnostic payloads (crashes, hangs, CPU and disk-write exceptions, slow launches) are always kept. A daily
/// metric payload is kept only when it counts an abnormal exit, such as a memory limit or watchdog kill, and
/// only its exit, responsiveness and memory sections.
public nonisolated final class CrashDiagnosticsStore: NSObject, @unchecked Sendable {
    public struct Configuration: Sendable {
        /// Shown in the export and the mail subject.
        public var appName: String
        /// Where Send diagnostics addresses the mail.
        public var supportAddress: String
        /// Folder that holds `reports.json`.
        public var directory: URL
        /// Reports kept; the oldest exit report goes first, then the oldest report.
        public var maxReports: Int
        public var redaction: CrashDiagnosticsRedactor.Policy

        public init(
            appName: String,
            supportAddress: String,
            directory: URL = CrashDiagnosticsStore.defaultDirectory(),
            maxReports: Int = 20,
            redaction: CrashDiagnosticsRedactor.Policy = .standard
        ) {
            self.appName = appName
            self.supportAddress = supportAddress
            self.directory = directory
            self.maxReports = max(1, maxReports)
            self.redaction = redaction
        }
    }

    /// Posted on the main queue after the stored reports change.
    public static let didChange = Notification.Name("CrashDiagnosticsStore.didChange")

    public let configuration: Configuration
    private let lock = NSLock()
    private var started = false

    public init(configuration: Configuration) {
        self.configuration = configuration
        super.init()
    }

    public static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("CrashDiagnostics", isDirectory: true)
    }

    private var fileURL: URL { configuration.directory.appendingPathComponent("reports.json") }

    /// Subscribes to MetricKit. Call once at launch; later calls do nothing.
    public func start() {
        lock.lock()
        let first = !started
        started = true
        lock.unlock()
        guard first else { return }
        #if canImport(MetricKit) && !os(watchOS) && !os(tvOS)
        MXMetricManager.shared.add(self)
        #endif
    }

    // MARK: Recording

    /// Stores one `MXDiagnosticPayload.jsonRepresentation()`, redacted. Returns false for unreadable JSON.
    @discardableResult
    public func recordDiagnosticPayload(_ json: Data, receivedAt: Date = Date()) -> Bool {
        guard let payload = CrashDiagnosticsRedactor.redactedObject(fromJSON: json, policy: configuration.redaction)
                as? [String: Any] else { return false }
        var summary: [String: Int] = [:]
        for (key, name) in Self.diagnosticKinds {
            if let list = payload[key] as? [Any], !list.isEmpty { summary[name] = list.count }
        }
        append(["kind": "diagnostic", "receivedAt": Self.timestamp(receivedAt), "summary": summary, "payload": payload])
        return true
    }

    /// Stores the exit, responsiveness and memory sections of one `MXMetricPayload.jsonRepresentation()` when
    /// it counts an abnormal exit. Background memory-pressure exits are counted in the summary but do not on
    /// their own make a report: the system ends suspended apps that way as a matter of course.
    @discardableResult
    public func recordMetricPayload(_ json: Data, receivedAt: Date = Date()) -> Bool {
        guard let object = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any],
              let exits = object["applicationExitMetrics"] else { return false }
        var summary: [String: Int] = [:]
        Self.collectExitCounts(exits, into: &summary)
        guard summary.contains(where: { $0.key != "MemoryPressure" && $0.value > 0 }) else { return false }
        var slim: [String: Any] = [:]
        for key in ["applicationExitMetrics", "applicationResponsivenessMetrics", "memoryMetrics", "metaData",
                    "appVersion", "timeStampBegin", "timeStampEnd"] {
            if let value = object[key] { slim[key] = value }
        }
        guard let payload = CrashDiagnosticsRedactor.redact(slim, policy: configuration.redaction) else { return false }
        append(["kind": "exits", "receivedAt": Self.timestamp(receivedAt), "summary": summary, "payload": payload])
        return true
    }

    // MARK: Reading

    public var reportCount: Int { lock.withLock { readLocked().count } }

    /// The stored reports, oldest first.
    public func reports() -> [[String: Any]] { lock.withLock { readLocked() } }

    /// The document Send diagnostics attaches: app and system versions, then every stored report.
    public func exportData(generatedAt: Date = Date()) -> Data {
        let stored = reports()
        let info = Bundle.main.infoDictionary ?? [:]
        let document: [String: Any] = [
            "about": "Crash, hang and exit reports that MetricKit collected on this device. Host names, user names, "
                + "email addresses, file paths, network addresses and tokens were removed before they were saved.",
            "app": configuration.appName,
            "appVersion": info["CFBundleShortVersionString"] as? String ?? "unknown",
            "appBuild": info["CFBundleVersion"] as? String ?? "unknown",
            "system": ProcessInfo.processInfo.operatingSystemVersionString,
            "generatedAt": Self.timestamp(generatedAt),
            "reportCount": stored.count,
            "reports": stored
        ]
        return (try? JSONSerialization.data(
            withJSONObject: document, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data()
    }

    /// Writes `exportData()` to a fresh file in the temporary folder, removing earlier exports.
    public func writeExportFile(generatedAt: Date = Date()) throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("CrashDiagnosticsExport", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let day = String(Self.timestamp(generatedAt).prefix(10))
        let name = configuration.appName.replacingOccurrences(of: " ", with: "-")
        let url = folder.appendingPathComponent("\(name)-diagnostics-\(day).json")
        try exportData(generatedAt: generatedAt).write(to: url, options: .atomic)
        return url
    }

    // MARK: Clearing

    public func clear() {
        lock.withLock { try? FileManager.default.removeItem(at: fileURL) }
        notifyChange()
    }

    // MARK: Storage

    private func append(_ report: [String: Any]) {
        lock.withLock {
            var reports = readLocked()
            reports.append(report)
            while reports.count > configuration.maxReports {
                if let exit = reports.firstIndex(where: { $0["kind"] as? String == "exits" }) {
                    reports.remove(at: exit)
                } else {
                    reports.removeFirst()
                }
            }
            writeLocked(reports)
        }
        notifyChange()
    }

    private func readLocked() -> [[String: Any]] {
        guard let data = try? Data(contentsOf: fileURL),
              let reports = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return [] }
        return reports
    }

    private func writeLocked(_ reports: [[String: Any]]) {
        do {
            try FileManager.default.createDirectory(at: configuration.directory, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: reports, options: [.sortedKeys])
            #if os(iOS) || os(watchOS) || os(tvOS) || os(visionOS)
            try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: fileURL, options: .atomic)
            #endif
        } catch {
            // A full disk loses this report only; the app carries on.
        }
    }

    private func notifyChange() {
        DispatchQueue.main.async { NotificationCenter.default.post(name: Self.didChange, object: self) }
    }

    private static let diagnosticKinds: [(String, String)] = [
        ("crashDiagnostics", "crashes"),
        ("hangDiagnostics", "hangs"),
        ("cpuExceptionDiagnostics", "cpuExceptions"),
        ("diskWriteExceptionDiagnostics", "diskWriteExceptions"),
        ("appLaunchDiagnostics", "slowLaunches")
    ]

    /// Sums every `cumulative…ExitCount` except normal exits, foreground and background together, keyed by the
    /// middle of the name (`MemoryResourceLimit`, `AppWatchdog`, `BadAccess`, …).
    private static func collectExitCounts(_ value: Any, into summary: inout [String: Int]) {
        if let dictionary = value as? [String: Any] {
            for (key, child) in dictionary {
                if key.hasPrefix("cumulative"), key.hasSuffix("ExitCount"), !key.contains("Normal"),
                   let count = (child as? NSNumber)?.intValue {
                    let name = String(key.dropFirst("cumulative".count).dropLast("ExitCount".count))
                    summary[name, default: 0] += count
                } else {
                    collectExitCounts(child, into: &summary)
                }
            }
        } else if let array = value as? [Any] {
            for child in array { collectExitCounts(child, into: &summary) }
        }
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: date)
    }
}

#if canImport(MetricKit) && !os(watchOS) && !os(tvOS)
extension CrashDiagnosticsStore: MXMetricManagerSubscriber {
    public func didReceive(_ payloads: [MXMetricPayload]) {
        for payload in payloads { recordMetricPayload(payload.jsonRepresentation()) }
    }

    public func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads { recordDiagnosticPayload(payload.jsonRepresentation()) }
    }
}
#endif

/// Removes personal details from MetricKit JSON before it is stored.
///
/// Numbers and booleans pass unchanged, so call stacks keep their addresses and offsets. `binaryUUID`,
/// `binaryName` and `bundleIdentifier` are kept as they are, because symbolication needs them. A string under
/// a key that names a host, user, path, URL, address, token or secret is replaced whole. Every other string has
/// private keys, URLs, named secrets, bearer tokens, email and `user@host` addresses, file paths, IP and MAC
/// addresses, host names with a known suffix and long opaque tokens replaced by markers.
///
/// `.strict` also drops the runtime text of an exception (`composedMessage` and `arguments`), which can carry
/// whatever the app was handling, and keeps only its static format string.
public nonisolated enum CrashDiagnosticsRedactor {
    public enum Policy: Sendable {
        case standard
        case strict
    }

    static let keptKeys: Set<String> = ["binaryUUID", "binaryName", "bundleIdentifier"]
    static let runtimeTextKeys: Set<String> = ["composedMessage", "arguments"]
    private static let sensitiveKeyParts = [
        "host", "user", "path", "url", "email", "token", "secret", "password", "passwd", "cookie", "auth",
        "account", "ssid", "serial", "location"
    ]

    public static func redactedObject(fromJSON data: Data, policy: Policy) -> Any? {
        guard let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return nil
        }
        return redact(object, policy: policy)
    }

    public static func redact(_ object: Any, policy: Policy) -> Any? {
        redact(object, key: nil, policy: policy)
    }

    private static func redact(_ object: Any, key: String?, policy: Policy) -> Any? {
        switch object {
        case let dictionary as [String: Any]:
            var out: [String: Any] = [:]
            for (childKey, child) in dictionary {
                if policy == .strict, runtimeTextKeys.contains(childKey) { continue }
                if let value = redact(child, key: childKey, policy: policy) { out[childKey] = value }
            }
            return out
        case let array as [Any]:
            return array.compactMap { redact($0, key: key, policy: policy) }
        case let string as String:
            guard let key else { return redact(string) }
            if keptKeys.contains(key) { return string }
            let lower = key.lowercased()
            if sensitiveKeyParts.contains(where: { lower.contains($0) }) { return string.isEmpty ? string : marker }
            return redact(string)
        default:
            return object
        }
    }

    static let marker = "<redacted>"

    /// Pattern and replacement, applied in this order.
    private static let ruleSources: [(String, String)] = [
        (#"-----BEGIN [A-Z0-9 ]*PRIVATE KEY[A-Z ]*-----[\s\S]*?(?:-----END [A-Z0-9 ]*PRIVATE KEY[A-Z ]*-----|$)"#,
         "<redacted-key>"),
        (#"(?i)\b[a-z][a-z0-9+.-]{1,31}://[^\s"'<>]+"#, "<redacted-url>"),
        // Header values run to the end of the line: a cookie list or an authorisation scheme and token.
        (#"(?i)\b((?:set-)?cookie|(?:proxy-)?authorization|x-api-key|x-auth-token)(\s*:\s*)[^\r\n]*"#,
         "$1$2<redacted>"),
        (#"(?i)\bbearer\s+[A-Za-z0-9._~+/=-]+"#, "Bearer <redacted>"),
        (#"(?i)\b(password|passwd|passphrase|secret|token|api[_-]?key|access[_-]?key|session|user(?:name)?|"#
            + #"login|account|host(?:name)?)(\s*[:=]\s*)("[^"]*"|'[^']*'|[^\s,;)\]}]+)"#,
         "$1$2<redacted>"),
        (#"[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*"#, "<redacted-account>"),
        (#"(?<![\w.~])(?:~/(?:[^\s/:"'<>(),\[\]{}]+/)*[^\s/:"'<>(),\[\]{}]*|/(?:[^\s/:"'<>(),\[\]{}]+/)+"#
            + #"[^\s/:"'<>(),\[\]{}]*)"#, "<redacted-path>"),
        (#"(?<![\w.])(?:\d{1,3}\.){3}\d{1,3}(?::\d{1,5})?(?![\w.])"#, "<redacted-ip>"),
        (#"(?i)(?<![\w:])(?:(?:[0-9a-f]{1,4}:){5,7}[0-9a-f]{1,4}|(?:[0-9a-f]{1,4}(?::[0-9a-f]{1,4})*)?::"#
            + #"(?:[0-9a-f]{1,4}(?::[0-9a-f]{1,4})*)?)(?![\w:])"#, "<redacted-ip>"),
        (#"(?i)\b(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+(?:local|lan|home|internal|localdomain|intranet|"#
            + #"corp|arpa|com|net|org|io|dev|app|uk|eu|de|fr|nl|be|ch|at|se|no|dk|fi|ie|es|pt|it|pl|hu|cz|ro|"#
            + #"co|me|cloud|tech|xyz|info|biz|us|ca|au|nz|jp|cn|in|ai|sh|tv|gg)\b"#, "<redacted-host>"),
        (#"(?<![\w+/=-])(?=[A-Za-z0-9_+/=-]*[0-9])(?=[A-Za-z0-9_+/=-]*[A-Za-z])[A-Za-z0-9_+/-]{32,}={0,2}"#,
         "<redacted-token>")
    ]

    private static let rules: [(NSRegularExpression, String)] = ruleSources.compactMap { pattern, template in
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        return (regex, template)
    }

    /// True when every pattern compiled. The store tests check it, so a broken pattern cannot ship unnoticed.
    static var allRulesCompiled: Bool { rules.count == ruleSources.count }

    /// Redacts free text; see the type comment for what goes.
    public static func redact(_ text: String) -> String {
        var result = text
        for (regex, template) in rules {
            let range = NSRange(result.startIndex..., in: result)
            result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: template)
        }
        return result
    }
}
