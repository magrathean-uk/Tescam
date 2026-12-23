import Foundation
import MagratheanStats
import os

/// Keeps crash reports on the device while the kill switch does not allow sending them. sentry-cocoa sends through
/// `Options.urlSession`. In the session made here each request first asks the switch; without a yes it fails as if there
/// were no connection, and the SDK then keeps the report on disk and tries again later.
nonisolated final class CrashUploadHold: URLProtocol {
    private static let isAllowed = OSAllocatedUnfairLock<@Sendable () -> Bool>(initialState: { false })

    static func session(isAllowed: @escaping @Sendable () -> Bool) -> URLSession {
        Self.isAllowed.withLock { $0 = isAllowed }
        // A copy: no cookies, no cache, no credentials.
        let configuration = RemoteSwitch.ephemeralSession.configuration
        configuration.protocolClasses = [CrashUploadHold.self] + (configuration.protocolClasses ?? [])
        return URLSession(configuration: configuration)
    }

    /// True takes the request over, so it never reaches the network.
    override class func canInit(with request: URLRequest) -> Bool {
        let allowed = isAllowed.withLock { $0 }
        return !allowed()
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }

    override func stopLoading() {}
}
