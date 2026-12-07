// Shared by the Safari (simweb) and Chrome (droidweb) inspector clients.
import Foundation

/// The command's page choice and its other arguments: "-p MATCH" (URL or title part) anywhere after the command,
/// else MOBILE_PAGE (`mobile` sets it from its own -p for commands that make several calls); nil: the page on screen.
func pageArguments() -> (match: String?, params: [String]) {
  var params = Array(args.dropFirst()), match = env["MOBILE_PAGE"].flatMap { $0.isEmpty ? nil : $0 }
  if let i = params.firstIndex(of: "-p"), i + 1 < params.count { match = params[i + 1]; params.removeSubrange(i...(i + 1)) }
  return (match, params)
}

/// A remote object (Runtime.RemoteObject, same shape in WebKit and Chrome) as text.
func describe(_ v: [String: Any]?) -> String {
  guard let v else { return "undefined" }
  if let val = v["value"] {
    if let s = val as? String { return s }
    return String(decoding: (try? JSONSerialization.data(withJSONObject: val, options: [.fragmentsAllowed, .sortedKeys])) ?? Data(), as: UTF8.self)
  }
  if v["subtype"] as? String == "node" { return v["description"] as? String ?? "node" }
  // Console arguments carry a shallow preview of objects and arrays.
  if let pre = v["preview"] as? [String: Any], let props = pre["properties"] as? [[String: Any]] {
    let array = (pre["subtype"] as? String) == "array"
    let items = props.map { p in (array ? "" : "\(p["name"] ?? ""): ") + "\(p["value"] ?? p["type"] ?? "")" }
    let more = (pre["overflow"] as? Bool) == true ? ", …" : ""
    return array ? "[\(items.joined(separator: ", "))\(more)]" : "{\(items.joined(separator: ", "))\(more)}"
  }
  return v["description"] as? String ?? (v["type"] as? String ?? "?")
}

/// Frame times (ms) over `seconds`: count, rate, average, worst, and how many were slow: longer than a 60 Hz frame
/// (16.7 ms) plus slack for timer jitter (requestAnimationFrame gaps of an idle page measure 16.5 to 17 ms).
func frameSummary(_ ms: [Double], seconds: Double) -> String {
  let slow = 17.5
  return String(format: "frames %d (%.0f/s)  avg %.1f ms  max %.1f ms  over %.1f ms: %d", ms.count, Double(ms.count) / seconds,
                ms.reduce(0, +) / Double(ms.count), ms.max() ?? 0, slow, ms.filter { $0 > slow }.count)
}

/// The request log, filled from the protocol's Network events (WebKit and Chrome differ in how they name the
/// response's source and size).
struct NetLog {
  struct Request { var url = "", type = "", status = 0, source = "", bytes = 0, start = 0.0, end = 0.0, error = "" }
  var order: [String] = [], requests: [String: Request] = [:]

  mutating func record(_ method: String, _ p: [String: Any]) {
    let id = p["requestId"] as? String ?? ""
    switch method {
    case "Network.requestWillBeSent":
      if requests[id] == nil { order.append(id) }
      var r = requests[id] ?? Request()
      r.url = (p["request"] as? [String: Any])?["url"] as? String ?? ""; r.type = p["type"] as? String ?? ""
      r.start = p["timestamp"] as? Double ?? 0; requests[id] = r
    case "Network.responseReceived":
      let resp = p["response"] as? [String: Any] ?? [:]
      requests[id]?.status = resp["status"] as? Int ?? 0
      // WebKit names the source; Chrome sets a flag for each.
      requests[id]?.source = resp["source"] as? String ?? ((resp["fromServiceWorker"] as? Bool) == true ? "service-worker"
        : (resp["fromDiskCache"] as? Bool) == true ? "disk-cache" : (resp["fromPrefetchCache"] as? Bool) == true ? "prefetch-cache" : "network")
      if let t = p["type"] as? String { requests[id]?.type = t }
    case "Network.requestServedFromMemoryCache":   // WebKit: a request of its own, never sent
      if requests[id] == nil { order.append(id); requests[id] = Request() }
      requests[id]?.url = (p["resource"] as? [String: Any])?["url"] as? String ?? ""; requests[id]?.source = "memory-cache"; requests[id]?.status = 200
    case "Network.requestServedFromCache":   // Chrome: a request already sent
      requests[id]?.source = "memory-cache"
    case "Network.loadingFinished":
      requests[id]?.end = p["timestamp"] as? Double ?? 0
      requests[id]?.bytes = ((p["metrics"] as? [String: Any])?["responseBodyBytesReceived"] as? Int) ?? Int(p["encodedDataLength"] as? Double ?? 0)
    case "Network.loadingFailed":
      requests[id]?.end = p["timestamp"] as? Double ?? 0; requests[id]?.error = p["errorText"] as? String ?? "failed"
    default: break
    }
  }

  /// Status, source (network / cache / service-worker), type, size, time, path.
  func print(pageURL: String, seconds: Double) {
    if order.isEmpty { out("no requests in \(seconds)s (try: net reload)") }
    let host = URL(string: pageURL)?.host
    for id in order {
      guard let r = requests[id], !r.url.isEmpty else { continue }
      let pending = r.error.isEmpty && r.status == 0
      let status = pending ? "..." : r.error.isEmpty ? String(r.status) : "ERR"
      let source = pending ? "pending" : r.error.isEmpty ? (r.source.isEmpty ? "?" : r.source) : r.error
      let ms = r.end > r.start ? String(format: "%5.0fms", (r.end - r.start) * 1000) : "      -"
      let path = r.url.hasPrefix("data:") ? "data:…" : (URL(string: r.url).map {
        ($0.host == host ? "" : ($0.host ?? "")) + $0.path + ($0.query.map { "?" + $0 } ?? "") } ?? r.url)
      out("\(pad(status, 4)) \(pad(source, 15)) \(pad(r.type, 11))" + String(format: "%7.1fKB %@  ", Double(r.bytes) / 1024, ms) + path)
    }
  }
}
