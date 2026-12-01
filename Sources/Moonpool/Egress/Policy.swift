import Compression
import Foundation
import Security

/// A rule after validation, in the form the broker matches requests against.
struct CompiledRule: Sendable {
  var rule: EgressRule
  var tls: Bool
  var host: String
  var port: UInt16
  /// The `Host` header the upstream is sent: the rule's host, with the port when it is not the default.
  var hostHeader: String
  var methods: [String]
  var paths: [PathPattern]
  /// Lowercased header names removed from every request to this upstream.
  var strip: Set<String>
  var injectHeader: String?
  var injectPrefix: String
  /// DER certificates from `caFile`.
  var anchors: [Data]?
  var allowPrivate: Bool
  /// A blind CONNECT passthrough rule (§5.1, mode 3): no injection, no path or method matching, TLS not
  /// terminated. Matched by the CONNECT target host, not by a request path.
  var tunnel = false
}

struct CompiledPolicy: Sendable {
  var policy = EgressPolicy()
  /// Base-URL capabilities, keyed by their path-segment name.
  var rules: [String: CompiledRule] = [:]
  /// Tunnel capabilities, keyed by their (lowercased) host. A CONNECT is matched against this.
  var tunnels: [String: CompiledRule] = [:]
  var names: [String] = []
  /// What the owner should know about the policy that is not an error.
  var warnings: [String] = []

  /// The hosts tunnel rules allow, for a refusal that teaches which CONNECT targets are reachable.
  var tunnelHosts: [String] { tunnels.keys.sorted() }
}

enum EgressNames {
  /// Request headers that carry a credential. They are removed from every request, whatever the rule says:
  /// the guest never chooses the identity a request is made with (SPEC §5.2, rule 3).
  static let credentialHeaders: Set<String> = [
    "authorization", "proxy-authorization", "x-api-key", "api-key", "x-goog-api-key", "x-auth-token", "x-amz-security-token",
    "cookie", "cookie2",
  ]
  /// Headers that belong to one hop, and the ones this proxy writes itself.
  static let hopHeaders: Set<String> = [
    "connection", "keep-alive", "proxy-connection", "proxy-authenticate", "te", "trailer", "transfer-encoding", "upgrade",
    "host", "content-length", "expect",
  ]
  /// Headers a client could use to speak for another address.
  static let forwardingHeaders: Set<String> = ["forwarded", "x-forwarded-for", "x-forwarded-host", "x-forwarded-proto", "x-real-ip", "via"]
  /// Query-string parameter names that carry a credential. On a host with an injected identity the broker
  /// drops any query parameter whose name (the part before `=`), compared without case, is one of these —
  /// the same reasoning as the credential headers: the guest never chooses the identity a request is made
  /// with, whether it tries through a header or through the query string (SPEC §5.2, rule 3). The name is
  /// matched as the guest wrote it; a percent-encoded name is not decoded first.
  static let credentialParams: Set<String> = [
    "api_key", "apikey", "api-key", "access_token", "accesstoken", "auth_token", "token", "key", "auth",
    "sig", "signature", "password", "passwd", "pwd", "secret", "client_secret", "private_key",
  ]

  /// Removes credential parameters from a raw query string (the part after `?`, without it). Parameters are
  /// split on both `&` and `;`, and the survivors are rejoined with `&`; a dropped parameter's value never
  /// reaches the upstream. Returns the cleaned query and how many parameters were removed.
  static func stripCredentialParams(_ query: String) -> (query: String, removed: Int) {
    var kept: [Substring] = []
    var removed = 0
    for part in query.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "&" || $0 == ";" }) {
      let name = part.prefix { $0 != "=" }
      if credentialParams.contains(name.lowercased()) { removed += 1 } else { kept.append(part) }
    }
    return (kept.joined(separator: "&"), removed)
  }
  /// Response headers the guest does not get.
  static let responseDrop: Set<String> = [
    "connection", "keep-alive", "proxy-connection", "proxy-authenticate", "te", "trailer", "transfer-encoding", "upgrade",
    "content-length", "set-cookie", "set-cookie2",
  ]

  static func validSecretName(_ name: String) -> Bool {
    let bytes = Array(name.utf8)
    guard (1...64).contains(bytes.count), let first = bytes.first, !(48...57).contains(first) else { return false }
    return bytes.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 95 }
  }

  static func validCapabilityName(_ name: String) -> Bool {
    let bytes = Array(name.utf8)
    guard (1...32).contains(bytes.count), bytes.first != 45 else { return false }
    return bytes.allSatisfy { (48...57).contains($0) || (97...122).contains($0) || $0 == 45 }
  }
}

enum EgressCompiler {
  private static func invalid(_ message: String, hint: String? = nil) -> MoonpoolError {
    MoonpoolError(.invalid, message, hint: hint)
  }

  /// `scheme://host[:port]` by hand: a URL parser is one more reader that could see a different host.
  static func parseUpstream(_ text: String, rule name: String) throws -> (tls: Bool, host: String, port: UInt16) {
    let tls: Bool
    var rest: Substring
    if text.hasPrefix("https://") {
      tls = true
      rest = text.dropFirst(8)
    } else if text.hasPrefix("http://") {
      tls = false
      rest = text.dropFirst(7)
    } else {
      throw invalid("rule \(name): upstream must start with https://", hint: #"for example "https://api.anthropic.com""#)
    }
    if rest.hasSuffix("/") { rest = rest.dropLast() }
    guard !rest.isEmpty, !rest.contains("/"), !rest.contains("@"), !rest.contains("?"), !rest.contains("#") else {
      throw invalid(
        "rule \(name): upstream must be a scheme and a host, with an optional port and nothing after it",
        hint: "paths belong in the rule's paths; credentials are never written into a URL")
    }
    var host: Substring = rest
    var port: UInt16 = tls ? 443 : 80
    if rest.hasPrefix("[") {
      guard let close = rest.firstIndex(of: "]") else { throw invalid("rule \(name): the IPv6 literal in upstream has no closing bracket") }
      host = rest[rest.index(after: rest.startIndex)..<close]
      let after = rest[rest.index(after: close)...]
      guard case .v6? = IPAddress(literal: String(host)) else { throw invalid("rule \(name): upstream holds brackets around something that is not an IPv6 address") }
      if !after.isEmpty {
        guard after.hasPrefix(":"), let value = UInt16(after.dropFirst()), value > 0 else { throw invalid("rule \(name): the port in upstream is not a number from 1 to 65535") }
        port = value
      }
    } else if let colon = rest.lastIndex(of: ":") {
      host = rest[..<colon]
      guard let value = UInt16(rest[rest.index(after: colon)...]), value > 0 else {
        throw invalid("rule \(name): the port in upstream is not a number from 1 to 65535")
      }
      port = value
    }
    let lowered = host.lowercased()
    let hostBytes = Set("abcdefghijklmnopqrstuvwxyz0123456789.-:".utf8)
    guard (1...253).contains(lowered.utf8.count), lowered.utf8.allSatisfy({ hostBytes.contains($0) }), !lowered.hasPrefix("."), !lowered.hasPrefix("-") else {
      throw invalid("rule \(name): the host in upstream is not a host name or an IP address", hint: "wildcards are not accepted: a capability has one fixed upstream")
    }
    if lowered.contains(":") {
      guard rest.hasPrefix("[") else { throw invalid("rule \(name): the host in upstream holds a colon", hint: "write an IPv6 address in brackets") }
    }
    return (tls, lowered, port)
  }

  /// Reads PEM certificates from a host file the owner named. The file is opened without following a
  /// symlink and is at most 1 MiB.
  static func loadAnchors(_ path: String, rule name: String) throws -> [Data] {
    guard path.hasPrefix("/") else { throw invalid("rule \(name): caFile must be an absolute path") }
    let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw invalid("rule \(name): cannot read caFile \(path): \(String(cString: strerror(errno)))") }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= 1 << 20 else {
      throw invalid("rule \(name): caFile \(path) is not a regular file of at most 1 MiB")
    }
    var bytes = [UInt8](repeating: 0, count: Int(info.st_size))
    var offset = 0
    while offset < bytes.count {
      let count = bytes.withUnsafeMutableBytes { read(fd, $0.baseAddress! + offset, $0.count - offset) }
      guard count > 0 else { break }
      offset += count
    }
    let text = String(decoding: bytes[..<offset], as: UTF8.self)
    var certificates: [Data] = []
    var current: String?
    for line in text.split(whereSeparator: \.isNewline) {
      if line.hasPrefix("-----BEGIN CERTIFICATE-----") {
        current = ""
      } else if line.hasPrefix("-----END CERTIFICATE-----") {
        if let body = current, let der = Data(base64Encoded: body), SecCertificateCreateWithData(nil, der as CFData) != nil { certificates.append(der) }
        current = nil
      } else if current != nil {
        current! += line.trimmingCharacters(in: .whitespaces)
      }
    }
    guard !certificates.isEmpty else {
      throw invalid("rule \(name): caFile \(path) holds no PEM certificate", hint: "it must hold one or more -----BEGIN CERTIFICATE----- blocks")
    }
    return certificates
  }

  static func compile(_ policy: EgressPolicy) throws -> CompiledPolicy {
    guard policy.rules.count <= 64 else { throw invalid("a policy holds at most 64 rules, got \(policy.rules.count)") }
    var compiled = CompiledPolicy(policy: policy)
    var usedNames = Set<String>()
    for rule in policy.rules {
      if rule.mode == "tunnel" {
        try compileTunnel(rule, into: &compiled, usedNames: &usedNames)
        continue
      } else if let mode = rule.mode {
        throw invalid("rule \(rule.name): unknown mode \(mode.debugDescription)", hint: #"the only mode is "tunnel"; a base-URL rule sets no mode"#)
      }
      let name = rule.name
      guard !usedNames.contains(name) else { throw invalid("two rules are named \(name)", hint: "a name picks one upstream") }
      guard EgressNames.validCapabilityName(name) else {
        throw invalid(
          "the rule name \(String(name.prefix(40)).debugDescription) is not valid",
          hint: "a name is the first path segment the guest uses: 1 to 32 of a-z, 0-9 and '-', not starting with '-'")
      }
      usedNames.insert(name)
      let (tls, host, port) = try parseUpstream(rule.upstream, rule: name)
      let allowPrivate = rule.allowPrivateAddress ?? false
      guard tls || allowPrivate else {
        throw invalid(
          "rule \(name): an http:// upstream is refused, because the request and any injected secret would cross the network in clear",
          hint: "use https://; http:// is accepted only together with allowPrivateAddress, for a stand-in on this Mac")
      }
      let methods = (rule.methods ?? ["GET", "HEAD", "POST"])
      guard !methods.isEmpty, methods.count <= 16, methods.allSatisfy({ (1...16).contains($0.utf8.count) && $0.utf8.allSatisfy { (65...90).contains($0) } }) else {
        throw invalid("rule \(name): methods must be 1 to 16 names in capital letters", hint: #"for example ["GET", "POST"]"#)
      }
      guard !methods.contains("CONNECT"), !methods.contains("TRACE") else {
        throw invalid("rule \(name): CONNECT and TRACE cannot be allowed", hint: "the broker does not tunnel, and TRACE echoes request headers back")
      }
      guard !rule.paths.isEmpty, rule.paths.count <= 64 else {
        throw invalid("rule \(name): paths must list 1 to 64 patterns", hint: #"for example ["/v1/messages", "/v1/models/**"]; ["/**"] allows every path"#)
      }
      let patternBytes = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~!$&'()+,;=:@/*".utf8)
      for path in rule.paths {
        guard path.hasPrefix("/"), path.utf8.count <= 256, path.utf8.allSatisfy({ patternBytes.contains($0) }) else {
          throw invalid(
            "rule \(name): the path pattern \(String(path.prefix(60)).debugDescription) is not valid",
            hint: "a pattern starts with / and holds URI path characters; * matches inside one segment and ** across segments")
        }
      }
      var strip = Set<String>()
      for header in rule.strip ?? [] {
        guard HTTPParse.isToken(header), header.utf8.count <= 64 else { throw invalid("rule \(name): strip holds \(String(header.prefix(40)).debugDescription), which is not a header name") }
        strip.insert(header.lowercased())
      }
      guard (rule.strip ?? []).count <= 32 else { throw invalid("rule \(name): strip lists at most 32 headers") }
      var injectHeader: String?
      var injectPrefix = ""
      if let inject = rule.inject {
        guard EgressNames.validSecretName(inject.secret) else {
          throw invalid("rule \(name): inject.secret \(String(inject.secret.prefix(40)).debugDescription) is not a secret name", hint: "1 to 64 of A-Z, a-z, 0-9 and _, not starting with a digit")
        }
        let header = inject.header.lowercased()
        guard HTTPParse.isToken(header), header.utf8.count <= 64, !EgressNames.hopHeaders.contains(header), !EgressNames.forwardingHeaders.contains(header) else {
          throw invalid("rule \(name): inject.header \(String(inject.header.prefix(40)).debugDescription) cannot carry a secret", hint: "name the header the API reads its key from, such as x-api-key or authorization")
        }
        let prefix = inject.prefix ?? (header == "authorization" ? "Bearer " : "")
        guard prefix.utf8.count <= 32, prefix.utf8.allSatisfy({ (32...126).contains($0) }) else {
          throw invalid("rule \(name): inject.prefix must be at most 32 printable ASCII characters")
        }
        injectHeader = header
        injectPrefix = prefix
        strip.insert(header)
      }
      let anchors = try rule.caFile.map { try loadAnchors($0, rule: name) }
      if let literal = IPAddress(literal: host), let why = literal.nonPublicReason, !allowPrivate {
        compiled.warnings.append("rule \(name): \(host) is a \(why) address, so every request to it will be refused unless the rule sets allowPrivateAddress")
      }
      let defaultPort: UInt16 = tls ? 443 : 80
      let bracketed = host.contains(":") ? "[\(host)]" : host
      compiled.rules[name] = CompiledRule(
        rule: rule, tls: tls, host: host, port: port, hostHeader: port == defaultPort ? bracketed : "\(bracketed):\(port)", methods: methods,
        paths: rule.paths.map(PathPattern.init), strip: strip, injectHeader: injectHeader, injectPrefix: injectPrefix, anchors: anchors,
        allowPrivate: allowPrivate)
      compiled.names.append(name)
    }
    return compiled
  }

  /// Compiles a `mode: "tunnel"` rule (§5.1, mode 3): a blind TLS passthrough to one host on port 443, with
  /// no credential injection. The fields a tunnel cannot act on are refused rather than silently ignored, so
  /// a rule written as if the broker could enforce more than it can fails closed.
  private static func compileTunnel(_ rule: EgressRule, into compiled: inout CompiledPolicy, usedNames: inout Set<String>) throws {
    guard let rawHost = rule.host, !rawHost.isEmpty else {
      throw invalid("a tunnel rule needs a host", hint: #"for example {"host": "registry.npmjs.org", "mode": "tunnel"}"#)
    }
    guard rule.inject == nil else {
      throw invalid(
        "tunnel rule for \(rawHost): a tunnel injects no credential, so inject does nothing",
        hint: "a tunnel is for credential-neutral hosts where every account is equally harmless; use base-URL mode to inject a secret")
    }
    guard rule.paths.isEmpty else {
      throw invalid("tunnel rule for \(rawHost): a tunnel cannot match paths (TLS is opaque to the broker), so remove paths")
    }
    guard rule.methods == nil else {
      throw invalid("tunnel rule for \(rawHost): a tunnel cannot match methods (TLS is opaque to the broker), so remove methods")
    }
    guard rule.strip == nil else {
      throw invalid("tunnel rule for \(rawHost): a tunnel rewrites no headers, so strip does nothing")
    }
    guard rule.caFile == nil else {
      throw invalid("tunnel rule for \(rawHost): the broker does not terminate TLS on a tunnel, so caFile does nothing")
    }
    // The host (and any port) is validated the same way a base-URL upstream's is, which also IPv6-brackets
    // and warns on a private literal. A tunnel reaches port 443 by default; a non-443 port is accepted only
    // with allowPrivateAddress, the same escape hatch base-URL mode uses for http:// and private addresses,
    // for a local stand-in in tests or a service on the owner's own network.
    let (_, host, port) = try parseUpstream("https://\(rawHost)", rule: rawHost)
    let allowPrivate = rule.allowPrivateAddress ?? false
    guard port == 443 || allowPrivate else {
      throw invalid(
        "tunnel rule for \(rawHost): a tunnel connects to port 443 only, got \(port)",
        hint: "package registries serve HTTPS on 443; a non-443 port is accepted only with allowPrivateAddress")
    }
    // The name is a label (counters and the audit log), not a path segment, so it is the host itself. The
    // stored rule carries this name too, so the counters key and the policy agree (the host may have been
    // given with a port, which the name drops).
    let name = host
    guard !usedNames.contains(name) else { throw invalid("two rules are named \(name)", hint: "a name, or a tunnel host, picks one capability") }
    usedNames.insert(name)
    var labelled = rule
    labelled.name = name
    if let literal = IPAddress(literal: host), let why = literal.nonPublicReason, !allowPrivate {
      compiled.warnings.append("tunnel rule for \(host): it is a \(why) address, so every CONNECT to it will be refused unless the rule sets allowPrivateAddress")
    }
    compiled.tunnels[host] = CompiledRule(
      rule: labelled, tls: true, host: host, port: port, hostHeader: host, methods: [], paths: [], strip: [], injectHeader: nil,
      injectPrefix: "", anchors: nil, allowPrivate: allowPrivate, tunnel: true)
    compiled.names.append(name)
  }
}

/// Secrets the host holds for the broker: one file per name under `<home>/secrets`, mode 0600 in a 0700
/// directory. A value is read when a request needs it and goes nowhere but into that request's header:
/// not into a guest, the ledger, a log, an event or an error message.
public final class SecretStore: Sendable {
  private let directory: URL
  private let lock = Locked(())

  init(home: URL) {
    directory = home.appendingPathComponent("secrets", isDirectory: true)
  }

  private func path(_ name: String) throws -> String {
    guard EgressNames.validSecretName(name) else {
      throw MoonpoolError(.invalid, "\(String(name.prefix(40)).debugDescription) is not a secret name", hint: "1 to 64 of A-Z, a-z, 0-9 and _, not starting with a digit")
    }
    return directory.appendingPathComponent(name).path
  }

  /// Stores a value. It must be usable as a header value: 8 to 8192 printable ASCII characters, with no
  /// space at either end. The lower bound is for the echo check: the broker cuts any response that holds
  /// the value, and a value of a few characters would be found in ordinary responses.
  public func set(_ name: String, value: String) throws {
    let path = try path(name)
    let bytes = Array(value.utf8)
    guard (8...8192).contains(bytes.count), bytes.allSatisfy({ (32...126).contains($0) }), bytes.first != 32, bytes.last != 32 else {
      throw MoonpoolError(
        .invalid, "the value for \(name) cannot be used as a credential in a header",
        hint: "it must be 8 to 8192 printable ASCII characters with no space or newline at either end; a trailing newline from echo is the usual cause")
    }
    try lock.withLock { _ in
      do {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      } catch {
        throw MoonpoolError(.internal, "cannot create \(directory.path)")
      }
      chmod(directory.path, 0o700)
      let temporary = directory.appendingPathComponent(".\(name).tmp").path
      unlink(temporary)
      let fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
      guard fd >= 0 else { throw MoonpoolError(.internal, "cannot write the secret \(name): \(String(cString: strerror(errno)))") }
      defer { close(fd) }
      try HostFile.writeAll(fd: fd, Data(bytes))
      guard fchmod(fd, 0o600) == 0, rename(temporary, path) == 0 else {
        unlink(temporary)
        throw MoonpoolError(.internal, "cannot store the secret \(name)")
      }
    }
  }

  /// Names and when each was set. Never a value.
  public func list() -> [SecretInfo] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    return names.sorted().compactMap { name in
      guard EgressNames.validSecretName(name) else { return nil }
      var info = stat()
      guard lstat(directory.appendingPathComponent(name).path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
      return SecretInfo(name: name, setAt: Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)))
    }
  }

  /// Idempotent. Returns whether there was one.
  @discardableResult
  public func delete(_ name: String) throws -> Bool {
    let path = try path(name)
    return lock.withLock { _ in unlink(path) == 0 }
  }

  /// The value, for the broker only.
  func value(_ name: String) -> [UInt8]? {
    guard let path = try? path(name) else { return nil }
    let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var buffer = [UInt8](repeating: 0, count: 8193)
    let count = read(fd, &buffer, buffer.count)
    guard (8...8192).contains(count) else { return nil }
    return Array(buffer[..<count])
  }
}

/// One line of JSON per request the broker saw, in `<home>/egress.log` (0600). The line holds the VM, the
/// capability, the method, the path cut to 256 bytes, the length of the query, the status, the byte counts
/// and the duration. It holds no header, no query text, no body and no secret.
final class EgressAudit: Sendable {
  struct Line: Encodable {
    var at: Date
    var vm: String
    var capability: String?
    var method: String?
    var path: String?
    var queryBytes: Int?
    /// Credential parameters removed from the query string of a request to an injected host. Absent when
    /// none were removed or the host injects no identity. Never the names or the values themselves.
    var queryStripped: Int?
    /// The status the guest was given.
    var status: Int
    /// Set when the broker refused or failed the request itself.
    var reason: String?
    var upstream: String?
    var bytesOut: UInt64
    var bytesIn: UInt64
    var ms: Double
  }

  private let url: URL
  private let cap: UInt64
  private let state = Locked<(fd: Int32, written: UInt64)>((-1, 0))

  init(home: URL, cap: UInt64) {
    url = home.appendingPathComponent("egress.log")
    self.cap = cap
  }

  deinit {
    let fd = state.withLock { $0.fd }
    if fd >= 0 { close(fd) }
  }

  func append(_ line: Line) {
    guard var data = try? WireJSON.encode(line) else { return }
    data.append(10)
    state.withLock { state in
      if state.fd >= 0, state.written + UInt64(data.count) > cap {
        // One generation is kept, so a guest that floods the log costs at most twice the cap.
        close(state.fd)
        state.fd = -1
        _ = rename(url.path, url.path + ".1")
      }
      if state.fd < 0 {
        state.fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        var info = stat()
        state.written = state.fd >= 0 && fstat(state.fd, &info) == 0 ? UInt64(info.st_size) : 0
      }
      guard state.fd >= 0 else { return }
      try? HostFile.writeAll(fd: state.fd, data)
      state.written += UInt64(data.count)
    }
  }
}

/// Finds any of a set of needles in a stream without holding the stream back: only bytes that could be the
/// start of one of the needles wait for the next piece. The broker feeds it the secret and the encodings a
/// reflecting upstream could hide it in (`SecretEcho.needles`).
struct EchoScanner {
  private let needles: [[UInt8]]
  private let longest: Int
  private var held: [UInt8] = []

  init(_ needle: [UInt8]) { self.init([needle]) }
  init(_ needles: [[UInt8]]) {
    self.needles = needles.filter { !$0.isEmpty }
    longest = self.needles.map(\.count).max() ?? 0
  }

  static func contains(_ haystack: [UInt8], _ needle: [UInt8]) -> Bool {
    guard !needle.isEmpty, haystack.count >= needle.count else { return false }
    let first = needle[0]
    var index = 0
    let last = haystack.count - needle.count
    while index <= last {
      if haystack[index] == first && haystack[index..<(index + needle.count)].elementsEqual(needle) { return true }
      index += 1
    }
    return false
  }

  /// Whether `haystack` holds any of `needles`.
  static func containsAny(_ haystack: [UInt8], _ needles: [[UInt8]]) -> Bool {
    needles.contains { contains(haystack, $0) }
  }

  /// The bytes that may go on, or `nil` when one of the needles is in the stream.
  mutating func feed(_ piece: [UInt8]) -> [UInt8]? {
    let data = held + piece
    if needles.contains(where: { Self.contains(data, $0) }) { return nil }
    // Hold back the longest suffix of `data` that is a prefix of some needle; a full match was ruled out above.
    var keep = min(max(0, longest - 1), data.count)
    while keep > 0 {
      let tail = data[(data.count - keep)...]
      if needles.contains(where: { $0.count >= keep && $0[..<keep].elementsEqual(tail) }) { break }
      keep -= 1
    }
    held = Array(data[(data.count - keep)...])
    return Array(data[..<(data.count - keep)])
  }

  /// What was held when the stream ended. It is not a secret, only the start of something like one.
  mutating func finish() -> [UInt8] {
    defer { held = [] }
    return held
  }
}

/// The byte forms of a secret the broker scans a response for: the secret itself, and the encodings an
/// upstream could hide an echo of it in — base64 (standard and URL-safe, padded and not), hex (either case)
/// and a full percent-encoding (either case). Detection is of an aligned encoding of the whole secret, the
/// realistic reflection; a secret buried at an arbitrary bit offset inside a larger blob is a known gap, so
/// a compressed body — where any byte offset is cheap to produce — is inflated and scanned in the clear
/// instead (`ResponseBody.inflate`).
enum SecretEcho {
  static func needles(_ secret: [UInt8]) -> [[UInt8]] {
    var out: [[UInt8]] = [secret]
    let data = Data(secret)
    let standard = data.base64EncodedString()
    out.append(Array(standard.utf8))
    out.append(Array(standard.replacingOccurrences(of: "=", with: "").utf8))
    let urlSafe = standard.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
    out.append(Array(urlSafe.utf8))
    out.append(Array(urlSafe.replacingOccurrences(of: "=", with: "").utf8))
    let hexLower = "0123456789abcdef"
    let hexUpper = "0123456789ABCDEF"
    var lower: [UInt8] = []
    var upper: [UInt8] = []
    var pctLower: [UInt8] = []
    var pctUpper: [UInt8] = []
    for byte in secret {
      let hi = Int(byte >> 4)
      let lo = Int(byte & 0x0f)
      let lh = Array(hexLower.utf8)[hi], ll = Array(hexLower.utf8)[lo]
      let uh = Array(hexUpper.utf8)[hi], ul = Array(hexUpper.utf8)[lo]
      lower += [lh, ll]
      upper += [uh, ul]
      pctLower += [37, lh, ll]
      pctUpper += [37, uh, ul]
    }
    out.append(lower)
    out.append(upper)
    out.append(pctLower)
    out.append(pctUpper)
    // Keep only distinct needles, so a short all-ASCII secret whose cases coincide is not scanned twice.
    var seen = Set<[UInt8]>()
    return out.filter { seen.insert($0).inserted }
  }
}

/// Inflates a response body the broker must read in the clear to scan it for the secret.
enum ResponseBody {
  /// Inflates a `gzip` or `deflate` body to at most `cap` bytes. Returns `nil` when the coding is one it
  /// cannot inflate (brotli and anything else), the stream is malformed, or the output would pass `cap` (a
  /// decompression bomb). The caller withholds the response (`secret_echo`) on `nil`: a body it cannot read
  /// in the clear cannot be proven free of the secret.
  static func inflate(_ data: [UInt8], encoding: String, cap: Int) -> [UInt8]? {
    switch encoding {
    case "gzip", "x-gzip":
      guard let body = stripGzip(data[...]) else { return nil }
      return rawInflate(body, cap: cap)
    case "deflate":
      return rawInflate(stripZlib(data[...]), cap: cap)
    default:
      return nil
    }
  }

  /// Drops the gzip header (RFC 1952) and 8-byte trailer, leaving the raw DEFLATE stream.
  private static func stripGzip(_ data: ArraySlice<UInt8>) -> ArraySlice<UInt8>? {
    let bytes = data
    guard bytes.count >= 18 else { return nil }
    let base = bytes.startIndex
    guard bytes[base] == 0x1f, bytes[base + 1] == 0x8b, bytes[base + 2] == 8 else { return nil }
    let flags = bytes[base + 3]
    var index = base + 10
    let end = bytes.endIndex - 8  // the CRC32 and ISIZE trailer
    func advance(_ n: Int) -> Bool { index += n; return index <= end }
    if flags & 0x04 != 0 {  // FEXTRA
      guard index + 2 <= end else { return nil }
      let xlen = Int(bytes[index]) | (Int(bytes[index + 1]) << 8)
      guard advance(2 + xlen) else { return nil }
    }
    if flags & 0x08 != 0 {  // FNAME, a NUL-terminated string
      while index < end, bytes[index] != 0 { index += 1 }
      guard advance(1) else { return nil }
    }
    if flags & 0x10 != 0 {  // FCOMMENT, a NUL-terminated string
      while index < end, bytes[index] != 0 { index += 1 }
      guard advance(1) else { return nil }
    }
    if flags & 0x02 != 0 { guard advance(2) else { return nil } }  // FHCRC
    guard index <= end else { return nil }
    return bytes[index..<end]
  }

  /// Drops a zlib (RFC 1950) 2-byte header when present; otherwise the bytes are a raw DEFLATE stream.
  private static func stripZlib(_ data: ArraySlice<UInt8>) -> ArraySlice<UInt8> {
    guard data.count >= 2 else { return data }
    let base = data.startIndex
    let cmf = Int(data[base])
    let flg = Int(data[base + 1])
    if cmf & 0x0f == 8, (cmf << 8 | flg) % 31 == 0 { return data[(base + 2)...] }
    return data
  }

  /// Raw DEFLATE (RFC 1951) through the Compression framework, bounded at `cap` output bytes.
  private static func rawInflate(_ input: ArraySlice<UInt8>, cap: Int) -> [UInt8]? {
    let src = Array(input)
    var stream = compression_stream(dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: -1)!, dst_size: 0, src_ptr: UnsafePointer<UInt8>(bitPattern: -1)!, src_size: 0, state: nil)
    guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { return nil }
    defer { compression_stream_destroy(&stream) }
    var output: [UInt8] = []
    var dst = [UInt8](repeating: 0, count: 64 * 1024)
    let flags = Int32(COMPRESSION_STREAM_FINALIZE.rawValue)
    return src.withUnsafeBufferPointer { srcBuffer -> [UInt8]? in
      stream.src_ptr = srcBuffer.baseAddress ?? UnsafePointer<UInt8>(bitPattern: -1)!
      stream.src_size = srcBuffer.count
      while true {
        let status: compression_status = dst.withUnsafeMutableBufferPointer { dstBuffer in
          stream.dst_ptr = dstBuffer.baseAddress!
          stream.dst_size = dstBuffer.count
          let result = compression_stream_process(&stream, flags)
          let produced = dstBuffer.count - stream.dst_size
          if produced > 0 { output.append(contentsOf: dstBuffer[0..<produced]) }
          return result
        }
        if output.count > cap { return nil }
        switch status {
        case COMPRESSION_STATUS_END: return output
        case COMPRESSION_STATUS_OK: continue
        default: return nil
        }
      }
    }
  }
}
