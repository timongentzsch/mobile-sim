// droidhid: Android emulator touch through its console (`event send`, multitouch protocol B), so fingers stay
// down across steps and several move together. Touch commands come from Touch.swift.
// Environment: MOBILE_CONSOLE (console port), MOBILE_PANEL (native panel WxH points), MOBILE_ORIENT.
import Foundation

guard let panel = size(env["MOBILE_PANEL"]) else { die("MOBILE_PANEL not set (run through mobile)") }
let screen = Screen(panelW: panel.0, panelH: panel.1, orientation: env["MOBILE_ORIENT"] ?? "portrait")

// MARK: console connection
guard let port = env["MOBILE_CONSOLE"].flatMap(UInt16.init) else { die("MOBILE_CONSOLE not set (run through mobile)") }
let fd = socket(AF_INET, SOCK_STREAM, 0)
var addr = sockaddr_in(); addr.sin_family = sa_family_t(AF_INET); addr.sin_port = port.bigEndian; addr.sin_addr.s_addr = inet_addr("127.0.0.1")
guard withUnsafePointer(to: &addr, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }) == 0
else { die("no emulator console on port \(port)") }
var buffer: [UInt8] = []
/// Reads to the next line starting with OK or KO (bytes, not String: "\r\n" is a single Character).
func reply() -> String {
  var chunk = [UInt8](repeating: 0, count: 4096)
  while true {
    var start = 0
    for i in 0..<buffer.count where buffer[i] == 10 {
      let line = String(decoding: buffer[start..<i], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
      start = i + 1
      if line.hasPrefix("OK") || line.hasPrefix("KO") { buffer.removeFirst(start); return line }
    }
    let n = read(fd, &chunk, chunk.count)
    if n <= 0 { die("console closed") }
    buffer += chunk[0..<n]
  }
}
func console(_ line: String) {
  _ = (line + "\n").withCString { write(fd, $0, strlen($0)) }
  let r = reply()
  if r.hasPrefix("KO") { die("console refused \"\(line)\": \(r)") }
}
_ = reply()   // banner
if let token = try? String(contentsOfFile: NSHomeDirectory() + "/.emulator_console_auth_token", encoding: .utf8) {
  console("auth \(token.trimmingCharacters(in: .whitespacesAndNewlines))")
}

// MARK: touch: one slot per finger; tracking id -1 lifts it; pressure must be non-zero (0 reads as no contact).
var fingersDown = 0
let touched = runTouchCommand(screen, settle: {}) { a, b, phase, _ in
  var parts: [String] = []
  for (i, f) in [a, b].compactMap({ $0 }).enumerated() {
    parts.append("EV_ABS:ABS_MT_SLOT:\(i)")
    if phase == .end { parts.append("EV_ABS:ABS_MT_TRACKING_ID:-1"); continue }
    if phase == .start || i >= fingersDown { parts.append("EV_ABS:ABS_MT_TRACKING_ID:\(i + 1)") }
    parts += ["EV_ABS:ABS_MT_POSITION_X:\(Int(f.x * 32767))", "EV_ABS:ABS_MT_POSITION_Y:\(Int(f.y * 32767))", "EV_ABS:ABS_MT_PRESSURE:80"]
  }
  console("event send " + (parts + ["EV_SYN:0:0"]).joined(separator: " "))
  fingersDown = phase == .end ? 0 : (b == nil ? 1 : 2)
}
if !touched { die("unknown command \(args.first ?? "")") }
close(fd)
