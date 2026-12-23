// Scrub harness for #34: drags a playhead back and forth across six long
// synthetic cameras the way a timeline drag does, and records pending decode
// jobs, main-thread upload time and peak retained bytes.
//
// usage: scrub_harness <folder with six .mp4 files> [drag seconds]
// build + run: script/measure_scrub.sh (see that script for what it needs)
import Foundation
import Metal
import MetalKit

let arguments = CommandLine.arguments
guard arguments.count >= 2 else { print("usage: scrub_harness <footage folder> [drag seconds]"); exit(2) }
let folder = URL(fileURLWithPath: arguments[1])
let dragSeconds = arguments.count > 2 ? (Double(arguments[2]) ?? 6) : 6
let cameras: [Camera] = Camera.hw4SixCamOrder
let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil))?
  .filter { $0.pathExtension == "mp4" }.sorted { $0.lastPathComponent < $1.lastPathComponent } ?? []
guard urls.count >= cameras.count, let device = MTLCreateSystemDefaultDevice() else { print("need \(cameras.count) mp4 files and Metal"); exit(2) }

var files: [Camera: URL] = [:]
for (camera, url) in zip(cameras, urls) { files[camera] = url }
let duration = Double(ProcessInfo.processInfo.environment["HARNESS_CLIP_SECONDS"] ?? "") ?? 120
let tile = CGSize(width: 640, height: 540) // one cell of a 3x2 grid on a 1920x1080 drawable
let cache = PreviewFrameCache(textureLoader: MTKTextureLoader(device: device), device: nil)

func snapshot(generation: Int, seconds: Double) -> PlaybackSnapshot {
  PlaybackSnapshot(loadEpoch: 1, seekGeneration: generation, itemSeconds: seconds, isPlaying: false, files: files,
                   cameraDurations: files.mapValues { _ in duration }, cameraFrameRates: files.mapValues { _ in 30 })
}

func draw(_ generation: Int, _ seconds: Double) -> [Camera: PreviewFrame] {
  var frames: [Camera: PreviewFrame] = [:]
  let snap = snapshot(generation: generation, seconds: seconds)
  for camera in cameras {
    cache.setDisplaySize(tile, for: camera)
    if let frame = cache.frame(for: camera, snapshot: snap, onReady: {}) { frames[camera] = frame }
  }
  return frames
}

// Drag: ~60 steps a second, a triangle wave across the whole clip with jumps.
var generation = 1
var seconds = 5.0
var direction = 1.0
var peakPending = 0
var drawSeconds = 0.0
var maxDrawSeconds = 0.0
let begin = ProcessInfo.processInfo.systemUptime
var step = 0
while ProcessInfo.processInfo.systemUptime - begin < dragSeconds {
  let t0 = ProcessInfo.processInfo.systemUptime
  generation += 1
  step += 1
  seconds += direction * 1.7
  if step % 50 == 0 { seconds = Double.random(in: 0..<duration) }
  if seconds > duration - 1 { seconds = duration - 1; direction = -1 }
  if seconds < 1 { seconds = 1; direction = 1 }
  _ = draw(generation, seconds)
  let spent = ProcessInfo.processInfo.systemUptime - t0
  drawSeconds += spent; maxDrawSeconds = max(maxDrawSeconds, spent)
  peakPending = max(peakPending, cache.stats().pendingJobs)
  RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.0 / 60.0))
}

let dragStats = cache.stats()

// Final seek: stop and wait for the paused image.
generation += 1
let target = (duration * 0.37 * 30).rounded(.down) / 30 + 0.001
let targetIndex = PreviewFrameTiming.sampleIndex(at: target, interval: 1.0 / 30.0)
let settleStart = ProcessInfo.processInfo.systemUptime
var settled = false
var finalFrames: [Camera: PreviewFrame] = [:]
var wrongSample = false
while ProcessInfo.processInfo.systemUptime - settleStart < 20 {
  finalFrames = draw(generation, target)
  // Holding the previous frame is allowed only while the scrub window is open.
  let atRest = ProcessInfo.processInfo.systemUptime - settleStart > PreviewFrameCache.scrubHoldWindow + 0.05
  if atRest { for frame in finalFrames.values where frame.sampleIndex != targetIndex { wrongSample = true } }
  let stats = cache.stats()
  if finalFrames.count == cameras.count, stats.pendingJobs == 0,
     finalFrames.values.allSatisfy({ $0.isFullQuality && $0.sampleIndex == targetIndex }) {
    settled = true; break
  }
  RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
}
let settleTime = ProcessInfo.processInfo.systemUptime - settleStart
// Late completions must not replace the selected image.
RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.0))
let late = draw(generation, target)
let lateWrong = late.values.contains { $0.sampleIndex != targetIndex } || late.count != cameras.count
let final = cache.stats()

func mib(_ bytes: Int) -> String { String(format: "%.1f MiB", Double(bytes) / 1_048_576) }
print("cameras: \(cameras.count), clip seconds: \(duration), drag: \(dragSeconds) s, steps: \(step)")
print("peak pending jobs (all cameras): \(final.peakPendingJobs) (sampled \(peakPending))")
print("decodes: \(final.decodes), uploads: \(final.uploads), dropped before upload: \(final.droppedBeforeUpload)")
print(String(format: "upload time total: %.3f s, on main thread: %.3f s", final.uploadSeconds, final.mainThreadUploadSeconds))
print(String(format: "draw-loop time on main during drag: total %.3f s, worst step %.1f ms", drawSeconds, maxDrawSeconds * 1000))
print("peak retained bytes: \(mib(final.peakRetainedBytes)); retained after settle: \(mib(final.retainedBytes))")
print("widest scrub image: \(final.largestInteractiveWidth) px (tile \(Int(tile.width))x\(Int(tile.height))); widest overall: \(final.largestDecodedWidth) px; drag decodes: \(dragStats.decodes)")
print(String(format: "settled: %@ in %.2f s; pending after settle: %d; wrong sample shown: %@; after 1 s: %@",
             "\(settled)", settleTime, final.pendingJobs, "\(wrongSample)", lateWrong ? "WRONG/missing" : "ok"))
print("final frame width: \(finalFrames.values.map { $0.texture.width }.max() ?? 0)")
