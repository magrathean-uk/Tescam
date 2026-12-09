// Fuzz target mp4_telemetry: TescamTelemetry's MP4 box walker and SEI/protobuf decoder, the first code that sees a
// dashcam file chosen by the user. Input = the whole MP4 file as bytes.
//
// Oracles (beyond "no trap, no hang, no ASan finding"):
//   - parsing is deterministic: two parses of the same bytes agree (errors included)
//   - frame count is bounded by the input: every frame consumes a length-prefixed NAL of at least 1 byte
//     (4 + 1 bytes), so frames * 5 <= input size ("box sizes and counts never trusted beyond the buffer")
//   - TelemetryTimeline.closest(to:) always returns a member of the timeline, and on a timeline with finite,
//     sorted timestamps it returns the frame at the minimum distance (checked against a linear scan)
//   - FUZZ_STRICT=1 (or TESCAM_FUZZ_STRICT=1) adds: timestamps are finite and non-decreasing. Off by default, because a zero
//     media timescale in mdhd gives infinite or NaN timestamps today (see fuzz/README.md, known findings).
// Caps: input at most 1 MiB. The parser itself caps the per-clip duration table at 1,000,000 samples, which is the
// slowest path (about 10-20 ms of appends), so one input stays far below 1 s.
import Foundation
import TescamTelemetry

private let strict = ProcessInfo.processInfo.environment["TESCAM_FUZZ_STRICT"] == "1" || ProcessInfo.processInfo.environment["FUZZ_STRICT"] == "1"

private func fail(_ message: String) -> Never {
    fatalError("oracle violation: \(message)")
}

/// Every field of a frame as raw bits, so floating point NaNs (the protobuf decoder takes float bit patterns straight
/// from the file) compare equal to themselves.
private func bits(_ frame: TelemetryFrame) -> [UInt64] {
    let s = frame.sei
    return [
        frame.timestampMs.bitPattern, frame.isTimeEstimated ? 1 : 0,
        UInt64(s.version), UInt64(s.gearState.rawValue), s.frameSeqNo,
        UInt64(s.vehicleSpeedMps.bitPattern), UInt64(s.acceleratorPedalPosition.bitPattern),
        UInt64(s.steeringWheelAngle.bitPattern),
        s.blinkerLeft ? 1 : 0, s.blinkerRight ? 1 : 0, s.brakeApplied ? 1 : 0, UInt64(s.autopilotState.rawValue),
        s.latitudeDeg.bitPattern, s.longitudeDeg.bitPattern, s.headingDeg.bitPattern,
        s.linearAccelX.bitPattern, s.linearAccelY.bitPattern, s.linearAccelZ.bitPattern,
    ]
}

@_cdecl("LLVMFuzzerTestOneInput")
public func fuzzOneInput(_ bytes: UnsafePointer<UInt8>?, _ size: Int) -> CInt {
    guard size <= 1 << 20 else { return 0 }
    let data = size == 0 ? Data() : Data(bytes: bytes!, count: size)

    let first: TelemetryTimeline?
    do { first = try TelemetryParser.parseTimeline(data: data) } catch { first = nil }
    let second: TelemetryTimeline?
    do { second = try TelemetryParser.parseTimeline(data: data) } catch { second = nil }
    if (first == nil) != (second == nil) { fail("two parses disagree on success") }
    guard let timeline = first, let again = second else { return 0 }
    let frames = timeline.frames
    let frameBits = frames.map(bits)
    if frameBits != again.frames.map(bits) { fail("two parses give different frames") }
    if frames.count * 5 > size { fail("\(frames.count) frames from \(size) bytes") }

    var sorted = true
    var finite = true
    var previous = -Double.infinity
    for frame in frames {
        if !frame.timestampMs.isFinite { finite = false }
        if frame.timestampMs < previous || frame.timestampMs.isNaN { sorted = false }
        previous = frame.timestampMs
    }
    if strict {
        if !finite { fail("non-finite frame timestamp") }
        if !sorted { fail("frame timestamps decrease") }
    }

    // closest(to:)
    var probes: [Double] = [0, -1, 1e12, 33.3333]
    for frame in frames.prefix(16) { probes.append(frame.timestampMs); probes.append(frame.timestampMs + 16.5) }
    for t in probes {
        guard let hit = timeline.closest(to: t) else {
            if !frames.isEmpty { fail("closest returned nil for a non-empty timeline") }
            continue
        }
        let hitBits = bits(hit)
        if !frameBits.contains(hitBits) { fail("closest returned a frame that is not in the timeline") }
        if finite, sorted, t.isFinite {
            var best = Double.infinity
            for frame in frames { best = min(best, abs(frame.timestampMs - t)) }
            if abs(hit.timestampMs - t) > best { fail("closest(\(t)) is not the nearest frame") }
        }
    }
    return 0
}
