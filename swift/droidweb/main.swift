// droidweb: Chrome on an Android emulator/device through the Chrome DevTools Protocol (Foundation's
// URLSessionWebSocketTask, no dependencies). The `mobile` front end forwards Chrome's devtools socket.
//   pages · eval [-p MATCH] JS · console [-p MATCH] [sec] · reload · tapel [-p MATCH] SELECTOR · perf [-p MATCH] [sec]
//   net [-p MATCH] [sec] [reload] · network PROFILE (held until killed) · push DATA · clear · clipboard [TEXT]
// MATCH picks a page by URL or title substring; default: the visible tab. Port: MOBILE_CDP_PORT.
import Foundation

guard let cmd = args.first else { die("usage: droidweb pages|eval|console|reload|tapel|perf|net|network|push|clear|clipboard ...") }
var params = Array(args.dropFirst())
var match: String?
if let i = params.firstIndex(of: "-p"), i + 1 < params.count { match = params[i + 1]; params.removeSubrange(i...(i + 1)) }
guard let port = env["MOBILE_CDP_PORT"] else { die("MOBILE_CDP_PORT not set (run through mobile)") }

// MARK: targets (HTTP /json)
func getJSON(_ path: String) -> Any? {
  guard let data = try? Data(contentsOf: URL(string: "http://127.0.0.1:\(port)\(path)")!) else { return nil }
  return try? JSONSerialization.jsonObject(with: data)
}
struct Target { let id, type, url, title, ws: String }
func targets() -> [Target] {
  ((getJSON("/json") as? [[String: Any]]) ?? []).compactMap { t in
    guard let ws = t["webSocketDebuggerUrl"] as? String else { return nil }
    return Target(id: t["id"] as? String ?? "", type: t["type"] as? String ?? "", url: t["url"] as? String ?? "",
                  title: t["title"] as? String ?? "", ws: ws)
  }
}

// MARK: one CDP connection
final class CDP {
  let task: URLSessionWebSocketTask
  var nextID = 1
  var replies: [Int: [String: Any]] = [:]
  var onEvent: (String, [String: Any]) -> Void = { _, _ in }
  let lock = NSCondition()
  var events: [(String, [String: Any])] = []
  var closed = false
  init(_ url: String) {
    task = URLSession.shared.webSocketTask(with: URL(string: url)!)
    task.maximumMessageSize = 64 << 20
    task.resume()
    receive()
  }
  private func receive() {
    task.receive { [weak self] result in
      guard let self else { return }
      self.lock.lock()
      switch result {
      case .success(.string(let s)):
        if let m = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any] {
          if let id = m["id"] as? Int { self.replies[id] = m } else if let method = m["method"] as? String { self.events.append((method, m["params"] as? [String: Any] ?? [:])) }
        }
      case .success: break
      case .failure: self.closed = true
      }
      self.lock.broadcast(); self.lock.unlock()
      if !self.closed { self.receive() }
    }
  }
  func send(_ method: String, _ params: [String: Any] = [:]) -> Int {
    let id = nextID; nextID += 1
    task.send(.string(jsonString(["id": id, "method": method, "params": params]))) { _ in }
    return id
  }
  // Waits for the reply to `method`, delivering events meanwhile.
  @discardableResult func call(_ method: String, _ params: [String: Any] = [:], timeout: Double = 15) -> [String: Any] {
    let id = send(method, params)
    let deadline = Date().addingTimeInterval(timeout)
    while true {
      lock.lock()
      let pending = events; events = []
      let reply = replies.removeValue(forKey: id)
      let gone = closed
      if pending.isEmpty && reply == nil && !gone { _ = lock.wait(until: min(deadline, Date().addingTimeInterval(0.2))) }
      lock.unlock()
      pending.forEach { onEvent($0.0, $0.1) }
      if let reply {
        if let e = reply["error"] as? [String: Any] { die("\(method): \(e["message"] ?? e)") }
        return reply["result"] as? [String: Any] ?? [:]
      }
      if gone { die("connection closed") }
      if Date() > deadline { die("\(method) timed out") }
    }
  }
  // Delivers events for `secs` (or until `done`).
  func pump(_ secs: Double, _ done: () -> Bool = { false }) {
    let deadline = Date().addingTimeInterval(secs)
    while Date() < deadline && !done() {
      lock.lock()
      if events.isEmpty && !closed { _ = lock.wait(until: min(deadline, Date().addingTimeInterval(0.2))) }
      let pending = events; events = []
      lock.unlock()
      pending.forEach { onEvent($0.0, $0.1) }
      if closed { return }
    }
  }
}

// MARK: target selection
let all = targets()
if cmd == "pages" {
  if all.isEmpty { out("(no Chrome targets — open a page in Chrome or launch an installed web app)") }
  for t in all where t.type == "page" || t.type == "service_worker" { out("\(t.type == "page" ? "page" : "sw  ")\t\(t.url)\t\(t.title)") }
  exit(0)
}
let pages = all.filter { $0.type == "page" && !$0.url.hasPrefix("chrome-native://") }
  .filter { p in match.map { p.url.localizedCaseInsensitiveContains($0) || p.title.localizedCaseInsensitiveContains($0) } ?? true }
guard !pages.isEmpty else { die("no page\(match.map { " matching \"\($0)\"" } ?? "") (try: pages)") }
func evalValue(_ c: CDP, _ js: String) -> Any? {
  ((c.call("Runtime.evaluate", ["expression": js, "returnByValue": true])["result"] as? [String: Any])?["value"])
}
// Several tabs: use the one on screen.
var page = pages[0], cdp = CDP(pages[0].ws)
if pages.count > 1 {
  for p in pages {
    let c = CDP(p.ws)
    if evalValue(c, "document.visibilityState") as? String == "visible" { page = p; cdp = c; break }
    c.task.cancel()
  }
}
let origin = URL(string: page.url).map { "\($0.scheme ?? "http")://\($0.host ?? "")" + ($0.port.map { ":\($0)" } ?? "") } ?? ""

var consoleOn = false
cdp.onEvent = { method, p in
  guard consoleOn else { return }
  if method == "Runtime.consoleAPICalled" {
    let level = (p["type"] as? String) == "warning" ? "warning" : p["type"] as? String ?? "log"
    out("[\(level)] " + ((p["args"] as? [[String: Any]]) ?? []).map { describe($0) }.joined(separator: " "))
  } else if method == "Runtime.exceptionThrown", let d = p["exceptionDetails"] as? [String: Any] {
    out("[error] " + (describe(d["exception"] as? [String: Any]) + " " + (d["text"] as? String ?? "")).trimmingCharacters(in: .whitespaces))
  }
}

// MARK: commands
switch cmd {
case "eval":
  guard let js = params.first else { die("eval \"js\"") }
  cdp.call("Runtime.enable"); cdp.pump(0.2)   // skip console history replayed on enable
  consoleOn = true
  // replMode: top-level await, and let/const may be declared again in a later call. It hands promises back
  // unawaited, so await a promise result explicitly, then read the value.
  var r = cdp.call("Runtime.evaluate", ["expression": js, "replMode": true, "generatePreview": true,
                                         "userGesture": true, "includeCommandLineAPI": true], timeout: 30)
  if let o = r["result"] as? [String: Any], r["exceptionDetails"] == nil, let id = o["objectId"] as? String {
    if o["subtype"] as? String == "promise" || o["className"] as? String == "Promise" {
      r = cdp.call("Runtime.awaitPromise", ["promiseObjectId": id, "returnByValue": true, "generatePreview": true], timeout: 30)
    } else if o["subtype"] as? String != "node" {
      let v = cdp.call("Runtime.callFunctionOn", ["objectId": id, "functionDeclaration": "function () { return this }", "returnByValue": true])
      if ((v["result"] as? [String: Any])?["value"]) != nil { r = v }
    }
  }
  cdp.pump(0.3)
  if let e = r["exceptionDetails"] as? [String: Any] { die("threw: \(describe(e["exception"] as? [String: Any]) )") }
  out(describe(r["result"] as? [String: Any]))
case "console":
  consoleOn = true
  cdp.call("Runtime.enable")
  let secs = Double(params.first ?? "10") ?? 10
  cdp.pump(secs == 0 ? 1e9 : secs)
case "reload":
  cdp.call("Page.reload", ["ignoreCache": true]); out("reloaded \(page.url)")
case "tapel":
  guard let sel = params.first, let selJSON = String(data: try! JSONSerialization.data(withJSONObject: [sel]), encoding: .utf8) else { die("tapel SELECTOR") }
  guard let xy = evalValue(cdp, "(() => { const e = document.querySelector(\(selJSON)[0]); if (!e) return null; e.scrollIntoView({block: 'center'}); const r = e.getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2] })()") as? [Double]
  else { die("no element matches \"\(sel)\"") }
  let point: [[String: Any]] = [["x": xy[0], "y": xy[1], "radiusX": 4, "radiusY": 4, "force": 1, "id": 1]]
  cdp.call("Input.dispatchTouchEvent", ["type": "touchStart", "touchPoints": point])
  usleep(80_000)
  cdp.call("Input.dispatchTouchEvent", ["type": "touchEnd", "touchPoints": []])
  out(String(format: "tap %.0f %.0f (page px)", xy[0], xy[1]))
case "perf":
  // Chrome's own counters over the window (Performance domain), frame pacing measured in the page, page timing.
  let secs = Double(params.first ?? "3") ?? 3
  cdp.call("Performance.enable")
  func metrics() -> [String: Double] {
    Dictionary(((cdp.call("Performance.getMetrics")["metrics"] as? [[String: Any]]) ?? []).map { ($0["name"] as? String ?? "", $0["value"] as? Double ?? 0) }) { a, _ in a }
  }
  let a = metrics()
  let frames = cdp.call("Runtime.evaluate", ["expression": """
    new Promise(done => { const gaps = []; let last = performance.now(), end = last + \(secs * 1000);
      const f = t => { gaps.push(t - last); last = t; t < end ? requestAnimationFrame(f) : done(gaps) }; requestAnimationFrame(f) })
    """, "awaitPromise": true, "returnByValue": true], timeout: secs + 10)
  let b = metrics()
  let d = { (k: String) in (b[k] ?? 0) - (a[k] ?? 0) }
  let gaps = ((frames["result"] as? [String: Any])?["value"] as? [Double] ?? []).dropFirst()
  if !gaps.isEmpty {
    out(String(format: "frames %d (%.0f/s)  avg %.1f ms  max %.1f ms  over 16.7 ms: %d", gaps.count, Double(gaps.count) / secs,
               gaps.reduce(0, +) / Double(gaps.count), gaps.max()!, gaps.filter { $0 > 17.5 }.count))
  }
  out(String(format: "main thread: task %.1f ms  script %.1f ms  layout %.1f ms (%.0f×)  style %.1f ms (%.0f×)",
             d("TaskDuration") * 1000, d("ScriptDuration") * 1000, d("LayoutDuration") * 1000, d("LayoutCount"),
             d("RecalcStyleDuration") * 1000, d("RecalcStyleCount")))
  out(String(format: "memory: JS heap %.1f / %.1f MB  nodes %.0f  listeners %.0f  documents %.0f", (b["JSHeapUsedSize"] ?? 0) / 1048576,
             (b["JSHeapTotalSize"] ?? 0) / 1048576, b["Nodes"] ?? 0, b["JSEventListeners"] ?? 0, b["Documents"] ?? 0))
case "net":
  let secs = Double(params.first(where: { Double($0) != nil }) ?? "3") ?? 3
  var reqs: [String: NetRequest] = [:], order: [String] = []
  cdp.onEvent = { method, p in
    let id = p["requestId"] as? String ?? ""
    switch method {
    case "Network.requestWillBeSent":
      if reqs[id] == nil { order.append(id) }
      var r = reqs[id] ?? NetRequest(); r.url = (p["request"] as? [String: Any])?["url"] as? String ?? ""
      r.type = p["type"] as? String ?? ""; r.start = p["timestamp"] as? Double ?? 0; reqs[id] = r
    case "Network.responseReceived":
      let resp = p["response"] as? [String: Any] ?? [:]
      reqs[id]?.status = resp["status"] as? Int ?? 0
      reqs[id]?.source = (resp["fromServiceWorker"] as? Bool) == true ? "service-worker" : (resp["fromDiskCache"] as? Bool) == true ? "disk-cache"
        : (resp["fromPrefetchCache"] as? Bool) == true ? "prefetch-cache" : "network"
    case "Network.requestServedFromCache": reqs[id]?.source = "memory-cache"
    case "Network.loadingFinished":
      reqs[id]?.end = p["timestamp"] as? Double ?? 0; reqs[id]?.bytes = Int(p["encodedDataLength"] as? Double ?? 0)
    case "Network.loadingFailed":
      reqs[id]?.end = p["timestamp"] as? Double ?? 0; reqs[id]?.error = p["errorText"] as? String ?? "failed"
    default: break
    }
  }
  cdp.call("Network.enable")
  if params.contains("reload") { cdp.call("Page.reload") }
  cdp.pump(secs)
  printRequests(order, reqs, pageURL: page.url, seconds: secs)
case "network":
  // Network conditions for the page and every service worker of its origin, held while this process lives
  // (DevTools drops emulation when its client disconnects). Presets follow Chrome DevTools' throttling menu.
  let presets: [String: (offline: Bool, latency: Double, down: Double, up: Double)] = [
    "offline": (true, 0, -1, -1), "slow-3g": (false, 2000, 50_000, 50_000),
    "fast-3g": (false, 563, 180_000, 84_375), "4g": (false, 170, 1_125_000, 375_000)]
  guard let name = params.first, let p = presets[name] else { die("network \(presets.keys.sorted().joined(separator: "|"))") }
  // An idle service worker is stopped and not listed: wake it with a request, then attach (an attached
  // DevTools session keeps it running, so the conditions hold).
  _ = evalValue(cdp, "navigator.serviceWorker && navigator.serviceWorker.controller && fetch(location.href, {method: 'HEAD', cache: 'no-store'}).catch(() => 0), 1")
  var workers: [Target] = []
  for _ in 0..<10 {
    workers = targets().filter { $0.type == "service_worker" && $0.url.hasPrefix(origin) }
    if !workers.isEmpty || evalValue(cdp, "!!(navigator.serviceWorker && navigator.serviceWorker.controller)") as? Bool != true { break }
    pause(0.3)
  }
  let conns = [cdp] + workers.map { CDP($0.ws) }
  for c in conns {
    c.call("Network.enable")
    c.call("Network.emulateNetworkConditions", ["offline": p.offline, "latency": p.latency, "downloadThroughput": p.down, "uploadThroughput": p.up])
  }
  out("\(name): \(page.url) and \(conns.count - 1) service worker(s)")
  signal(SIGTERM) { _ in exit(0) }   // closing the sockets restores the network
  while true { conns.forEach { $0.pump(5) }; if conns.allSatisfy({ $0.closed }) { exit(0) } }
case "push":
  // A push message to the page's service worker: Chrome runs its push handler (ServiceWorker.deliverPushMessage).
  let data = params.first ?? ""
  var registration: String?
  cdp.onEvent = { method, p in
    if method == "ServiceWorker.workerRegistrationUpdated" {
      for r in p["registrations"] as? [[String: Any]] ?? [] where (r["isDeleted"] as? Bool) != true {
        if let scope = r["scopeURL"] as? String, page.url.hasPrefix(scope) { registration = r["registrationId"] as? String }
      }
    }
  }
  cdp.call("ServiceWorker.enable")
  cdp.pump(3) { registration != nil }
  guard let registration else { die("no service worker registered for \(page.url)") }
  cdp.call("ServiceWorker.deliverPushMessage", ["origin": origin, "registrationId": registration, "data": data])
  out("pushed to the service worker of \(origin)")
case "clipboard":
  // The system clipboard through the page (Android has no adb clipboard command). Focus is emulated, since the
  // async clipboard API needs a focused document; reading may first raise Chrome's paste permission prompt.
  cdp.call("Emulation.setFocusEmulationEnabled", ["enabled": true])
  let js = params.first.map { "navigator.clipboard.writeText(\(jsonString([$0]))[0]).then(() => 'copied')" } ?? "navigator.clipboard.readText()"
  let r = cdp.call("Runtime.evaluate", ["expression": js, "awaitPromise": true, "returnByValue": true, "userGesture": true], timeout: 20)
  if let e = r["exceptionDetails"] as? [String: Any] { die("clipboard: \(describe(e["exception"] as? [String: Any]))") }
  out(describe(r["result"] as? [String: Any]))
case "clear":
  cdp.call("Storage.clearDataForOrigin", ["origin": origin, "storageTypes": "all"])
  cdp.call("Page.reload", ["ignoreCache": true])
  out("cleared all site data for \(origin), reloaded")
default:
  die("unknown command \(cmd)")
}
