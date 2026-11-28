import Foundation

/// An IP address the host resolved, as bytes. The broker classifies and connects to exactly this value, so
/// a name cannot answer one address to the check and another to the connection (SPEC §5.3, rule 8).
enum IPAddress: Sendable, Hashable, CustomStringConvertible {
  case v4([UInt8])
  case v6([UInt8])

  /// A dotted quad or an IPv6 literal, strictly: no octal, hex or short forms.
  init?(literal: String) {
    var four = in_addr()
    if inet_pton(AF_INET, literal, &four) == 1 {
      self = .v4(withUnsafeBytes(of: &four) { Array($0) })
      return
    }
    var sixteen = in6_addr()
    if inet_pton(AF_INET6, literal, &sixteen) == 1 {
      self = .v6(withUnsafeBytes(of: &sixteen) { Array($0) })
      return
    }
    return nil
  }

  var description: String {
    var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
    switch self {
    case .v4(let bytes):
      _ = bytes.withUnsafeBytes { inet_ntop(AF_INET, $0.baseAddress, &buffer, socklen_t(buffer.count)) }
    case .v6(let bytes):
      _ = bytes.withUnsafeBytes { inet_ntop(AF_INET6, $0.baseAddress, &buffer, socklen_t(buffer.count)) }
    }
    return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
  }

  /// Why the address is not a public unicast address, or `nil` when it is one.
  ///
  /// The list follows the IANA special-purpose registries: loopback, link-local (the cloud metadata
  /// address is in it), private, shared (100.64/10), "this network", protocol assignments, benchmarking,
  /// documentation, multicast and reserved space; for IPv6, everything outside 2000::/3, the special
  /// block 2001::/23 (Teredo included) and documentation. An IPv6 address that carries an IPv4 address
  /// (mapped, NAT64, 6to4) is judged by the IPv4 address inside it.
  var nonPublicReason: String? {
    switch self {
    case .v4(let b):
      let (a, c, d) = (b[0], b[1], b[2])
      if a == 127 { return "loopback" }
      if a == 169 && c == 254 { return "link-local" }
      if a == 10 || (a == 172 && (16..<32).contains(c)) || (a == 192 && c == 168) { return "private" }
      if a == 100 && (64..<128).contains(c) { return "shared address space" }
      if a == 0 { return "this network" }
      if a == 192 && c == 0 && (d == 0 || d == 2) { return "reserved" }
      if a == 192 && c == 88 && d == 99 { return "reserved" }
      if a == 198 && (c == 18 || c == 19) { return "benchmarking" }
      if (a == 198 && c == 51 && d == 100) || (a == 203 && c == 0 && d == 113) { return "documentation" }
      if a >= 224 { return a < 240 ? "multicast" : "reserved" }
      return nil
    case .v6(let b):
      if b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 0xff && b[11] == 0xff {
        return IPAddress.v4(Array(b[12..<16])).nonPublicReason.map { "IPv4-mapped \($0)" }
      }
      if b[0] == 0x00 && b[1] == 0x64 && b[2] == 0xff && b[3] == 0x9b && b[4..<12].allSatisfy({ $0 == 0 }) {
        return IPAddress.v4(Array(b[12..<16])).nonPublicReason.map { "NAT64 \($0)" }
      }
      if b[0] == 0x20 && b[1] == 0x02 {
        return IPAddress.v4(Array(b[2..<6])).nonPublicReason.map { "6to4 \($0)" }
      }
      if b.allSatisfy({ $0 == 0 }) { return "unspecified" }
      if b[0..<15].allSatisfy({ $0 == 0 }) && b[15] == 1 { return "loopback" }
      if b[0] == 0xfe && b[1] & 0xc0 == 0x80 { return "link-local" }
      if b[0] & 0xfe == 0xfc { return "private" }
      if b[0] == 0xff { return "multicast" }
      if b[0] & 0xe0 != 0x20 { return "reserved" }
      if b[0] == 0x20 && b[1] == 0x01 && b[2] < 0x02 { return "reserved" }
      if b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x0d && b[3] == 0xb8 { return "documentation" }
      return nil
    }
  }
}

enum HostResolver {
  /// Resolves on the host. The guest has no resolver and never supplies an address.
  static func resolve(_ host: String) throws -> [IPAddress] {
    if let literal = IPAddress(literal: host) { return [literal] }
    var hints = addrinfo()
    hints.ai_socktype = SOCK_STREAM
    hints.ai_family = AF_UNSPEC
    var list: UnsafeMutablePointer<addrinfo>?
    let status = getaddrinfo(host, nil, &hints, &list)
    guard status == 0, let first = list else {
      throw RelayStop.upstream("cannot be resolved (\(String(cString: gai_strerror(status))))")
    }
    defer { freeaddrinfo(first) }
    var result: [IPAddress] = []
    var cursor: UnsafeMutablePointer<addrinfo>? = first
    while let entry = cursor {
      if let address = entry.pointee.ai_addr {
        if entry.pointee.ai_family == AF_INET {
          address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { pointer in
            var value = pointer.pointee.sin_addr
            result.append(.v4(withUnsafeBytes(of: &value) { Array($0) }))
          }
        } else if entry.pointee.ai_family == AF_INET6 {
          address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { pointer in
            var value = pointer.pointee.sin6_addr
            result.append(.v6(withUnsafeBytes(of: &value) { Array($0) }))
          }
        }
      }
      cursor = entry.pointee.ai_next
    }
    var seen = Set<IPAddress>()
    return result.filter { seen.insert($0).inserted }
  }

  /// The addresses of this Mac's own interfaces. A public address of the host itself is as much a way to
  /// the host's services as loopback is.
  static func ownAddresses() -> Set<IPAddress> {
    var result = Set<IPAddress>()
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0, let first = list else { return result }
    defer { freeifaddrs(first) }
    var cursor: UnsafeMutablePointer<ifaddrs>? = first
    while let entry = cursor {
      if let address = entry.pointee.ifa_addr {
        if address.pointee.sa_family == sa_family_t(AF_INET) {
          address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { pointer in
            var value = pointer.pointee.sin_addr
            result.insert(.v4(withUnsafeBytes(of: &value) { Array($0) }))
          }
        } else if address.pointee.sa_family == sa_family_t(AF_INET6) {
          address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { pointer in
            var value = pointer.pointee.sin6_addr
            result.insert(.v6(withUnsafeBytes(of: &value) { Array($0) }))
          }
        }
      }
      cursor = entry.pointee.ifa_next
    }
    return result
  }
}
