import CameraCore
import Foundation

#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

// CLI only. Never follow a device-supplied LOCATION.
func discover() throws -> Set<String> {
  #if canImport(Darwin)
    let fd = socket(AF_INET, SOCK_DGRAM, 0)
  #else
    let fd = socket(AF_INET, Int32(SOCK_DGRAM.rawValue), 0)
  #endif
  guard fd >= 0 else { throw Fault.disconnected }
  defer { close(fd) }
  var target = sockaddr_in()
  #if canImport(Darwin)
    target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
  #endif
  target.sin_family = sa_family_t(AF_INET)
  target.sin_port = UInt16(1900).bigEndian
  target.sin_addr.s_addr = inet_addr("239.255.255.250")
  let payload = Array(
    [
      "M-SEARCH * HTTP/1.1", "HOST: 239.255.255.250:1900", "MAN: \"ssdp:discover\"", "MX: 1",
      "ST: urn:schemas-upnp-org:device:MediaServer:1", "", "",
    ].joined(separator: "\r\n").utf8)
  let length = socklen_t(MemoryLayout<sockaddr_in>.size)
  let sent = withUnsafePointer(to: &target) { p in
    p.withMemoryRebound(to: sockaddr.self, capacity: 1) { addr in
      payload.withUnsafeBytes { sendto(fd, $0.baseAddress, $0.count, 0, addr, length) }
    }
  }
  guard sent == payload.count else { throw Fault.disconnected }
  let deadline = ProcessInfo.processInfo.systemUptime + 2
  var result = Set<String>()
  var buffer = [UInt8](repeating: 0, count: 4096)
  var state = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
  while ProcessInfo.processInfo.systemUptime < deadline && result.count < 32 {
    guard poll(&state, 1, 200) > 0 else { continue }
    var peer = sockaddr_in()
    var n = length
    let size = withUnsafeMutablePointer(to: &peer) { p in
      p.withMemoryRebound(to: sockaddr.self, capacity: 1) { addr in
        buffer.withUnsafeMutableBytes { recvfrom(fd, $0.baseAddress, $0.count, 0, addr, &n) }
      }
    }
    guard size > 0 else { break }
    let response = String(decoding: buffer.prefix(size), as: UTF8.self).lowercased()
    guard response.hasPrefix("http/1.1 200"), response.contains("mediaserver") else { continue }
    let host = withUnsafeBytes(of: peer.sin_addr.s_addr) {
      $0.map { String($0) }.joined(separator: ".")
    }
    if (try? CameraEndpoint(host)) != nil { result.insert(host) }
  }
  return result
}
