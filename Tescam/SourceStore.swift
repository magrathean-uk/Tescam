import CryptoKit
import Foundation

/// Owns the URLs the user picked as inputs, the security-scoped access lifecycle,
/// and the persisted bookmarks so the same picks survive across launches.
///
/// Carved out of `AppState` so the rest of the app talks to source-folder
/// concerns through a small interface and can be unit-tested with a stand-in
/// `UserDefaults` / `FileManager`.
final class SourceStore {
  /// `UserDefaults` key holding `[Data]` of the bookmark blobs for the last
  /// successful set of input folders. Public so test doubles can target it.
  static let defaultBookmarkKey = "Tescam.lastSourceBookmarks"

  private let bookmarkKey: String
  private let openingKey: String
  private let userDefaults: UserDefaults
  private let fileExists: (String) -> Bool
  private let bookmarkCreationOptions: URL.BookmarkCreationOptions
  private let resolveBookmark: BookmarkResolver
  private let startSecurityScopedAccess: (URL) -> Bool
  private let stopSecurityScopedAccess: (URL) -> Void
  private var activeSecurityScopedURLs: [URL] = []

  /// Turns a stored bookmark into its folder, and says whether the bookmark is outdated.
  typealias BookmarkResolver = (Data) throws -> (url: URL, isStale: Bool)

  init(
    bookmarkKey: String = SourceStore.defaultBookmarkKey,
    userDefaults: UserDefaults = .standard,
    fileManager: FileManager = .default,
    bookmarkCreationOptions: URL.BookmarkCreationOptions = PlatformFileAccess.bookmarkCreationOptions,
    bookmarkResolutionOptions: URL.BookmarkResolutionOptions = PlatformFileAccess.bookmarkResolutionOptions,
    resolveBookmark: BookmarkResolver? = nil,
    fileExists: ((String) -> Bool)? = nil,
    startSecurityScopedAccess: @escaping (URL) -> Bool = { $0.startAccessingSecurityScopedResource() },
    stopSecurityScopedAccess: @escaping (URL) -> Void = { $0.stopAccessingSecurityScopedResource() }
  ) {
    self.bookmarkKey = bookmarkKey
    self.userDefaults = userDefaults
    self.fileExists = fileExists ?? { fileManager.fileExists(atPath: $0) }
    self.bookmarkCreationOptions = bookmarkCreationOptions
    self.resolveBookmark = resolveBookmark ?? { bookmark in
      var isStale = false
      let url = try URL(
        resolvingBookmarkData: bookmark,
        options: bookmarkResolutionOptions,
        relativeTo: nil,
        bookmarkDataIsStale: &isStale
      )
      return (url, isStale)
    }
    self.startSecurityScopedAccess = startSecurityScopedAccess
    self.stopSecurityScopedAccess = stopSecurityScopedAccess
    openingKey = bookmarkKey + ".opening"
    stoppedWhileOpening = userDefaults.bool(forKey: bookmarkKey + ".opening")
  }

  /// Standardizes paths, drops missing entries, and de-duplicates while preserving order.
  func normalize(_ urls: [URL]) -> [URL] {
    survey(urls).found
  }

  /// Which of the wanted sources are there, and the names of those that are not.
  struct Survey: Equatable {
    var found: [URL] = []
    var missingNames: [String] = []
  }

  /// `normalize` with the names of the missing entries.
  func survey(_ urls: [URL]) -> Survey {
    var seen = Set<String>()
    var survey = Survey()
    for raw in urls {
      let standardized = raw.standardizedFileURL
      // The URL as it was handed over can carry the permission to open it.
      let u = standardized == raw ? raw : standardized
      guard seen.insert(u.path).inserted else { continue }
      if withSecurityScopedAccess(for: u, { fileExists(u.path) }) {
        survey.found.append(u)
      } else {
        survey.missingNames.append(u.lastPathComponent)
      }
    }
    return survey
  }

  /// False for a file that is not named like a recording. What a folder holds
  /// only a scan can tell.
  func mayHoldRecordings(_ url: URL) -> Bool {
    if ClipIndexer.isRecordingName(url.lastPathComponent) { return true }
    return withSecurityScopedAccess(for: url) {
      (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) != true
    }
  }

  /// Whether two URLs name the same place, also when one path goes through a link.
  static func isSamePlace(_ first: URL, _ second: URL) -> Bool {
    first.resolvingSymlinksInPath().standardizedFileURL.path == second.resolvingSymlinksInPath().standardizedFileURL.path
  }

  // MARK: Unfinished opening

  /// The app ended last time between `beginOpening` and `finishOpening`, so the
  /// remembered folders may hold a clip that stops it.
  let stoppedWhileOpening: Bool
  private var isOpening = false
  private var hasOpened = false

  /// Notes that a source is being opened. The note outlives a crash.
  func beginOpening() {
    isOpening = true
    userDefaults.set(true, forKey: openingKey)
    userDefaults.synchronize() // The next step may be the one that stops the app.
  }

  /// A source has opened: removes the note.
  func finishOpening() {
    guard isOpening else { return }
    hasOpened = true
    isOpening = false
    userDefaults.removeObject(forKey: openingKey)
  }

  /// The opening was given up or failed: removes the note of this launch. A note
  /// left by an earlier one stays until a source has opened, so the folder is not
  /// tried again at every other launch.
  func abandonOpening() {
    guard isOpening else { return }
    isOpening = false
    if !stoppedWhileOpening || hasOpened { userDefaults.removeObject(forKey: openingKey) }
  }

  /// In the background the system may end the app at any time, which is no crash.
  func setInBackground(_ isInBackground: Bool) {
    guard isOpening else { return }
    if !isInBackground {
      userDefaults.set(true, forKey: openingKey)
    } else if !stoppedWhileOpening || hasOpened {
      userDefaults.removeObject(forKey: openingKey)
    }
    userDefaults.synchronize()
  }

  /// Persists security-scoped bookmarks for the supplied URLs so they can be
  /// re-resolved on the next launch.
  func rememberBookmarks(for urls: [URL]) {
    let bookmarks = urls.compactMap { url -> Data? in
      try? url.bookmarkData(
        options: bookmarkCreationOptions,
        includingResourceValuesForKeys: nil,
        relativeTo: nil
      )
    }
    userDefaults.set(bookmarks, forKey: bookmarkKey)
  }

  /// What reopening the remembered folders found.
  struct BookmarkRestoration: Equatable {
    var urls: [URL]
    /// Names of remembered folders that could not be reopened (empty name: unknown).
    var missingNames: [String]
    /// Outdated bookmarks that could not be made anew; the old ones are kept.
    var failedRefreshCount = 0
  }

  /// Resolves the persisted bookmarks. Stale bookmarks are refreshed in place and
  /// the persisted blob is rewritten only for that. A bookmark that does not
  /// resolve, or whose folder is gone, stays in the blob: the drive may only be
  /// unplugged, and "try again" must find it once it is back. Choosing a new
  /// source replaces the blob.
  func restoreBookmarks() -> BookmarkRestoration {
    guard
      let bookmarks = userDefaults.array(forKey: bookmarkKey) as? [Data],
      !bookmarks.isEmpty
    else {
      return BookmarkRestoration(urls: [], missingNames: [])
    }

    var restored: [URL] = []
    var missing: [String] = []
    var persisted: [Data] = []
    var refreshedAny = false
    var failedRefreshCount = 0
    for bookmark in bookmarks {
      guard let (url, stale) = try? resolveBookmark(bookmark) else {
        let name = URL.resourceValues(forKeys: [.nameKey], fromBookmarkData: bookmark)?.name
        missing.append(name ?? "")
        persisted.append(bookmark)
        continue
      }
      // Existence must be probed with security-scoped access started: a
      // sandboxed folder bookmark can read as "missing" even when it is
      // present and reachable. (Plain, non-scoped bookmarks return false from
      // startAccessing and the probe still works.)
      let exists = withSecurityScopedAccess(for: url) { fileExists(url.path) }
      guard exists else {
        missing.append(url.lastPathComponent)
        persisted.append(bookmark)
        continue
      }
      restored.append(url)
      guard stale else {
        persisted.append(bookmark)
        continue
      }
      // A sandboxed app may only bookmark a folder while it has access to it.
      let refreshed = withSecurityScopedAccess(for: url) {
        try? url.bookmarkData(
          options: bookmarkCreationOptions,
          includingResourceValuesForKeys: nil,
          relativeTo: nil
        )
      }
      if let refreshed {
        persisted.append(refreshed)
        refreshedAny = true
      } else {
        persisted.append(bookmark)
        failedRefreshCount += 1
      }
    }

    if refreshedAny {
      userDefaults.set(persisted, forKey: bookmarkKey)
    }
    return BookmarkRestoration(urls: restored, missingNames: missing, failedRefreshCount: failedRefreshCount)
  }

  /// The live URLs that survived resolution (empty if nothing usable persists).
  func restoreBookmarkedURLs() -> [URL] {
    restoreBookmarks().urls
  }

  /// A scan owns its own access until it finishes, independent of the session.
  /// Each export takes and returns its own access through the same two calls.
  func beginScanAccess(for urls: [URL]) -> [URL] {
    urls.filter { startSecurityScopedAccess($0) }
  }

  func endScanAccess(_ urls: [URL]) {
    urls.forEach { stopSecurityScopedAccess($0) }
  }

  func adoptScanAccess(_ urls: [URL]) {
    deactivateSecurityScope()
    activeSecurityScopedURLs = urls
  }

  /// Starts security-scoped access for the supplied URLs and remembers which
  /// ones succeeded so they can be released later. Idempotent: any previously
  /// active scope is released first.
  func activateSecurityScope(for urls: [URL]) {
    deactivateSecurityScope()
    activeSecurityScopedURLs = urls.filter { startSecurityScopedAccess($0) }
  }

  /// Releases all currently held security-scoped access.
  func deactivateSecurityScope() {
    for url in activeSecurityScopedURLs {
      stopSecurityScopedAccess(url)
    }
    activeSecurityScopedURLs.removeAll()
  }

  private func withSecurityScopedAccess<T>(for url: URL, _ body: () -> T) -> T {
    let scoped = startSecurityScopedAccess(url)
    defer {
      if scoped {
        stopSecurityScopedAccess(url)
      }
    }
    return body()
  }
}

/// What earlier scans read from the clips (length, picture size, frame rate and
/// codec), kept in the caches folder so that a launch or a reload opens only new
/// and changed files. The file names no clip: paths and times stay out of it. The
/// system may delete it at any time; the next scan then reads the clips again.
nonisolated final class ClipDetailsCache: @unchecked Sendable {
  /// One state of one file: a hash of its path, size and date. A changed file gets
  /// another key, and nothing about the recording can be read from it.
  nonisolated struct Key: Hashable {
    fileprivate let text: String

    init?(_ url: URL) {
      guard
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
        let size = values.fileSize,
        let modified = values.contentModificationDate
      else { return nil }
      // The system names the same file with and without this prefix.
      let path = url.path.hasPrefix("/private/") ? String(url.path.dropFirst("/private".count)) : url.path
      let state = "\(path)\n\(size)\n\(modified.timeIntervalSinceReferenceDate)"
      text = SHA256.hash(data: Data(state.utf8)).map { String(format: "%02x", $0) }.joined()
    }
  }

  nonisolated private struct Contents: Codable {
    var version: Int
    var entries: [String: ClipAssetProbe]
  }

  static let version = 1

  private let fileURL: URL?
  private let entryLimit: Int
  private let lock = NSLock()
  /// Nil until the first use has read the file.
  private var loaded: [String: ClipAssetProbe]?
  /// What the scans of this launch asked for.
  private var used = Set<String>()
  private var hasChanges = false

  init(fileURL: URL? = ClipDetailsCache.defaultFileURL, entryLimit: Int = 20_000) {
    self.fileURL = fileURL
    self.entryLimit = entryLimit
  }

  static var defaultFileURL: URL? {
    FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
      .appendingPathComponent(Bundle.main.bundleIdentifier ?? "Tescam", isDirectory: true)
      .appendingPathComponent("ClipDetails.json")
  }

  /// The earlier result for this file, nil when it is new or has changed.
  func probe(for url: URL) -> ClipAssetProbe? {
    guard let key = Key(url) else { return nil }
    return lock.withLock {
      let found = readEntries()[key.text]
      if found != nil { used.insert(key.text) }
      return found
    }
  }

  /// A clip that could not be read is not kept: it may be repaired or still be copied.
  func keep(_ probe: ClipAssetProbe, for key: Key) {
    guard probe.isReadable else { return }
    lock.withLock {
      if loaded == nil { loaded = readEntries() }
      loaded?[key.text] = probe
      used.insert(key.text)
      hasChanges = true
    }
  }

  /// Forgets every clip that no scan of this launch asked for.
  func keepOnlyUsed() {
    lock.withLock {
      let all = readEntries()
      let kept = all.filter { used.contains($0.key) }
      guard kept.count != all.count else { return }
      loaded = kept
      hasChanges = true
    }
  }

  func save() {
    lock.withLock {
      guard hasChanges, let fileURL else { return }
      var entries = readEntries()
      if entries.count > entryLimit {
        let wanted = entries.keys.sorted { used.contains($0) && !used.contains($1) }.prefix(entryLimit)
        entries = Dictionary(uniqueKeysWithValues: wanted.compactMap { key in entries[key].map { (key, $0) } })
        loaded = entries
      }
      hasChanges = false
      guard let data = try? JSONEncoder().encode(Contents(version: Self.version, entries: entries)) else { return }
      try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
      try? data.write(to: fileURL, options: .atomic)
    }
  }

  /// Call with the lock held.
  private func readEntries() -> [String: ClipAssetProbe] {
    if let loaded { return loaded }
    guard
      let fileURL,
      let data = try? Data(contentsOf: fileURL),
      let contents = try? JSONDecoder().decode(Contents.self, from: data),
      contents.version == Self.version
    else {
      loaded = [:]
      return [:]
    }
    loaded = contents.entries
    return contents.entries
  }
}
