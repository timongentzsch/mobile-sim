// simhid: iOS simulator input over XPC to the simulator's dtuhidd services — the path Xcode 27's DeviceHub uses
// (wire format: facebook/idb, MIT: FBSimulatorControl/HID/DTUHIDModels.swift, XPC/SimulatorXPCConnection.swift).
// Touch commands come from Touch.swift; this file adds the iOS transport and iOS-only commands:
//   button NAME|PAGE:USAGE [holdSec] · buttons · type TEXT · key USAGE · orient NAME · purple-orient N
//   hinge DEG [sec] [fromDeg] · chrome · scale · size
// Environment: MOBILE_DEVICE (UDID), MOBILE_ORIENT, MOBILE_PANEL (native panel WxH points, default main screen),
// MOBILE_TARGET (digitizer: 0 main, 3 = iPhone Duo inner screen).
import Foundation
import XPC

guard let command = args.first, let udid = env["MOBILE_DEVICE"] else { die("usage: MOBILE_DEVICE=UDID simhid COMMAND ...") }

// MARK: SimDevice from CoreSimulator (Objective-C runtime, no headers)
let developerDir = env["DEVELOPER_DIR"] ?? "/Applications/Xcode.app/Contents/Developer"
guard dlopen("/Library/Developer/PrivateFrameworks/CoreSimulator.framework/CoreSimulator", RTLD_NOW) != nil else { die("cannot load CoreSimulator") }
func imp<T>(_ obj: AnyObject, _ sel: String, _: T.Type) -> T {
  guard let m = class_getMethodImplementation(object_getClass(obj), NSSelectorFromString(sel)) else { die("no \(sel)") }
  return unsafeBitCast(m, to: T.self)
}
typealias ErrPtr = UnsafeMutablePointer<NSError?>
var err: NSError?
guard let contextClass: AnyObject = NSClassFromString("SimServiceContext"),
      let context = imp(contextClass, "sharedServiceContextForDeveloperDir:error:", (@convention(c) (AnyObject, Selector, NSString, ErrPtr) -> AnyObject?).self)(
        contextClass, NSSelectorFromString("sharedServiceContextForDeveloperDir:error:"), developerDir as NSString, &err),
      let deviceSet = imp(context, "defaultDeviceSetWithError:", (@convention(c) (AnyObject, Selector, ErrPtr) -> AnyObject?).self)(
        context, NSSelectorFromString("defaultDeviceSetWithError:"), &err),
      let device = (deviceSet.value(forKey: "devices") as? [NSObject])?.first(where: { ($0.value(forKey: "UDID") as? UUID)?.uuidString == udid.uppercased() })
else { die("no simulator \(udid) \(err?.localizedDescription ?? "")") }
func lookup(_ service: String) -> mach_port_t {
  imp(device, "lookup:error:", (@convention(c) (AnyObject, Selector, NSString, ErrPtr) -> mach_port_t).self)(
    device, NSSelectorFromString("lookup:error:"), service as NSString, &err)
}

let deviceType = device.value(forKey: "deviceType") as! NSObject
let scale = (deviceType.value(forKey: "mainScreenScale") as! NSNumber).doubleValue
let mainPixels = deviceType.value(forKey: "mainScreenSize") as! CGSize
let panel = size(env["MOBILE_PANEL"]) ?? (mainPixels.width / scale, mainPixels.height / scale)
let screen = Screen(panelW: panel.0, panelH: panel.1, orientation: env["MOBILE_ORIENT"] ?? "portrait")
let chromeDir = "/Library/Developer/DeviceKit/Chrome/" + ((deviceType.value(forKey: "chromeIdentifier") as? String)?.split(separator: ".").last.map(String.init) ?? "") + ".devicechrome"

// MARK: buttons — one table: this device's DeviceKit chrome buttons (name -> HID page/usage), software buttons,
// and the short names shared with Android (volup, voldown, power, lock, side).
var buttonTable: [String: (UInt64, UInt64)] = ["home": (0x0C, 0x40), "siri": (0x0C, 0xCF), "playpause": (0x0C, 0xCD)]
func walkChrome(_ o: Any) {
  if let d = o as? [String: Any] {
    if let name = d["name"] as? String, let page = d["usagePage"] as? Int, let usage = d["usage"] as? Int { buttonTable[name] = (UInt64(page), UInt64(usage)) }
    d.values.forEach(walkChrome)
  } else if let a = o as? [Any] { a.forEach(walkChrome) }
}
if let data = try? Data(contentsOf: URL(fileURLWithPath: chromeDir + "/Contents/Resources/chrome.json")),
   let json = try? JSONSerialization.jsonObject(with: data) { walkChrome(json) }
for (alias, name) in [("volup", "volume-up"), ("voldown", "volume-down"), ("lock", "power"), ("side", "side-button")] {
  if let b = buttonTable[name] { buttonTable[alias] = b }
}
if buttonTable["power"] == nil, let side = buttonTable["side-button"] { buttonTable["power"] = side; buttonTable["lock"] = side }

// MARK: commands that need no input connection
switch command {
case "chrome": out(chromeDir); exit(0)
case "scale": out(String(Int(scale))); exit(0)
case "size": out("\(Int(screen.w)) \(Int(screen.h))"); exit(0)   // points, as currently shown
case "buttons":
  for (name, b) in buttonTable.sorted(by: { $0.key < $1.key }) { out("\(name)\t0x\(String(b.0, radix: 16)):0x\(String(b.1, radix: 16))") }
  exit(0)
case "purple-orient":
  // Rotation on runtimes without device motion: a GSEvent (type 50) mach message to SpringBoard's
  // PurpleWorkspacePort (facebook/idb SimulatorPurpleHID.swift). 1 portrait, 2 upside down, 3/4 landscape.
  let port = lookup("PurpleWorkspacePort")
  guard port != MACH_PORT_NULL else { die("no PurpleWorkspacePort") }
  var buf = [UInt8](repeating: 0, count: 112)
  func put(_ v: UInt32, _ at: Int) { withUnsafeBytes(of: v.littleEndian) { for (i, b) in $0.enumerated() { buf[at + i] = b } } }
  put(0x13, 0x00); put(108, 0x04); put(port, 0x08); put(0x7B, 0x14)   // mach header: COPY_SEND, size, port, id
  put(50 | 0x2_0000, 0x18); put(4, 0x48); put(UInt32(num(1)), 0x4C)    // GSEvent orientation changed, 4-byte record
  let kr = buf.withUnsafeMutableBytes { raw in
    mach_msg(raw.baseAddress!.assumingMemoryBound(to: mach_msg_header_t.self), MACH_SEND_MSG | MACH_SEND_TIMEOUT, 108, 0, mach_port_t(MACH_PORT_NULL), 2000, mach_port_t(MACH_PORT_NULL))
  }
  guard kr == KERN_SUCCESS else { die("orientation send failed (\(kr))") }
  exit(0)
default: break
}

// MARK: XPC connection to dtuhidd
// Rotation and hinge go to the vendor-defined service (dtuhidd then keeps touch routing in step); the rest to the digitizer service.
let service = ["orient", "hinge"].contains(command) ? "com.apple.coredevice.feature.remote.hid.vendordefined"
                                                    : "com.apple.coredevice.feature.remote.hid.digitizer"
let port = lookup(service)
guard port != MACH_PORT_NULL else { die("\(service) not found (is the simulator booted?)") }
func cfunc<T>(_ name: String, _: T.Type) -> T {
  guard let p = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else { die("missing \(name)") }   // RTLD_DEFAULT
  return unsafeBitCast(p, to: T.self)
}
let endpointFromPort = cfunc("xpc_endpoint_create_mach_port_4sim", (@convention(c) (mach_port_t, UInt64, UInt64) -> Unmanaged<AnyObject>?).self)
let connectionFromEndpoint = cfunc("xpc_connection_create_from_endpoint", (@convention(c) (xpc_object_t) -> Unmanaged<AnyObject>?).self)
let enableSim2Host = cfunc("xpc_connection_enable_sim2host_4sim", (@convention(c) (xpc_connection_t) -> Void).self)
guard let endpoint = endpointFromPort(port, 0, 0)?.takeRetainedValue() as? xpc_object_t,
      let conn = connectionFromEndpoint(endpoint)?.takeRetainedValue() as? xpc_connection_t
else { die("could not create the XPC connection") }
enableSim2Host(conn)   // without this the daemon sees the peer but never a payload
let queue = DispatchQueue(label: "simhid")
xpc_connection_set_target_queue(conn, queue)
xpc_connection_set_event_handler(conn) { _ in }
xpc_connection_resume(conn)

func dict(_ fill: (xpc_object_t) -> Void) -> xpc_object_t { let d = xpc_dictionary_create(nil, nil, 0); fill(d); return d }
func message(_ type: String, _ payload: xpc_object_t, barrier: Bool = false) -> xpc_object_t {
  dict {
    xpc_dictionary_set_string($0, "messageType", type); xpc_dictionary_set_bool($0, "isBarrier", barrier)
    xpc_dictionary_set_string($0, "featureIdentifier", service); xpc_dictionary_set_value($0, "payload", payload)
  }
}
func send(_ type: String, _ payload: xpc_object_t) { xpc_connection_send_message(conn, message(type, payload)) }
func keyboard(_ usage: UInt64, _ state: UInt64) -> xpc_object_t {
  dict { xpc_dictionary_set_uint64($0, "usageCode", usage); xpc_dictionary_set_uint64($0, "state", state) }
}
/// Round-trips a barrier: proves dtuhidd is alive (demand-launched; slow right after boot) and that it has
/// consumed everything sent before it.
func barrier(attempts: Int = 1) {
  for attempt in 1...attempts {
    let done = DispatchSemaphore(value: 0)
    var failed = false
    xpc_connection_send_message_with_reply(conn, message("IndigoKeyboardButtonEvent", keyboard(0, 2), barrier: true), queue) { reply in
      failed = xpc_get_type(reply) == XPC_TYPE_ERROR; done.signal()
    }
    if done.wait(timeout: .now() + 4) == .success && !failed { return }
    if attempt < attempts { pause(2) }
  }
  die("input service did not answer (try again in a few seconds)")
}
barrier(attempts: 3)

// MARK: touch
let target = UInt64(env["MOBILE_TARGET"] ?? "0") ?? 0
let touched = runTouchCommand(screen, settle: { barrier() }) { a, b, phase, edge in
  func point(_ p: P) -> xpc_object_t { dict { xpc_dictionary_set_double($0, "x", p.x); xpc_dictionary_set_double($0, "y", p.y) } }
  send("IndigoDigitizerEvent", dict {
    xpc_dictionary_set_value($0, "pointOne", point(a))
    if let b { xpc_dictionary_set_value($0, "pointTwo", point(b)) }
    xpc_dictionary_set_uint64($0, "eventType", UInt64(phase.rawValue))
    xpc_dictionary_set_uint64($0, "edge", UInt64(edge))
    xpc_dictionary_set_uint64($0, "target", target)
  })
}

// MARK: buttons, keyboard, device state
/// US keyboard: character -> (HID usage, shift).
func usage(_ c: Character) -> (UInt64, Bool)? {
  if let a = c.asciiValue {
    switch a {
    case 97...122: return (UInt64(a - 97 + 4), false)   // a-z
    case 65...90: return (UInt64(a - 65 + 4), true)     // A-Z
    case 49...57: return (UInt64(a - 49 + 30), false)   // 1-9
    case 48: return (39, false)                         // 0
    default: break
    }
  }
  let table: [Character: (UInt64, Bool)] = [
    "\n": (40, false), "\t": (43, false), " ": (44, false), "-": (45, false), "_": (45, true), "=": (46, false), "+": (46, true),
    "[": (47, false), "{": (47, true), "]": (48, false), "}": (48, true), "\\": (49, false), "|": (49, true),
    ";": (51, false), ":": (51, true), "'": (52, false), "\"": (52, true), "`": (53, false), "~": (53, true),
    ",": (54, false), "<": (54, true), ".": (55, false), ">": (55, true), "/": (56, false), "?": (56, true),
    "!": (30, true), "@": (31, true), "#": (32, true), "$": (33, true), "%": (34, true), "^": (35, true),
    "&": (36, true), "*": (37, true), "(": (38, true), ")": (39, true)]
  return table[c]
}
func key(_ code: UInt64, shift: Bool = false) {
  if shift { send("IndigoKeyboardButtonEvent", keyboard(225, 1)) }
  send("IndigoKeyboardButtonEvent", keyboard(code, 1)); send("IndigoKeyboardButtonEvent", keyboard(code, 2))
  if shift { send("IndigoKeyboardButtonEvent", keyboard(225, 2)) }
}
/// DeviceHub's own control event: HID page 0xFF61 / usage 0x5B with an IOCFSerialize'd {provider, source, type, value}
/// (skarol/duoctl, artemnovichkov/hinge, MIT), under both provider names DeviceHub has used.
func control(_ source: String, _ type: String, _ value: Any) {
  guard let sym = dlsym(dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW), "IOCFSerialize") else { die("IOCFSerialize unavailable") }
  let serialize = unsafeBitCast(sym, to: (@convention(c) (CFTypeRef, CFOptionFlags) -> Unmanaged<CFData>?).self)
  for provider in ["com.apple.Virtualization.VirtualMachines", "com.apple.Virtualization"] {
    let payload = ["provider": provider, "source": source, "type": type, "value": value] as CFDictionary
    guard let data = serialize(payload, 1)?.takeRetainedValue() as Data? else { die("could not serialize \(source)") }
    send("IndigoVendorDefinedEvent", dict { d in
      xpc_dictionary_set_uint64(d, "usagePage", 0xFF61); xpc_dictionary_set_uint64(d, "usage", 0x5B); xpc_dictionary_set_uint64(d, "version", 0)
      data.withUnsafeBytes { xpc_dictionary_set_data(d, "data", $0.baseAddress!, data.count) }
    })
  }
}

if !touched {
  switch command {
  case "button":
    guard args.count > 1 else { die("button \(buttonTable.keys.sorted().joined(separator: "|"))|PAGE:USAGE [holdSec]") }
    let raw = args[1].lowercased().split(separator: ":").map { s in s.hasPrefix("0x") ? UInt64(s.dropFirst(2), radix: 16) : UInt64(s) }
    guard let (page, code) = buttonTable[args[1].lowercased()] ?? (raw.count == 2 && raw.allSatisfy { $0 != nil } ? (raw[0]!, raw[1]!) : nil)
    else { die("unknown button \(args[1]) (try: buttons)") }
    for (state, wait) in [(UInt64(1), num(2, 0.05)), (2, 0.05)] {
      send("IndigoButtonEvent", dict { xpc_dictionary_set_uint64($0, "usagePage", page); xpc_dictionary_set_uint64($0, "usageCode", code); xpc_dictionary_set_uint64($0, "state", state) })
      pause(wait)
    }
  case "type":
    guard args.count > 1 else { die("type \"text\"") }
    for c in args[1] { guard let (code, shift) = usage(c) else { die("cannot type \"\(c)\"") }; key(code, shift: shift) }
  case "key":
    key(UInt64(num(1)))
  case "orient":
    let names = ["portrait", "pud", "landscape-left", "landscape-right", "faceup", "facedown"]
    guard args.count > 1, names.contains(args[1]) else { die("orient \(names.joined(separator: "|"))") }
    control("orientation-picker-control", "enum", args[1])
  case "hinge":
    // Sweeps the angle sensor (smoothstep, 60 Hz): iOS stops switching screens after an instant jump.
    let to = min(max(num(1), 0), 180), secs = num(2, 0.6), from = num(3, to), steps = max(1, Int(secs * 60))
    for i in 1...steps {
      let t = Double(i) / Double(steps)
      control("hinge-slider-control", "range", from + (to - from) * t * t * (3 - 2 * t)); pause(secs / Double(steps))
    }
  default:
    die("unknown command \(command)")
  }
}
barrier(); pause(0.08)   // the daemon has consumed every event
