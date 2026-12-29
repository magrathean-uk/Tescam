// Hidden camera harness for #187: plays six cameras in the grid, then one of them alone,
// and records what the preview cache still holds for the five that are not drawn and how
// long they take to show their pictures again.
//
// usage: hidden_camera_harness <folder with six .mp4 files> [--retire] [focus seconds]
// build + run: script/measure_hidden_cameras.sh (see that script for what it needs)
//
// Prints the report in every case. The exit status is 0 only when every camera came back
// with the right picture, 1 when one did not, and 2 when nothing could be measured.
import Foundation
import Metal
import MetalKit

func stop(_ message: String) -> Never { print(message); exit(2) }

let usage = "usage: hidden_camera_harness <footage folder> [--retire] [focus seconds]"
var arguments = Array(CommandLine.arguments.dropFirst())
let retires = arguments.contains("--retire")
arguments.removeAll { $0 == "--retire" }
guard let folderPath = arguments.first, arguments.count <= 2 else { stop(usage) }
guard let focusSeconds = arguments.count > 1 ? Double(arguments[1]) : 20, focusSeconds >= 5 else { stop("focus seconds must be a number from 5") }
let folder = URL(fileURLWithPath: folderPath)
let cameras: [Camera] = Camera.hw4SixCamOrder
let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil))?
  .filter { $0.pathExtension == "mp4" }.sorted { $0.lastPathComponent < $1.lastPathComponent } ?? []
guard urls.count >= cameras.count, let device = MTLCreateSystemDefaultDevice() else { stop("need \(cameras.count) mp4 files and Metal") }
let duration = Double(ProcessInfo.processInfo.environment["HARNESS_CLIP_SECONDS"] ?? "") ?? 120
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
  let stats: PreviewCacheStats
  let footprint: Int
  let resident: Int
}

struct Phase {
  let name: String
  let samples: [Sample]

  /// The middle value of the last second, which one busy moment does not move.
  func settled(_ value: (Sample) -> Int) -> Int {
    let last = samples.suffix(30).map(value).sorted()
    return last.isEmpty ? 0 : last[last.count / 2]
  }

  func peak(_ value: (Sample) -> Int) -> Int { samples.map(value).max() ?? 0 }
}

var clip = 0
var generation = 1
var position = duration - 5.5
var visible = cameras
var phases: [Phase] = []
var wrongPictures = 0
/// Until then the picture from before a seek may stay up, as during a drag.
var holdsUntil = 0.0

func snapshot(files: [Camera: URL]? = nil) -> PlaybackSnapshot {
  let files = files ?? clips[clip]
  let isNearEnd = clip == 0 && !files.isEmpty && duration - position <= 1.5 // as in the app
  return PlaybackSnapshot(loadEpoch: 1, seekGeneration: generation, itemSeconds: position, isPlaying: true, files: files,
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
    // Playback may be a little behind the clock, never ahead of it and never a second late.
    if frame.sampleTime > position + interval * 0.25 || PreviewFrameTiming.isTooFarBehind(frameTime: frame.sampleTime, target: position) {
      wrongPictures += 1
    }
  }
  return shown
}

/// Plays with the clock for `seconds`, passing into the next clip where this one ends.
func play(_ name: String, for seconds: Double, onDraw: (Set<Camera>, Double) -> Void = { _, _ in }) {
  var samples: [Sample] = []
  let begin = ProcessInfo.processInfo.systemUptime
  let from = position
  var passed = 0.0
  var handedOver = false
  while passed < seconds {
    position = from + passed - (handedOver ? duration : 0)
    if clip == 0, position >= duration {
      clip = 1
      generation += 1
      handedOver = true
      position -= duration
    }
    let shown = draw()
    onDraw(shown, ProcessInfo.processInfo.systemUptime - begin)
    let memory = processMemory()
    samples.append(Sample(stats: cache.stats(), footprint: memory.footprint, resident: memory.resident))
    RunLoop.main.run(until: Date(timeIntervalSinceNow: interval))
    passed = ProcessInfo.processInfo.systemUptime - begin
  }
  phases.append(Phase(name: name, samples: samples))
}

// The grid, until the readers of the next clip are open. Then one camera alone.
play("grid, next clip prepared", for: 5)
let hidden = cameras.filter { $0 != single }
visible = [single]
if retires {
  // A moment without files closes both readers of a camera and drops its picture.
  for camera in hidden { _ = cache.frame(for: camera, snapshot: snapshot(files: [:]), onReady: {}) }
}
play("one camera", for: focusSeconds)

generation += 1
position = duration / 2
holdsUntil = ProcessInfo.processInfo.systemUptime + PreviewFrameCache.scrubHoldWindow + 0.05
play("one camera after a seek", for: 4)

// What the app gives back during playback when iOS warns it.
cache.releaseMemory(keepingShown: true, keepingReaders: true)
play("one camera after a memory warning", for: 3)

visible = cameras
var backAfter: [Camera: Double] = [:]
play("grid again", for: 5) { shown, elapsed in
  for camera in shown where backAfter[camera] == nil { backAfter[camera] = elapsed }
}

func mib(_ bytes: Int) -> String { String(format: "%.1f", Double(bytes) / 1_048_576) }
func row(_ cells: [String]) -> String {
  cells.enumerated().map { index, cell in
    let padding = String(repeating: " ", count: max(0, (index == 0 ? 34 : 11) - cell.count))
    return index == 0 ? cell + padding : padding + cell
  }.joined()
}
print("cameras: \(cameras.count), clip seconds: \(duration), focus: \(focusSeconds) s, hidden cameras: \(retires ? "retired" : "as in the app")")
print("middle values of the last second of each part, memory in MiB; pending is the most at any time")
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
let delays = hidden.compactMap { backAfter[$0] }.sorted()
if let quickest = delays.first, let slowest = delays.last {
  print(String(format: "hidden cameras back: %d of %d, first after %.0f ms, last after %.0f ms", delays.count, hidden.count, quickest * 1000, slowest * 1000))
} else {
  print("hidden cameras back: 0 of \(hidden.count)")
}
print("pictures from another moment: \(wrongPictures)")

var failures: [String] = []
if delays.count < hidden.count { failures.append("not every hidden camera came back in 5 s") }
if wrongPictures > 0 { failures.append("a picture from another moment was shown") }
for failure in failures { FileHandle.standardError.write(Data("FAILED: \(failure)\n".utf8)) }
exit(failures.isEmpty ? 0 : 1)
