import CoreGraphics
import Foundation
import Testing
@testable import Tescam

/// Files that leave the app unchanged: copies of the recordings and a single picture.
struct OriginalClipsTests {
  private let start = Date(timeIntervalSince1970: 1_700_000_000)

  private func write(_ text: String, to path: String, in root: URL) throws -> URL {
    let url = root.appendingPathComponent(path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
    return url
  }

  private func set(_ id: String, _ files: [Camera: URL]) -> ClipSet {
    ClipSet(timestamp: id, date: start, duration: 60, files: files)
  }

  /// Two event folders of one drive, and the names both use.
  private func drive(in root: URL) throws -> (source: URL, sets: [ClipSet]) {
    let source = root.appendingPathComponent("drive", isDirectory: true)
    let sets = try ["SavedClips/one", "SentryClips/two"].map { event in
      _ = try write("event of \(event)", to: "\(event)/event.json", in: source)
      return set(event, [
        .front: try write("front of \(event)", to: "\(event)/minute-front.mp4", in: source),
        .back: try write("back of \(event)", to: "\(event)/minute-back.mp4", in: source)
      ])
    }
    return (source, sets)
  }

  private func text(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }

  @Test func everyCameraAndEventFileIsCopiedToItsOwnPlace() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let (source, sets) = try drive(in: root.url)
    let files = OriginalClips.files(of: sets, sources: [source])
    let target = try OriginalClips.makeFolder(named: "copies", in: root.url)

    var reported: [Int] = []
    #expect(try OriginalClips.copy(files, to: target, onFile: { reported.append($0) }).isEmpty)

    #expect(reported == Array(1...6))
    for event in ["SavedClips/one", "SentryClips/two"] {
      #expect(text(target.appendingPathComponent("drive/\(event)/minute-front.mp4")) == "front of \(event)")
      #expect(text(target.appendingPathComponent("drive/\(event)/minute-back.mp4")) == "back of \(event)")
      #expect(text(target.appendingPathComponent("drive/\(event)/event.json")) == "event of \(event)")
      #expect(text(source.appendingPathComponent("\(event)/minute-front.mp4")) == "front of \(event)")
    }
  }

  @Test func sourcesWithTheSameNameDoNotMeet() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let first = try write("first", to: "a/drive/minute-front.mp4", in: root.url)
    let second = try write("second", to: "b/drive/minute-front.mp4", in: root.url)
    let files = OriginalClips.files(
      of: [set("1", [.front: first]), set("2", [.front: second])],
      sources: [first.deletingLastPathComponent(), second.deletingLastPathComponent()]
    )
    #expect(files.map(\.relativePath) == ["drive/minute-front.mp4", "drive 2/minute-front.mp4"])
  }

  @Test func anExistingFileIsKeptAndAFailureDoesNotStopTheOthers() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let (source, sets) = try drive(in: root.url)
    let files = OriginalClips.files(of: sets, sources: [source])
    let target = root.url.appendingPathComponent("copies", isDirectory: true)
    let existing = try write("mine", to: files[0].relativePath, in: target)
    try FileManager.default.removeItem(at: files[1].source)

    let failed = try OriginalClips.copy(files, to: target)
    #expect(failed == Array(files.prefix(2)))
    #expect(text(existing) == "mine")
    for file in files.dropFirst(2) {
      #expect(text(target.appendingPathComponent(file.relativePath)) == text(file.source))
    }
    // Nothing unfinished is left under any name.
    let left = FileManager.default.enumerator(at: target, includingPropertiesForKeys: nil)?.compactMap { ($0 as? URL)?.pathExtension } ?? []
    #expect(!left.contains("partial"))
  }

  @Test func aTakenFolderNameGetsANumberAndTheRecordingsAreRefused() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let (source, _) = try drive(in: root.url)
    // Until every file is there the name says so, and no folder takes the place of another.
    let first = try OriginalClips.makeFolder(named: "copies", in: root.url)
    let second = try OriginalClips.makeFolder(named: "copies", in: root.url)
    #expect([first, second].map(\.lastPathComponent) == ["copies_incomplete", "copies_incomplete-2"])
    #expect(try OriginalClips.finish(first, as: "copies").lastPathComponent == "copies")
    #expect(try OriginalClips.finish(second, as: "copies").lastPathComponent == "copies-2")
    #expect(!FileManager.default.fileExists(atPath: first.path))
    #expect(OriginalClips.isInside(source.appendingPathComponent("SavedClips"), sources: [source]))
    #expect(!OriginalClips.isInside(root.url, sources: [source]))
    // A clip opened by itself: its folder counts for a picture that would replace a file.
    let clip = source.appendingPathComponent("SavedClips/one/minute-front.mp4")
    #expect(!OriginalClips.isInside(clip.deletingLastPathComponent(), sources: [clip]))
    #expect(OriginalClips.isInside(clip.deletingLastPathComponent(), sources: OriginalClips.folders(of: [clip])))
  }

  // MARK: Picture

  @Test @MainActor func aPictureHasTheRecordedSizeTimeAndCamera() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let clip = root.url.appendingPathComponent("front.mov")
    let size = CGSize(width: 1280, height: 960)
    try await makeVideo(at: clip, duration: 2, size: size, fill: 90)

    let picture = try await CameraPicture.read(from: clip, at: 1.5, frameRate: nil, duration: 2)
    #expect(picture.image.width == 1280 && picture.image.height == 960)
    #expect(picture.seconds <= 1.55 && picture.seconds > 1)

    let url = root.url.appendingPathComponent("picture.png")
    try CameraPicture.writePNG(picture.image, to: url)
    #expect(try Data(contentsOf: url).starts(with: [0x89, 0x50, 0x4E, 0x47]))

    let zone = try #require(TimeZone(secondsFromGMT: 3600))
    #expect(ExportStore().pictureFilename(camera: .left_pillar, date: start, timeZone: zone)
      == "tescam_2023-11-14_23-13-20_left-pillar.png")
  }
}
