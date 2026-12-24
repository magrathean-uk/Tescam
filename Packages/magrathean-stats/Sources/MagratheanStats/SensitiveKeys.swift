import Foundation

/// Decides whether a property key names something personal, matching whole words of the key (`userName`,
/// `user_name`, `remote-host`) rather than substrings, so `latency`, `platform` and `description` stay readable.
public nonisolated enum SensitiveKeys {
    static let words: Set<String> = [
        "token", "secret", "password", "passwd", "passphrase", "authorization", "auth", "cookie", "apikey",
        "credential", "credentials", "latitude", "longitude", "lat", "lon", "lng", "coordinate", "coordinates",
        "address", "ip", "host", "hostname", "server", "user", "username", "email", "url", "uri", "path", "location",
        "ssid", "serial", "vin", "answer", "answers", "question", "prompt", "note", "notes", "transcript", "body",
        "query", "queries", "phone", "account", "addresses", "bodies", "verifier",
    ]

    /// The key's words, lower-cased: `remoteHostName` gives `remote`, `host`, `name`; `IPAddress` gives `ip`,
    /// `address`; `api_key` gives `api`, `key`; and each time the joined key, here `apikey`.
    static func words(of key: String) -> [String] {
        var result: [String] = []
        var current = ""
        var previous: Character?
        let characters = Array(key)
        for (index, character) in characters.enumerated() {
            if !character.isLetter && !character.isNumber {
                if !current.isEmpty { result.append(current) }
                current = ""
            } else if character.isUppercase, let previous, previous.isLowercase || previous.isNumber
                || (previous.isUppercase && startsWord(characters[index...])) {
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

    /// True when a run of capitals ends before this one: `Address` in `IPAddress`, but not the `Ps` of `hostIPs`.
    private static func startsWord(_ rest: ArraySlice<Character>) -> Bool {
        let tail = rest.dropFirst().prefix { $0.isLowercase }
        return !tail.isEmpty && tail != ["s"]
    }

    /// A plural in `s` counts like its singular: `hosts`, `accessTokens`.
    public static func isSensitive(_ key: String) -> Bool {
        words(of: key).contains { word in
            isSensitiveWord(word) || (word.hasSuffix("s") && isSensitiveWord(String(word.dropLast())))
        }
    }

    private static func isSensitiveWord(_ word: String) -> Bool {
        words.contains(word) || word.hasSuffix("token") || word.hasSuffix("secret") || word.hasSuffix("password")
    }
}
