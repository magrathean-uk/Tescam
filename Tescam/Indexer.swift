import Foundation
import AVFoundation
import CoreGraphics

enum ClipIndexError: Error {
  case noClipsFound
  /// No clip set can be made, but these items could not be read and may hold recordings.
  case noReadableClips(unreadable: [UnreadableSourceItem])
  /// No clip set can be made, and `count` recordings are encrypted. `isPartial` when
  /// something could not be read, so there may be other recordings.
  case onlyEncryptedClips(count: Int, isPartial: Bool)
}

final class ClipIndexer {
  nonisolated private static let regex: NSRegularExpression = {
    // Accept broad camera tokens and normalize them in code to avoid dropping clips
    // from slightly different Tesla naming variants.
    let pattern = "^(\\d{4}-\\d{2}-\\d{2}_\\d{2}-\\d{2}-\\d{2})-([A-Za-z0-9_-]+)\\.(mp4|mov)$"
    return try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
  }()

  /// `probe` replaces the reading of each clip's media (tests).
  static nonisolated func index(
    inputURLs: [URL],
    timeZone: TimeZone = .current,
    phase: (@Sendable (ScanProgress) -> Void)? = nil,
    clipDetails: ClipDetailsCache? = nil,
    isCancelled: @escaping @Sendable () -> Bool = { false },
    probe: (@Sendable (URL) -> ClipAssetProbe)? = nil
  ) throws -> ClipIndex {
    try measure("clip_index_full") {
      let fm = FileManager.default
      // Discovery, probing and matching are reported separately and coalesced, so a
      // large folder shows movement through the slow probe rather than a stuck count.
      let reporter = phase.map { ScanProgressReporter(isCancelled: isCancelled, sink: $0) }
      var discovered = 0
      let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .nameKey, .isHiddenKey]

      var notes = ScanNotes()
      var metadataCache: [String: ClipAssetProbe] = [:]

      let normalizedInputs = normalizeInputs(inputURLs)
      guard !normalizedInputs.isEmpty else {
        throw ClipIndexError.noClipsFound
      }

      // Pass 1: enumerate every candidate file in a deterministic order
      // (per input, path-sorted within a directory) WITHOUT probing media.
      var orderedURLs: [URL] = []
      // One input can lie inside another. A file counts once.
      var listedPaths = Set<String>()
      for input in normalizedInputs {
        let values: URLResourceValues
        do {
          values = try input.resourceValues(forKeys: Set(keys))
        } catch {
          notes.unreadableItems.append(UnreadableSourceItem(
            url: input, isFolder: input.hasDirectoryPath, reason: error.localizedDescription
          ))
          continue
        }

        if values.isDirectory == true {
          var unreadable: [UnreadableSourceItem] = []
          guard let enumerator = fm.enumerator(
            at: input,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles],
            errorHandler: { url, error in
              if !hasHiddenPathComponent(url, relativeTo: input) {
                let isFolder = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? url.hasDirectoryPath
                unreadable.append(UnreadableSourceItem(url: url, isFolder: isFolder, reason: error.localizedDescription))
              }
              return true  // the rest of the folder is still worth reading
            }
          ) else {
            notes.unreadableItems.append(UnreadableSourceItem(
              url: input, isFolder: true, reason: "The folder could not be opened."
            ))
            continue
          }

          var fileURLs: [URL] = []
          while let item = enumerator.nextObject() as? URL {
            if isCancelled() { throw CancellationError() }
            let fileURL = item.standardizedFileURL
            var resourceValues: URLResourceValues?
            var readError: Error?
            do {
              resourceValues = try fileURL.resourceValues(forKeys: Set(keys))
            } catch {
              readError = error
            }

            if hasHiddenPathComponent(fileURL, relativeTo: input) {
              if resourceValues?.isDirectory == true {
                enumerator.skipDescendants()
              }
              continue
            }

            if let readError {
              unreadable.append(UnreadableSourceItem(
                url: fileURL, isFolder: item.hasDirectoryPath, reason: readError.localizedDescription
              ))
              continue
            }

            if resourceValues?.isSymbolicLink == true {
              if resourceValues?.isDirectory == true {
                enumerator.skipDescendants()
              }
              continue
            }

            if resourceValues?.isDirectory == true {
              continue
            }

            guard resourceValues?.isRegularFile == true, listedPaths.insert(fileURL.path).inserted else {
              continue
            }

            fileURLs.append(fileURL)
            discovered += 1
            if discovered % 100 == 0 {
              reporter?.report(ScanProgress(phase: .discovering, completed: discovered, total: nil))
            }
          }

          fileURLs.sort(by: ClipCopyRule.precedes)
          orderedURLs.append(contentsOf: fileURLs)
          notes.unreadableItems.append(contentsOf: unreadable)
        } else {
          if values.isSymbolicLink == true || values.isRegularFile != true {
            continue
          }
          if listedPaths.insert(input.path).inserted {
            orderedURLs.append(input)
          }
        }
      }

      // Encrypted clips are taken out before the names are judged, so that they are
      // never clip sets, duplicates or rejected names.
      var openURLs: [URL] = []
      openURLs.reserveCapacity(orderedURLs.count)
      for url in orderedURLs {
        if isCancelled() { throw CancellationError() }
        if isEncryptedClip(url) {
          notes.encryptedClipCount += 1
        } else {
          openURLs.append(url)
        }
      }

      // Pass 2: probe the actual clips' media metadata concurrently. This is
      // the cold-scan bottleneck on large dumps; parallelizing it is the win.
      let wallTimes = ClipClock.wallTimeParser()
      var clips: [NamedClip] = []
      for url in openURLs {
        if isCancelled() { throw CancellationError() }
        guard let name = recordingName(in: url.lastPathComponent) else { continue }
        if let camera = name.camera, let wall = wallTimes.date(from: name.timestamp) {
          clips.append(NamedClip(url: url, timestamp: name.timestamp, wall: wall, camera: camera))
        } else {
          notes.rejectedNameCount += 1
        }
      }
      let clipURLs = clips.map(\.url)
      reporter?.report(ScanProgress(phase: .probing, completed: 0, total: clipURLs.count))
      prewarmMetadata(
        clipURLs, cache: &metadataCache, clipDetails: clipDetails, isCancelled: isCancelled, using: probe
      ) { done in
        reporter?.report(ScanProgress(phase: .probing, completed: done, total: clipURLs.count))
      }
      if isCancelled() { throw CancellationError() }

      // Pass 3: build the index in deterministic order from the probed clips,
      // so this pass does no blocking media I/O.
      let zoneClock = ClipClock(timeZone: timeZone)
      let clock = ClipClock.thatNamed(clips.map(\.wall), timeZone: timeZone)
      var groups: [ClipSetKey: [NamedClip]] = [:]
      var recordings: [(file: URL, setID: String)] = []
      recordings.reserveCapacity(clips.count)
      for (clip, key) in zip(clips, clipSetKeys(for: clips, clock: clock)) {
        groups[key, default: []].append(clip)
        recordings.append((clip.url, key.setID))
      }
      var sets: [ClipSet] = []
      sets.reserveCapacity(groups.count)
      var duplicateFileCount = 0
      var duplicateTimestampCount = 0
      var scanned = 0
      for (key, members) in groups {
        if isCancelled() { throw CancellationError() }
        reporter?.report(ScanProgress(phase: .matching, completed: scanned, total: clips.count))
        let set = clipSet(for: key, clips: members, probes: metadataCache, notes: &notes)
        sets.append(set)
        let extraCopies = members.count - Set(members.map(\.camera)).count
        duplicateFileCount += extraCopies
        if extraCopies > 0 { duplicateTimestampCount += 1 }
        if key.isRepeated { notes.repeatedTimeSetIDs.insert(set.id) }
        if zoneClock.isSkipped(members[0].wall) { notes.skippedTimeCount += 1 }
        scanned += members.count
      }
      reporter?.report(ScanProgress(phase: .matching, completed: clips.count, total: clips.count))
      if isCancelled() { throw CancellationError() }

      sets.sort { lhs, rhs in
        if lhs.date == rhs.date {
          if lhs.timestamp == rhs.timestamp {
            let lhsPaths = lhs.files.values.sorted(by: ClipCopyRule.precedes)
            let rhsPaths = rhs.files.values.sorted(by: ClipCopyRule.precedes)
            if lhsPaths == rhsPaths {
              return lhs.id < rhs.id
            }
            return lhsPaths.lexicographicallyPrecedes(rhsPaths, by: ClipCopyRule.precedes)
          }
          return lhs.timestamp < rhs.timestamp
        }
        return lhs.date < rhs.date
      }

      guard let first = sets.first, let last = sets.last else {
        if notes.encryptedClipCount > 0 {
          throw ClipIndexError.onlyEncryptedClips(
            count: notes.encryptedClipCount, isPartial: !notes.unreadableItems.isEmpty
          )
        }
        if !notes.unreadableItems.isEmpty {
          throw ClipIndexError.noReadableClips(unreadable: notes.unreadableItems)
        }
        throw ClipIndexError.noClipsFound
      }

      let maxEnd = sets.map(\.endDate).max() ?? last.endDate
      let totalDuration = max(0.1, maxEnd.timeIntervalSince(first.date))

      let camerasFound = Set(clips.map(\.camera))
      return ClipIndex(
        sets: sets,
        minDate: first.date,
        maxDate: maxEnd,
        totalDuration: totalDuration,
        camerasFound: camerasFound,
        layoutProfile: detectLayoutProfile(camerasFound: camerasFound),
        duplicateSummary: DuplicateResolutionSummary(
          duplicateFileCount: duplicateFileCount,
          duplicateTimestampCount: duplicateTimestampCount,
          overlapSeconds: overlapSeconds(in: sets)
        ),
        timeZone: clock.timeZone,
        events: TelemetryProcessor.buildEventSummaries(recordings: recordings, sets: sets, timeZone: clock.timeZone),
        notes: notes
      )
    }
  }

  private static nonisolated func measure<T>(_ name: String, _ work: () throws -> T) rethrows -> T {
    #if DEBUG
    let start = ContinuousClock.now
    defer {
      let elapsed = start.duration(to: .now)
      NSLog("[perf] %@ took %@", name, String(describing: elapsed))
    }
    #endif
    return try work()
  }

  private static nonisolated func normalizeInputs(_ inputs: [URL]) -> [URL] {
    var seen = Set<String>()
    var out: [URL] = []
    out.reserveCapacity(inputs.count)
    for raw in inputs {
      let url = raw.standardizedFileURL
      let key = url.path
      if seen.contains(key) { continue }
      seen.insert(key)
      out.append(url)
    }
    return out
  }

  private static nonisolated func hasHiddenPathComponent(_ url: URL, relativeTo root: URL) -> Bool {
    let rootPath = root.standardizedFileURL.path
    let filePath = url.standardizedFileURL.path
    let relativePath: String
    if filePath.hasPrefix(rootPath) {
      relativePath = String(filePath.dropFirst(rootPath.count))
    } else {
      relativePath = filePath
    }
    return relativePath.split(separator: "/").contains { $0.hasPrefix(".") }
  }

  /// The clip set each clip belongs to. In a repeated hour the file dates tell the two
  /// passes apart; a clip whose date proves nothing joins the pass that the other
  /// files of its timestamp prove, or else the second.
  private static nonisolated func clipSetKeys(for clips: [NamedClip], clock: ClipClock) -> [ClipSetKey] {
    var proven: [String: Set<ClipClock.Pass>] = [:]
    let passes = clips.map { clip -> ClipClock.Pass? in
      guard case .repeated(let first, let second) = clock.reading(of: clip.wall) else { return nil }
      let changed = try? FileManager.default.attributesOfItem(atPath: clip.url.path)[.modificationDate] as? Date
      let pass = ClipClock.pass(changed: changed, first: first, second: second)
      if let pass { proven[clip.timestamp, default: []].insert(pass) }
      return pass
    }
    return zip(clips, passes).map { clip, pass in
      switch clock.reading(of: clip.wall) {
      case .once(let date), .skipped(let date):
        return ClipSetKey(timestamp: clip.timestamp, date: date, isRepeated: false, isFirstPass: false)
      case .repeated(let first, let second):
        let others = proven[clip.timestamp, default: []]
        let isFirst = pass.map { $0 == .first } ?? (others.contains(.first) && !others.contains(.second))
        return ClipSetKey(
          timestamp: clip.timestamp, date: isFirst ? first : second, isRepeated: true, isFirstPass: isFirst
        )
      }
    }
  }

  /// The clip set that the clips of one timestamp make, with the best copy of each camera.
  private static nonisolated func clipSet(
    for key: ClipSetKey,
    clips: [NamedClip],
    probes: [String: ClipAssetProbe],
    notes: inout ScanNotes
  ) -> ClipSet {
    var main = IndexedClipSetBuilder(id: key.setID, timestamp: key.timestamp, date: key.date)
    for (camera, members) in Dictionary(grouping: clips, by: \.camera) {
      let copies = members.map { (url: $0.url, probe: probes[$0.url.path] ?? .unreadable) }
      let chosen = copies[ClipCopyRule.preferredIndex(of: copies)]
      if chosen.probe.hasUsableLength { notes.damagedCopyCount += copies.filter { !$0.probe.hasUsableLength }.count }
      main.insert(camera: camera, url: chosen.url, metadata: chosen.probe)
    }
    return main.makeClipSet()
  }

  /// True for every name the camera system gives a clip, also with a camera this app does not know.
  static nonisolated func isRecordingName(_ filename: String) -> Bool {
    regex.firstMatch(in: filename, range: NSRange(filename.startIndex..., in: filename)) != nil
  }

  /// True for a video in a folder named EncryptedClips that does not begin like an
  /// MP4. Newer cars write their encrypted recordings there. A file that does begin
  /// like one may have been decrypted and put there, so it is an ordinary clip.
  /// Only files in such a folder are opened here. As in the CLI, the name of the real
  /// folder counts, not that of a link to it, and hidden files are no recordings.
  static nonisolated func isEncryptedClip(_ url: URL) -> Bool {
    let file = url.standardizedFileURL
    guard ["mp4", "mov"].contains(file.pathExtension.lowercased()),
          !file.lastPathComponent.hasPrefix("."),
          file.deletingLastPathComponent().resolvingSymlinksInPath().pathComponents.contains(where: {
            $0.caseInsensitiveCompare("EncryptedClips") == .orderedSame
          }),
          (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
          let handle = try? FileHandle(forReadingFrom: file) else { return false }
    defer { try? handle.close() }
    // Every ordinary MP4 has `ftyp` in bytes 4 to 7. A read may return less than asked.
    var head = Data()
    do {
      while head.count < 8 {
        guard let more = try handle.read(upToCount: 8 - head.count), !more.isEmpty else { break }
        head.append(more)
      }
    } catch {
      // A file that cannot be read follows the normal rules.
      return false
    }
    return head.count < 8 || !head.dropFirst(4).elementsEqual("ftyp".utf8)
  }

  /// A clip without a usable length does not lengthen its set, whatever it declares: a
  /// file with only sound can be longer than any video. Without any other clip 60 s is assumed.
  static nonisolated func setDuration(_ durations: [Camera: Double], unreadable: Set<Camera>) -> Double {
    durations.filter { !unreadable.contains($0.key) }.values.max() ?? 60.0
  }

  /// The parts of a name for which `isRecordingName` is true, otherwise nil. The camera
  /// is nil when this app does not know it; the time can still be an impossible one.
  private static nonisolated func recordingName(in filename: String) -> (timestamp: String, camera: Camera?)? {
    let name = filename as NSString
    let range = NSRange(location: 0, length: name.length)
    guard let match = regex.firstMatch(in: filename, range: range) else { return nil }
    return (name.substring(with: match.range(at: 1)), normalizeCamera(name.substring(with: match.range(at: 2))))
  }

  private static nonisolated func normalizeCamera(_ raw: String) -> Camera? {
    var token = raw.lowercased().replacingOccurrences(of: "-", with: "_")
    token = token.replacingOccurrences(of: "_+", with: "_", options: .regularExpression)
    token = token.replacingOccurrences(of: "_?\\d+$", with: "", options: .regularExpression)

    if token == "front" || token == "fwd" || token == "forward" {
      return .front
    }
    if token == "back" || token == "rear" || token == "rear_camera" {
      return .back
    }
    if token.contains("left") && token.contains("pillar") {
      return .left_pillar
    }
    if token.contains("right") && token.contains("pillar") {
      return .right_pillar
    }
    if (token.contains("left") && token.contains("repeat")) || token == "left_rear" {
      return .left_repeater
    }
    if (token.contains("right") && token.contains("repeat")) || token == "right_rear" {
      return .right_repeater
    }
    if token == "left" {
      return .left
    }
    if token == "right" {
      return .right
    }

    return Camera(rawValue: token)
  }

  /// Loads one clip's duration + natural size. `ClipLengthRule` says whether the
  /// clip is readable and which length it counts with.
  private static nonisolated func computeMetadata(for fileURL: URL, isCancelled: @Sendable () -> Bool) -> ClipAssetProbe {
    let asset = SourceAsset.open(fileURL, preciseTiming: true)
    let loaded = loadAssetMetadata(for: asset, isCancelled: isCancelled)
    return ClipLengthRule.probe(
      declaredSeconds: CMTimeGetSeconds(loaded.duration),
      videoSeconds: loaded.videoEnd.map(CMTimeGetSeconds),
      naturalSize: loaded.naturalSize,
      frameRate: loaded.frameRate
    )
  }

  /// Probes every supplied clip's metadata concurrently, populating `cache`.
  ///
  /// AVAsset duration/track loading is I/O bound, so probing serially (one
  /// blocking load per file) dominates cold-scan time on large dumps. This
  /// fans the work out across `concurrentPerform`'s libdispatch worker pool;
  /// each `computeMetadata` bridges its own async load via a private
  /// semaphore on a worker thread, distinct from the Swift cooperative pool
  /// that runs the loads — so there is no thread-pool deadlock.
  private static nonisolated func prewarmMetadata(
    _ urls: [URL],
    cache: inout [String: ClipAssetProbe],
    clipDetails: ClipDetailsCache?,
    isCancelled: @Sendable () -> Bool,
    using probe: (@Sendable (URL) -> ClipAssetProbe)?,
    probed progress: @escaping @Sendable (Int) -> Void = { _ in }
  ) {
    var toProbe: [URL] = []
    var seen = Set<String>()
    toProbe.reserveCapacity(urls.count)
    for url in urls {
      let path = url.path
      if cache[path] != nil { continue }
      if let earlier = clipDetails?.probe(for: url) {
        cache[path] = earlier
        continue
      }
      if seen.insert(path).inserted {
        toProbe.append(url)
      }
    }
    let known = cache.count
    // The clips known from an earlier scan are done, which can be all of them.
    progress(known)
    guard !toProbe.isEmpty else {
      return
    }

    guard toProbe.count > 1 else {
      for url in toProbe {
        cache[url.path] = readDetails(of: url, clipDetails: clipDetails, isCancelled: isCancelled, using: probe)
      }
      progress(known + toProbe.count)
      return
    }

    let pending = toProbe
    let results = LockedBox<[String: ClipAssetProbe]>([:])
    DispatchQueue.concurrentPerform(iterations: pending.count) { index in
      if isCancelled() { return }
      let url = pending[index]
      let result = readDetails(of: url, clipDetails: clipDetails, isCancelled: isCancelled, using: probe)
      var done = known
      results.update {
        $0[url.path] = result
        done += $0.count
      }
      // Outside the lock, so a later count can overtake this one; the reporter then drops this one.
      progress(done)
    }
    for (path, result) in results.value {
      cache[path] = result
    }
  }

  /// Opens the clip and keeps what it says for the next scan. The key is taken
  /// first, so a file that grows while it is read counts as changed afterwards.
  private static nonisolated func readDetails(
    of url: URL,
    clipDetails: ClipDetailsCache?,
    isCancelled: @Sendable () -> Bool,
    using probe: (@Sendable (URL) -> ClipAssetProbe)?
  ) -> ClipAssetProbe {
    let key = clipDetails == nil ? nil : ClipDetailsCache.Key(url)
    let details = probe?(url) ?? computeMetadataAwayFromMainThread(for: url, isCancelled: isCancelled)
    if let key { clipDetails?.keep(details, for: key) }
    return details
  }

  private static nonisolated func computeMetadataAwayFromMainThread(
    for fileURL: URL,
    isCancelled: @Sendable () -> Bool = { false }
  ) -> ClipAssetProbe {
    if Thread.isMainThread {
      return DispatchQueue.global(qos: .userInitiated).sync {
        computeMetadata(for: fileURL, isCancelled: isCancelled)
      }
    }
    return computeMetadata(for: fileURL, isCancelled: isCancelled)
  }

  /// How long one clip may take to answer. After that it counts as unreadable, so
  /// a drive that stops answering cannot hold a scan for ever.
  private static nonisolated let probeTimeLimit: DispatchTimeInterval = .seconds(60)

  private static nonisolated func loadAssetMetadata(for asset: AVURLAsset, isCancelled: @Sendable () -> Bool) -> LoadedAssetMetadata {
    let semaphore = DispatchSemaphore(value: 0)
    // Read by the waiting thread, which may have given up by then.
    let result = LockedBox(LoadedAssetMetadata())

    let loading = Task.detached(priority: .userInitiated) {
      defer { semaphore.signal() }
      do {
        async let duration = asset.load(.duration)
        async let tracks = asset.loadTracks(withMediaType: .video)
        var loaded = LoadedAssetMetadata()
        loaded.duration = try await duration
        if let track = try await tracks.first {
          // Pictures kept in another file are not read, so there is nothing to show.
          guard try await track.load(.isSelfContained) else { return }
          let (naturalSize, preferredTransform, frameRate, timeRange) = try await track.load(
            .naturalSize, .preferredTransform, .nominalFrameRate, .timeRange
          )
          loaded.videoEnd = timeRange.end
          if frameRate > 0, Double(frameRate) < ExportFrameRate.minimum,
             let timing = ExportVideoTrack.pictureTiming(of: track) {
            // Without a usable mapping the declared length stands.
            let edits = ((try? await track.load(.segments)) ?? []).lazy.map { segment in
              let mapping = segment.timeMapping
              return ClipLengthRule.Edit(
                isEmpty: segment.isEmpty,
                mediaStart: mapping.source.start.seconds, mediaSeconds: mapping.source.duration.seconds,
                clipStart: mapping.target.start.seconds, clipSeconds: mapping.target.duration.seconds
              )
            }
            if let last = ClipLengthRule.clipTime(ofMedia: timing.last, edits: edits) {
              let declared = loaded.duration.seconds
              let end = ClipLengthRule.endIncludingLastPicture(declared: declared, last: last, usual: timing.usual)
              if end > declared { loaded.duration = CMTime(seconds: end, preferredTimescale: 600_000) }
            }
          }
          loaded.naturalSize = PreviewOrientation.displayedSize(natural: naturalSize, transform: preferredTransform)
          loaded.frameRate = frameRate > 0 ? Double(frameRate) : nil
        }
        result.update { $0 = loaded }
      } catch {
        // The clip stays unreadable.
      }
    }

    let deadline = DispatchTime.now() + probeTimeLimit
    while semaphore.wait(timeout: min(DispatchTime.now() + .milliseconds(250), deadline)) == .timedOut {
      if isCancelled() || DispatchTime.now() >= deadline {
        loading.cancel()
        asset.cancelLoading()
        return LoadedAssetMetadata()
      }
    }
    return result.value
  }

  private static nonisolated func detectLayoutProfile(camerasFound: Set<Camera>) -> CameraLayoutProfile {
    CameraLayoutPlan.detectedProfile(for: camerasFound)
  }

  /// How much of the recorded time was recorded more than once. Neighbours that overlap
  /// by up to a second are ordinary: names hold whole seconds, and a clip lasts a little
  /// longer than its minute.
  static nonisolated func overlapSeconds(in sets: [ClipSet], tolerance: Double = 1) -> Double {
    var total = 0.0
    var coveredEnd = Date.distantPast
    for set in sets.sorted(by: { $0.date < $1.date }) {
      let overlap = min(coveredEnd, set.endDate).timeIntervalSince(set.date)
      if overlap > tolerance { total += overlap }
      coveredEnd = max(coveredEnd, set.endDate)
    }
    return total
  }
}

/// A clip whose name could be read in full.
nonisolated private struct NamedClip {
  let url: URL
  let timestamp: String
  /// The time in the name as if it were UTC.
  let wall: Date
  let camera: Camera
}

/// What the clips of one set have in common.
nonisolated private struct ClipSetKey: Hashable {
  let timestamp: String
  let date: Date
  let isRepeated: Bool
  let isFirstPass: Bool

  /// Both passes through a repeated hour can hold the same timestamp.
  var setID: String { isFirstPass ? "\(timestamp)__first" : timestamp }
}

nonisolated private struct LoadedAssetMetadata {
  var duration = CMTime.invalid
  var videoEnd: CMTime?
  var naturalSize: CGSize?
  var frameRate: Double?
}

/// What the scan needs to know about the media in one file.
/// Kept between launches by `ClipDetailsCache`: when a field changes its meaning,
/// raise `ClipDetailsCache.version`.
nonisolated struct ClipAssetProbe: Codable {
  let duration: Double
  let naturalSize: CGSize
  let frameRate: Double?
  /// `false` when the asset failed to load a valid duration / video track —
  /// i.e. a corrupt or truncated clip. Such clips still get a fallback
  /// duration so the timeline stays intact, but they are flagged rather than
  /// silently presented as a healthy 60-second set.
  var isReadable: Bool = true
  /// `false` when the clip declares more than a clip can last (`ClipLengthRule`).
  /// Its pictures are shown, but it does not decide how long its set is.
  var isLengthKnown: Bool = true

  /// What a copy needs to be preferred to another one of the same clip.
  var hasUsableLength: Bool { isReadable && isLengthKnown }

  static let unreadable = ClipAssetProbe(
    duration: 60, naturalSize: CGSize(width: 1280, height: 960), frameRate: nil, isReadable: false
  )
}

nonisolated private struct IndexedClipSetBuilder {
  let id: String
  let timestamp: String
  let date: Date
  var files: [Camera: URL] = [:]
  var durations: [Camera: Double] = [:]
  var naturalSizes: [Camera: CGSize] = [:]
  var frameRates: [Camera: Double] = [:]
  var unreadableCameras: Set<Camera> = []
  var camerasOfUnknownLength: Set<Camera> = []

  mutating func insert(camera: Camera, url: URL, metadata: ClipAssetProbe) {
    files[camera] = url
    durations[camera] = metadata.duration
    naturalSizes[camera] = metadata.naturalSize
    if let frameRate = metadata.frameRate {
      frameRates[camera] = frameRate
    } else {
      frameRates.removeValue(forKey: camera)
    }
    if metadata.isReadable {
      unreadableCameras.remove(camera)
    } else {
      unreadableCameras.insert(camera)
    }
    if metadata.isLengthKnown {
      camerasOfUnknownLength.remove(camera)
    } else {
      camerasOfUnknownLength.insert(camera)
    }
  }

  func makeClipSet() -> ClipSet {
    let duration = ClipIndexer.setDuration(durations, unreadable: unreadableCameras.union(camerasOfUnknownLength))
    // Such a clip is asked for pictures until the set ends; where they really end is
    // seen while they are read.
    var lengths = durations
    for camera in camerasOfUnknownLength { lengths[camera] = duration }
    return ClipSet(
      id: id,
      timestamp: timestamp,
      date: date,
      duration: duration,
      files: files,
      cameraDurations: lengths,
      naturalSizes: naturalSizes,
      cameraFrameRates: frameRates,
      unreadableCameras: unreadableCameras
    )
  }
}
