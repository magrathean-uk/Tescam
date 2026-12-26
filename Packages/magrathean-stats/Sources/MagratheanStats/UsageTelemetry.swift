import Foundation

/// Anonymous usage events on their own: call `UsageTelemetry.start` once at launch and `sceneBecameActive()` each time
/// the app comes to the foreground.
///
/// Always on and anonymous: there is no setting in the app. The only gate before anything leaves the device is the
/// remote kill switch (`RemoteSwitch`), which fails closed.
/// magrathean-telemetry builds crash reporting on top of this through `onSwitchChanged`.
@MainActor
public final class UsageTelemetry {
    public struct Configuration: Sendable {
        /// Lower-case app slug: `nodex`, `termex`, `codexex`, `tescam`, `trackex`, `unsaid`.
        public var app: String
        /// The Umami website; nil leaves usage events off.
        public var usage: UsageReporter.Configuration?
        public var remoteSwitchURL: URL

        public init(app: String, usage: UsageReporter.Configuration?, remoteSwitchURL: URL = RemoteSwitch.defaultURL) {
            self.app = app
            self.usage = usage
            self.remoteSwitchURL = remoteSwitchURL
        }
    }

    public private(set) static var shared: UsageTelemetry?

    public let configuration: Configuration
    public let remoteSwitch: RemoteSwitch
    /// Usage events, when the app has an Umami website. Record through the static helpers below.
    public let usage: UsageReporter?
    /// The kill switch as last read: the cached value at launch, closed when there is none.
    public private(set) var state: RemoteSwitchState
    private var switchHandlers: [@MainActor (RemoteSwitchState) -> Void] = []
    private var isSending = false
    /// The read of the switch under way, shared by everyone who asks for one meanwhile.
    private var reading: Task<RemoteSwitchState, Never>?

    private init(configuration: Configuration) {
        self.configuration = configuration
        self.remoteSwitch = RemoteSwitch(app: configuration.app, url: configuration.remoteSwitchURL,
                                         userAgent: configuration.usage?.userAgent)
        self.usage = configuration.usage.map { UsageReporter(configuration: $0) }
        self.state = remoteSwitch.cachedState() ?? .closed
    }

    /// Starts usage events once per process. Later calls return the running instance.
    @discardableResult
    public static func start(_ configuration: Configuration) -> UsageTelemetry {
        if let shared { return shared }
        let telemetry = UsageTelemetry(configuration: configuration)
        shared = telemetry
        telemetry.begin()
        return telemetry
    }

    /// True when usage data may be sent now: the switch, read within 24 hours, allows it.
    public var isUsageAllowed: Bool {
        remoteSwitch.cachedState()?.usage ?? false
    }

    /// Runs after each read of the kill switch with the state just read.
    public func onSwitchChanged(_ handler: @escaping @MainActor (RemoteSwitchState) -> Void) {
        switchHandlers.append(handler)
    }

    /// Reads the kill switch again, unless its answer is younger than an hour, and applies it. When the server says
    /// that usage is off, events not yet sent are deleted; when it cannot be read, they only wait.
    public func refresh() async {
        let task = startReading()
        state = await task.value
        if reading == task { reading = nil }
        if remoteSwitch.cachedState()?.usage == false { usage?.deleteQueue() }
        switchHandlers.forEach { $0(state) }
    }

    /// The read runs off the main actor, so its answer is stored even when the app is busy launching.
    private func startReading() -> Task<RemoteSwitchState, Never> {
        if let reading { return reading }
        let task = Task.detached { [remoteSwitch] in await remoteSwitch.refresh() }
        reading = task
        return task
    }

    /// Call each time the app comes to the foreground, the first time after launch included: records `active` for the
    /// day and sends a due batch. Nothing else does, because the system also launches apps in the background.
    public func sceneBecameActive() {
        usage?.recordActive()
        Task {
            await refresh()
            await sendUsage()
        }
    }

    private func begin() {
        usage?.recordFirstLaunch()
        _ = startReading()
        Task { await refresh() }
    }

    private func sendUsage() async {
        guard let usage, !isSending, isUsageAllowed else { return }
        isSending = true
        await usage.sendDue(whileAllowed: { [remoteSwitch] in
            remoteSwitch.cachedState()?.usage == true
        })
        isSending = false
    }

    // MARK: Recording usage

    private static var recorder: UsageReporter? {
        shared?.usage
    }

    /// One use of a main screen (`server_list`), action (`refresh`) or error type (`connection_failed`).
    public static func count(_ kind: UsageReporter.Counted, _ name: String) {
        recorder?.count(kind, name)
    }

    /// A settings choice, reported once a day with its last value.
    public static func setting(_ key: String, _ value: String) {
        recorder?.setting(key, value)
    }

    /// An event reported once a day with the day's last value (`servers`, `setup`).
    public static func daily(_ name: String, _ data: [String: UsageValue]) {
        recorder?.daily(name, data)
    }

    /// One occurrence of an app event from the catalogue.
    public static func event(_ name: String, _ data: [String: UsageValue] = [:]) {
        recorder?.event(name, data)
    }
}
