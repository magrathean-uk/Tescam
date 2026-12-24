import Foundation
import Sentry
import Testing
@testable import MagratheanTelemetry

/// GlitchTip symbolicates native frames only from the `debug_meta.images` of the event it receives (image UUID and
/// address), and it does not store them, so a missing image cannot be seen afterwards. These tests run events
/// through a real SDK client with the package's options and check the serialised result: the images stay with their
/// UUID, address and size, and only private folders are cut from `code_file`.
@Suite("Debug images reach the upload", .serialized)
struct DebugImageTests {
    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var value: [String: Any]?
        var event: [String: Any]? {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    private static let appPath =
        "/private/var/containers/Bundle/Application/0F1E2D3C-AAAA-BBBB-CCCC-DDDDEEEEFFFF/Nodex.app/Nodex"
    private static let homePath = "/Users/alice/Library/Developer/Xcode/DerivedData/Nodex/Build/Nodex.app/Nodex"
    private static let systemPath = "/System/Library/Frameworks/UIKit.framework/UIKit"

    private static func image(_ path: String, id: String, address: String) -> DebugMeta {
        let image = DebugMeta()
        image.type = "macho"
        image.debugID = id
        image.codeFile = path
        image.imageAddress = address
        image.imageSize = 0x4000
        return image
    }

    /// Captures one event through an SDK client with the package's options, keeps the serialised event that
    /// `beforeSend` returns and sends nothing.
    private func serialisedEvent(_ event: Event) throws -> [String: Any] {
        let box = Box()
        let options = Options()
        CrashReporting.configure(options, dsn: "https://key@localhost.invalid/1", release: "test@1.0+1")
        options.enableMetricKit = false
        options.beforeSend = { event in
            if let scrubbed = CrashReporting.scrub(event) { box.event = scrubbed.serialize() }
            return nil
        }
        let client = try #require(SentryClient(options: options))
        client.capture(event: event, scope: Scope())
        let deadline = Date().addingTimeInterval(5)
        while box.event == nil, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        return try #require(box.event)
    }

    private func crashEvent(images: [DebugMeta]) -> Event {
        let event = Event(level: .fatal)
        let frame = Frame()
        frame.imageAddress = "0x0000000102360000"
        frame.instructionAddress = "0x0000000102365788"
        frame.package = Self.appPath
        let thread = SentryThread(threadId: 0)
        thread.crashed = true
        thread.stacktrace = SentryStacktrace(frames: [frame], registers: [:])
        event.threads = [thread]
        let exception = Exception(value: "Stack overflow", type: "EXC_BAD_ACCESS")
        exception.stacktrace = SentryStacktrace(frames: [frame], registers: [:])
        event.exceptions = [exception]
        event.debugMeta = images
        return event
    }

    @Test func imagesKeepUUIDAddressAndSizeAndLosePrivatePaths() throws {
        let app = Self.image(Self.appPath, id: "70B89F27-1634-3580-A695-57CDB41D7743", address: "0x0000000102360000")
        let home = Self.image(Self.homePath, id: "11111111-2222-3333-4444-555555555555", address: "0x0000000103000000")
        let system = Self.image(Self.systemPath, id: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE", address: "0x000000019d000000")
        let serialised = try serialisedEvent(crashEvent(images: [app, home, system]))

        let meta = try #require(serialised["debug_meta"] as? [String: Any], "debug_meta missing from the upload")
        let images = try #require(meta["images"] as? [[String: Any]])
        #expect(images.count == 3)
        #expect(images.map { $0["debug_id"] as? String } == [
            "70B89F27-1634-3580-A695-57CDB41D7743", "11111111-2222-3333-4444-555555555555",
            "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE",
        ])
        #expect(images.map { $0["image_addr"] as? String } == [
            "0x0000000102360000", "0x0000000103000000", "0x000000019d000000",
        ])
        #expect(images.allSatisfy { $0["type"] as? String == "macho" && $0["image_size"] as? Int == 0x4000 })
        #expect(images.map { $0["code_file"] as? String } == ["Nodex", "Nodex", Self.systemPath])

        let data = try JSONSerialization.data(withJSONObject: serialised)
        let text = String(bytes: data, encoding: .utf8) ?? ""
        for leak in ["/Users/", "alice", "0F1E2D3C-AAAA", "/private/var/containers"] {
            #expect(!text.contains(leak), "\(leak) in \(text)")
        }
    }

    @Test func framesStillPointAtTheirImages() throws {
        let app = Self.image(Self.appPath, id: "70B89F27-1634-3580-A695-57CDB41D7743", address: "0x0000000102360000")
        let serialised = try serialisedEvent(crashEvent(images: [app]))
        let threads = try #require((serialised["threads"] as? [String: Any])?["values"] as? [[String: Any]])
        let frames = try #require((threads.first?["stacktrace"] as? [String: Any])?["frames"] as? [[String: Any]])
        let images = try #require((serialised["debug_meta"] as? [String: Any])?["images"] as? [[String: Any]])
        #expect(frames.first?["image_addr"] as? String == images.first?["image_addr"] as? String)
        #expect(frames.first?["package"] as? String == "Nodex")
        #expect(frames.first?["instruction_addr"] as? String == "0x0000000102365788")
    }
}
