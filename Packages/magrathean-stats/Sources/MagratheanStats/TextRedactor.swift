import Foundation

/// Removes personal details from free text before it is sent: private keys, URLs, header and named secret values
/// (`password=`, `token:`, `Cookie:`, `Authorization:`, `user=`, `host=`, `"latitude": 51.5`), bearer tokens,
/// email and `user@host` addresses, file paths, IPv4, IPv6 and MAC addresses, host names with a known suffix,
/// coordinates and other high-precision decimals, vehicle identification numbers and 32+ character opaque tokens.
/// Each is replaced by a marker such as `<redacted-path>`. Rules after Tesatlas's `TesatlasSecurityRedactor`.
public nonisolated enum TextRedactor {
    /// Pattern and replacement, applied in this order.
    private static let ruleSources: [(String, String)] = [
        (#"-----BEGIN [A-Z0-9 ]*PRIVATE KEY[A-Z ]*-----[\s\S]*?(?:-----END [A-Z0-9 ]*PRIVATE KEY[A-Z ]*-----|$)"#,
         "<redacted-key>"),
        (#"(?i)\b[a-z][a-z0-9+.-]{1,31}://[^\s"'<>]+"#, "<redacted-url>"),
        // Header values run to the end of the line: a cookie list or an authorisation scheme and token.
        (#"(?i)\b((?:set-)?cookie|(?:proxy-)?authorization|x-api-key|x-auth-token)(\s*:\s*)[^\r\n]*"#,
         "$1$2<redacted>"),
        (#"(?i)\bbearer\s+[A-Za-z0-9._~+/=-]+"#, "Bearer <redacted>"),
        // A sensitive key inside serialised JSON loses its value, string or scalar.
        (#"(?i)("(?:password|passwd|secret|token|api[_-]?key|access[_-]?token|auth[_-]?token|authorization|cookie|"#
            + #"host|hostname|server|database|dbname|user|username|email|latitude|longitude|lat|lon|lng)"\s*:\s*)"#
            + #"("(?:[^"\\]|\\.)*"|-?\d+(?:\.\d+)?|true|false|null)"#,
         "$1\"<redacted>\""),
        (#"(?i)\b(password|passwd|passphrase|secret|token|api[_-]?key|access[_-]?key|session|user(?:name)?|"#
            + #"login|account|email|database|dbname|latitude|longitude|lat|lon|lng|host(?:name)?)(\s*[:=]\s*)("[^"]*"|'[^']*'|[^\s,;)\]}]+)"#,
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
        // A latitude, longitude pair, then any decimal with four or more places that is not a timing (`0.2454s`).
        (#"(?<![\d.])-?\d{1,2}\.\d{4,}\s*,\s*-?\d{1,3}\.\d{4,}(?![\d.])"#, "<redacted-coordinate>"),
        (#"(?<![\d.])-?(?:1[0-7]\d|180|[1-9]?\d)\.\d{4,}(?![\d.])(?!\s*(?:ms|s|sec|secs|seconds)\b)"#,
         "<redacted-coordinate>"),
        // Vehicle identification numbers (ISO 3779: 17 characters, no I, O or Q).
        (#"\b(?=[A-HJ-NPR-Z0-9]*[A-HJ-NPR-Z])(?=[A-HJ-NPR-Z0-9]*[0-9])[A-HJ-NPR-Z0-9]{17}\b"#, "<redacted-vin>"),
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
