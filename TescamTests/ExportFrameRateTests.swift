import Foundation
import Testing
@testable import Tescam

/// Export frame-rate selection (#39), pinned by the fixture shared with the CLI.
struct ExportFrameRateTests {
  private struct Fixture: Decodable {
    struct Expected: Decodable {
      let fps: Double
      let source: String
      let mixed: Bool
      let acceptedRates: [Double]
      let ignoredSources: Int

      enum CodingKeys: String, CodingKey {
        case fps, source, mixed
        case acceptedRates = "accepted_rates"
        case ignoredSources = "ignored_sources"
      }
    }

    struct Case: Decodable {
      let name: String
      let rates: [Double?]
      let expected: Expected
    }

    let defaultFps: Double
    let minFps: Double
    let maxFps: Double
    let cases: [Case]

    enum CodingKeys: String, CodingKey {
      case defaultFps = "default_fps"
      case minFps = "min_fps"
      case maxFps = "max_fps"
      case cases
    }
  }

  private func loadFixture() throws -> Fixture {
    let url = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .appendingPathComponent("fixtures", isDirectory: true)
      .appendingPathComponent("domain", isDirectory: true)
      .appendingPathComponent("frame_rate.json")
    return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
  }

  @Test func constantsMatchTheSharedFixture() throws {
    let fixture = try loadFixture()
    #expect(ExportFrameRate.defaultFPS == fixture.defaultFps)
    #expect(ExportFrameRate.minimum == fixture.minFps)
    #expect(ExportFrameRate.maximum == fixture.maxFps)
  }

  @Test func sharedFixtureCasesResolveIdenticallyToTheCLI() throws {
    let fixture = try loadFixture()
    #expect(fixture.cases.count >= 8)
    for item in fixture.cases {
      let resolved = ExportFrameRate.resolve(item.rates)
      #expect(resolved.fps == item.expected.fps, "\(item.name): fps")
      #expect(resolved.isDefault == (item.expected.source == "default"), "\(item.name): source")
      #expect(resolved.isMixed == item.expected.mixed, "\(item.name): mixed")
      #expect(resolved.acceptedRates == item.expected.acceptedRates, "\(item.name): accepted rates")
      #expect(resolved.ignoredSources == item.expected.ignoredSources, "\(item.name): ignored")
    }
  }

  /// The command line gives every part at least one frame; the app has no parts.
  @Test func theMovieLengthOfShortStretchesMatchesTheSharedCases() throws {
    struct Lengths: Decodable {
      struct Case: Decodable {
        let name: String
        let fps: Double
        let seconds: [Double]
        let appFrames: Int
      }
      let cases: [Case]
    }
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    let url = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .appendingPathComponent("fixtures/domain/part_frames.json")
    let lengths = try decoder.decode(Lengths.self, from: Data(contentsOf: url))
    #expect(!lengths.cases.isEmpty)
    for item in lengths.cases {
      let frames = ExportFrameCount.frames(seconds: item.seconds.reduce(0, +), fps: item.fps)
      #expect(frames == item.appFrames, "\(item.name)")
    }
  }

  @Test func missingRateNoLongerFallsBackTo30() {
    #expect(ExportFrameRate.resolve([nil]).fps == 36.027)
    #expect(ExportFrameRate.resolve([]).fps == 36.027)
  }

  @Test func singlePrecisionMetadataRoundsToTheNominalRate() {
    // AVAssetTrack.nominalFrameRate is a Float.
    #expect(ExportFrameRate.resolve([Double(Float(36.027))]).fps == 36.027)
    #expect(ExportFrameRate.resolve([Double(Float(29.97003))]).fps == 29.97)
    #expect(ExportFrameRate.resolve([Double(Float(24))]).fps == 24)
  }

  @Test func nonFiniteRatesAreIgnored() {
    let resolved = ExportFrameRate.resolve([.nan, .infinity, 30])
    #expect(resolved.fps == 30)
    #expect(resolved.ignoredSources == 2)
  }

  @Test func mixedRatesAreSummarised() {
    let resolved = ExportFrameRate.resolve([24, 36.027])
    #expect(resolved.isMixed)
    #expect(resolved.summary.contains("24.000"))
    #expect(resolved.summary.contains("36.027"))
  }
}
