// The touch commands both platforms share. A platform only supplies `Digitizer`: how to send one
// contact frame (normalised native coordinates). Everything else — gestures, paths, orientation,
// the touch log for recordings — lives here.
import Foundation

typealias P = (x: Double, y: Double)
func lerp(_ a: P, _ b: P, _ t: Double) -> P { (a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t) }

enum Phase: Int { case start = 0, move = 1, end = 2 }

/// The screen as currently shown (points), mapped onto the native portrait panel.
struct Screen {
  let panelW: Double, panelH: Double   // native portrait panel, points
  let orientation: String              // portrait | landscape-left | landscape-right | pud
  var landscape: Bool { orientation.hasPrefix("landscape") }
  var w: Double { landscape ? panelH : panelW }
  var h: Double { landscape ? panelW : panelH }

  /// A point as shown -> 0...1 on the native panel. landscape-left is verified on iOS and Android
  /// (native (300,300) shows at (300, panelW-300)); the others follow by symmetry.
  func normalized(_ p: P) -> P {
    let n: P
    switch orientation {
    case "landscape-left": n = (panelW - p.y, p.x)
    case "landscape-right": n = (p.y, panelH - p.x)
    case "pud": n = (panelW - p.x, panelH - p.y)
    default: n = p
    }
    return (min(max(n.x / panelW, 0), 1), min(max(n.y / panelH, 0), 1))
  }
  /// The native edge a point starts on: 1 top, 2 left, 3 bottom, 4 right, 0 none (IndigoHIDEdge numbering).
  func edge(_ p: P) -> Int {
    let n = normalized(p)
    return n.y < 0.01 ? 1 : n.y > 0.99 ? 3 : n.x < 0.01 ? 2 : n.x > 0.99 ? 4 : 0
  }
}

/// Sends one frame: one or two fingers (normalised native 0...1), phase, native edge (0 = none).
typealias Digitizer = (_ a: P, _ b: P?, _ phase: Phase, _ edge: Int) -> Void

/// Runs a touch command (tap, doubletap, swipe, pinch, rotate, twofinger, edge, gesture) given in points
/// as shown. `settle` is called before a gesture's `run` step so earlier input has landed. Returns false
/// for any other command.
func runTouchCommand(_ screen: Screen, settle: () -> Void, _ send: Digitizer) -> Bool {
  // While a recording runs, contacts are logged next to the video for touch indicators.
  let log = env["MOBILE_TOUCHLOG"].flatMap { path -> FileHandle? in
    if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
    let h = FileHandle(forWritingAtPath: path); h?.seekToEndOfFile(); return h
  }
  var fingers = ""   // contacts now down, "x,y;x2,y2", for screenshots taken by `run` steps
  var edgeCode = 0
  func touch(_ a: P, _ b: P?, _ phase: Phase) {
    fingers = phase == .end ? "" : [a, b].compactMap { $0 }.map { "\($0.x),\($0.y)" }.joined(separator: ";")
    log?.write(Data(String(format: "%.4f %d %.1f %.1f %@ %.0fx%.0f\n", Date().timeIntervalSince1970, phase.rawValue, a.x, a.y,
                           b.map { String(format: "%.1f %.1f", $0.x, $0.y) } ?? "-", screen.w, screen.h).utf8))
    send(screen.normalized(a), b.map(screen.normalized), phase, edgeCode)
  }
  /// Moves one or two fingers along path(t), t in 0...1, over `secs` at 60 Hz.
  func gesture(_ secs: Double, hold: Double = 0, _ path: (Double) -> (P, P?)) {
    let steps = max(2, Int(secs * 60))
    let (a0, b0) = path(0)
    touch(a0, b0, .start); pause(hold)
    for i in 1..<steps { let (a, b) = path(Double(i) / Double(steps)); touch(a, b, .move); pause(secs / Double(steps)) }
    let (a1, b1) = path(1)
    touch(a1, b1, .end)
  }

  switch args.first ?? "" {
  case "tap":
    // iOS turns contacts shorter than ~80 ms into no click.
    let p = (num(1), num(2)); touch(p, nil, .start); pause(num(3, 0.1)); touch(p, nil, .end)
  case "doubletap":
    let p = (num(1), num(2)); for _ in 0..<2 { touch(p, nil, .start); pause(0.05); touch(p, nil, .end); pause(0.08) }
  case "swipe":
    let a = (num(1), num(2)), b = (num(3), num(4))
    gesture(num(5, 0.3), hold: num(6, 0)) { t in (lerp(a, b, t), nil) }
  case "pinch":
    let (cx, cy, r1, r2) = (num(1), num(2), num(3), num(4))
    gesture(num(5, 0.5)) { t in let r = r1 + (r2 - r1) * t; return ((cx - r, cy), (cx + r, cy)) }
  case "rotate":
    let (cx, cy, r, deg) = (num(1), num(2), num(3), num(4))
    gesture(num(5, 0.6)) { t in
      let a = deg * t * .pi / 180
      return ((cx - r * cos(a), cy - r * sin(a)), (cx + r * cos(a), cy + r * sin(a)))
    }
  case "twofinger":
    let a = (num(1), num(2)), b = (num(3), num(4)), gap = 20.0
    gesture(num(5, 0.3)) { t in let p = lerp(a, b, t); return ((p.x - gap, p.y), (p.x + gap, p.y)) }
  case "edge":
    // System edge gestures; the native edge is flagged so the OS treats them as such.
    let w = screen.w, h = screen.h
    let paths: [String: (P, P)] = ["left": ((1, h / 2), (w * 0.6, h / 2)), "right": ((w - 1, h / 2), (w * 0.4, h / 2)),
                                   "top": ((w / 2, 1), (w / 2, h * 0.6)), "bottom": ((w / 2, h - 1), (w / 2, h * 0.55)),
                                   "topright": ((w - 20, 1), (w - 20, h * 0.5))]
    guard args.count > 1, let (a, b) = paths[args[1].lowercased()] else { die("edge left|right|top|bottom|topright [sec]") }
    edgeCode = screen.edge(a)
    gesture(num(2, 0.25)) { t in (lerp(a, b, t), nil) }
  case "gesture":
    // Steps separated by ";" or newlines (stdin when no argument); fingers stay down between steps:
    //   down X Y [X2 Y2] | move X Y [X2 Y2] [sec] | hold sec | run COMMAND | up
    // `run`: a mobile command (shot, eval …) runs for this platform and device; anything else is a
    // shell command (with `mobile` on PATH). MOBILE_RUN / MOBILE_COMMANDS come from common.sh.
    let script = args.count > 1 ? args[1] : String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
    var a: P?, b: P?
    for raw in script.split(whereSeparator: { $0 == ";" || $0 == "\n" }) {
      let words = raw.split(separator: " ").map(String.init)
      guard let op = words.first else { continue }
      let n = words.dropFirst().compactMap(Double.init)
      switch op {
      case "down":
        guard n.count >= 2, a == nil else { die("gesture: down X Y [X2 Y2] (fingers must be up)") }
        a = (n[0], n[1]); b = n.count >= 4 ? (n[2], n[3]) : nil
        touch(a!, b, .start)
      case "move":
        guard let from = a, n.count >= 2 else { die("gesture: move needs a finger down") }
        let to: P = (n[0], n[1]), toB: P? = n.count >= 4 ? (n[2], n[3]) : b, fromB = b
        let secs = n.count == 3 ? n[2] : n.count >= 5 ? n[4] : 0.2, steps = max(1, Int(secs * 60))
        for i in 1...steps {
          let t = Double(i) / Double(steps)
          touch(lerp(from, to, t), fromB.flatMap { fb in toB.map { lerp(fb, $0, t) } }, .move)
          pause(secs / Double(steps))
        }
        a = to; b = toB
      case "hold":
        pause(n.first ?? 0.5)
      case "run":
        settle()   // input so far has landed before the command looks at the screen
        let cmd = raw.drop(while: { $0 == " " }).dropFirst(3).trimmingCharacters(in: .whitespaces)
        let mobileCommand = (env["MOBILE_COMMANDS"] ?? "").split(separator: " ").contains { $0 == cmd.split(separator: " ").first ?? "" }
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", mobileCommand ? "\(env["MOBILE_RUN"] ?? "mobile") \(cmd)" : cmd]
        p.environment = env.merging(["MOBILE_TOUCHES": fingers, "MOBILE_SCREEN": "\(screen.w)x\(screen.h)"]) { $1 }
        try? p.run(); p.waitUntilExit()
      case "up":
        guard let at = a else { die("gesture: up without down") }
        touch(at, b, .end); a = nil; b = nil
      default:
        die("gesture: unknown step \"\(op)\"")
      }
    }
    if let at = a { touch(at, b, .end) }   // never leave a finger down
  default:
    return false
  }
  return true
}
