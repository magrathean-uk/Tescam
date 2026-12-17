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
/// `setting` one event per key per day; `daily(_:_:)` events keep the day's last value. Unsaid's answers, skips and
/// topic picks go through `roundReport`, as noised vectors over the whole catalogue.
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
    }

    public enum Counted: String, Sendable {
        case screen, action, error
    }

    public typealias Send = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    public typealias Pause = @Sendable (Duration) async -> Void

    static let maxEventsPerBatch = 50
    static let keepDays = 7
    static let hostname = "data.magrathean.uk"

    public let configuration: Configuration
    private let send: Send
    private let pause: Pause
    private let lock = NSLock()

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
    }

    private var fileURL: URL { configuration.directory.appendingPathComponent("usage-\(configuration.app).json") }

    private func load() -> State {
        guard let data = try? Data(contentsOf: fileURL),
              let state = try? JSONDecoder().decode(State.self, from: data) else { return State() }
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

    private func mutate(_ change: (inout State) -> Void) {
        lock.withLock {
            var state = load()
            change(&state)
            save(state)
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
        mutate { state in
            guard state.activeDays.insert(day).inserted else { return }
            state.activeDays = state.activeDays.filter { Self.ageInDays(of: $0, now: now) <= Self.keepDays + 1 }
            state.queue.append(QueuedEvent(day: day, name: "active", data: data))
            Self.scheduleIfNeeded(&state, now: now)
        }
    }

    /// `first_launch`, once per install.
    public func recordFirstLaunch(now: Date = Date()) {
        let day = Self.day(of: now)
        mutate { state in
            guard !state.firstLaunchRecorded else { return }
            state.firstLaunchRecorded = true
            state.queue.append(QueuedEvent(day: day, name: "first_launch", data: ["v": .string(configuration.appVersion)]))
            Self.scheduleIfNeeded(&state, now: now)
        }
    }

    /// Counts one use of a screen, action or error type (`name` like `server_list`, `connection_failed`).
    public func count(_ kind: Counted, _ name: String, now: Date = Date()) {
        guard Self.isName(name) else { return }
        let day = Self.day(of: now)
        mutate { state in
            state.counters[day, default: [:]]["\(kind.rawValue)|\(name)", default: 0] += 1
            Self.scheduleIfNeeded(&state, now: now)
        }
    }

    /// A settings choice; the day's last value is reported.
    public func setting(_ key: String, _ value: String, now: Date = Date()) {
        guard Self.isName(key), Self.isSettingValue(value) else { return }
        let day = Self.day(of: now)
        mutate { state in
            state.settings[day, default: [:]][key] = value
            Self.scheduleIfNeeded(&state, now: now)
        }
    }

    /// An event reported once a day with the day's last value (`servers`, `setup`).
    public func daily(_ name: String, _ data: [String: UsageValue], now: Date = Date()) {
        guard Self.isName(name) else { return }
        let clean = Self.cleaned(data)
        let day = Self.day(of: now)
        mutate { state in
            state.daily[day, default: [:]][name] = clean
            Self.scheduleIfNeeded(&state, now: now)
        }
    }

    /// One occurrence of an event (`export`, `connection`, `topic`, `round_finished`).
    public func event(_ name: String, _ data: [String: UsageValue] = [:], now: Date = Date()) {
        guard Self.isName(name) else { return }
        let clean = Self.cleaned(data)
        let day = Self.day(of: now)
        mutate { state in
            state.queue.append(QueuedEvent(day: day, name: name, data: clean))
            Self.scheduleIfNeeded(&state, now: now)
        }
    }

    /// Characters per packed property value; Umami keeps string values up to 500.
    static let maxPackedLength = 400

    /// Unsaid: one round's answers, skips and topic picks as fixed-length vectors over the whole catalogue, so
    /// which questions were answered or which topics were picked is never shown by what is present.
    ///
    /// - `topics`: one flag per topic in catalogue order (picked or not), each noised with binary randomised
    ///   response; sent as `topics` with `bits`.
    /// - `skips`: one flag per question (skipped or not), binary randomised response; sent as `skips` in parts.
    /// - `answers`: one value per question, 0 = not answered, 1...5 = the answer, k-ary randomised response with
    ///   k = 6; sent as `answers` in parts with `digits`.
    ///
    /// Every value is randomised once, here, with epsilon 2. `cv` is the catalogue version the order belongs to.
    public func roundReport(catalogueVersion cv: String, topics: [Bool], skips: [Bool], answers: [Int],
                            now: Date = Date()) {
        var generator = SystemRandomNumberGenerator()
        roundReport(catalogueVersion: cv, topics: topics, skips: skips, answers: answers, now: now, using: &generator)
    }

    func roundReport<G: RandomNumberGenerator>(catalogueVersion cv: String, topics: [Bool], skips: [Bool],
                                               answers: [Int], now: Date, using generator: inout G) {
        guard cv.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,31}$"#, options: .regularExpression) != nil,
              answers.allSatisfy({ (0...5).contains($0) }) else { return }
        let eps = 2
        var topicBits = ""
        for flag in topics { topicBits.append(RandomisedResponse.noisedBit(flag, epsilon: Double(eps), using: &generator) ? "1" : "0") }
        var skipBits = ""
        for flag in skips { skipBits.append(RandomisedResponse.noisedBit(flag, epsilon: Double(eps), using: &generator) ? "1" : "0") }
        var digits = ""
        for answer in answers {
            digits += String(RandomisedResponse.noisedAnswer(answer, choices: 6, epsilon: Double(eps), using: &generator))
        }
        let base: [String: UsageValue] = ["cv": .string(cv), "eps": .int(eps), "v": .string(configuration.appVersion)]
        var events: [(String, [String: UsageValue])] = []
        if !topics.isEmpty {
            events.append(("topics", base.merging(["bits": .string(topicBits)]) { $1 }))
        }
        for (part, chunk) in Self.chunks(skipBits).enumerated() {
            events.append(("skips", base.merging(["part": .int(part), "bits": .string(chunk)]) { $1 }))
        }
        for (part, chunk) in Self.chunks(digits).enumerated() {
            events.append(("answers", base.merging(["part": .int(part), "digits": .string(chunk)]) { $1 }))
        }
        let day = Self.day(of: now)
        mutate { state in
            for (name, data) in events { state.queue.append(QueuedEvent(day: day, name: name, data: data)) }
            Self.scheduleIfNeeded(&state, now: now)
        }
    }

    static func chunks(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var parts: [String] = []
        var rest = Substring(text)
        while !rest.isEmpty {
            parts.append(String(rest.prefix(maxPackedLength)))
            rest = rest.dropFirst(maxPackedLength)
        }
        return parts
    }

    /// Deletes everything not yet sent. What was reported once stays marked.
    public func deleteQueue() {
        mutate { state in
            state.queue = []
            state.counters = [:]
            state.settings = [:]
            state.daily = [:]
            state.nextSendAfter = nil
        }
    }

    // MARK: Sending

    /// Events waiting, including today's aggregates (for tests and diagnostics).
    var pendingCount: Int { lock.withLock { load().queue.count } }

    /// Sends the due batch when `allowed` (the kill switch is open). Returns the events sent.
    @discardableResult
    public func sendDue(now: Date = Date(), allowed: Bool) async -> Int {
        guard allowed else { return 0 }
        let today = Self.day(of: now)
        let batch: [QueuedEvent] = lock.withLock {
            var state = load()
            Self.materialise(&state, before: today)
            state.queue.removeAll { Self.ageInDays(of: $0.day, now: now) > Self.keepDays }
            guard let after = state.nextSendAfter, now >= after else {
                save(state)
                return []
            }
            let due = Array(state.queue.filter { $0.day < today }.prefix(Self.maxEventsPerBatch))
            save(state)
            return due
        }
        guard !batch.isEmpty else { return 0 }
        var sent: [QueuedEvent] = []
        var dropped: [QueuedEvent] = []
        sending: for (index, event) in batch.enumerated() {
            if index > 0 { await pause(.milliseconds(1100)) }
            switch await post(event) {
            case .sent: sent.append(event)
            case .dropEvent: dropped.append(event)
            case .dropBatch:
                dropped.append(contentsOf: batch[index...])
                break sending
            case .retryTomorrow:
                break sending
            }
        }
        mutate { state in
            for event in sent + dropped {
                if let position = state.queue.firstIndex(of: event) { state.queue.remove(at: position) }
            }
            state.nextSendAfter = Self.nextMoment(after: now)
        }
        return sent.count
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
        request.setValue("\(configuration.appName)/\(configuration.appVersion)", forHTTPHeaderField: "User-Agent")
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

    static func isQuestionID(_ text: String) -> Bool {
        text.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$"#, options: .regularExpression) != nil
    }

    static func isSettingValue(_ text: String) -> Bool {
        text.range(of: #"^[a-z0-9][a-z0-9_+-]{0,15}$"#, options: .regularExpression) != nil
    }

    /// Property keys must be names; string values short tokens such as `2-5`, `<1m`, `hevc` or `iOS 27`, never
    /// free text. Anything else is dropped before it is stored.
    static func cleaned(_ data: [String: UsageValue]) -> [String: UsageValue] {
        data.filter { key, value in
            guard key.range(of: #"^[a-z][a-z0-9_]{0,15}$"#, options: .regularExpression) != nil else { return false }
            if case let .string(text) = value {
                return text.range(of: #"^[A-Za-z0-9<>+._ -]{1,64}$"#, options: .regularExpression) != nil
            }
            return true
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
