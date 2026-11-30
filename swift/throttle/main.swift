// throttle: a local TCP proxy that shapes traffic to a dev server, for runtimes without built-in throttling
// (iOS 27.2). Usage: throttle LISTEN_PORT TARGET_PORT MODE_FILE. The mode file is read for every connection
// and every chunk, so the profile can change without changing the page's origin:
//   online | offline (connections are refused: the site looks unreachable) | LATENCY_MS DOWN_BPS UP_BPS
import Foundation

guard args.count == 3, let listenPort = UInt16(args[0]), let targetPort = UInt16(args[1]) else { die("usage: throttle LISTEN_PORT TARGET_PORT MODE_FILE") }
let modeFile = args[2]
struct Mode { var offline = false, latency = 0.0, down = 0.0, up = 0.0 }   // bytes per second; 0 = unlimited
func mode() -> Mode {
  let f = ((try? String(contentsOfFile: modeFile, encoding: .utf8)) ?? "online").split(whereSeparator: \.isWhitespace).map(String.init)
  if f.first == "offline" { return Mode(offline: true) }
  guard f.count == 3, let l = Double(f[0]), let d = Double(f[1]), let u = Double(f[2]) else { return Mode() }
  return Mode(latency: l / 1000, down: d, up: u)
}

func listener(_ port: UInt16) -> Int32 {
  let fd = socket(AF_INET, SOCK_STREAM, 0)
  var on: Int32 = 1; setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
  var addr = sockaddr_in(); addr.sin_family = sa_family_t(AF_INET); addr.sin_port = port.bigEndian; addr.sin_addr.s_addr = inet_addr("127.0.0.1")
  guard withUnsafePointer(to: &addr, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }) == 0,
        listen(fd, 64) == 0 else { die("port \(port) is in use") }
  return fd
}
func connectTarget() -> Int32? {
  let fd = socket(AF_INET, SOCK_STREAM, 0)
  var addr = sockaddr_in(); addr.sin_family = sa_family_t(AF_INET); addr.sin_port = targetPort.bigEndian; addr.sin_addr.s_addr = inet_addr("127.0.0.1")
  let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } == 0
  if !ok { close(fd) }
  return ok ? fd : nil
}
/// Copies one direction. A burst after a quiet moment (a new request or response) waits one latency; every
/// chunk then takes as long as the bandwidth allows.
func pipe(_ from: Int32, _ to: Int32, upstream: Bool) {
  var buf = [UInt8](repeating: 0, count: 16 * 1024)
  var last = Date.distantPast
  while true {
    let n = read(from, &buf, buf.count)
    if n <= 0 { break }
    let m = mode()
    if m.offline { break }
    if Date().timeIntervalSince(last) > 0.05 { pause(m.latency / 2) }   // half the round trip each way
    let rate = upstream ? m.up : m.down
    if rate > 0 { pause(Double(n) / rate) }
    var sent = 0
    while sent < n { let w = buf.withUnsafeBytes { write(to, $0.baseAddress! + sent, n - sent) }; if w <= 0 { break }; sent += w }
    if sent < n { break }
    last = Date()
  }
  shutdown(to, SHUT_WR); shutdown(from, SHUT_RD)
}

signal(SIGPIPE, SIG_IGN)
let server = listener(listenPort)
while true {
  let client = accept(server, nil, nil)
  if client < 0 { continue }
  guard !mode().offline, let upstream = connectTarget() else { close(client); continue }
  Thread.detachNewThread { pipe(client, upstream, upstream: true); }
  Thread.detachNewThread { pipe(upstream, client, upstream: false); close(upstream); close(client) }
}
