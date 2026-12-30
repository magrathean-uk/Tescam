import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

// Standalone driver for the real NativeExportController (measurement only, never shipped).
// usage: export_harness export <new out.mp4> <metal|cpu> <preset> <seconds> cam=path ...
// Never replaces or deletes a file: an earlier measurement at <out.mp4> stops the run.

/// Whether anything has this name, also a link that leads nowhere.
func isTaken(_ url: URL) -> Bool {
  (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
}

@MainActor func readerProbe(_ path: String) async -> Int32 {
  let asset = AVURLAsset(url: URL(fileURLWithPath: path))
  guard let track = try? await asset.loadTracks(withMediaType: .video).first, let reader = try? AVAssetReader(asset: asset) else { return 1 }
  let out = PreviewOrientation.makeReaderOutput(track: track, settings: [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)]).output
  reader.add(out); reader.startReading()
  guard let s = out.copyNextSampleBuffer(), let pb = CMSampleBufferGetImageBuffer(s) else { print("no frame"); return 1 }
  guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return 1 }
  defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
  let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), bpr = CVPixelBufferGetBytesPerRow(pb)
  guard w >= 4, h >= 4, let base = CVPixelBufferGetBaseAddress(pb) else { return 1 }
  func px(_ x: Int, _ y: Int) -> String {
    let p = base.advanced(by: y * bpr + x * 4).assumingMemoryBound(to: UInt8.self)
    return "\(p[2]),\(p[1]),\(p[0])"
  }
  print("READER \(w)x\(h) TL(\(px(3,3))) TR(\(px(w-4,3))) BL(\(px(3,h-4))) BR(\(px(w-4,h-4)))")
  return 0
}

@MainActor func run() async -> Int32 {
  let args = Array(CommandLine.arguments.dropFirst())
  if args.count == 2, args[0] == "reader" { return await readerProbe(args[1]) }
  guard args.count >= 6, args[0] == "export" else { print("usage"); return 2 }
  let out = URL(fileURLWithPath: args[1])
  guard !isTaken(out) else {
    FileHandle.standardError.write(Data("\(out.path) exists already and was left alone. Give the movie a new name.\n".utf8))
    return 2
  }
  let forceCPU = args[2] == "cpu"
  let preset = ExportPreset(rawValue: args[3]) ?? .maxQualityHEVC
  let seconds = Double(args[4]) ?? 1
  var files: [Camera: URL] = [:]
  var sizes: [Camera: CGSize] = [:]
  for item in args.dropFirst(5) {
    let parts = item.split(separator: "=", maxSplits: 1).map(String.init)
    guard parts.count == 2, let camera = Camera(rawValue: parts[0]) else { print("bad camera \(item)"); return 2 }
    let url = URL(fileURLWithPath: parts[1])
    files[camera] = url
    let asset = AVURLAsset(url: url)
    if let track = try? await asset.loadTracks(withMediaType: .video).first,
       let (natural, transform) = try? await track.load(.naturalSize, .preferredTransform) {
      sizes[camera] = PreviewOrientation.presentationSize(natural: natural, transform: transform)
    }
  }
  print("FILES \(files.keys.map(\.rawValue).sorted()) sizes \(sizes.mapValues { "\(Int($0.width))x\(Int($0.height))" })")
  let base = Date(timeIntervalSince1970: 1_775_650_200)
  let clip = ClipSet(timestamp: "synthetic_0", date: base, duration: 2, files: files,
                     cameraDurations: files.mapValues { _ in 2.0 }, naturalSizes: sizes)
  let request = ExportRequest(
    sets: [clip], outputURL: out, preset: preset,
    enabledCameras: Set(files.keys), trimStartSeconds: 0, trimEndSeconds: seconds,
    trimStartDate: base, trimEndDate: base.addingTimeInterval(seconds),
    selectedRangeText: "synthetic", partialClipCount: 0)
  if let plan = try? ExportPlan(request: request) {
    let h = plan.canvasSize.height
    var cells: [String] = []
    for camera in plan.cameraOrder {
      if let r = plan.boundsByCamera[camera] {
        cells.append("\"\(camera.rawValue)\":[\(r.minX),\(h - r.maxY),\(r.width),\(r.height)]")
      }
    }
    print("PLAN {\"canvas\":[\(plan.canvasSize.width),\(plan.canvasSize.height)],\"cells\":{\(cells.joined(separator: ","))}}")
  }
  // A measurement must not replace the user's export log.
  let log = FileManager.default.temporaryDirectory.appendingPathComponent("tescam-measure-\(UUID().uuidString).log")
  let controller = NativeExportController(logFileURL: log)
  defer {
    if controller.currentJob?.isTerminal == true { try? FileManager.default.removeItem(at: log) }
  }
  controller.exportFaults.forceCPUComposite = forceCPU
  controller.export(request: request)
  let deadline = Date().addingTimeInterval(120)
  while Date() < deadline, controller.currentJob?.isTerminal != true { try? await Task.sleep(nanoseconds: 100_000_000) }
  print("PHASE \(String(describing: controller.currentJob?.phase))")
  if let line = controller.log.split(separator: "\n").first(where: { $0.contains("metal_frames") }) { print(line) }
  return controller.currentJob?.phase == .completed ? 0 : 1
}
let status = await run()
exit(status)
