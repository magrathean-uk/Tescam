// Hidden camera harness for #187: plays six cameras in the grid, then one of them alone,
// and records what the preview cache still holds for the five that are not drawn and how
// long they take to show their pictures again. Then the same with playback paused, where a
// picture that was kept is shown at once and one that was dropped has to be decoded.
//
// usage: hidden_camera_harness <folder with six .mp4 files> [--retire] [focus seconds]
// build + run: script/measure_hidden_cameras.sh (see that script for what it needs)
//
// Prints the report in every case. The exit status is 0 only when every camera came back
// with the right picture, 1 when one did not, and 2 when nothing could be measured.
import Darwin
import Foundation
import Metal
import MetalKit

func stop(_ message: String) -> Never { print(message); exit(2) }

let usage = "usage: hidden_camera_harness <footage folder> [--retire] [focus seconds]"
var arguments = Array(CommandLine.arguments.dropFirst())
let retires = arguments.contains("--retire")
arguments.removeAll { $0 == "--retire" }
guard let folderPath = arguments.first, arguments.count <= 2 else { stop(usage) }
guard let focusSeconds = Double(arguments.count > 1 ? arguments[1] : "20"), focusSeconds.isFinite, focusSeconds >= 5 else {
  stop("Focus must last at least five seconds.")
}
let folder = URL(fileURLWithPath: folderPath)
let cameras: [Camera] = Camera.hw4SixCamOrder
let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil))?
  .filter { $0.pathExtension == "mp4" }.sorted { $0.lastPathComponent < $1.lastPathComponent } ?? []
guard urls.count >= cameras.count, let device = MTLCreateSystemDefaultDevice() else { stop("need \(cameras.count) mp4 files and Metal") }
guard let duration = Double(ProcessInfo.processInfo.environment["HARNESS_CLIP_SECONDS"] ?? "120"),
      duration.isFinite, duration < Double(Int.max) / 30 else {
  stop("HARNESS_CLIP_SECONDS must be a duration with a representable frame count.")
}
// The seek goes to the middle of the clip, and playback must neither have reached it nor end after it.
guard duration >= focusSeconds * 2 + 30 else { stop("the clips are too short for a focus of \(focusSeconds) s: use longer ones and HARNESS_CLIP_SECONDS") }

// The next clip of each camera is the file of its neighbour: another path, nothing more to make.
var clips: [[Camera: URL]] = [[:], [:]]
for (index, camera) in cameras.enumerated() {
  clips[0][camera] = urls[index]
  clips[1][camera] = urls[(index + 1) % cameras.count]
}
let single: Camera = .front
let interval = 1.0 / 30.0
let gridTile = CGSize(width: 640, height: 540) // one cell of a 3x2 grid on a 1920x1080 drawable
let wholeTile = CGSize(width: 1920, height: 1080)
let cache = PreviewFrameCache(textureLoader: MTKTextureLoader(device: device), device: device)

/// Memory of this process: what the system counts against it, and what is in memory.
func processMemory() -> (footprint: Int, resident: Int) {
  var usage = rusage_info_v4()
  let status = withUnsafeMutablePointer(to: &usage) { pointer in
    pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
  }
  guard status == 0 else { stop("the memory of the process could not be read") }
  return (Int(usage.ri_phys_footprint), Int(usage.ri_resident_size))
}

struct Sample {
  let elapsed: Double
  let stats: PreviewCacheStats
  let footprint: Int
  let resident: Int
}

struct Phase {
  let name: String
  let samples: [Sample]

  /// The middle value of the last half second, which one busy moment does not move. Taken
  /// by time, not by draws: the readers of the next clip open only a second before the end.
  func settled(_ value: (Sample) -> Int) -> Int {
    let end = samples.last?.elapsed ?? 0
    let last = samples.filter { $0.elapsed >= end - 0.5 }.map(value).sorted()
    return last.isEmpty ? 0 : last[last.count / 2]
  }

  func peak(_ value: (Sample) -> Int) -> Int { samples.map(value).max() ?? 0 }
}

var clip = 0
var generation = 1
var position = duration - 5.5
var visible = cameras
var isPlaying = true
/// Paused, with nothing left of the playback before: only the chosen sample is right.
var isAtRest = false
var phases: [Phase] = []
var wrongPictures = 0
/// Until then the picture from before a seek may stay up, as during a drag.
var holdsUntil = 0.0

func snapshot(files: [Camera: URL]? = nil) -> PlaybackSnapshot {
  let files = files ?? clips[clip]
  let isNearEnd = clip == 0 && !files.isEmpty && duration - position <= 1.5 // as in the app
  return PlaybackSnapshot(loadEpoch: 1, seekGeneration: generation, itemSeconds: position, isPlaying: isPlaying, files: files,
                          cameraDurations: files.mapValues { _ in duration }, cameraFrameRates: files.mapValues { _ in 30 },
                          upcomingFiles: isNearEnd ? clips[1] : [:])
}

/// Draws the visible cameras once and returns those that showed a picture.
func draw() -> Set<Camera> {
  var shown: Set<Camera> = []
  let snap = snapshot()
  let mayHold = ProcessInfo.processInfo.systemUptime < holdsUntil
  for camera in visible {
    cache.setDisplaySize(visible.count == 1 ? wholeTile : gridTile, for: camera)
    guard let frame = cache.frame(for: camera, snapshot: snap, onReady: {}) else { continue }
    shown.insert(camera)
    if mayHold { continue }
    if isAtRest {
      if frame.sampleIndex != PreviewFrameTiming.sampleIndex(at: position, interval: interval) { wrongPictures += 1 }
      continue
    }
    // Playback may be a little behind the clock, never ahead of it and never a second late.
    if frame.sampleTime > position + interval * 0.25 || PreviewFrameTiming.isTooFarBehind(frameTime: frame.sampleTime, target: position) {
      wrongPictures += 1
    }
  }
  return shown
}

/// Draws for `seconds`. Playback follows the clock and passes into the next clip where this
/// one ends; a paused position stays. Returns when each camera first showed a picture.
@discardableResult
func run(_ name: String, for seconds: Double) -> [Camera: Double] {
  var firstShown: [Camera: Double] = [:]
  var samples: [Sample] = []
  let begin = ProcessInfo.processInfo.systemUptime
  let from = position
  var passed = 0.0
  var handedOver = false
  while passed < seconds {
    if isPlaying { position = from + passed - (handedOver ? duration : 0) }
    if clip == 0, position >= duration {
      clip = 1
      generation += 1
      handedOver = true
      position -= duration
    }
    let shown = draw()
    let elapsed = ProcessInfo.processInfo.systemUptime - begin
    for camera in shown where firstShown[camera] == nil { firstShown[camera] = elapsed }
    let memory = processMemory()
    samples.append(Sample(elapsed: elapsed, stats: cache.stats(), footprint: memory.footprint, resident: memory.resident))
    RunLoop.main.run(until: Date(timeIntervalSinceNow: interval))
    passed = ProcessInfo.processInfo.systemUptime - begin
  }
  phases.append(Phase(name: name, samples: samples))
  return firstShown
}

let hidden = cameras.filter { $0 != single }

func hideAllButOne() {
  visible = [single]
  guard retires else { return }
  // A moment without files closes both readers of a camera and drops its picture.
  for camera in hidden { _ = cache.frame(for: camera, snapshot: snapshot(files: [:]), onReady: {}) }
}

// The grid, until the readers of the next clip are open. Then one camera alone.
run("grid, next clip prepared", for: 5)
hideAllButOne()
run("one camera", for: focusSeconds)

generation += 1
position = duration / 2
holdsUntil = ProcessInfo.processInfo.systemUptime + PreviewFrameCache.scrubHoldWindow + 0.05
run("one camera after a seek", for: 4)

// What the app gives back when iOS warns it: the readers stay only during playback.
cache.releaseMemory(keepingShown: true, keepingReaders: true)
run("one camera after a memory warning", for: 3)

visible = cameras
let backPlaying = run("grid again", for: 4)

// The same at rest, on one position from here on.
isPlaying = false
run("paused, grid", for: 3)
isAtRest = true
hideAllButOne()
run("paused, one camera", for: 2)
cache.releaseMemory(keepingShown: true, keepingReaders: false)
run("paused, after a memory warning", for: 2)
visible = cameras
let backPaused = run("paused, grid again", for: 4)

func mib(_ bytes: Int) -> String { String(format: "%.1f", Double(bytes) / 1_048_576) }
func row(_ cells: [String]) -> String {
  cells.enumerated().map { index, cell in
    let padding = String(repeating: " ", count: max(0, (index == 0 ? 34 : 11) - cell.count))
    return index == 0 ? cell + padding : padding + cell
  }.joined()
}
print("cameras: \(cameras.count), clip seconds: \(duration), focus: \(focusSeconds) s, hidden cameras: \(retires ? "retired" : "as in the app")")
print("middle values of the last half second of each part, memory in MiB; pending is the most at any time")
print(row(["", "readers", "prepared", "pending", "pictures", "shown", "cached", "footprint", "resident"]))
for phase in phases {
  print(row([
    phase.name,
    "\(phase.settled { $0.stats.openReaders })", "\(phase.settled { $0.stats.preparedReaders })",
    "\(phase.peak { $0.stats.pendingJobs })", "\(phase.settled { $0.stats.shownTextures })",
    mib(phase.settled { $0.stats.shownBytes }), mib(phase.settled { $0.stats.retainedBytes }),
    mib(phase.settled { $0.footprint }), mib(phase.settled { $0.resident }),
  ]))
}
var failures: [String] = []
if let grid = phases.first, grid.settled({ $0.stats.preparedReaders }) != cameras.count {
  failures.append("the measurement needs all six next clips prepared before hiding cameras")
}
for (moment, back) in [("during playback", backPlaying), ("while paused", backPaused)] {
  let delays = hidden.compactMap { back[$0] }.sorted()
  var line = "hidden cameras back \(moment): \(delays.count) of \(hidden.count)"
  if let quickest = delays.first, let slowest = delays.last {
    line += String(format: ", first after %.0f ms, last after %.0f ms", quickest * 1000, slowest * 1000)
  }
  print(line)
  if delays.count < hidden.count { failures.append("not every hidden camera came back \(moment) in 4 s") }
}
print("pictures from another moment: \(wrongPictures)")
if wrongPictures > 0 { failures.append("a picture from another moment was shown") }
for failure in failures { FileHandle.standardError.write(Data("FAILED: \(failure)\n".utf8)) }
exit(failures.isEmpty ? 0 : 1)
