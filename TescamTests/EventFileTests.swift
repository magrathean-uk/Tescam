import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Tescam

/// Events read from generated folders. The clips hold no media, so each counts as 60 s.
@MainActor
struct EventFileTests {
  private let newYork = TimeZone(identifier: "America/New_York")!

  private func write(_ minutes: [String], cameras: [String] = ["front", "back"], in folder: String, of root: URL) throws {
    let url = root.appendingPathComponent(folder, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    for minute in minutes {
      for camera in cameras {
        try Data("clip".utf8).write(to: url.appendingPathComponent("2026-01-02_\(minute)-\(camera).mp4"))
      }
    }
  }

  private func writeEvent(_ json: String, in folder: String, of root: URL) throws {
    try Data(json.utf8).write(to: root.appendingPathComponent(folder).appendingPathComponent("event.json"))
  }

  private func scan(_ root: URL) async throws -> ClipIndex {
    let zone = newYork
    return try await Task.detached {
      try ClipIndexer.index(inputURLs: [root], timeZone: zone)
    }.value
  }

  /// "HH:mm:ss" of the event in the zone of the scan.
  private func clock(_ event: TescamEventSummary) -> String {
    ClockText.timeOfDay(event.timestamp, timeZone: newYork)
  }

  private func opening(of event: TescamEventSummary, in index: ClipIndex) -> EventTrigger.Resolution {
    let coverage = TimelineCoverageMap(sets: index.sets)
    let table = EventTriggerTable.build(events: [event]) { clip in
      EventTrigger.Clip(timelineStart: coverage.clipStartOffset(at: clip), date: index.sets[clip].date, duration: index.sets[clip].duration)
    }
    return EventTrigger.Resolution(seconds: table.entries[0].seconds, usedFallback: table.entries[0].usedFallback)
  }

  // MARK: folders

  @Test func anEventWhoseMinutesAreAlsoInRecentClipsIsListed() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let minutes = ["10-00-00", "10-01-00"]
    try write(minutes, in: "RecentClips", of: root.url)
    try write(minutes, in: "SentryClips/2026-01-02_10-01-30", of: root.url)
    try writeEvent(#"{"timestamp":"2026-01-02T10:01:30","reason":"sentry_aware_object_detection"}"#,
                   in: "SentryClips/2026-01-02_10-01-30", of: root.url)

    let index = try await scan(root.url)
    #expect(index.sets.allSatisfy { $0.files.values.allSatisfy { $0.path.contains("RecentClips") } })
    let event = try #require(index.events.first)
    #expect(index.events.count == 1)
    #expect(event.reasonTitle == "Sentry Aware Object Detection")
    #expect(clock(event) == "10:01:30")
    #expect(opening(of: event, in: index) == .init(seconds: 90, usedFallback: false))
  }

  @Test func camerasSplitOverTwoFoldersKeepBothEvents() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    for (folder, camera) in [("SavedClips/a", "front"), ("SentryClips/b", "back")] {
      try write(["10-00-00"], cameras: [camera], in: folder, of: root.url)
      try writeEvent(#"{"timestamp":"2026-01-02T10:00:20"}"#, in: folder, of: root.url)
    }
    let index = try await scan(root.url)
    #expect(index.sets.count == 1)
    #expect(index.events.map { $0.folderURL?.lastPathComponent } == ["a", "b"])
    #expect(index.events.map(\.reasonTitle) == ["Saved", "Sentry"])
  }

  /// Only the last clip of the Sentry folder is loaded from there; its trigger lies in a shared minute.
  @Test func anEventThatSharesClipsOpensAtItsOwnTrigger() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let shared = ["10-10-00", "10-11-00"]
    try write(shared, in: "SavedClips/a", of: root.url)
    try write(shared + ["10-12-00"], in: "SentryClips/b", of: root.url)
    try writeEvent(#"{"timestamp":"2026-01-02T10:11:30"}"#, in: "SentryClips/b", of: root.url)

    let index = try await scan(root.url)
    let event = try #require(index.events.first { $0.folderURL?.lastPathComponent == "b" })
    #expect(event.clipIndices == [0, 1, 2])
    #expect(opening(of: event, in: index) == .init(seconds: 90, usedFallback: false))
  }

  @Test func ordinaryFootageIsNotAnEvent() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    try write(["10-00-00"], in: "RecentClips", of: root.url)
    try write(["11-00-00"], in: "Holiday", of: root.url)
    let index = try await scan(root.url)
    #expect(index.sets.count == 2)
    #expect(index.events.isEmpty)
  }

  @Test func aTriggerAfterTheFootageDoesNotOpenTheNextEvent() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    try write(["12-00-00"], in: "SentryClips/a", of: root.url)
    try writeEvent(#"{"timestamp":"2026-01-02T12:01:02"}"#, in: "SentryClips/a", of: root.url)
    try write(["15-00-00"], in: "SentryClips/b", of: root.url)
    try writeEvent(#"{"timestamp":"2026-01-02T15:00:10"}"#, in: "SentryClips/b", of: root.url)

    let index = try await scan(root.url)
    let first = opening(of: index.events[0], in: index)
    #expect(clock(index.events[0]) == "12:01:02")
    #expect(first.usedFallback && first.seconds > 59 && first.seconds < 60)
    #expect(opening(of: index.events[1], in: index) == .init(seconds: 70, usedFallback: false))
  }

  // MARK: contents

  @Test func anEventFolderWithoutAUsableFileSaysSo() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    try write(["10-00-00"], in: "SentryClips/missing", of: root.url)
    try write(["11-00-00"], in: "SentryClips/damaged", of: root.url)
    try writeEvent(#"{"timestamp":"2026-01-02T11:0"#, in: "SentryClips/damaged", of: root.url)

    let events = try await scan(root.url).events
    #expect(events.map(\.isEventFileUnreadable) == [false, true])
    for event in events {
      #expect(event.reasonTitle == "Sentry")
      #expect(!event.hasRecordedTrigger)
    }
    #expect(events.map(clock) == ["10:00:00", "11:00:00"])
    #expect(EventListText.time("10:00", of: events[0]) != "10:00")
    #expect(EventListText.note(for: events[0], isOutsideClips: false) == nil)
    #expect(EventListText.note(for: events[1], isOutsideClips: false) != nil)
  }

  private func event(from json: String) throws -> TescamEventSummary {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    try writeEvent(json, in: "", of: root.url)
    return TelemetryProcessor.loadEventSummary(
      folder: root.url, fallbackDate: .distantPast, clipIndex: 0, timestamps: EventTimestampParser(timeZone: newYork)
    )
  }

  @Test func oneFieldOfAnotherTypeDoesNotCostTheOthers() throws {
    let event = try event(from: """
      {"timestamp":"2026-01-02T10:01:30","city":"Sampletown","street":7,"est_lat":51.5,"est_lon":"-0.25","reason":"saved","camera":0}
      """)
    #expect(clock(event) == "10:01:30")
    #expect(event.hasRecordedTrigger)
    #expect(event.city == "Sampletown")
    #expect(event.street.isEmpty)
    #expect(event.reason == "saved")
    #expect(event.coordinate == TelemetryCoordinate(latitude: 51.5, longitude: -0.25))
    #expect(!event.isEventFileUnreadable)
  }

  @Test(arguments: [
    ("2026-01-02T10:01:30", "10:01:30"), ("2026-01-02_10-01-30", "10:01:30"), ("2026-01-02T10:01", "10:01:00")
  ])
  func theTimestampFormsOfTheCommandLineAreRead(_ form: (text: String, clock: String)) throws {
    let event = try event(from: "\u{FEFF}{\"timestamp\":\"\(form.text)\"}")
    #expect(event.hasRecordedTrigger)
    #expect(clock(event) == form.clock)
  }

  @Test(arguments: [
    ("Main Street", "Sampletown", "Main Street, Sampletown"), ("Main Street", " ", "Main Street"),
    ("", "Sampletown", "Sampletown"), ("", "", "Event")
  ])
  func thePlaceUsesWhateverIsRecorded(_ place: (street: String, city: String, title: String)) throws {
    let event = try event(from: #"{"street":"\#(place.street)","city":"\#(place.city)"}"#)
    #expect(event.locationTitle == place.title)
  }

  // MARK: the hour that comes twice

  /// An event at 01:30 on 25 October 2026 in London, which is 00:30 and 01:30 UTC.
  /// `clips` maps a clip's name to the seconds after 00:30 UTC at which its file was
  /// last changed, which proves its pass.
  private func repeatedHourEvent(
    clips: [String: Double], trigger: String = "2026-10-25T01:30:00"
  ) async throws -> TescamEventSummary {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let folder = root.url.appendingPathComponent("SentryClips/a", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for (name, changed) in clips {
      let clip = folder.appendingPathComponent("2026-10-25_\(name)-front.mp4")
      try Data("clip".utf8).write(to: clip)
      try FileManager.default.setAttributes(
        [.modificationDate: Date(timeIntervalSince1970: 1_792_888_200 + changed)], ofItemAtPath: clip.path
      )
    }
    try writeEvent(#"{"timestamp":"\#(trigger)"}"#, in: "SentryClips/a", of: root.url)
    let london = try #require(TimeZone(identifier: "Europe/London"))
    let source = root.url
    let index = try await Task.detached {
      try ClipIndexer.index(inputURLs: [source], timeZone: london)
    }.value
    return try #require(index.events.first)
  }

  private func utcTime(_ event: TescamEventSummary) -> String {
    ISO8601DateFormatter().string(from: event.timestamp)
  }

  @Test func aTriggerInARepeatedHourFollowsTheFootageOfTheFirstPass() async throws {
    let event = try await repeatedHourEvent(clips: ["01-30-00": 60])
    #expect(event.hasRecordedTrigger)
    #expect(utcTime(event) == "2026-10-25T00:30:00Z")
  }

  /// Footage that ends before the trigger still decides by its nearest edge.
  @Test func aTriggerInARepeatedHourGoesToTheNearerFootage() async throws {
    let event = try await repeatedHourEvent(clips: ["01-28-00": -60])
    #expect(utcTime(event) == "2026-10-25T00:30:00Z")
  }

  @Test func aTriggerInARepeatedHourFollowsTheFootageOfTheSecondPass() async throws {
    let event = try await repeatedHourEvent(clips: ["01-30-00": 3_660])
    #expect(utcTime(event) == "2026-10-25T01:30:00Z")
  }

  /// Both passes hold the trigger: 01:30:00 of the first and 01:29:30 of the second.
  @Test func aTriggerThatBothPassesHoldIsTheSecond() async throws {
    let event = try await repeatedHourEvent(clips: ["01-30-00": 60, "01-29-30": 3_630])
    #expect(utcTime(event) == "2026-10-25T01:30:00Z")
  }

  @Test func theWallTimeOfATriggerIsReadInTheZoneOfTheFootage() throws {
    let london = EventTimestampParser(timeZone: try #require(TimeZone(identifier: "Europe/London")))
    let formatter = ISO8601DateFormatter()
    func utc(_ text: String, near recorded: [ClosedRange<Date>] = []) -> String? {
      london.date(from: text, near: recorded).map(formatter.string(from:))
    }
    let first = Date(timeIntervalSince1970: 1_792_888_200)           // 00:30:00 UTC
    for text in ["2026-10-25T01:30:00", "2026-10-25_01-30-00", "2026-10-25T01:30"] {
      #expect(utc(text) == "2026-10-25T01:30:00Z")
      #expect(utc(text, near: [first...first.addingTimeInterval(60)]) == "2026-10-25T00:30:00Z")
    }
    // Ordinary summer and winter times have one instant, wherever the footage is.
    #expect(utc("2026-07-01T12:00:00", near: [first...first]) == "2026-07-01T11:00:00Z")
    #expect(utc("2026-12-01T12:00:00", near: [first...first]) == "2026-12-01T12:00:00Z")
    #expect(utc("half past one") == nil)
    #expect(utc("") == nil)
  }

  // MARK: picture

  private func writePicture(side: Int, to url: URL) throws {
    let context = try #require(CGContext(
      data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ))
    let image = try #require(context.makeImage())
    let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    try #require(CGImageDestinationFinalize(destination))
  }

  @Test func theEventPictureIsReducedAndLimited() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let picture = root.url.appendingPathComponent("thumb.png")
    try writePicture(side: 640, to: picture)
    #expect(TelemetryProcessor.eventPicture(at: picture, maxPixels: 100)?.width == 100)

    let link = root.url.appendingPathComponent("link.png")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: picture)
    #expect(TelemetryProcessor.eventPicture(at: link, maxPixels: 100) == nil)

    try writePicture(side: TelemetryProcessor.maxEventPictureSide + 1, to: picture)
    #expect(TelemetryProcessor.eventPicture(at: picture, maxPixels: 100) == nil)
  }

  // MARK: words and time zone

  @Test func theFileNameAndTheListUseTheZoneOfTheFootage() throws {
    let start = Date(timeIntervalSince1970: 1_700_000_000)           // 22:13:20 UTC, one day later in Tokyo
    let set = ClipSet(timestamp: "a", date: start, duration: 60, files: [.front: URL(fileURLWithPath: "/tmp/front.mp4")])
    func name(_ zone: String) throws -> String {
      ExportStore().defaultFilename(
        sets: [set], preset: .maxQualityHEVC, trimStartDate: start, trimEndDate: start.addingTimeInterval(60),
        timeZone: try #require(TimeZone(identifier: zone))
      )
    }
    #expect(try name("UTC").contains("2023-11-14_22-13-20_to_2023-11-14_22-14-20"))
    #expect(try name("Asia/Tokyo").contains("2023-11-15_07-13-20_to_2023-11-15_07-14-20"))

    let event = TescamEventSummary(id: "a", clipIndex: 0, timestamp: start, folderURL: nil, thumbnailURL: nil,
                                   city: "", street: "", reason: "saved", camera: "", coordinate: nil)
    func matches(_ query: String, _ zone: String) -> Bool {
      !DerivedBrowsingCache.filter([event], query: query, reason: "all", mode: .oldestFirst, timeZone: TimeZone(identifier: zone)!).isEmpty
    }
    #expect(matches("07:13", "Asia/Tokyo") && !matches("22:13", "Asia/Tokyo"))
    #expect(matches("22:13", "UTC"))
  }

  @Test func theSourceSummaryFitsASmallRecording() {
    let utc = TimeZone(identifier: "UTC")!
    let start = Date(timeIntervalSince1970: 1_700_000_000)
    #expect(SourceText.counts(spans: 1, clips: 1) == "1 clip, 1 file")
    #expect(SourceText.counts(spans: 2, clips: 8) == "2 clips, 8 files")
    #expect(SourceText.dateRange(from: start, to: start.addingTimeInterval(40), timeZone: utc) == "14 Nov 2023")
    #expect(SourceText.dateRange(from: start, to: start.addingTimeInterval(86_400), timeZone: utc) == "14 Nov 2023 – 15 Nov 2023")
    #expect(EventListText.count(1, query: " ", reason: "all") == "1 event")
    #expect(EventListText.count(0, query: "x", reason: "all") == "0 matching events")
  }
}
