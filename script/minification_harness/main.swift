import Foundation
import Metal

// #37 measurement harness (never shipped). Renders synthetic fine patterns into six-camera
// tiles with the product's own shader and sampler (Tescam/MetalShaders.metal, linear sampler,
// clamp to edge, the same fullscreen quad per tile viewport) and compares it with two
// candidate reductions for severe minification:
//   linear  - what MetalRenderer and MetalExportCompositor do today (one pass, no mip chain)
//   mips    - generateMipmaps on the source each frame, trilinear sampling (1 blit + 1 pass)
//   staged  - 2x2 box halving passes down to within 2x of the tile, then the linear pass
// against an exact CPU area average of the same source ("area", the ideal prefilter).
// usage: minification_harness <MetalShaders.metal> [frames]
setvbuf(stdout, nil, _IOLBF, 0)
let shaderPath = CommandLine.arguments[1]
let frames = CommandLine.arguments.count > 2 ? Int(CommandLine.arguments[2])! : 48
let device = MTLCreateSystemDefaultDevice()!
let queue = device.makeCommandQueue()!
let library = try! device.makeLibrary(source: String(contentsOfFile: shaderPath, encoding: .utf8), options: nil)
let pd = MTLRenderPipelineDescriptor()
pd.vertexFunction = library.makeFunction(name: "vertex_main")
pd.fragmentFunction = library.makeFunction(name: "fragment_main")
pd.colorAttachments[0].pixelFormat = .bgra8Unorm
let pipeline = try! device.makeRenderPipelineState(descriptor: pd)
func sampler(mip: Bool) -> MTLSamplerState {
  let d = MTLSamplerDescriptor()
  d.minFilter = .linear; d.magFilter = .linear
  d.mipFilter = mip ? .linear : .notMipmapped
  d.sAddressMode = .clampToEdge; d.tAddressMode = .clampToEdge
  return device.makeSamplerState(descriptor: d)!
}
let linearSampler = sampler(mip: false), trilinearSampler = sampler(mip: true)
let quad: [Float] = [-1,-1,0,1, 1,-1,1,1, -1,1,0,0, 1,-1,1,1, 1,1,1,0, -1,1,0,0]
let quadBuffer = device.makeBuffer(bytes: quad, length: quad.count * 4, options: [])!

let sw = 1280, sh = 960 // Tesla source size

func texture(_ w: Int, _ h: Int, mips: Bool = false, target: Bool = false, shared: Bool = true) -> MTLTexture {
  let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: mips)
  d.usage = target ? [.shaderRead, .renderTarget] : [.shaderRead]
  d.storageMode = shared ? .shared : .private
  return device.makeTexture(descriptor: d)!
}

// MARK: patterns (value 0...255 for source pixel x, y at frame f)
enum Pattern: String, CaseIterable {
  case lines2, lines3, lines5, grid8, line1, ticks
  func value(_ x: Int, _ y: Int, _ f: Int) -> UInt8 {
    switch self {
    case .lines2: return (x + f) % 2 == 0 ? 0 : 255
    case .lines3: return (x + f) % 3 == 0 ? 0 : 255
    case .lines5: return (x + f) % 5 < 2 ? 0 : 255
    case .grid8: return ((x + f) % 8 == 0 || (y + f) % 8 == 0) ? 0 : 255
    case .line1: return x == 200 + f ? 0 : 255                       // one 1 px line moving 1 px/frame
    case .ticks: return ((x + f) % 40 == 0 && y % 32 < 16) ? 0 : 255  // 1 px x 16 px lane-marker ticks
    }
  }
  var isIsolated: Bool { self == .line1 || self == .ticks }
}
func sourceBytes(_ p: Pattern, frame f: Int) -> [UInt8] {
  var b = [UInt8](repeating: 255, count: sw * sh * 4)
  for y in 0..<sh { for x in 0..<sw {
    let v = p.value(x, y, f); let o = (y * sw + x) * 4
    b[o] = v; b[o+1] = v; b[o+2] = v; b[o+3] = 255
  } }
  return b
}

// MARK: reference: exact area (box) average, separable, fractional coverage
func areaWeights(from n: Int, to m: Int) -> [[(Int, Double)]] {
  let ratio = Double(n) / Double(m)
  return (0..<m).map { i in
    let a = Double(i) * ratio, b = Double(i + 1) * ratio
    var out: [(Int, Double)] = []
    for s in Int(a)..<min(n, Int(b.rounded(.up))) {
      let w = min(b, Double(s + 1)) - max(a, Double(s))
      if w > 0 { out.append((s, w / ratio)) }
    }
    return out
  }
}
func areaReference(_ src: [UInt8], tw: Int, th: Int) -> [Double] {
  let wx = areaWeights(from: sw, to: tw), wy = areaWeights(from: sh, to: th)
  var tmp = [Double](repeating: 0, count: tw * sh)
  for y in 0..<sh { for i in 0..<tw {
    var acc = 0.0
    for (s, w) in wx[i] { acc += Double(src[(y * sw + s) * 4]) * w }
    tmp[y * tw + i] = acc
  } }
  var out = [Double](repeating: 0, count: tw * th)
  for j in 0..<th { for i in 0..<tw {
    var acc = 0.0
    for (s, w) in wy[j] { acc += tmp[s * tw + i] * w }
    out[j * tw + i] = acc
  } }
  return out
}

// MARK: GPU paths
func stagedPlan(tw: Int, th: Int) -> [(Int, Int)] {
  var sizes: [(Int, Int)] = []
  var w = sw, h = sh
  while w / 2 >= tw && h / 2 >= th { w /= 2; h /= 2; sizes.append((w, h)) }
  return sizes
}
func draw(_ cb: MTLCommandBuffer, from src: MTLTexture, to dst: MTLTexture, viewport: MTLViewport, mip: Bool, load: MTLLoadAction = .clear) {
  let pass = MTLRenderPassDescriptor()
  pass.colorAttachments[0].texture = dst
  pass.colorAttachments[0].loadAction = load
  pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
  pass.colorAttachments[0].storeAction = .store
  let e = cb.makeRenderCommandEncoder(descriptor: pass)!
  e.setRenderPipelineState(pipeline)
  e.setVertexBuffer(quadBuffer, offset: 0, index: 0)
  e.setFragmentSamplerState(mip ? trilinearSampler : linearSampler, index: 0)
  e.setViewport(viewport)
  e.setFragmentTexture(src, index: 0)
  e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
  e.endEncoding()
}
func fullViewport(_ w: Int, _ h: Int) -> MTLViewport { MTLViewport(originX: 0, originY: 0, width: Double(w), height: Double(h), znear: 0, zfar: 1) }

enum Method: String, CaseIterable { case linear, mips, staged }
func passes(_ m: Method, tw: Int, th: Int) -> Int {
  switch m { case .linear: return 1; case .mips: return 2; case .staged: return 1 + stagedPlan(tw: tw, th: th).count }
}
func extraBytesPerCamera(_ m: Method, tw: Int, th: Int) -> Int {
  switch m {
  case .linear: return 0
  case .mips: return sw * sh * 4 / 3
  case .staged: return stagedPlan(tw: tw, th: th).reduce(0) { $0 + $1.0 * $1.1 * 4 }
  }
}
/// Encodes one camera's reduction into `dst` at `origin`. `scratch` holds the staged intermediates.
func encode(_ m: Method, cb: MTLCommandBuffer, source: MTLTexture, mipSource: MTLTexture, scratch: [MTLTexture], dst: MTLTexture, origin: (Int, Int), tw: Int, th: Int) {
  let vp = MTLViewport(originX: Double(origin.0), originY: Double(origin.1), width: Double(tw), height: Double(th), znear: 0, zfar: 1)
  switch m {
  case .linear: draw(cb, from: source, to: dst, viewport: vp, mip: false, load: .load)
  case .mips:
    let blit = cb.makeBlitCommandEncoder()!
    blit.copy(from: source, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: MTLSize(width: sw, height: sh, depth: 1),
              to: mipSource, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
    blit.generateMipmaps(for: mipSource)
    blit.endEncoding()
    draw(cb, from: mipSource, to: dst, viewport: vp, mip: true, load: .load)
  case .staged:
    var current = source
    for t in scratch { draw(cb, from: current, to: t, viewport: fullViewport(t.width, t.height), mip: false); current = t }
    draw(cb, from: current, to: dst, viewport: vp, mip: false, load: .load)
  }
}
func gpuRender(_ m: Method, sourceBytes bytes: [UInt8], tw: Int, th: Int, into shared: (MTLTexture, MTLTexture, [MTLTexture], MTLTexture)) -> [UInt8] {
  let (source, mipSource, scratch, target) = shared
  source.replace(region: MTLRegionMake2D(0, 0, sw, sh), mipmapLevel: 0, withBytes: bytes, bytesPerRow: sw * 4)
  let cb = queue.makeCommandBuffer()!
  encode(m, cb: cb, source: source, mipSource: mipSource, scratch: scratch, dst: target, origin: (0, 0), tw: tw, th: th)
  cb.commit(); cb.waitUntilCompleted()
  var out = [UInt8](repeating: 0, count: tw * th * 4)
  target.getBytes(&out, bytesPerRow: tw * 4, from: MTLRegionMake2D(0, 0, tw, th), mipmapLevel: 0)
  return out
}

// MARK: cost: six tiles, GPU time of the command buffer
func gpuTime(_ m: Method, tw: Int, th: Int, runs: Int = 150) -> (ms: Double, gpuBytes: Int) {
  let sources = (0..<6).map { _ in texture(sw, sh) }
  let mipSources = (0..<6).map { _ in texture(sw, sh, mips: true, shared: false) }
  let plan = stagedPlan(tw: tw, th: th)
  let scratch = plan.map { texture($0.0, $0.1, target: true, shared: false) } // shared by all six cameras, reused serially
  let canvas = texture(tw * 3, th * 2, target: true)
  let pixels = [UInt8](repeating: 128, count: sw * sh * 4)
  for s in sources { s.replace(region: MTLRegionMake2D(0, 0, sw, sh), mipmapLevel: 0, withBytes: pixels, bytesPerRow: sw * 4) }
  var times: [Double] = []
  for run in 0..<(runs + 20) {
    let cb = queue.makeCommandBuffer()!
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = canvas; pass.colorAttachments[0].loadAction = .clear; pass.colorAttachments[0].storeAction = .store
    cb.makeRenderCommandEncoder(descriptor: pass)!.endEncoding()
    for i in 0..<6 {
      encode(m, cb: cb, source: sources[i], mipSource: mipSources[i], scratch: scratch, dst: canvas, origin: ((i % 3) * tw, (i / 3) * th), tw: tw, th: th)
    }
    cb.commit(); cb.waitUntilCompleted()
    if run >= 20 { times.append((cb.gpuEndTime - cb.gpuStartTime) * 1000) }
  }
  times.sort()
  let extra: Int
  switch m {
  case .linear: extra = 0
  case .mips: extra = 6 * extraBytesPerCamera(.mips, tw: tw, th: th) + 6 * sw * sh * 4 // the mip chain is a second copy of every source
  case .staged: extra = extraBytesPerCamera(.staged, tw: tw, th: th) // scratch shared across cameras
  }
  return (times[times.count / 2], extra)
}

/// What the moving patterns report about one method, added up frame by frame.
struct Score {
  var sq = 0.0, n = 0.0, shimmer = 0.0, shimmerN = 0.0
  var prevErr: [Double]? = nil
  var cmin = 255.0, cmax = 0.0, rmin = 255.0, rmax = 0.0

  mutating func add(_ out: [UInt8], reference: [Double]) {
    var err = [Double](repeating: 0, count: reference.count)
    var darkest = 255.0, rdarkest = 255.0
    for i in 0..<reference.count {
      let v = Double(out[i * 4]); err[i] = v - reference[i]
      sq += err[i] * err[i]; n += 1
      darkest = min(darkest, v); rdarkest = min(rdarkest, reference[i])
    }
    if let p = prevErr { for i in 0..<err.count { shimmer += abs(err[i] - p[i]) }; shimmerN += Double(err.count) }
    prevErr = err
    // Skip frames where the line has left the source or sits in the first/last tile column.
    cmin = min(cmin, 255 - darkest); cmax = max(cmax, 255 - darkest); rmin = min(rmin, 255 - rdarkest); rmax = max(rmax, 255 - rdarkest)
  }
}

// MARK: run
let scales = [0.75, 0.5, 0.35, 0.25, 0.15]
print("six-camera tile, source \(sw)x\(sh), \(frames) frames, pattern moves 1 source px per frame")
print("rmse = RMS of (output - area reference) in 0-255 levels; shimmer = mean |frame-to-frame change of that error|; contrast = 255 - darkest output value of an isolated 1 px mark (min..max over frames; area reference in brackets)")
print("")
print("scale tile      pattern  method  rmse  shimmer  contrast")
for scale in scales {
  let tw = Int((Double(sw) * scale).rounded()), th = Int((Double(sh) * scale).rounded())
  for pattern in Pattern.allCases {
    // One frame at a time: all of a pattern's sources and references together are about half a gigabyte.
    // The methods take turns on one set of textures; each writes every pixel it reads.
    let tex = (texture(sw, sh), texture(sw, sh, mips: true, shared: false),
               stagedPlan(tw: tw, th: th).map { texture($0.0, $0.1, target: true, shared: false) }, texture(tw, th, target: true))
    var scores = Method.allCases.map { _ in Score() }
    for f in 0..<frames {
      let src = sourceBytes(pattern, frame: f), ref = areaReference(src, tw: tw, th: th)
      for (m, method) in Method.allCases.enumerated() {
        scores[m].add(gpuRender(method, sourceBytes: src, tw: tw, th: th, into: tex), reference: ref)
      }
    }
    for (method, s) in zip(Method.allCases, scores) {
      let rmse = (s.sq / s.n).squareRoot(), sh2 = s.shimmer / max(1, s.shimmerN)
      let contrast = pattern.isIsolated ? String(format: "%3.0f..%3.0f [%3.0f..%3.0f]", s.cmin, s.cmax, s.rmin, s.rmax) : "-"
      print(String(format: "%.2f  %4dx%-4d %-8@ %-7@ %5.1f  %6.2f   %@", scale, tw, th, pattern.rawValue as NSString, method.rawValue as NSString, rmse, sh2, contrast as NSString))
    }
  }
}
print("")
print("static pattern, tile resized one pixel at a time (a paused frame while the window is dragged): 24 consecutive widths from the tile width shown, aspect kept")
print("rmse = mean..max over the 24 sizes against the area reference; contrast = 255 - darkest value of a static 1 px line (min..max over sizes; area reference in brackets)")
print("scale tile      pattern  method  rmse mean..max   contrast")
for scale in [0.35, 0.25, 0.15] {
  let tw0 = Int((Double(sw) * scale).rounded())
  for pattern in [Pattern.lines3, Pattern.grid8, Pattern.line1] {
    let bytes = sourceBytes(pattern, frame: 0)
    for method in Method.allCases {
      var rm: [Double] = [], cmin = 255.0, cmax = 0.0, rmin = 255.0, rmax = 0.0
      for k in 0..<24 {
        let tw = tw0 + k, th = Int((Double(tw) * Double(sh) / Double(sw)).rounded())
        let tex = (texture(sw, sh), texture(sw, sh, mips: true, shared: false),
                   stagedPlan(tw: tw, th: th).map { texture($0.0, $0.1, target: true, shared: false) }, texture(tw, th, target: true))
        let out = gpuRender(method, sourceBytes: bytes, tw: tw, th: th, into: tex)
        let ref = areaReference(bytes, tw: tw, th: th)
        var sq = 0.0, darkest = 255.0, rdark = 255.0
        for i in 0..<(tw * th) { let e = Double(out[i * 4]) - ref[i]; sq += e * e; darkest = min(darkest, Double(out[i * 4])); rdark = min(rdark, ref[i]) }
        rm.append((sq / Double(tw * th)).squareRoot())
        cmin = min(cmin, 255 - darkest); cmax = max(cmax, 255 - darkest); rmin = min(rmin, 255 - rdark); rmax = max(rmax, 255 - rdark)
      }
      let contrast = pattern == .line1 ? String(format: "%3.0f..%3.0f [%3.0f..%3.0f]", cmin, cmax, rmin, rmax) : "-"
      print(String(format: "%.2f  %4d+     %-8@ %-7@ %5.1f..%5.1f   %@", scale, tw0, pattern.rawValue as NSString, method.rawValue as NSString, rm.reduce(0, +) / Double(rm.count), rm.max()!, contrast as NSString))
    }
  }
}
print("")
print("cost per six-camera frame (GPU time median of 150, extra GPU memory, passes per camera)")
print("scale tile      method  passes  gpu ms   extra MB")
for scale in scales {
  let tw = Int((Double(sw) * scale).rounded()), th = Int((Double(sh) * scale).rounded())
  for method in Method.allCases {
    let c = gpuTime(method, tw: tw, th: th)
    print(String(format: "%.2f  %4dx%-4d %-7@ %d       %.3f    %.1f", scale, tw, th, method.rawValue as NSString, passes(method, tw: tw, th: th), c.ms, Double(c.gpuBytes) / 1_048_576))
  }
}

// MARK: product route (#37 implementation): chain built once per paused frame, redraws reuse it
// MetalRenderer builds the chain for a paused, native-size frame under half tile scale (one blit encoder in
// the draw's command buffer) and every redraw of that frame afterwards is one trilinear pass.
func pausedRedrawTime(tw: Int, th: Int, runs: Int = 150) -> Double {
  let chains = (0..<6).map { _ in texture(sw, sh, mips: true, shared: false) }
  let canvas = texture(tw * 3, th * 2, target: true)
  let pixels = [UInt8](repeating: 128, count: sw * sh * 4)
  let upload = texture(sw, sh)
  upload.replace(region: MTLRegionMake2D(0, 0, sw, sh), mipmapLevel: 0, withBytes: pixels, bytesPerRow: sw * 4)
  let cb0 = queue.makeCommandBuffer()!
  let blit = cb0.makeBlitCommandEncoder()!
  for c in chains {
    blit.copy(from: upload, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: MTLSize(width: sw, height: sh, depth: 1),
              to: c, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
    blit.generateMipmaps(for: c)
  }
  blit.endEncoding(); cb0.commit(); cb0.waitUntilCompleted()
  var times: [Double] = []
  for run in 0..<(runs + 20) {
    let cb = queue.makeCommandBuffer()!
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = canvas; pass.colorAttachments[0].loadAction = .clear; pass.colorAttachments[0].storeAction = .store
    cb.makeRenderCommandEncoder(descriptor: pass)!.endEncoding()
    for i in 0..<6 {
      draw(cb, from: chains[i], to: canvas, viewport: MTLViewport(originX: Double((i % 3) * tw), originY: Double((i / 3) * th), width: Double(tw), height: Double(th), znear: 0, zfar: 1), mip: true, load: .load)
    }
    cb.commit(); cb.waitUntilCompleted()
    if run >= 20 { times.append((cb.gpuEndTime - cb.gpuStartTime) * 1000) }
  }
  times.sort()
  return times[times.count / 2]
}
print("")
print("product route per six-camera frame: playback = linear; paused first draw = build chain + trilinear pass (the mips row); paused redraw = trilinear pass on the kept chain")
print("scale tile      linear ms  first-draw ms  redraw ms  chain MB (six cameras, held only while paused under 0.5)")
for scale in scales where scale < 0.5 {
  let tw = Int((Double(sw) * scale).rounded()), th = Int((Double(sh) * scale).rounded())
  let lin = gpuTime(.linear, tw: tw, th: th), first = gpuTime(.mips, tw: tw, th: th)
  print(String(format: "%.2f  %4dx%-4d %.3f      %.3f          %.3f      %.1f", scale, tw, th, lin.ms, first.ms, pausedRedrawTime(tw: tw, th: th), 6 * Double(sw * sh * 4 * 4 / 3) / 1_048_576))
}
