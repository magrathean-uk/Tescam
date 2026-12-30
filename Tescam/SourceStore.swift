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
  private let sessionKey: String
  private let unrememberedKey: String
  private let userDefaults: UserDefaults
  private let fileExists: (String) -> Bool
  private let createBookmark: BookmarkCreator
  private let resolveBookmark: BookmarkResolver
  private let startSecurityScopedAccess: (URL) -> Bool
  private let stopSecurityScopedAccess: (URL) -> Void
  private var activeSecurityScopedURLs: [URL] = []

  /// Turns a stored bookmark into its folder, and says whether the bookmark is outdated.
  typealias BookmarkResolver = (Data) throws -> (url: URL, isStale: Bool)
  typealias BookmarkCreator = (URL) throws -> Data

  init(
    bookmarkKey: String = SourceStore.defaultBookmarkKey,
    userDefaults: UserDefaults = .standard,
    fileManager: FileManager = .default,
    bookmarkCreationOptions: URL.BookmarkCreationOptions = PlatformFileAccess.bookmarkCreationOptions,
    bookmarkResolutionOptions: URL.BookmarkResolutionOptions = PlatformFileAccess.bookmarkResolutionOptions,
    createBookmark: BookmarkCreator? = nil,
    resolveBookmark: BookmarkResolver? = nil,
    fileExists: ((String) -> Bool)? = nil,
    startSecurityScopedAccess: @escaping (URL) -> Bool = { $0.startAccessingSecurityScopedResource() },
    stopSecurityScopedAccess: @escaping (URL) -> Void = { $0.stopAccessingSecurityScopedResource() }
  ) {
    self.bookmarkKey = bookmarkKey
    self.userDefaults = userDefaults
    self.fileExists = fileExists ?? { fileManager.fileExists(atPath: $0) }
    self.createBookmark = createBookmark ?? {
      try $0.bookmarkData(options: bookmarkCreationOptions, includingResourceValuesForKeys: nil, relativeTo: nil)
    }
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
    sessionKey = bookmarkKey + ".session"
    unrememberedKey = bookmarkKey + ".unremembered"
    stoppedWhileOpening = userDefaults.bool(forKey: bookmarkKey + ".opening")
  }

  /// Standardizes paths, drops missing entries, and de-duplicates while preserving order.
  func normalize(_ urls: [URL]) -> [URL] {
    survey(urls).found
  }

  /// Which of the wanted sources are there, and the names of those that are not.
  struct Survey: Equatable {
    var found: [URL] = []
    var missing: [URL] = []
    var missingNames: [String] { missing.map(\.lastPathComponent) }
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
        survey.missing.append(u)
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
    place(of: first) == place(of: second)
  }

  /// The places of several sources, in an order that does not depend on theirs.
  static func places(of urls: [URL]) -> [String] {
    urls.map(place(of:)).sorted()
  }

  private static func place(of url: URL) -> String {
    url.resolvingSymlinksInPath().standardizedFileURL.path
  }

  // MARK: Session

  /// What was chosen for the remembered folders when the app last left the
  /// foreground. Nil when nothing was saved or another version wrote it.
  var savedSession: SavedSession? {
    get {
      guard let data = userDefaults.data(forKey: sessionKey),
            let session = try? JSONDecoder().decode(SavedSession.self, from: data),
            session.version == SavedSession.currentVersion else { return nil }
      return session
    }
    set {
      if let data = newValue.flatMap({ try? JSONEncoder().encode($0) }) {
        userDefaults.set(data, forKey: sessionKey)
      } else {
        userDefaults.removeObject(forKey: sessionKey)
      }
    }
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
  /// re-resolved on the next launch. A source without a bookmark is noted in
  /// `unrememberedSources`, so the next launch does not pass the others off as everything.
  func rememberBookmarks(for urls: [URL]) {
    var bookmarks: [Data] = []
    var unremembered: [String] = []
    for url in urls {
      if let bookmark = try? createBookmark(url) {
        bookmarks.append(bookmark)
      } else {
        unremembered.append(url.path)
      }
    }
    userDefaults.set(bookmarks, forKey: bookmarkKey)
    if unremembered.isEmpty {
      userDefaults.removeObject(forKey: unrememberedKey)
    } else {
      userDefaults.set(unremembered, forKey: unrememberedKey)
    }
    // A new choice starts with the whole recording.
    savedSession = nil
  }

  /// The sources of the last choice that got no bookmark. They say what is missing;
  /// after a relaunch only a new choice can open them.
  var unrememberedSources: [URL] {
    (userDefaults.stringArray(forKey: unrememberedKey) ?? []).map { URL(fileURLWithPath: $0, isDirectory: false) }
  }

  /// The names of the unremembered sources that are not among the open ones.
  func unrememberedNames(besides open: [URL] = []) -> [String] {
    unrememberedSources.filter { source in !open.contains { Self.isSamePlace($0, source) } }.map(\.lastPathComponent)
  }

  /// The open sources that the next launch cannot reopen.
  func unremembered(among open: [URL]) -> [URL] {
    let unremembered = unrememberedSources
    return open.filter { url in unremembered.contains { Self.isSamePlace($0, url) } }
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
        try? createBookmark(url)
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

/// The range, position and export settings of an open recording. Times belong to a
/// clip and not to the timeline, so new or missing clips do not move them.
nonisolated struct SavedSession: Codable, Equatable {
  static let currentVersion = 1

  nonisolated struct Position: Codable, Equatable {
    var clipID: String
    var seconds: Double
  }

  var version = SavedSession.currentVersion
  var sourcePaths: [String]
  /// Both nil when the whole recording is selected.
  var rangeStart: Position?
  var rangeEnd: Position?
  var playhead: Position?
  var camerasOff: [Camera]
  var exportPreset: String
  var engravesTelemetry: Bool
}

/// What became of copying the original clips of a range.
nonisolated enum OriginalsCopyStatus: Equatable {
  case running(done: Int, total: Int)
  case finished(message: String, isComplete: Bool)
}

/// Copies recordings unchanged. Each copy gets its name only after its SHA-256 hash
/// matched what was read from the recording, and no existing file is replaced.
nonisolated enum OriginalClips {
  nonisolated struct File: Equatable {
    let source: URL
    /// Place in the new folder: the folder opened in the app, then the path inside it.
    let relativePath: String
  }

  nonisolated enum Problem: LocalizedError {
    case differs, exists, changed

    var errorDescription: String? {
      switch self {
      case .differs: return "The copy differs from the recording."
      case .exists: return "A file with this name already exists."
      case .changed: return "The recording changed while it was copied."
      }
    }
  }

  /// Every camera file of `sets` and the event file beside them, once each.
  static func files(of sets: [ClipSet], sources: [URL]) -> [File] {
    var roots: [(path: [String], name: String)] = []
    func addRoot(_ folder: URL) {
      let path = folder.resolvingSymlinksInPath().standardizedFileURL.pathComponents
      guard !roots.contains(where: { $0.path == path }) else { return }
      // Two sources can have the same name; their files must not meet.
      let base = path.last == "/" ? "Recordings" : path.last ?? "Recordings"
      var name = base
      var number = 2
      while roots.contains(where: { $0.name.lowercased() == name.lowercased() }) {
        name = "\(base) \(number)"
        number += 1
      }
      roots.append((path, name))
    }
    for source in folders(of: sources) { addRoot(source) }

    var files: [File] = []
    var seen = Set<[String]>()
    func add(_ url: URL) {
      let folder = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
      let path = folder.pathComponents + [url.lastPathComponent]
      guard seen.insert(path).inserted else { return }
      if !roots.contains(where: { path.starts(with: $0.path) }) { addRoot(folder) }
      guard let root = roots.first(where: { path.starts(with: $0.path) }) else { return }
      files.append(File(source: url, relativePath: ([root.name] + path.dropFirst(root.path.count)).joined(separator: "/")))
    }
    var folders = Set<String>()
    for set in sets {
      for (_, clip) in set.files.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
        add(clip)
        let folder = clip.deletingLastPathComponent()
        let event = folder.appendingPathComponent("event.json")
        if folders.insert(folder.path).inserted, FileManager.default.fileExists(atPath: event.path) { add(event) }
      }
    }
    return files
  }

  /// The folders that were opened, and those of clips that were opened one by one.
  static func folders(of sources: [URL]) -> [URL] {
    sources.map { isFolder($0) ? $0 : $0.deletingLastPathComponent() }
  }

  /// A folder of recordings that was opened as a whole; a clip opened by itself has none.
  static func isInside(_ folder: URL, sources: [URL]) -> Bool {
    let path = folder.resolvingSymlinksInPath().standardizedFileURL.pathComponents
    return sources.contains { isFolder($0) && path.starts(with: $0.resolvingSymlinksInPath().standardizedFileURL.pathComponents) }
  }

  /// Stands in the folder's name until every file is copied and checked, so that a
  /// copy that was cut short is never taken for the whole set.
  static let incompleteMark = "_incomplete"

  /// A new folder, marked as incomplete, with a number behind its name when that is taken.
  static func makeFolder(named name: String, in parent: URL) throws -> URL {
    try withFreeName(name + incompleteMark, in: parent) {
      try FileManager.default.createDirectory(at: $0, withIntermediateDirectories: false)
    }
  }

  /// Gives a folder that holds every file the name without the mark.
  static func finish(_ folder: URL, as name: String) throws -> URL {
    try withFreeName(name, in: folder.deletingLastPathComponent()) {
      try FileManager.default.moveItem(at: folder, to: $0)
    }
  }

  private static func withFreeName(_ name: String, in parent: URL, _ use: (URL) throws -> Void) throws -> URL {
    var number = 1
    while true {
      let folder = parent.appendingPathComponent(number == 1 ? name : "\(name)-\(number)", isDirectory: true)
      do {
        try use(folder)
        return folder
      } catch CocoaError.fileWriteFileExists where number < 1000 {
        number += 1
      }
    }
  }

  /// Bytes that are missing on the volume of `folder`; nil when the files fit or
  /// the volume does not say.
  static func missingBytes(for files: [File], in folder: URL) -> Int64? {
    let needed = files.reduce(Int64(0)) { sum, file in
      sum + Int64((try? file.source.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }
    guard let free = (try? FileManager.default.attributesOfFileSystem(forPath: folder.path))?[.systemFreeSize] as? NSNumber,
          needed > free.int64Value else { return nil }
    return needed - free.int64Value
  }

  /// Returns the files that could not be copied; the others are complete. Throws
  /// only when `isCancelled` says so.
  static func copy(
    _ files: [File], to folder: URL, onFile: (Int) -> Void = { _ in }, isCancelled: () -> Bool = { false }
  ) throws -> [File] {
    var failed: [File] = []
    for (index, file) in files.enumerated() {
      do {
        try copy(file.source, to: folder.appendingPathComponent(file.relativePath), isCancelled: isCancelled)
      } catch {
        if isCancelled() { throw CancellationError() }
        failed.append(file)
      }
      onFile(index + 1)
    }
    return failed
  }

  private static func copy(_ source: URL, to target: URL, isCancelled: () -> Bool) throws {
    let manager = FileManager.default
    try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
    guard !manager.fileExists(atPath: target.path) else { throw Problem.exists }
    let partial = target.appendingPathExtension("partial")
    try Data().write(to: partial, options: .withoutOverwriting)
    var isInPlace = false
    defer { if !isInPlace { try? manager.removeItem(at: partial) } }

    func state() throws -> [NSObject?] {
      let values = try manager.attributesOfItem(atPath: source.path)
      return [values[.size] as? NSNumber, values[.modificationDate] as? NSDate]
    }
    let before = try state()
    let input = try FileHandle(forReadingFrom: source)
    defer { try? input.close() }
    let output = try FileHandle(forWritingTo: partial)
    defer { try? output.close() }
    var hasher = SHA256()
    while true {
      if isCancelled() { throw CancellationError() }
      let isAtEnd = try autoreleasepool { () -> Bool in
        guard let chunk = try input.read(upToCount: FileHasher.defaultChunkSize), !chunk.isEmpty else { return true }
        hasher.update(data: chunk)
        try output.write(contentsOf: chunk)
        return false
      }
      if isAtEnd { break }
    }
    try output.synchronize()
    guard try FileHasher.fingerprint(of: partial, shouldCancel: isCancelled).sha256 == FileHasher.hex(hasher.finalize()) else {
      throw Problem.differs
    }
    guard try state() == before else { throw Problem.changed }
    if let dates = try? manager.attributesOfItem(atPath: source.path).filter({ $0.key == .creationDate || $0.key == .modificationDate }) {
      try? manager.setAttributes(dates, ofItemAtPath: partial.path)
    }
    try manager.moveItem(at: partial, to: target) // Refuses an existing file.
    isInPlace = true
  }

  private static func isFolder(_ url: URL) -> Bool {
    (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
  }
}

/// What earlier scans read from the clips (length, picture size and frame rate),
/// kept in the caches folder so that a launch or a reload opens only new
/// and changed files. The file names no clip: paths and times stay out of it. The
/// system may delete it at any time; the next scan then reads the clips again.
nonisolated final class ClipDetailsCache: @unchecked Sendable {
  /// One state of one file: a hash of its path, size and date. A changed file gets
  /// another key, and nothing about the recording can be read from it.
  nonisolated struct Key: Hashable {
    fileprivate let text: String

    init?(_ url: URL) {
      // A URL retained across scans can still hold the previous size and date.
      var fresh = url
      fresh.removeAllCachedResourceValues()
      guard
        let values = try? fresh.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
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

  /// Version 3 stores the whole upright picture size and counts late pictures in sparse recordings.
  static let version = 3

  private let fileURL: URL?
  private let entryLimit: Int
  private let lock = NSLock()
  /// Nil until the first use has read the file.
  private var loaded: [String: ClipAssetProbe]?
  /// What the scans of this launch asked for, among the entries that are still held.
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

  var usedCount: Int { lock.withLock { used.count } }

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
      guard hasChanges else { return }
      var entries = readEntries()
      if entries.count > entryLimit {
        let wanted = entries.keys.sorted { used.contains($0) && !used.contains($1) }.prefix(entryLimit)
        entries = Dictionary(uniqueKeysWithValues: wanted.compactMap { key in entries[key].map { (key, $0) } })
        loaded = entries
        used.formIntersection(entries.keys)
      }
      hasChanges = false
      guard let fileURL,
            let data = try? JSONEncoder().encode(Contents(version: Self.version, entries: entries)) else { return }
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
