import Foundation

/// Decides whether a property key names something personal, matching whole words of the key (`userName`,
/// `user_name`, `remote-host`) rather than substrings, so `latency`, `platform` and `description` stay readable.
public nonisolated enum SensitiveKeys {
    static let words: Set<String> = [
        "token", "secret", "password", "passwd", "passphrase", "authorization", "auth", "cookie", "apikey",
        "credential", "credentials", "latitude", "longitude", "lat", "lon", "lng", "coordinate", "coordinates",
        "address", "ip", "host", "hostname", "server", "user", "username", "email", "url", "uri", "path", "location",
        "ssid", "serial", "vin", "answer", "answers", "question", "prompt", "note", "notes", "transcript", "body",
        "query", "phone", "account",
    ]

    /// The key's words, lower-cased: `remoteHostName` gives `remote`, `host`, `name`; `api_key` gives `api`, `key`
    /// and the joined `apikey`.
    static func words(of key: String) -> [String] {
        var result: [String] = []
        var current = ""
        var previous: Character?
        for character in key {
            if !character.isLetter && !character.isNumber {
                if !current.isEmpty { result.append(current) }
                current = ""
            } else if character.isUppercase, let previous, previous.isLowercase || previous.isNumber {
                result.append(current)
                current = String(character)
            } else {
                current.append(character)
            }
            previous = character
        }
        if !current.isEmpty { result.append(current) }
        let lowered = result.map { $0.lowercased() }
        return lowered + [lowered.joined()]
    }

    public static func isSensitive(_ key: String) -> Bool {
        words(of: key).contains { word in
            words.contains(word) || word.hasSuffix("token") || word.hasSuffix("secret") || word.hasSuffix("password")
        }
    }
}
