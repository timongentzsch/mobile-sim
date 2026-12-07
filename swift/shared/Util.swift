// Shared by every helper: arguments, environment, errors, small formatting.
import Foundation

let env = ProcessInfo.processInfo.environment
/// Arguments after the program name; args[0] is the command.
let args = Array(CommandLine.arguments.dropFirst())
let toolName = (CommandLine.arguments[0] as NSString).lastPathComponent

func die(_ message: String) -> Never {
  FileHandle.standardError.write(Data("\(toolName): \(message)\n".utf8))
  exit(1)
}
func out(_ line: String) { FileHandle.standardOutput.write(Data((line + "\n").utf8)) }

/// Numeric argument `i`, or `fallback` when absent.
func num(_ i: Int, _ fallback: Double? = nil) -> Double {
  if i < args.count, let v = Double(args[i]) { return v }
  if let fallback { return fallback }
  die("expected a number at argument \(i) (\(args.first ?? ""))")
}
func pause(_ seconds: Double) { if seconds > 0 { usleep(useconds_t(seconds * 1_000_000)) } }
func pad(_ s: String, _ n: Int) -> String { s.count >= n ? s : s + String(repeating: " ", count: n - s.count) }
func jsonData(_ object: Any) -> Data { (try? JSONSerialization.data(withJSONObject: object)) ?? Data() }
func jsonString(_ object: Any) -> String { String(decoding: jsonData(object), as: UTF8.self) }
/// "WxH" -> (w, h).
func size(_ s: String?) -> (Double, Double)? {
  let v = (s ?? "").split(separator: "x").compactMap { Double($0) }
  return v.count == 2 ? (v[0], v[1]) : nil
}
/// 127.0.0.1:port, for bind and connect.
func loopback(_ port: UInt16) -> sockaddr_in {
  var addr = sockaddr_in(); addr.sin_family = sa_family_t(AF_INET); addr.sin_port = port.bigEndian; addr.sin_addr.s_addr = inet_addr("127.0.0.1")
  return addr
}
/// A TCP connection to 127.0.0.1:port, or nil.
func connectLocal(_ port: UInt16) -> Int32? {
  let fd = socket(AF_INET, SOCK_STREAM, 0)
  var addr = loopback(port)
  let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } == 0
  if !ok { close(fd) }
  return ok ? fd : nil
}
