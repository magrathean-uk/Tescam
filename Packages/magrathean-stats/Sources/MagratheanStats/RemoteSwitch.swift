import Foundation

/// What the remote kill switch allows for one app.
public struct RemoteSwitchState: Codable, Sendable, Equatable {
    public var crash: Bool
    public var usage: Bool

    public init(crash: Bool, usage: Bool) {
        self.crash = crash
        self.usage = usage
    }

    /// Nothing is sent: also the state when the switch cannot be read (`RemoteSwitch.cachedState` tells the two apart).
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
/// An app's value is the global value AND its own entry; a missing entry or key counts as false. The answer is
/// cached: it is not asked for again within `minInterval`, and after `maxAge` it no longer counts, so when the
/// server cannot be reached for that long nothing is sent (fail closed). A document that does not parse as schema 1
/// is no answer: nothing is sent until a valid one has been read.
public nonisolated final class RemoteSwitch: @unchecked Sendable {
    public typealias Fetch = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    public static let defaultURL = URL(string: "https://data.magrathean.uk/config.json")!

    public let app: String
    public let url: URL
    public let maxAge: TimeInterval
    public let minInterval: TimeInterval
    /// The fixed `User-Agent`, the same as on usage events: `<App>/<marketing version>`.
    public let userAgent: String
    /// Safe to use from every thread, and never used under a lock of ours: a write posts a notification before it
    /// returns, SwiftUI answers it by waiting for its own lock, and the main thread may be needed to release that one.
    /// If the main thread waited here for the write, the app would hang.
    private let defaults: UserDefaults
    private let fetch: Fetch

    public init(
        app: String,
        url: URL = RemoteSwitch.defaultURL,
        maxAge: TimeInterval = 24 * 60 * 60,
        minInterval: TimeInterval = 60 * 60,
        userAgent: String? = nil,
        defaults: UserDefaults = .standard,
        fetch: @escaping Fetch = RemoteSwitch.ephemeralFetch
    ) {
        self.app = app
        self.url = url
        self.maxAge = maxAge
        self.minInterval = minInterval
        self.userAgent = userAgent ?? "\(app)/\(UsageReporter.marketingVersion())"
        self.defaults = defaults
        self.fetch = fetch
    }

    private var cacheKey: String { "magrathean.telemetry.remoteSwitch.\(app)" }

    private struct Cached: Codable {
        var state: RemoteSwitchState
        var fetchedAt: Date
    }

    private func loadCached() -> Cached? {
        defaults.data(forKey: cacheKey).flatMap { try? JSONDecoder().decode(Cached.self, from: $0) }
    }

    private func store(_ answer: Cached) {
        if let encoded = try? JSONEncoder().encode(answer) { defaults.set(encoded, forKey: cacheKey) }
    }

    /// The answer of the last valid document if it was read within `maxAge`, else nil. Nil means that the switch
    /// could not be read, which only holds data back; a value of false in an answer is the server's own no.
    public func cachedState(now: Date = Date()) -> RemoteSwitchState? {
        guard let cached = loadCached() else { return nil }
        let age = now.timeIntervalSince(cached.fetchedAt)
        return age >= 0 && age < maxAge ? cached.state : nil
    }

    /// The answer of the last valid document, however old it is. It never allows sending.
    public func lastKnownState() -> RemoteSwitchState? {
        loadCached()?.state
    }

    /// Fetches the document and caches the answer, unless the cached one is younger than `minInterval`. When the
    /// server cannot be reached, the answer cached within `maxAge` stays valid; else the result is `.closed`.
    @discardableResult
    public func refresh(now: Date = Date()) async -> RemoteSwitchState {
        if let cached = loadCached() {
            let age = now.timeIntervalSince(cached.fetchedAt)
            if age >= 0, age < minInterval { return age < maxAge ? cached.state : .closed }
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 15)
        request.httpShouldHandleCookies = false
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        // URLSession would otherwise add the device's preferred languages.
        request.setValue("*", forHTTPHeaderField: "Accept-Language")
        do {
            let (data, response) = try await fetch(request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { return cachedState(now: now) ?? .closed }
            guard let state = Self.parse(data, app: app) else {
                // The last answer stays known, but no longer counts as read.
                if let last = lastKnownState() { store(Cached(state: last, fetchedAt: .distantPast)) }
                return .closed
            }
            store(Cached(state: state, fetchedAt: now))
            return state
        } catch {
            return cachedState(now: now) ?? .closed
        }
    }

    public func clearCache() {
        defaults.removeObject(forKey: cacheKey)
    }

    /// The state for `app`, or nil when the document is not schema 1.
    public static func parse(_ data: Data, app: String) -> RemoteSwitchState? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let schema = root["schema"] as? NSNumber, schema == 1, !isBool(schema) else { return nil }
        func flag(_ object: [String: Any]?, _ key: String) -> Bool? {
            guard let value = object?[key] else { return false }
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
