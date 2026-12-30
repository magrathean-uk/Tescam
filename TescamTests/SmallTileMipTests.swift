import Testing
import Foundation
@testable import Tescam

struct SmallTileMipTests {
  private func key(_ id: AnyObject, w: Int = 1280, h: Int = 960, index: Int = 3, time: Double = 0.1) -> PausedMipLedger.Key {
    PausedMipLedger.Key(textureID: ObjectIdentifier(id), width: w, height: h, sampleIndex: index, sampleTime: time)
  }

  @Test func onlyPausedNativeFramesUnderHalfScaleWantMips() {
    #expect(SmallTileMips.wantsMips(paused: true, fullQuality: true, scale: 0.35))
    #expect(SmallTileMips.wantsMips(paused: true, fullQuality: true, scale: 0.4999))
    #expect(!SmallTileMips.wantsMips(paused: true, fullQuality: true, scale: 0.5))
    #expect(!SmallTileMips.wantsMips(paused: true, fullQuality: true, scale: 0.8))
    #expect(!SmallTileMips.wantsMips(paused: false, fullQuality: true, scale: 0.2), "playback and scrub stay linear")
    #expect(!SmallTileMips.wantsMips(paused: true, fullQuality: false, scale: 0.2), "reduced scrub images stay linear")
    #expect(!SmallTileMips.wantsMips(paused: true, fullQuality: true, scale: nil))
    #expect(!SmallTileMips.wantsMips(paused: true, fullQuality: true, scale: 0))
  }

  @Test func tileScaleIsTheAspectFitRatio() throws {
    let wide = try #require(SmallTileMips.tileScale(tileWidth: 448, tileHeight: 336, textureWidth: 1280, textureHeight: 960))
    #expect(abs(wide - 0.35) < 1e-9)
    let limited = try #require(SmallTileMips.tileScale(tileWidth: 640, tileHeight: 200, textureWidth: 1280, textureHeight: 960))
    #expect(abs(limited - 200.0 / 960.0) < 1e-9)
    #expect(SmallTileMips.tileScale(tileWidth: 0, tileHeight: 10, textureWidth: 10, textureHeight: 10) == nil)
    #expect(SmallTileMips.tileScale(tileWidth: .nan, tileHeight: 10, textureWidth: 10, textureHeight: 10) == nil)
    #expect(SmallTileMips.tileScale(tileWidth: 10, tileHeight: 10, textureWidth: 0, textureHeight: 10) == nil)
  }

  @Test func aFrameIsBuiltOnceWhilePausedAndReusedAcrossResizes() {
    var ledger = PausedMipLedger()
    let texture = NSObject()
    let k = key(texture)
    #expect(ledger.plan(camera: .front, key: k, paused: true, fullQuality: true, scale: 0.35) == .build)
    ledger.finish(ledger.buildNumbers, succeeded: true)
    // Window dragged: scale changes but stays under half. The chain does not depend on the tile.
    #expect(ledger.plan(camera: .front, key: k, paused: true, fullQuality: true, scale: 0.30) == .reuse)
    #expect(ledger.plan(camera: .front, key: k, paused: true, fullQuality: true, scale: 0.45) == .reuse)
    #expect(ledger.builds == 1)
    #expect(ledger.reuses == 2)
  }

  @Test func aBuildThatDidNotHappenIsDoneAgainAndALateFailureLeavesANewerOne() throws {
    var ledger = PausedMipLedger()
    let texture = NSObject()
    let first = key(texture), second = key(texture, index: 4, time: 0.13)
    func plan(_ key: PausedMipLedger.Key) -> PausedMipLedger.Action {
      ledger.plan(camera: .front, key: key, paused: true, fullQuality: true, scale: 0.3)
    }
    #expect(plan(first) == .build)
    let lost = try #require(ledger.buildNumbers[.front])
    ledger.finish([.front: lost], succeeded: false)
    #expect(plan(first) == .build, "the chain still holds something else")
    let older = ledger.buildNumbers
    #expect(plan(first) == .build, "the GPU has not finished yet")
    ledger.finish(older, succeeded: true)
    #expect(plan(first) == .build, "the earlier completion cannot approve a later draw")
    let pending = ledger.buildNumbers
    #expect(plan(second) == .build)
    ledger.finish(pending, succeeded: false)
    ledger.finish(ledger.buildNumbers, succeeded: true)
    #expect(plan(second) == .reuse)
  }

  @Test func growingToHalfScaleOrPlayingReleasesTheChain() {
    var ledger = PausedMipLedger()
    let texture = NSObject()
    let k = key(texture)
    _ = ledger.plan(camera: .front, key: k, paused: true, fullQuality: true, scale: 0.3)
    #expect(ledger.totalBytes > 0)
    #expect(ledger.plan(camera: .front, key: k, paused: true, fullQuality: true, scale: 0.6) == .linear)
    #expect(ledger.totalBytes == 0)
    #expect(ledger.plan(camera: .front, key: k, paused: true, fullQuality: true, scale: 0.3) == .build, "shrinking again rebuilds")
    #expect(ledger.plan(camera: .front, key: k, paused: false, fullQuality: true, scale: 0.3) == .linear)
    #expect(ledger.totalBytes == 0)
  }

  @Test func newFrameSourceOrDimensionsRebuild() {
    var ledger = PausedMipLedger()
    let a = NSObject(), b = NSObject()
    _ = ledger.plan(camera: .back, key: key(a), paused: true, fullQuality: true, scale: 0.3)
    ledger.finish(ledger.buildNumbers, succeeded: true)
    #expect(ledger.plan(camera: .back, key: key(a, index: 4, time: 0.13), paused: true, fullQuality: true, scale: 0.3) == .build, "next frame")
    ledger.finish(ledger.buildNumbers, succeeded: true)
    #expect(ledger.plan(camera: .back, key: key(b, index: 4, time: 0.13), paused: true, fullQuality: true, scale: 0.3) == .build, "other texture, same sample (source switch)")
    ledger.finish(ledger.buildNumbers, succeeded: true)
    #expect(ledger.plan(camera: .back, key: key(b, w: 1448, h: 938, index: 4, time: 0.13), paused: true, fullQuality: true, scale: 0.3) == .build, "profile or source size change")
    ledger.finish(ledger.buildNumbers, succeeded: true)
    #expect(ledger.plan(camera: .back, key: key(b, w: 1448, h: 938, index: 4, time: 0.13), paused: true, fullQuality: true, scale: 0.3) == .reuse)
    #expect(ledger.keys.count == 1, "one chain per camera, never accumulating")
  }

  @Test func camerasLeavingTheLayoutDropTheirChains() {
    var ledger = PausedMipLedger()
    let textures = (0..<3).map { _ in NSObject() }
    let cameras: [Camera] = [.front, .back, .left_repeater]
    for (c, t) in zip(cameras, textures) { _ = ledger.plan(camera: c, key: key(t), paused: true, fullQuality: true, scale: 0.3) }
    #expect(ledger.keys.count == 3)
    ledger.retain(only: [.front])   // focus on one camera
    #expect(ledger.keys.keys.map { $0 } == [.front])
    ledger.removeAll()
    #expect(ledger.totalBytes == 0)
  }

  @Test func extraMemoryIsBounded() {
    var ledger = PausedMipLedger(byteLimit: 20 * 1024 * 1024)
    let textures = (0..<6).map { _ in NSObject() }
    let cameras: [Camera] = [.front, .back, .left, .right, .left_pillar, .right_pillar]
    var actions: [PausedMipLedger.Action] = []
    for (c, t) in zip(cameras, textures) { actions.append(ledger.plan(camera: c, key: key(t), paused: true, fullQuality: true, scale: 0.3)) }
    #expect(actions.filter { $0 == .build }.count == 3, "6.25 MiB chains: three fit in 20 MiB")
    #expect(actions.filter { $0 == .linear }.count == 3, "the rest keep the linear route")
    #expect(ledger.totalBytes <= 20 * 1024 * 1024)
  }
}
