// simweb: Safari Web Inspector access to pages in a booted iOS simulator (Safari tabs, home-screen
// web apps, WKWebViews marked inspectable), using only Foundation. Speaks the webinspectord RPC
// protocol on the simulator's socket: 4-byte big-endian length + binary plist {__selector, __argument};
// inspector commands are WebKit protocol JSON wrapped in Target.sendMessageToTarget.
// Protocol reference: google/ios-webkit-debug-proxy (src/webinspector.c, src/rpc.c) and
// appium/appium-remote-debugger (lib/rpc).
//
//   pages · eval [-p MATCH] JS · console [-p MATCH] [sec] · perf [-p MATCH] [sec] · reload · net [-p MATCH] [sec] [reload] · clearcookies
// MATCH picks a page by URL or title substring; default: the page on screen. Device: MOBILE_DEVICE (UDID).
import Foundation

guard let cmd = args.first, let udid = env["MOBILE_DEVICE"] else { die("usage: MOBILE_DEVICE=UDID simweb pages|eval|console|perf|reload|net ...") }
var params = Array(args.dropFirst())
var match: String?
if let i = params.firstIndex(of: "-p"), i + 1 < params.count { match = params[i + 1]; params.removeSubrange(i...(i + 1)) }

// MARK: socket
func socketPath() -> String {
  let p = Process(); let pipe = Pipe()
  p.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
  p.arguments = ["simctl", "getenv", udid, "RWI_LISTEN_SOCKET"]
  p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
  try? p.run(); p.waitUntilExit()
  let s = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
  guard p.terminationStatus == 0, !s.isEmpty else { die("no inspector socket (is \(udid) booted?)") }
  return s
}
let fd = socket(AF_UNIX, SOCK_STREAM, 0)
var addr = sockaddr_un(); addr.sun_family = sa_family_t(AF_UNIX)
let path = socketPath()
withUnsafeMutableBytes(of: &addr.sun_path) { buf in _ = path.utf8CString.withUnsafeBytes { memcpy(buf.baseAddress!, $0.baseAddress!, min($0.count, buf.count - 1)) } }
let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
guard ok == 0 else { die("cannot connect to \(path)") }

func writeAll(_ d: Data) { d.withUnsafeBytes { var o = 0; while o < d.count { let n = write(fd, $0.baseAddress! + o, d.count - o); if n <= 0 { die("socket closed") }; o += n } } }
func readExact(_ n: Int) -> Data? {
  var d = Data(count: n), o = 0
  while o < n { let r = d.withUnsafeMutableBytes { read(fd, $0.baseAddress! + o, n - o) }; if r <= 0 { return nil }; o += r }
  return d
}
func rpc(_ selector: String, _ argument: [String: Any]) {
  let body = try! PropertyListSerialization.data(fromPropertyList: ["__selector": selector, "__argument": argument], format: .binary, options: 0)
  var len = UInt32(body.count).bigEndian
  writeAll(Data(bytes: &len, count: 4) + body)
}
// Reads one RPC message; nil when the deadline passes.
func receive(until deadline: Date) -> (String, [String: Any])? {
  var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
  let ms = Int32(max(0, deadline.timeIntervalSinceNow * 1000))
  guard poll(&pfd, 1, ms) > 0 else { return nil }
  guard let h = readExact(4) else { die("inspector closed the connection") }
  let n = Int(h.withUnsafeBytes { $0.load(as: UInt32.self) }.bigEndian)
  guard let body = readExact(n), let msg = try? PropertyListSerialization.propertyList(from: body, format: nil) as? [String: Any]
  else { die("bad message") }
  return (msg["__selector"] as? String ?? "", msg["__argument"] as? [String: Any] ?? [:])
}

// MARK: discovery
let connID = UUID().uuidString, senderID = UUID().uuidString
struct Page { let app: String; let appName: String; let id: Int; let url: String; let title: String; let active: Bool; var worker = false }
var apps: [String: (name: String, active: Bool)] = [:]
var pages: [Page] = []

func addListing(_ arg: [String: Any]) {
  let app = arg["WIRApplicationIdentifierKey"] as? String ?? ""
  pages.removeAll { $0.app == app }
  for (_, p) in arg["WIRListingKey"] as? [String: [String: Any]] ?? [:] {
    // Pages only (WIRTypeWebPage, …); iOS 27.2 lists no service workers.
    let t = p["WIRTypeKey"] as? String ?? ""
    // Pages, and service workers where the runtime lists them (iOS 27.2 doesn't); nothing else.
    let worker = t.contains("ServiceWorker")
    if !worker && !t.contains("Web") && !t.contains("Page") && !t.contains("Automation") { continue }
    pages.append(Page(app: app, appName: apps[app]?.name ?? app, id: p["WIRPageIdentifierKey"] as? Int ?? 0,
                      url: p["WIRURLKey"] as? String ?? "", title: p["WIRTitleKey"] as? String ?? "", active: apps[app]?.active ?? false, worker: worker))
  }
}

rpc("_rpc_reportIdentifier:", ["WIRConnectionIdentifierKey": connID])
var deadline = Date().addingTimeInterval(1.5)
var asked = Set<String>()
/// Applications and their pages as webinspectord reports them; returns how long to keep listening.
func handleListing(_ sel: String, _ arg: [String: Any]) -> TimeInterval? {
  switch sel {
  case "_rpc_reportConnectedApplicationList:", "_rpc_applicationConnected:", "_rpc_applicationUpdated:":
    let list = (arg["WIRApplicationDictionaryKey"] as? [String: [String: Any]]) ?? [(arg["WIRApplicationIdentifierKey"] as? String ?? ""): arg]
    for (id, info) in list where !id.isEmpty {
      apps[id] = (info["WIRApplicationNameKey"] as? String ?? id, (info["WIRIsApplicationActiveKey"] as? Int ?? 0) != 0)
      pages = pages.map { $0.app == id ? Page(app: $0.app, appName: apps[id]!.name, id: $0.id, url: $0.url, title: $0.title, active: apps[id]!.active, worker: $0.worker) : $0 }
      if asked.insert(id).inserted { rpc("_rpc_forwardGetListing:", ["WIRApplicationIdentifierKey": id, "WIRConnectionIdentifierKey": connID]) }
    }
    return 1.0
  case "_rpc_applicationSentListing:":
    addListing(arg)
    return 0.4
  default: return nil
  }
}
while let (sel, arg) = receive(until: deadline) {
  if let more = handleListing(sel, arg) { deadline = Date().addingTimeInterval(more) }
}
// Right after a boot webinspectord lists pages late: keep asking for up to 12 s before giving up.
let giveUp = Date().addingTimeInterval(12)
while pages.isEmpty, Date() < giveUp {
  for id in apps.keys { rpc("_rpc_forwardGetListing:", ["WIRApplicationIdentifierKey": id, "WIRConnectionIdentifierKey": connID]) }
  while let (sel, arg) = receive(until: Date().addingTimeInterval(1)), sel == "_rpc_applicationSentListing:" || pages.isEmpty {
    if sel == "_rpc_applicationSentListing:" { addListing(arg) }
    if !pages.isEmpty { break }
  }
}
// A web app just opened from the Home Screen connects and lists its page a moment after it shows; meanwhile
// only background pages are known, and a Safari tab behind it still says "visible". With no MATCH and no
// loaded page of the app in front, wait up to 5 s for one rather than pick a page that is not on screen.
// A page still at about:blank is one that is starting to load: wait for its address too.
func ready(_ p: Page) -> Bool { p.active && !p.worker && !p.url.isEmpty && p.url != "about:blank" }
if match == nil, cmd != "pages", !pages.contains(where: ready) {
  let until = Date().addingTimeInterval(5)
  while Date() < until, !pages.contains(where: ready) {
    for (id, a) in apps where a.active { rpc("_rpc_forwardGetListing:", ["WIRApplicationIdentifierKey": id, "WIRConnectionIdentifierKey": connID]) }
    while let (sel, arg) = receive(until: Date().addingTimeInterval(0.5)) { _ = handleListing(sel, arg) }
  }
}
pages.sort { ($0.active ? 0 : 1, $0.app, $0.id) < ($1.active ? 0 : 1, $1.app, $1.id) }

if cmd == "pages" {
  if pages.isEmpty { out("(no inspectable pages — open one in Safari or a home-screen web app)") }
  for p in pages { out("\(p.id)\t\(p.worker ? "sw" : p.appName)\(p.active ? " *" : "")\t\(p.url)\t\(p.title)") }
  exit(0)
}

pages.removeAll { $0.worker }
let candidates = match.map { m in pages.filter { $0.url.localizedCaseInsensitiveContains(m) || $0.title.localizedCaseInsensitiveContains(m) || String($0.id) == m } } ?? pages
guard var page = candidates.first else { die("no page\(match.map { " matching \"\($0)\"" } ?? "") (try: pages)") }

// MARK: inspector session on one page
var base: [String: Any] = [:]
var targetID: String?
var nextID = 1
var pendingInner: [Int: ([String: Any]) -> Void] = [:]

func sendRaw(_ msg: [String: Any]) { rpc("_rpc_forwardSocketData:", base.merging(["WIRSocketDataKey": jsonData(msg)]) { $1 }) }
func command(_ method: String, _ params: [String: Any] = [:], reply: (([String: Any]) -> Void)? = nil) {
  guard let targetID else { return }
  let inner = nextID; nextID += 1
  if let reply { pendingInner[inner] = reply }
  let message = jsonString(["id": inner, "method": method, "params": params])
  sendRaw(["id": nextID, "method": "Target.sendMessageToTarget", "params": ["targetId": targetID, "message": message]])
  nextID += 1
}
var consoleOn = false
var onEvent: (String, [String: Any]) -> Void = { _, _ in }
func onInner(_ m: [String: Any]) {
  if let id = m["id"] as? Int, let cb = pendingInner.removeValue(forKey: id) { cb(m); return }
  guard let method = m["method"] as? String, let params = m["params"] as? [String: Any] else { return }
  onEvent(method, params)
  guard consoleOn else { return }
  if method == "Console.messageAdded", let msg = params["message"] as? [String: Any] {
    let level = msg["level"] as? String ?? "log"
    let text = (msg["parameters"] as? [[String: Any]])?.map { describe($0) }.joined(separator: " ") ?? (msg["text"] as? String ?? "")
    let loc = (msg["url"] as? String).flatMap { u in u.isEmpty ? nil : " (\(URL(string: u)?.lastPathComponent ?? u):\(msg["line"] as? Int ?? 0))" } ?? ""
    out("[\(level)] \(text)\(level == "error" ? loc : "")")
  }
}
// Pumps messages until `done()` or the deadline.
func pump(until deadline: Date, _ done: () -> Bool = { false }) {
  while !done(), let (sel, arg) = receive(until: deadline) {
    guard sel == "_rpc_applicationSentData:", let data = arg["WIRMessageDataKey"] as? Data,
          let m = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
    let method = m["method"] as? String, params = m["params"] as? [String: Any]
    if method == "Target.targetCreated" || method == "Target.didCommitProvisionalTarget",
       let info = params?["targetInfo"] as? [String: Any] ?? params.map({ ["targetId": $0["newTargetId"] as Any] }),
       let id = info["targetId"] as? String { targetID = id }
    if method == "Target.dispatchMessageFromTarget", let s = params?["message"] as? String,
       let inner = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any] { onInner(inner) }
  }
}
/// Sends a command and waits for its reply (inner protocol message).
func call(_ method: String, _ params: [String: Any] = [:], timeout: Double = 15) -> [String: Any] {
  var reply: [String: Any]?
  command(method, params) { reply = $0 }
  pump(until: Date().addingTimeInterval(timeout)) { reply != nil }
  guard let reply else { die("no answer from the page (\(method))") }
  if let e = reply["error"] as? [String: Any] { die("\(method): \(e["message"] ?? e)") }
  return reply["result"] as? [String: Any] ?? [:]
}
func attach(_ p: Page) -> Bool {
  base = ["WIRApplicationIdentifierKey": p.app, "WIRConnectionIdentifierKey": connID, "WIRPageIdentifierKey": p.id, "WIRSenderKey": senderID]
  targetID = nil
  rpc("_rpc_forwardSocketSetup:", base.merging(["WIRAutomaticallyPause": false, "WIRMessageDataTypeChunkSupportedKey": 0]) { $1 })
  pump(until: Date().addingTimeInterval(3)) { targetID != nil }
  return targetID != nil
}
// Several candidates (e.g. Safari tabs): use the one on screen, else the first.
var attached = false
if candidates.count > 1 {
  for p in candidates {
    guard attach(p) else { continue }
    var state: String?
    command("Runtime.evaluate", ["expression": "document.visibilityState", "returnByValue": true]) {
      state = (($0["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? String ?? "?"
    }
    pump(until: Date().addingTimeInterval(2)) { state != nil }
    if state == "visible" { page = p; attached = true; break }
    rpc("_rpc_forwardDidClose:", base)
  }
}
if !attached { guard attach(page) else { die("page \(page.id) did not open an inspector target") } }

switch cmd {
case "eval":
  guard let source = params.first else { die("eval \"js\"") }
  _ = call("Console.enable"); consoleOn = true   // output the code causes is printed before the result; earlier history is not
  /// Evaluates as a user gesture; resolves a promise; returns {result, wasThrown} with the value fetched where JSON can hold it.
  func evaluate(_ js: String) -> [String: Any] {
    var r = call("Runtime.evaluate", ["expression": js, "objectGroup": "console", "includeCommandLineAPI": true, "generatePreview": true, "emulateUserGesture": true])
    if r["wasThrown"] as? Bool != true, let o = r["result"] as? [String: Any], let id = o["objectId"] as? String, o["className"] as? String == "Promise" {
      r = call("Runtime.awaitPromise", ["promiseObjectId": id, "returnByValue": false, "generatePreview": true], timeout: 30)
    }
    if r["wasThrown"] as? Bool != true, let o = r["result"] as? [String: Any], let id = o["objectId"] as? String, o["subtype"] as? String != "node",
       let v = call("Runtime.callFunctionOn", ["objectId": id, "functionDeclaration": "function () { return this }", "returnByValue": true])["result"] as? [String: Any],
       v["value"] != nil { r["result"] = v }
    return r
  }
  // WebKit has no top-level await: on a SyntaxError, retry as an async expression, then as an async function body.
  var r: [String: Any] = [:]
  for js in [source, "(async () => (\(source)))()", "(async () => { \(source) })()"] {
    r = evaluate(js)
    guard source.contains("await"), r["wasThrown"] as? Bool == true, describe(r["result"] as? [String: Any]).hasPrefix("SyntaxError") else { break }
  }
  pump(until: Date().addingTimeInterval(0.3))   // late logs from timers the code started
  if r["wasThrown"] as? Bool == true { die("threw: \(describe(r["result"] as? [String: Any]))") }
  out(describe(r["result"] as? [String: Any]))
case "clearcookies":
  // All cookies of the page, HttpOnly ones included (page JavaScript can't see those).
  let cookies = call("Page.getCookies")["cookies"] as? [[String: Any]] ?? []
  for c in cookies { _ = call("Page.deleteCookie", ["cookieName": c["name"] as? String ?? "", "url": page.url]) }
  out("\(cookies.count) cookies")
case "console":
  consoleOn = true
  command("Console.enable")
  let secs = Double(params.first ?? "10") ?? 10
  pump(until: secs == 0 ? .distantFuture : Date().addingTimeInterval(secs))
case "perf":
  // A Safari "Timelines" recording: CPU and memory tracking plus every layout / style / paint / script
  // record with its duration, and rendering frames. Record times come from the inspector's stopwatch,
  // which only Page.enable starts (WebKit InspectorPageAgent), as Safari's own Web Inspector does.
  let secs = Double(params.first ?? "3") ?? 3
  var cpu: [Double] = [], mainThread: [Double] = [], memory: [[String: Any]] = []
  var work: [String: (count: Int, ms: Double, maxMs: Double)] = [:]
  var frames: [Double] = []
  func record(_ r: [String: Any]) {
    let type = r["type"] as? String ?? "?"
    let ms = max(0, ((r["endTime"] as? Double ?? 0) - (r["startTime"] as? Double ?? 0)) * 1000)
    if type == "RenderingFrame" { frames.append(ms) }
    else { let w = work[type] ?? (0, 0, 0); work[type] = (w.count + 1, w.ms + ms, max(w.maxMs, ms)) }
    (r["children"] as? [[String: Any]])?.forEach(record)
  }
  let previous = onEvent
  onEvent = { method, params in
    let e = params["event"] as? [String: Any] ?? [:]
    if method == "CPUProfiler.trackingUpdate" {
      cpu.append(e["usage"] as? Double ?? 0)
      if let main = (e["threads"] as? [[String: Any]])?.first(where: { ($0["type"] as? String) == "main" }) { mainThread.append(main["usage"] as? Double ?? 0) }
    }
    if method == "Memory.trackingUpdate" { memory = e["categories"] as? [[String: Any]] ?? memory }
    if method == "Timeline.eventRecorded", let r = params["record"] as? [String: Any] { record(r) }
    previous(method, params)
  }
  _ = call("Page.enable")   // without it timeline records carry no timestamps
  command("CPUProfiler.startTracking"); command("Memory.startTracking")
  command("Timeline.setInstruments", ["instruments": ["Timeline"]]); command("Timeline.start")
  pump(until: Date().addingTimeInterval(secs))
  command("CPUProfiler.stopTracking"); command("Memory.stopTracking")
  _ = call("Timeline.stop")
  func stat(_ xs: [Double]) -> String { xs.isEmpty ? "n/a" : String(format: "avg %.1f%%  max %.1f%%", xs.reduce(0, +) / Double(xs.count), xs.max()!) }
  out("cpu (web process)  \(stat(cpu))   main thread \(stat(mainThread))   samples \(cpu.count)")
  if !frames.isEmpty {
    out(String(format: "frames %d (%.0f/s)  avg %.1f ms  max %.1f ms  over 16.7 ms: %d", frames.count, Double(frames.count) / secs,
               frames.reduce(0, +) / Double(frames.count), frames.max()!, frames.filter { $0 > 16.7 }.count))
  }
  if work.isEmpty { out("work: none (page idle)") }
  for (type, w) in work.sorted(by: { ($0.value.ms, $0.value.count) > ($1.value.ms, $1.value.count) }).prefix(10) {
    out(String(format: "  %@  %d× (%.0f/s)  total %.1f ms  max %.2f ms", type as NSString, w.count, Double(w.count) / secs, w.ms, w.maxMs))
  }
  let mb = { (b: Any?) in String(format: "%.1f MB", Double((b as? Int) ?? 0) / 1_048_576) }
  if !memory.isEmpty {
    let total = memory.reduce(0) { $0 + (($1["size"] as? Int) ?? 0) }
    out("memory \(mb(total)): " + memory.map { "\($0["type"] ?? "?") \(mb($0["size"]))" }.joined(separator: ", "))
  }
case "net":
  // Request log: every load the page makes, with where the response came from (network, memory/disk
  // cache, service worker), status, size and time. "reload" as an argument reloads first (a full load).
  let secs = Double(params.first(where: { Double($0) != nil }) ?? "3") ?? 3
  var reqs: [String: NetRequest] = [:], order: [String] = []
  let previous = onEvent
  onEvent = { method, params in
    let id = params["requestId"] as? String ?? ""
    switch method {
    case "Network.requestWillBeSent":
      if reqs[id] == nil { order.append(id) }
      var r = reqs[id] ?? NetRequest()
      r.url = (params["request"] as? [String: Any])?["url"] as? String ?? ""; r.type = params["type"] as? String ?? ""
      r.start = params["timestamp"] as? Double ?? 0; reqs[id] = r
    case "Network.responseReceived":
      let resp = params["response"] as? [String: Any] ?? [:]
      reqs[id]?.status = resp["status"] as? Int ?? 0; reqs[id]?.source = resp["source"] as? String ?? ""
      if let t = params["type"] as? String { reqs[id]?.type = t }
    case "Network.requestServedFromMemoryCache":
      if reqs[id] == nil { order.append(id); reqs[id] = NetRequest() }
      let res = params["resource"] as? [String: Any] ?? [:]
      reqs[id]?.url = res["url"] as? String ?? ""; reqs[id]?.source = "memory-cache"; reqs[id]?.status = 200
    case "Network.loadingFinished":
      reqs[id]?.end = params["timestamp"] as? Double ?? 0
      reqs[id]?.bytes = ((params["metrics"] as? [String: Any])?["responseBodyBytesReceived"] as? Int) ?? 0
    case "Network.loadingFailed":
      reqs[id]?.end = params["timestamp"] as? Double ?? 0; reqs[id]?.error = params["errorText"] as? String ?? "failed"
    default: break
    }
    previous(method, params)
  }
  _ = call("Page.enable"); _ = call("Network.enable")
  if params.contains("reload") { command("Page.reload", ["ignoreCache": false]) }
  pump(until: Date().addingTimeInterval(secs))
  printRequests(order, reqs, pageURL: page.url, seconds: secs)
case "reload":
  _ = call("Page.reload", ["ignoreCache": true])
  out("reloaded \(page.url)")
default:
  die("unknown command \(cmd)")
}
rpc("_rpc_forwardDidClose:", base)
