import Foundation

/// What the remote kill switch allows for one app.
public struct RemoteSwitchState: Codable, Sendable, Equatable {
    public var crash: Bool
    public var usage: Bool

    public init(crash: Bool, usage: Bool) {
        self.crash = crash
        self.usage = usage
    }

    /// Nothing is sent: the state when the switch cannot be read.
    public static let closed = RemoteSwitchState(crash: false, usage: false)
}

/// Reads `https://data.magrathean.uk/config.json` before anything is sent, so every upload can be stopped from
/// the server without an app update.
///
/// The document:
///
/// ```json
/// {"schema": 1, "crash": true, "usage": true, "apps": {"nodex": {"crash": true, "usage": false}}}
/// ```
///
/// An app's value is the global value AND its own entry (a missing entry or key counts as true). Anything that
/// does not parse as schema 1 closes the switch. The answer is cached for `maxAge`; an older cache does not
/// count, so when the server cannot be reached for that long nothing is sent (fail closed).
public nonisolated final class RemoteSwitch: @unchecked Sendable {
    public typealias Fetch = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    public static let defaultURL = URL(string: "https://data.magrathean.uk/config.json")!

    public let app: String
    public let url: URL
    public let maxAge: TimeInterval
    private let defaults: UserDefaults
    private let fetch: Fetch
    private let lock = NSLock()

    public init(
        app: String,
        url: URL = RemoteSwitch.defaultURL,
        maxAge: TimeInterval = 24 * 60 * 60,
        defaults: UserDefaults = .standard,
        fetch: @escaping Fetch = RemoteSwitch.ephemeralFetch
    ) {
        self.app = app
        self.url = url
        self.maxAge = maxAge
        self.defaults = defaults
        self.fetch = fetch
    }

    private var cacheKey: String { "magrathean.telemetry.remoteSwitch.\(app)" }

    private struct Cached: Codable {
        var state: RemoteSwitchState
        var fetchedAt: Date
    }

    /// The cached answer if it is younger than `maxAge`, else nil.
    public func cachedState(now: Date = Date()) -> RemoteSwitchState? {
        lock.withLock {
            guard let data = defaults.data(forKey: cacheKey),
                  let cached = try? JSONDecoder().decode(Cached.self, from: data),
                  now.timeIntervalSince(cached.fetchedAt) >= 0,
                  now.timeIntervalSince(cached.fetchedAt) < maxAge else { return nil }
            return cached.state
        }
    }

    /// Fetches the document and caches the result. A fetch or parse failure returns the fresh cache if there is
    /// one, else `.closed`.
    @discardableResult
    public func refresh(now: Date = Date()) async -> RemoteSwitchState {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 15)
        request.httpShouldHandleCookies = false
        do {
            let (data, response) = try await fetch(request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { return cachedState(now: now) ?? .closed }
            let state = Self.parse(data, app: app) ?? .closed
            lock.withLock {
                if let encoded = try? JSONEncoder().encode(Cached(state: state, fetchedAt: now)) {
                    defaults.set(encoded, forKey: cacheKey)
                }
            }
            return state
        } catch {
            return cachedState(now: now) ?? .closed
        }
    }

    public func clearCache() {
        lock.withLock { defaults.removeObject(forKey: cacheKey) }
    }

    /// The state for `app`, or nil when the document is not schema 1.
    public static func parse(_ data: Data, app: String) -> RemoteSwitchState? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let schema = root["schema"] as? NSNumber, schema == 1, !isBool(schema) else { return nil }
        func flag(_ object: [String: Any]?, _ key: String) -> Bool? {
            guard let value = object?[key] else { return true }
            guard let number = value as? NSNumber, isBool(number) else { return nil }
            return number.boolValue
        }
        let apps = root["apps"] as? [String: Any]
        if root["apps"] != nil, apps == nil { return nil }
        let entry = apps?[app]
        let appObject = entry as? [String: Any]
        if entry != nil, appObject == nil { return nil }
        guard let crash = flag(root, "crash"), let usage = flag(root, "usage"),
              let appCrash = flag(appObject, "crash"), let appUsage = flag(appObject, "usage") else { return nil }
        return RemoteSwitchState(crash: crash && appCrash, usage: usage && appUsage)
    }

    private static func isBool(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    /// One request through an ephemeral session: no cookies, no cache, no credentials.
    public static let ephemeralFetch: Fetch = { request in
        try await ephemeralSession.data(for: request)
    }

    /// The session every upload in this package uses.
    public static let ephemeralSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        return URLSession(configuration: configuration)
    }()
}
