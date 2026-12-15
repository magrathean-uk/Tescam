// mp4_dump: prints what TescamTelemetry extracts from each file, one line per file, for fuzz/differential.py.
//   mp4_dump FILE...        or        mp4_dump @LISTFILE   (one path per line)
// Output line: `<path>\tOK\t<frames>` or `<path>\tERR`. <frames> is a JSON array; every number is the raw IEEE or
// integer bit pattern in hex so that NaN, infinities and rounding compare exactly. Lines are flushed one by one:
// if the parser traps on a file, the first path of the list with no line is the file that did it.
import Foundation
import TescamTelemetry

func hex(_ value: UInt64) -> String { String(value, radix: 16) }

func frameJSON(_ frame: TelemetryFrame) -> String {
    let s = frame.sei
    let fields: [(String, UInt64)] = [
        ("t", frame.timestampMs.bitPattern), ("est", frame.isTimeEstimated ? 1 : 0),
        ("version", UInt64(s.version)), ("gear", UInt64(s.gearState.rawValue)), ("seq", s.frameSeqNo),
        ("speed", UInt64(s.vehicleSpeedMps.bitPattern)), ("accel", UInt64(s.acceleratorPedalPosition.bitPattern)),
        ("steer", UInt64(s.steeringWheelAngle.bitPattern)),
        ("blinkL", s.blinkerLeft ? 1 : 0), ("blinkR", s.blinkerRight ? 1 : 0), ("brake", s.brakeApplied ? 1 : 0),
        ("ap", UInt64(s.autopilotState.rawValue)),
        ("lat", s.latitudeDeg.bitPattern), ("lon", s.longitudeDeg.bitPattern), ("head", s.headingDeg.bitPattern),
        ("ax", s.linearAccelX.bitPattern), ("ay", s.linearAccelY.bitPattern), ("az", s.linearAccelZ.bitPattern),
    ]
    return "{" + fields.map { "\"\($0.0)\":\"\(hex($0.1))\"" }.joined(separator: ",") + "}"
}

var paths: [String] = []
for arg in CommandLine.arguments.dropFirst() {
    if arg.hasPrefix("@") {
        let text = (try? String(contentsOfFile: String(arg.dropFirst()), encoding: .utf8)) ?? ""
        paths += text.split(separator: "\n").map(String.init)
    } else {
        paths.append(arg)
    }
}

for path in paths {
    var line = path + "\t"
    if let data = FileManager.default.contents(atPath: path), let timeline = try? TelemetryParser.parseTimeline(data: data) {
        line += "OK\t[" + timeline.frames.map(frameJSON).joined(separator: ",") + "]"
    } else {
        line += "ERR"
    }
    // Unbuffered write: if the next file traps, this line is already out.
    FileHandle.standardOutput.write(Data((line + "\n").utf8))
}
