import Foundation
import os

#if DEBUG
/// Debug builds only: notices when the main thread stops answering for 250 ms or more. Adapted from Tesatlas's
/// monitor. Every 100 ms a utility-queue timer hops to the main queue and measures how long the hop took; a
/// delay at or over a threshold is logged (`os.Logger`, category `stall`) and handed to `onStall`. It reports a
/// stall once the main thread is free again, so it measures, it does not catch a hang in progress (MetricKit does
/// that in release builds).
public nonisolated final class DevMainThreadStallMonitor: @unchecked Sendable {
    public typealias StallHandler = @Sendable (_ delayMs: Int, _ bucket: String) -> Void

    public static let shared = DevMainThreadStallMonitor()

    private let queue = DispatchQueue(label: "uk.magrathean.telemetry.stallmonitor", qos: .utility)
    private let lock = NSLock()
    private var running = false
    private var generation: UInt64 = 0
    private var handlers: [String: StallHandler] = [:]
    private let interval: TimeInterval
    private let thresholds: (warn: Int, severe: Int)
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "MagratheanTelemetry", category: "stall")

    public init(interval: TimeInterval = 0.1, warnMs: Int = 250, severeMs: Int = 1000) {
        self.interval = interval
        self.thresholds = (warnMs, severeMs)
    }

    /// Starts watching for `client`; a later call for the same client replaces its handler.
    public func start(client: String = "app", onStall: StallHandler? = nil) {
        let (shouldStart, current) = lock.withLock { () -> (Bool, UInt64) in
            handlers[client] = onStall ?? { _, _ in }
            let starting = !running
            if starting {
                running = true
                generation &+= 1
            }
            return (starting, generation)
        }
        if shouldStart { scheduleTick(generation: current) }
    }

    public func stop(client: String = "app") {
        lock.withLock {
            handlers.removeValue(forKey: client)
            if handlers.isEmpty, running {
                running = false
                generation &+= 1
            }
        }
    }

    public var isRunning: Bool { lock.withLock { running } }

    /// The bucket for a measured delay, or nil below the warning threshold.
    func bucket(forDelayMs delay: Int) -> String? {
        if delay >= thresholds.severe { return "gt\(thresholds.severe)" }
        if delay >= thresholds.warn { return "gt\(thresholds.warn)" }
        return nil
    }

    private func scheduleTick(generation expected: UInt64) {
        queue.asyncAfter(deadline: .now() + interval) { [weak self] in
            guard let self, self.isActive(expected) else { return }
            let sent = DispatchTime.now()
            DispatchQueue.main.async {
                guard self.isActive(expected) else { return }
                let delayMs = Int((DispatchTime.now().uptimeNanoseconds - sent.uptimeNanoseconds) / 1_000_000)
                if let bucket = self.bucket(forDelayMs: delayMs) {
                    self.logger.warning("Main thread stalled \(delayMs, privacy: .public) ms (\(bucket, privacy: .public))")
                    for handler in self.lock.withLock({ Array(self.handlers.values) }) { handler(delayMs, bucket) }
                }
                self.scheduleTick(generation: expected)
            }
        }
    }

    private func isActive(_ expected: UInt64) -> Bool {
        lock.withLock { running && generation == expected }
    }
}
#endif
