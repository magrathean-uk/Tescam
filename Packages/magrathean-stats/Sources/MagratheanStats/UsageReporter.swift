import Foundation

/// A property value in a usage event: text, a whole number or a flag.
public enum UsageValue: Codable, Equatable, Sendable {
    case string(String)
    case int(Int)
    case bool(Bool)

    var json: Any {
        switch self {
        case let .string(value): value
        case let .int(value): value
        case let .bool(value): value
        }
    }
}

extension UsageValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: Int) { self = .int(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
}

/// Anonymous usage events for the Umami instance at `data.magrathean.uk` (client contract of 17 December 2026).
///
/// Events are kept on the device and sent once a day, at a random moment after the day (UTC) ends: at most 50, one
/// a second, each a separate `POST /api/send` with a fixed `User-Agent` of `<App>/<version>` and nothing else that
/// could tell devices apart. The payload carries the website, hostname, url, event name and its data; never an ID,
/// address, language, screen, device or timestamp field.
///
/// Daily aggregates: `screen`, `action` and `error` become one event per name per day with a bucketed count;
/// `setting` one event per key per day; `daily(_:_:)` events keep the day's last value. Answers are never reported
/// here: a finished round's answers are not usage events (Unsaid sends its own copy, in the app).
public nonisolated final class UsageReporter: @unchecked Sendable {
    public struct Configuration: Sendable {
        /// Lower-case app slug; the event url is `/<app>`.
        public var app: String
        /// Shown in the User-Agent: `Unsaid/2027.1.0`.
        public var appName: String
        public var websiteID: String
        /// Marketing version, no build number.
        public var appVersion: String
        public var endpoint: URL
        public var directory: URL

        public init(
            app: String,
            appName: String,
            websiteID: String,
            appVersion: String = UsageReporter.marketingVersion(),
            endpoint: URL = URL(string: "https://data.magrathean.uk/api/send")!,
            directory: URL = UsageReporter.defaultDirectory()
        ) {
            self.app = app
            self.appName = appName
            self.websiteID = websiteID
            self.appVersion = appVersion
            self.endpoint = endpoint
            self.directory = directory
        }

        /// Fixed per app and version, nothing about the device.
        var userAgent: String { "\(appName)/\(appVersion)" }
    }

    public enum Counted: String, Sendable {
        case screen, action, error
    }

    public typealias Send = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    public typealias Pause = @Sendable (Duration) async -> Void

    static let maxEventsPerBatch = 50
    static let keepDays = 7
    /// More than this cannot be sent before it is too old, so the oldest events go first.
    static let maxQueued = maxEventsPerBatch * keepDays
    static let firstLaunch = "first_launch"
    static let hostname = "data.magrathean.uk"

    public let configuration: Configuration
    private let send: Send
    private let pause: Pause
    /// Every read and write of the state file runs here, in the order it was asked for. Recording does not wait for it,
    /// so an app never spends time on the file in its main thread.
    private let queue = DispatchQueue(label: "uk.magrathean.telemetry.usage", qos: .utility)

    /// Accessed only on queue. Clearing the file also invalidates an already selected batch.
    private var deletionGeneration: UInt64 = 0

    public init(
        configuration: Configuration,
        send: @escaping Send = { try await RemoteSwitch.ephemeralSession.data(for: $0) },
        pause: @escaping Pause = { try? await Task.sleep(for: $0) }
    ) {
        self.configuration = configuration
        self.send = send
        self.pause = pause
    }

    public static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("MagratheanTelemetry", isDirectory: true)
    }

    public static func marketingVersion(bundle: Bundle = .main) -> String {
        let version = bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        return version.range(of: #"^[0-9]{1,4}(\.[0-9]{1,4}){0,3}$"#, options: .regularExpression) != nil ? version : "0"
    }

    // MARK: State

    struct QueuedEvent: Codable, Equatable {
        var day: String
        var name: String
        var data: [String: UsageValue]
    }

    struct State: Codable {
        var queue: [QueuedEvent] = []
        /// day -> "screen|name" -> count
        var counters: [String: [String: Int]] = [:]
        /// day -> key -> value
        var settings: [String: [String: String]] = [:]
        /// day -> event name -> data (last value of the day wins)
        var daily: [String: [String: [String: UsageValue]]] = [:]
        /// Days `active` was recorded.
        var activeDays: Set<String> = []
        var firstLaunchRecorded = false
        /// Retired (0.2.x per-question answers); kept so older state files still decode.
        var reported: Set<String> = []
        /// The next batch goes no earlier than this.
        var nextSendAfter: Date?

        init() {}

        /// Every key is optional on disk, so a state file from an older version keeps its queue.
        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            queue = try values.decodeIfPresent([QueuedEvent].self, forKey: .queue) ?? []
            counters = try values.decodeIfPresent([String: [String: Int]].self, forKey: .counters) ?? [:]
            settings = try values.decodeIfPresent([String: [String: String]].self, forKey: .settings) ?? [:]
            daily = try values.decodeIfPresent([String: [String: [String: UsageValue]]].self, forKey: .daily) ?? [:]
            activeDays = try values.decodeIfPresent(Set<String>.self, forKey: .activeDays) ?? []
            firstLaunchRecorded = try values.decodeIfPresent(Bool.self, forKey: .firstLaunchRecorded) ?? false
            reported = try values.decodeIfPresent(Set<String>.self, forKey: .reported) ?? []
            nextSendAfter = try values.decodeIfPresent(Date.self, forKey: .nextSendAfter)
        }
    }

    private var fileURL: URL { configuration.directory.appendingPathComponent("usage-\(configuration.app).json") }

    /// Events an earlier version queued and this one no longer sends: the noised random sample of a round
    /// (`answer_sample`, `topic_sample`). They are dropped when the state is read, so none is sent after an update.
    static let retiredEvents: Set<String> = ["answer_sample", "topic_sample"]

    private func load() -> State {
        guard let data = try? Data(contentsOf: fileURL),
              var state = try? JSONDecoder().decode(State.self, from: data) else { return State() }
        state.queue.removeAll { Self.retiredEvents.contains($0.name) }
        return state
    }

    private func save(_ state: State) {
        try? FileManager.default.createDirectory(at: configuration.directory, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(state) else { return }
        #if os(iOS)
        try? data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try? data.write(to: fileURL, options: .atomic)
        #endif
    }

    /// Runs on `queue`. What is too old goes with every write, whether or not sending is allowed.
    private func mutate(now: Date, _ change: (inout State) -> Void) {
        var state = load()
        change(&state)
        Self.prune(&state, now: now)
        save(state)
    }

    private func record(now: Date, _ change: @escaping @Sendable (inout State) -> Void) {
        queue.async { [self] in mutate(now: now, change) }
    }

    /// Removes days older than `keepDays` and, above `maxQueued`, the oldest events. `first_launch` happens once per
    /// install, so it stays until it has been sent.
    static func prune(_ state: inout State, now: Date) {
        let oldest = day(of: now.addingTimeInterval(-Double(keepDays) * 86_400))
        state.queue.removeAll { $0.name != firstLaunch && $0.day < oldest }
        state.counters = state.counters.filter { $0.key >= oldest }
        state.settings = state.settings.filter { $0.key >= oldest }
        state.daily = state.daily.filter { $0.key >= oldest }
        var excess = state.queue.count - maxQueued
        guard excess > 0 else { return }
        state.queue.removeAll { event in
            guard excess > 0, event.name != firstLaunch else { return false }
            excess -= 1
            return true
        }
    }

    // MARK: Recording

    /// The `active` event, once per device per day: version, OS family and major version, device class, and the
    /// language and region from the device's settings.
    public func recordActive(
        now: Date = Date(),
        os: String = UsageReporter.osName(),
        device: String = UsageReporter.deviceClass(),
        locale: Locale = .current
    ) {
        let day = Self.day(of: now)
        var data: [String: UsageValue] = ["v": .string(configuration.appVersion), "os": .string(os), "device": .string(device)]
        if let lang = locale.language.languageCode?.identifier, lang.count == 2 { data["lang"] = .string(lang.lowercased()) }
        if let region = locale.region?.identifier, region.count == 2 { data["region"] = .string(region.uppercased()) }
        record(now: now) { [data] state in
            guard state.activeDays.insert(day).inserted else { return }
            state.activeDays = state.activeDays.filter { Self.ageInDays(of: $0, now: now) <= Self.keepDays + 1 }
            state.queue.append(QueuedEvent(day: day, name: "active", data: data))
            Self.scheduleIfNeeded(&state, now: now)
        }
    }

    /// `first_launch`, once per install.
    public func recordFirstLaunch(now: Date = Date()) {
        let day = Self.day(of: now)
        let version = configuration.appVersion
        record(now: now) { state in
            guard !state.firstLaunchRecorded else { return }
            state.firstLaunchRecorded = true
            state.queue.append(QueuedEvent(day: day, name: Self.firstLaunch, data: ["v": .string(version)]))
            Self.scheduleIfNeeded(&state, now: now)
        }
    }

    /// Counts one use of a screen, action or error type (`name` like `server_list`, `connection_failed`).
    public func count(_ kind: Counted, _ name: String, now: Date = Date()) {
        guard Self.isName(name) else { return }
        let day = Self.day(of: now)
        record(now: now) { state in
            state.counters[day, default: [:]]["\(kind.rawValue)|\(name)", default: 0] += 1
            Self.scheduleIfNeeded(&state, now: now)
        }
    }

    /// A settings choice; the day's last value is reported.
    public func setting(_ key: String, _ value: String, now: Date = Date()) {
        guard Self.isName(key), Self.isSettingValue(value) else { return }
        let day = Self.day(of: now)
        record(now: now) { state in
            state.settings[day, default: [:]][key] = value
            Self.scheduleIfNeeded(&state, now: now)
        }
    }

    /// An event reported once a day with the day's last value (`servers`, `setup`).
    public func daily(_ name: String, _ data: [String: UsageValue], now: Date = Date()) {
        guard Self.isName(name) else { return }
        let clean = Self.cleaned(data)
        let day = Self.day(of: now)
        record(now: now) { state in
            state.daily[day, default: [:]][name] = clean
            Self.scheduleIfNeeded(&state, now: now)
        }
    }

    /// One occurrence of an event (`export`, `connection`, `topic`, `round_finished`).
    public func event(_ name: String, _ data: [String: UsageValue] = [:], now: Date = Date()) {
        guard Self.isName(name) else { return }
        let clean = Self.cleaned(data)
        let day = Self.day(of: now)
        record(now: now) { state in
            state.queue.append(QueuedEvent(day: day, name: name, data: clean))
            Self.scheduleIfNeeded(&state, now: now)
        }
    }

    /// Deletes everything not yet sent except `first_launch`, which is never recorded again.
    public func deleteQueue() {
        record(now: Date()) { [self] state in
            deletionGeneration &+= 1
            state.queue.removeAll { $0.name != Self.firstLaunch }
            state.counters = [:]
            state.settings = [:]
            state.daily = [:]
            if state.queue.isEmpty { state.nextSendAfter = nil }
        }
    }

    /// Returns once everything recorded so far is in the state file. An app that is about to delete the folder waits for
    /// this first, or a record still on its way would write the file again.
    public func finishWriting() async {
        await withCheckedContinuation { done in queue.async { done.resume() } }
    }

    // MARK: Sending

    /// Events waiting, including today's aggregates (for tests and diagnostics).
    var pendingCount: Int { queue.sync { load().queue.count } }

    /// Sends the due batch when `allowed` (the kill switch is open). Returns the events sent. Each event leaves the
    /// state file as soon as it is answered, and the next batch is set for the next day before the first request, so
    /// an app that is closed on the way repeats at most the one event whose answer it missed.
    @discardableResult
    public func sendDue(now: Date = Date(), allowed: Bool) async -> Int {
        await sendDue(now: now, whileAllowed: { allowed })
    }

    /// A batch can span a change to the switch or a long suspension. Read the cached answer
    /// again after pacing each event, without issuing another network request.
    @discardableResult
    func sendDue(now: Date = Date(), whileAllowed: @Sendable () -> Bool) async -> Int {
        guard !Task.isCancelled, whileAllowed() else { return 0 }
        let today = Self.day(of: now)
        let (generation, batch): (UInt64, [QueuedEvent]) = queue.sync {
            var state = load()
            Self.materialise(&state, before: today)
            Self.prune(&state, now: now)
            guard let after = state.nextSendAfter, now >= after else {
                save(state)
                return (deletionGeneration, [])
            }
            let due = Array(state.queue.filter { $0.day < today }.prefix(Self.maxEventsPerBatch))
            if !due.isEmpty { state.nextSendAfter = Self.nextMoment(after: now) }
            save(state)
            return (deletionGeneration, due)
        }
        var sent = 0
        for (index, event) in batch.enumerated() {
            if index > 0 { await pause(.milliseconds(1100)) }
            guard !Task.isCancelled, queue.sync(execute: { deletionGeneration == generation }),
                  whileAllowed() else { return sent }
            switch await post(event) {
            case .sent:
                sent += 1
                remove([event], now: now)
            case .dropEvent:
                remove([event], now: now)
            case .dropBatch:
                remove(batch[index...], now: now)
                return sent
            case .retryTomorrow:
                return sent
            }
        }
        return sent
    }

    /// Takes answered events out of the state file, and returns once that is written.
    private func remove(_ events: ArraySlice<QueuedEvent>, now: Date) {
        queue.sync {
            mutate(now: now) { state in
                for event in events {
                    if let position = state.queue.firstIndex(of: event) { state.queue.remove(at: position) }
                }
            }
        }
    }

    enum Outcome {
        case sent, dropEvent, dropBatch, retryTomorrow
    }

    private func post(_ event: QueuedEvent) async -> Outcome {
        var request = URLRequest(url: configuration.endpoint, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                                 timeoutInterval: 15)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(configuration.userAgent, forHTTPHeaderField: "User-Agent")
        // URLSession would otherwise add the device's preferred languages.
        request.setValue("*", forHTTPHeaderField: "Accept-Language")
        request.httpBody = body(for: event)
        do {
            let (_, response) = try await send(request)
            switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
            case 200...299: return .sent
            case 403, 404: return .dropBatch
            case 429, 500...599: return .retryTomorrow
            case 400...499: return .dropEvent
            default: return .retryTomorrow
            }
        } catch {
            return .retryTomorrow
        }
    }

    /// The request body: exactly `type` and `payload` with website, hostname, url, name and data.
    func body(for event: QueuedEvent) -> Data {
        let document: [String: Any] = [
            "type": "event",
            "payload": [
                "website": configuration.websiteID,
                "hostname": Self.hostname,
                "url": "/\(configuration.app)",
                "name": event.name,
                "data": event.data.mapValues(\.json),
            ] as [String: Any],
        ]
        return (try? JSONSerialization.data(withJSONObject: document, options: [.sortedKeys])) ?? Data()
    }

    // MARK: Aggregation

    static func materialise(_ state: inout State, before today: String) {
        for day in state.counters.keys.sorted() where day < today {
            for (key, count) in state.counters[day] ?? [:] {
                let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
                guard parts.count == 2, let kind = Counted(rawValue: parts[0]) else { continue }
                let nameKey = kind == .error ? "type" : "name"
                state.queue.append(QueuedEvent(day: day, name: kind.rawValue,
                                               data: [nameKey: .string(parts[1]), "times": .string(bucket(count))]))
            }
            state.counters[day] = nil
        }
        for day in state.settings.keys.sorted() where day < today {
            for (key, value) in state.settings[day] ?? [:] {
                state.queue.append(QueuedEvent(day: day, name: "setting", data: ["key": .string(key), "value": .string(value)]))
            }
            state.settings[day] = nil
        }
        for day in state.daily.keys.sorted() where day < today {
            for (name, data) in state.daily[day] ?? [:] {
                state.queue.append(QueuedEvent(day: day, name: name, data: data))
            }
            state.daily[day] = nil
        }
    }

    /// The catalogue's count buckets.
    public static func bucket(_ count: Int) -> String {
        switch count {
        case ...1: "1"
        case 2...5: "2-5"
        case 6...20: "6-20"
        default: "21+"
        }
    }

    /// The catalogue's size buckets for setups (`servers`).
    public static func sizeBucket(_ count: Int) -> String {
        switch count {
        case ...0: "0"
        case 1: "1"
        case 2...5: "2-5"
        case 6...20: "6-20"
        default: "21+"
        }
    }

    private static func scheduleIfNeeded(_ state: inout State, now: Date) {
        if state.nextSendAfter == nil { state.nextSendAfter = nextMoment(after: now) }
    }

    /// A random moment one to seven hours into the next UTC day.
    static func nextMoment(after now: Date) -> Date {
        let start = endOfDay(day(of: now)) ?? now.addingTimeInterval(86_400)
        return start.addingTimeInterval(3600 + Double.random(in: 0..<(6 * 3600)))
    }

    // MARK: Validation

    static func isName(_ text: String) -> Bool {
        text.range(of: #"^[a-z][a-z0-9_]{0,31}$"#, options: .regularExpression) != nil
    }

    static func isSettingValue(_ text: String) -> Bool {
        text.range(of: #"^[a-z0-9][a-z0-9_+-]{0,15}$"#, options: .regularExpression) != nil
    }

    /// Property keys must be names; string values one short token such as `2-5`, `<1m` or `hevc`, with a dot only in
    /// the version `v`, and nothing that `TextRedactor` knows as personal. Anything else is dropped before it is
    /// stored. A single word, such as a short host name, still passes: the app must not hand one over.
    static func cleaned(_ data: [String: UsageValue]) -> [String: UsageValue] {
        data.filter { key, value in
            guard key.range(of: #"^[a-z][a-z0-9_]{0,15}$"#, options: .regularExpression) != nil else { return false }
            guard case let .string(text) = value else { return true }
            let pattern = key == "v" ? #"^[0-9]{1,4}(\.[0-9]{1,4}){0,3}$"# : #"^[A-Za-z0-9<>+_-]{1,32}$"#
            return text.range(of: pattern, options: .regularExpression) != nil
                && (key == "v" || TextRedactor.redact(text) == text)
        }
    }

    // MARK: Device

    /// `iOS 27`, `iPadOS 27`, `macOS 27`: family and major version only.
    public static func osName() -> String {
        let major = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        #if os(macOS) || targetEnvironment(macCatalyst)
        return "macOS \(major)"
        #elseif os(watchOS)
        return "watchOS \(major)"
        #elseif os(visionOS)
        return "visionOS \(major)"
        #else
        return deviceClass() == "ipad" ? "iPadOS \(major)" : "iOS \(major)"
        #endif
    }

    /// `iphone`, `ipad`, `mac`, `watch` or `vision`.
    public static func deviceClass() -> String {
        #if os(macOS) || targetEnvironment(macCatalyst)
        return "mac"
        #elseif os(watchOS)
        return "watch"
        #elseif os(visionOS)
        return "vision"
        #else
        return ProcessInfo.processInfo.isiOSAppOnMac ? "mac" : (Self.isPad ? "ipad" : "iphone")
        #endif
    }

    #if os(iOS)
    private static var isPad: Bool {
        // UIDevice needs the main actor; the model identifier needs nothing.
        var info = utsname()
        uname(&info)
        let machine = withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        if machine.hasPrefix("iPad") { return true }
        if machine.hasPrefix("iPhone") { return false }
        // The simulator reports the Mac's architecture; its model is in the environment.
        return (ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? "").hasPrefix("iPad")
    }
    #endif

    // MARK: Days (UTC)

    private static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        return calendar
    }()

    static func day(of date: Date) -> String {
        let parts = utc.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    static func startOfDay(_ day: String) -> Date? {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return utc.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    static func endOfDay(_ day: String) -> Date? {
        startOfDay(day).flatMap { utc.date(byAdding: .day, value: 1, to: $0) }
    }

    static func ageInDays(of day: String, now: Date) -> Int {
        guard let start = startOfDay(day) else { return Int.max }
        return utc.dateComponents([.day], from: start, to: now).day ?? Int.max
    }
}
