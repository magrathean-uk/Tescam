import CoreGraphics
import Foundation
import Testing
@testable import Tescam

/// The cases under `fixtures/domain`, run through the app's own scan, timeline and
/// export naming. tests/test_domain_contract.py runs the same cases through the
/// command line.
@MainActor
struct DomainFixtureParityTests {
  private struct Case: Decodable {
    let name: String
    let timeZone: String?
    let files: [File]
    let eventFiles: [EventFile]?
    let expectedScan: [String: Scan]
    let expectedSelection: [String: Selection]
    let expectedOutput: Output
    let expectedTime: Time?
    let expectedEvents: [Event]?
  }

  private struct File: Decodable {
    let path: String
    let mtime: Double?
    let duration: Double?
    let readable: Bool?
  }

  private struct EventFile: Decodable {
    let path: String
    let content: [String: String]
  }

  private struct Scan: Decodable, Equatable {
    let clipSetCount: Int
    let duplicateFileCount: Int
    let duplicateTimestampCount: Int
    let damagedCopyCount: Int
    let unreadableItemCount: Int
    let rejectedNameCount: Int
    let repeatedTimeCount: Int
    let skippedTimeCount: Int
    let cameras: [String]
    let clipSets: [ScannedSet]
  }

  private struct ScannedSet: Decodable, Equatable {
    let timestamp: String
    let startTime: String
    let cameras: [String]
    let files: [String: String]
  }

  private struct Selection: Decodable, Equatable {
    let clipSetCount: Int
    let renderedDuration: Double
    let clipSets: [SelectedSet]
  }

  private struct SelectedSet: Decodable, Equatable {
    let timestamp: String
    let startTime: String
    let duration: Double
    let trimStart: Double
    let trimEnd: Double
    let renderedDuration: Double
    let cameras: [String]
    let files: [String: String]
  }

  private struct Output: Decodable {
    let appDefaultFilename: String
  }

  private struct Time: Decodable {
    let startUtc: [String]
  }

  private struct Event: Decodable {
    let folder: String
    let timestamp: String?
    let reason: String?
  }

  private struct RangeCases: Decodable {
    let fps: Double
    let cases: [RangeCase]
  }

  private struct RangeCase: Decodable {
    let name: String
    let sets: [LengthOfSet]
    let timelineRange: [Double]
    let appSelected: [Stretch]
    let appFrames: Int
  }

  private struct LengthOfSet: Decodable {
    let timestamp: String
    let duration: Double
  }

  private struct GridCases: Decodable {
    let cases: [GridCase]
  }

  private struct GridCase: Decodable {
    let name: String
    let sets: [SizesOfSet]
    let timelineRange: [Double]
    let kind: String
    let canvas: [Double]
    let cells: [String: [Double]]
  }

  private struct SizesOfSet: Decodable {
    let timestamp: String
    let sizes: [String: [Double]]
  }

  /// `[timestamp, first second, last second]`
  private struct Stretch: Decodable, Equatable {
    let timestamp: String
    let start: Double
    let end: Double

    init(timestamp: String, start: Double, end: Double) {
      self.timestamp = timestamp
      self.start = start
      self.end = end
    }

    init(from decoder: Decoder) throws {
      var values = try decoder.unkeyedContainer()
      timestamp = try values.decode(String.self)
      start = try values.decode(Double.self)
      end = try values.decode(Double.self)
    }
  }

  private static let fixtures = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("fixtures/domain", isDirectory: true)

  private static let policies: [(name: String, policy: DuplicateClipPolicy)] = [
    ("merge-by-time", .mergeByTime), ("prefer-newest", .preferNewest), ("keep-all", .keepAll)
  ]

  private func decoder() -> JSONDecoder {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return decoder
  }

  /// Runs `body` with every case and the folder its files were written to.
  private func forEachCase(_ body: (Case, URL) throws -> Void) throws {
    let urls = try FileManager.default.contentsOfDirectory(
      at: Self.fixtures.appendingPathComponent("cases", isDirectory: true), includingPropertiesForKeys: nil
    ).filter { $0.pathExtension == "json" }
    #expect(urls.count >= 4)
    for url in urls {
      let item = try decoder().decode(Case.self, from: Data(contentsOf: url))
      let root = try TemporaryDirectory.make()
      defer { try? root.remove() }
      for file in item.files {
        let target = root.url.appendingPathComponent(file.path)
        try makeFolder(for: target)
        try Data("fixture".utf8).write(to: target)
        if let mtime = file.mtime {
          try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: mtime)], ofItemAtPath: target.path
          )
        }
      }
      for event in item.eventFiles ?? [] {
        let target = root.url.appendingPathComponent(event.path)
        try makeFolder(for: target)
        try JSONEncoder().encode(event.content).write(to: target)
      }
      try body(item, root.url)
    }
  }

  private func makeFolder(for file: URL) throws {
    try FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true
    )
  }

  private func zone(of item: Case) throws -> TimeZone {
    guard let name = item.timeZone else { return .current }
    return try #require(TimeZone(identifier: name))
  }

  /// Scans the case. The lengths come from the case, because its files hold no media.
  private func scan(_ item: Case, at root: URL, policy: DuplicateClipPolicy) throws -> ClipIndex {
    var probes: [String: ClipAssetProbe] = [:]
    for file in item.files {
      probes[root.appendingPathComponent(file.path).standardizedFileURL.path] = ClipAssetProbe(
        duration: file.duration ?? 60,
        naturalSize: CGSize(width: 1280, height: 960),
        frameRate: 36.027,
        codec: .hevc,
        isReadable: file.readable ?? true
      )
    }
    let answers = probes
    return try ClipIndexer.index(
      inputURLs: [root],
      duplicatePolicy: policy,
      timeZone: try zone(of: item),
      probe: { answers[$0.standardizedFileURL.path] ?? .unreadable },
      progress: { _ in }
    )
  }

  @Test func scansMatchForEveryDuplicatePolicy() throws {
    try forEachCase { item, root in
      for (name, policy) in Self.policies {
        let index = try scan(item, at: root, policy: policy)
        let manifest = index.domainScanManifest(relativeTo: root)
        let actual = Scan(
          clipSetCount: manifest.clipSetCount,
          duplicateFileCount: manifest.duplicateFileCount,
          duplicateTimestampCount: manifest.duplicateTimestampCount,
          damagedCopyCount: index.notes.damagedCopyCount,
          unreadableItemCount: index.notes.unreadableItems.count,
          rejectedNameCount: index.notes.rejectedNameCount,
          repeatedTimeCount: index.notes.repeatedTimeSetIDs.count,
          skippedTimeCount: index.notes.skippedTimeCount,
          cameras: manifest.cameras,
          clipSets: manifest.clipSets.map {
            ScannedSet(timestamp: $0.timestamp, startTime: $0.startTime, cameras: $0.cameras, files: $0.files)
          }
        )
        #expect(actual == item.expectedScan[name], "\(item.name), \(name)")
      }
    }
  }

  @Test func clipSetsStartAtTheSameInstants() throws {
    var checked = 0
    try forEachCase { item, root in
      guard let expected = item.expectedTime else { return }
      checked += 1
      let formatter = ISO8601DateFormatter()
      let starts = try scan(item, at: root, policy: .mergeByTime).sets.map { formatter.string(from: $0.date) }
      #expect(starts == expected.startUtc, "\(item.name)")
    }
    #expect(checked >= 3)
  }

  /// The whole timeline, selected through the store that the export uses.
  @Test func selectingEverythingGivesTheSameClipSets() throws {
    try forEachCase { item, root in
      for (name, policy) in Self.policies {
        let index = try scan(item, at: root, policy: policy)
        let scanned = index.domainScanManifest(relativeTo: root).clipSets
        let byID = Dictionary(uniqueKeysWithValues: zip(index.sets.map(\.id), zip(index.sets, scanned)))
        var store = TimelineStore()
        store.load(sets: index.sets)
        store.setFullRange()
        let selected = try store.selectedIntervals.map { interval -> SelectedSet in
          let (set, manifest) = try #require(byID[interval.clipID])
          return SelectedSet(
            timestamp: set.timestamp,
            startTime: manifest.startTime,
            duration: rounded(set.duration),
            trimStart: rounded(interval.localStart),
            trimEnd: rounded(interval.localEnd),
            renderedDuration: rounded(interval.duration),
            cameras: manifest.cameras,
            files: manifest.files
          )
        }
        let actual = Selection(
          clipSetCount: selected.count,
          renderedDuration: rounded(selected.reduce(0) { $0 + $1.renderedDuration }),
          clipSets: selected
        )
        #expect(actual == item.expectedSelection[name], "\(item.name), \(name)")
      }
    }
  }

  @Test func requestedRangesSelectTheExpectedStretches() throws {
    let url = Self.fixtures.appendingPathComponent("selection.json")
    let ranges = try decoder().decode(RangeCases.self, from: Data(contentsOf: url))
    let wallTimes = ClipClock.wallTimeParser()
    for item in ranges.cases {
      let sets = try item.sets.map {
        ClipSet(
          timestamp: $0.timestamp, date: try #require(wallTimes.date(from: $0.timestamp)),
          duration: $0.duration, files: [:]
        )
      }
      var store = TimelineStore()
      store.load(sets: sets)
      store.setTrimRange(startSeconds: item.timelineRange[0], endSeconds: item.timelineRange[1])
      let actual = store.selectedIntervals.map {
        Stretch(timestamp: $0.clipID, start: rounded($0.localStart), end: rounded($0.localEnd))
      }
      #expect(actual == item.appSelected, "\(item.name)")
      let seconds = SelectedClipInterval.totalDuration(store.selectedIntervals)
      #expect(ExportFrameCount.frames(seconds: seconds, fps: ranges.fps) == item.appFrames, "\(item.name)")
    }
  }

  /// A range of the timeline, planned the way the export button does it.
  @Test func theGridFollowsTheSelectedClipSets() throws {
    let url = Self.fixtures.appendingPathComponent("selected_grid.json")
    let grids = try decoder().decode(GridCases.self, from: Data(contentsOf: url))
    let wallTimes = ClipClock.wallTimeParser()
    for item in grids.cases {
      let sets = try item.sets.map { set -> ClipSet in
        var files: [Camera: URL] = [:]
        var sizes: [Camera: CGSize] = [:]
        for (name, size) in set.sizes {
          let camera = try #require(Camera(rawValue: name))
          files[camera] = URL(fileURLWithPath: "/tmp/\(set.timestamp)-\(name).mp4")
          sizes[camera] = CGSize(width: size[0], height: size[1])
        }
        return ClipSet(
          timestamp: set.timestamp, date: try #require(wallTimes.date(from: set.timestamp)),
          duration: 60, files: files, naturalSizes: sizes
        )
      }
      var store = TimelineStore()
      store.load(sets: sets)
      store.setTrimRange(startSeconds: item.timelineRange[0], endSeconds: item.timelineRange[1])
      let request = try #require(ExportStore().makeRequest(
        sets: store.selectedSetsForExport,
        chosenURL: URL(fileURLWithPath: "/tmp/grid.mp4"),
        preset: .maxQualityHEVC,
        enabledCameras: Set(sets.flatMap { $0.files.keys }),
        trimStartSeconds: store.trimStartSeconds,
        trimEndSeconds: store.trimEndSeconds,
        trimStartDate: store.trimStartDate,
        trimEndDate: store.trimEndDate,
        intervals: store.selectedIntervals,
        selectedRangeText: "range",
        partialClipCount: 0
      ))
      let plan = try ExportPlan(request: request)
      #expect((plan.useSixCam ? "6up" : "4up") == item.kind, "\(item.name)")
      #expect([Double(plan.canvasSize.width), Double(plan.canvasSize.height)] == item.canvas, "\(item.name)")
      var cells: [String: [Double]] = [:]
      for (camera, bounds) in plan.boundsByCamera {
        // The plan counts from the lower left corner.
        let top = plan.canvasSize.height - bounds.maxY
        cells[camera.rawValue] = [bounds.minX, top, bounds.width, bounds.height].map { Double($0) }
      }
      #expect(cells == item.cells, "\(item.name)")
    }
  }

  @Test func defaultExportNameAndSuffixMatch() throws {
    let exportStore = ExportStore()
    try forEachCase { item, root in
      // The name uses the zone of this computer, so a case in another zone does not apply.
      guard item.timeZone == nil else { return }
      let index = try scan(item, at: root, policy: .mergeByTime)
      var store = TimelineStore()
      store.load(sets: index.sets)
      store.setFullRange()
      let name = exportStore.defaultFilename(
        sets: index.sets, preset: .maxQualityHEVC,
        trimStartDate: store.trimStartDate, trimEndDate: store.trimEndDate
      )
      #expect(name == item.expectedOutput.appDefaultFilename, "\(item.name)")

      let folder = try TemporaryDirectory.make()
      defer { try? folder.remove() }
      let stem = (name as NSString).deletingPathExtension
      for expected in ["\(stem).mp4", "\(stem)-2.mp4", "\(stem)-3.mp4"] {
        let output = exportStore.resolvedOutputURL(
          chosenURL: folder.url, preferredFilename: name, preset: .maxQualityHEVC
        )
        #expect(output.lastPathComponent == expected)
        try Data().write(to: output)
      }
    }
  }

  @Test func recordedEventsMatch() throws {
    var checked = 0
    try forEachCase { item, root in
      guard let expected = item.expectedEvents else { return }
      checked += 1
      let index = try scan(item, at: root, policy: .mergeByTime)
      let events = index.events
      let formatter = DateFormatter()
      formatter.locale = Locale(identifier: "en_US_POSIX")
      formatter.timeZone = index.timeZone
      formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
      for event in expected {
        let folder = root.appendingPathComponent(event.folder).standardizedFileURL.path
        let actual = try #require(events.first { $0.folderURL?.standardizedFileURL.path == folder })
        #expect(actual.reason == event.reason)
        #expect((actual.hasRecordedTrigger ? formatter.string(from: actual.timestamp) : nil) == event.timestamp)
      }
      #expect(events.filter(\.hasRecordedTrigger).count == expected.filter { $0.timestamp != nil }.count)
    }
    #expect(checked >= 1)
  }

  private func rounded(_ value: Double) -> Double {
    (value * 1_000_000).rounded() / 1_000_000
  }
}
