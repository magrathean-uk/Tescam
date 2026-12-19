import Foundation
import Testing
@testable import Tescam

/// Poster and report publication, and the cancel flag shared between threads (#28).
struct ExportSidecarAndFlagTests {
  @Test func sidecarIsWrittenThroughATempFileAndLeavesNothingBehind() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let target = root.url.appendingPathComponent("clip.report.pdf")
    var seenTemp: URL?
    try ExportSidecarFile.write(to: target) { temp in
      seenTemp = temp
      #expect(temp != target)
      try Data("new".utf8).write(to: temp)
    }
    #expect(try Data(contentsOf: target) == Data("new".utf8))
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.url.path) == ["clip.report.pdf"])
    #expect(seenTemp.map { !FileManager.default.fileExists(atPath: $0.path) } == true)
  }

  @Test func sidecarRefusesToReplaceAnEarlierRunsFile() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let target = root.url.appendingPathComponent("clip.poster.png")
    try Data("earlier".utf8).write(to: target)
    var bodyRan = false
    #expect(throws: ExportSidecarFile.Conflict.self) {
      try ExportSidecarFile.write(to: target) { _ in bodyRan = true }
    }
    #expect(!bodyRan)
    #expect(try Data(contentsOf: target) == Data("earlier".utf8))
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.url.path) == ["clip.poster.png"])
  }

  @Test func sidecarLosingTheRaceDoesNotReplaceAndCleansUp() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let target = root.url.appendingPathComponent("clip.poster.png")
    // The name appears while the body is still writing.
    #expect(throws: ExportSidecarFile.Conflict.self) {
      try ExportSidecarFile.write(to: target) { temp in
        try Data("late".utf8).write(to: temp)
        try Data("other".utf8).write(to: target)
      }
    }
    #expect(try Data(contentsOf: target) == Data("other".utf8))
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.url.path) == ["clip.poster.png"])
  }

  @Test func failedSidecarWriteLeavesNoTruncatedFile() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let target = root.url.appendingPathComponent("clip.report.pdf")
    struct Boom: Error {}
    #expect(throws: Boom.self) {
      try ExportSidecarFile.write(to: target) { temp in
        try Data("half".utf8).write(to: temp)
        throw Boom()
      }
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.url.path).isEmpty)
  }

  @Test func atomicFlagSurvivesConcurrentWritersAndReaders() async {
    let flag = AtomicFlag()
    #expect(!flag.value)
    await withTaskGroup(of: Void.self) { group in
      for i in 0..<8 {
        group.addTask {
          for _ in 0..<2_000 { if i == 0 { flag.value = true } else { _ = flag.value } }
        }
      }
    }
    #expect(flag.value)
    flag.value = false
    #expect(!flag.value)
  }
}
