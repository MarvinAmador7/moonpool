import Foundation
import MoonpoolTestSupport
import Testing

@testable import Moonpool

/// The guest's end of a connection to the broker, as raw bytes, so a test can send what no client would.
final class GuestSide: @unchecked Sendable {
  struct Response {
    var status: Int
    var headers: [(name: String, value: String)]
    var body: [UInt8]
    var text: String { String(decoding: body, as: UTF8.self) }
    func header(_ name: String) -> String? { headers.first { $0.name.lowercased() == name }?.value }
  }

  private let fd: Int32
  private var buffer: [UInt8] = []

  init(fd: Int32) {
    self.fd = fd
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    var timeout = timeval(tv_sec: 10, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
  }

  deinit { close(fd) }

  func send(_ text: String) { send(Array(text.utf8)) }
  func send(_ bytes: [UInt8]) {
    var offset = 0
    while offset < bytes.count {
      let count = bytes.withUnsafeBytes { write(fd, $0.baseAddress! + offset, bytes.count - offset) }
      if count <= 0 { return }
      offset += count
    }
  }

  private func fill() -> Bool {
    var chunk = [UInt8](repeating: 0, count: 65536)
    let count = read(fd, &chunk, chunk.count)
    guard count > 0 else { return false }
    buffer.append(contentsOf: chunk[..<count])
    return true
  }

  private func line() -> String? {
    while true {
      if let index = buffer.firstIndex(of: 10) {
        let text = String(decoding: buffer[..<index], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        buffer.removeFirst(index + 1)
        return text
      }
      if !fill() { return nil }
    }
  }

  private func take(_ count: Int) -> [UInt8]? {
    while buffer.count < count { if !fill() { return nil } }
    defer { buffer.removeFirst(count) }
    return Array(buffer[..<count])
  }

  /// The next response; `nil` when the broker closed without one. An interim 100 is skipped.
  func response(head: Bool = false) -> Response? {
    while true {
      guard let first = line(), first.hasPrefix("HTTP/1.1 "), let status = Int(first.dropFirst(9).prefix(3)) else { return nil }
      var response = Response(status: status, headers: [], body: [])
      while let text = line(), !text.isEmpty {
        guard let colon = text.firstIndex(of: ":") else { return nil }
        response.headers.append((String(text[..<colon]), text[text.index(after: colon)...].trimmingCharacters(in: .whitespaces)))
      }
      if status == 100 { continue }
      if head { return response }
      if response.header("transfer-encoding") == "chunked" {
        while true {
          guard let sizeLine = line(), let size = Int(sizeLine, radix: 16) else { return nil }
          if size == 0 {
            _ = line()
            break
          }
          guard let piece = take(size), line() != nil else { return nil }
          response.body += piece
        }
      } else if let length = response.header("content-length").flatMap({ Int($0) }) {
        guard let body = take(length) else { return nil }
        response.body = body
      }
      return response
    }
  }

  /// True when the broker has closed the connection.
  func isClosed() -> Bool {
    if !buffer.isEmpty { return false }
    return !fill()
  }
}

/// A sandbox VM with a broker, a stand-in upstream and a host secret.
struct EgressFixture {
  static let secret = "sk-host-REAL-0123456789abcdefghijklmnopqrstuvwxyz"
  let sandbox: Sandbox
  let upstream: FakeUpstream
  let vm: VM
  let events = Locked<[EgressEvent]>([])
  private let collector: Task<Void, Never>

  init(rules: ((FakeUpstream) -> [EgressRule])? = nil, budget: EgressBudget? = nil, options: MoonpoolOptions = .init()) async throws {
    sandbox = try await Sandbox(options: options)
    upstream = try FakeUpstream()
    try sandbox.pool.secrets.set("API_KEY", value: Self.secret)
    vm = try await sandbox.makeVM("alpha")
    let rules = rules?(upstream) ?? [Self.rule(upstream)]
    try await vm.setEgress(EgressPolicy(rules: rules, budget: budget))
    try await vm.boot()
    let stream = sandbox.pool.egressEvents()
    let events = events
    collector = Task { for await event in stream { events.withLock { $0.append(event) } } }
  }

  static func rule(_ upstream: FakeUpstream, name: String = "api", paths: [String] = ["/v1/**"], methods: [String]? = nil) -> EgressRule {
    EgressRule(
      name: name, upstream: upstream.url, methods: methods, paths: paths, inject: EgressInject(secret: "API_KEY", header: "x-api-key"),
      allowPrivateAddress: true)
  }

  func dial() throws -> GuestSide {
    GuestSide(fd: try #require(try sandbox.hypervisor.guestDialsEgress()))
  }

  /// One request on a new connection.
  func exchange(_ raw: String) throws -> GuestSide.Response? {
    let guest = try dial()
    guest.send(raw)
    return guest.response()
  }

  /// Waits until `count` events arrived.
  func waitForEvents(_ count: Int) async -> [EgressEvent] {
    for _ in 0..<200 {
      let seen = events.withLock { $0 }
      if seen.count >= count { return seen }
      try? await Task.sleep(for: .milliseconds(10))
    }
    return events.withLock { $0 }
  }

  func stop() async {
    collector.cancel()
    try? await vm.destroy()
  }
}

private let host = "Host: 127.0.0.1:3128\r\n"

@Suite struct EgressParsingTests {
  @Test func `a head is split strictly`() throws {
    let parsed = try HTTPParse.head(Array("GET /a HTTP/1.1\r\nHost: x\r\nX-Two:  spaced \r\n\r\n".utf8))
    #expect(parsed.first == "GET /a HTTP/1.1" && parsed.headers.map(\.name) == ["Host", "X-Two"] && parsed.headers[1].value == "spaced")
  }

  @Test(arguments: [
    ("GET /a HTTP/1.1\nHost: x\r\n\r\n", "smuggling"),  // a bare LF
    ("GET /a HTTP/1.1\r\nHost: x\rY: z\r\n\r\n", "smuggling"),  // a bare CR
    ("GET /a HTTP/1.1\r\nHost: x\r\n folded\r\n\r\n", "smuggling"),  // obs-fold
    ("GET /a HTTP/1.1\r\nHost : x\r\n\r\n", "smuggling"),  // a space before the colon
    ("GET /a HTTP/1.1\r\n: x\r\n\r\n", "smuggling"),  // an empty name
    ("GET /a HTTP/1.1\r\nHost: x\u{0}y\r\n\r\n", "malformed"),  // NUL
    ("GET /a HTTP/1.1\r\nno colon here\r\n\r\n", "malformed"),
    ("\r\nGET /a HTTP/1.1\r\n\r\n", "malformed"),
  ])
  func `a head that two parsers could read differently is refused`(raw: String, reason: String) {
    #expect { try HTTPParse.head(Array(raw.utf8)) } throws: { ($0 as? Refusal)?.reason == reason }
  }

  @Test func `request lines`() throws {
    #expect(try HTTPParse.requestLine("POST /x HTTP/1.1") == ("POST", "/x"))
    for line in ["GET  /x HTTP/1.1", "GET /x HTTP/1.0", "GET /x HTTP/2", "get /x HTTP/1.1", "GET /x", "GET /x HTTP/1.1 ", "G@T /x HTTP/1.1"] {
      #expect(throws: Refusal.self, "\(line)") { try HTTPParse.requestLine(line) }
    }
  }

  @Test func `request framing is read strictly`() throws {
    func framing(_ headers: [(String, String)]) throws -> HTTPParse.Framing {
      try HTTPParse.requestFraming(headers.map { HTTPHeader(name: $0.0, value: $0.1) })
    }
    #expect(try framing([]) == .none)
    #expect(try framing([("Content-Length", "12")]) == .length(12))
    #expect(try framing([("transfer-encoding", "Chunked")]) == .chunked)
    let refused: [[(String, String)]] = [
      [("Content-Length", "5"), ("Transfer-Encoding", "chunked")],
      [("Content-Length", "5"), ("Content-Length", "5")],
      [("Content-Length", "5"), ("content-length", "6")],
      [("Content-Length", "+5")], [("Content-Length", "5, 5")], [("Content-Length", "0x10")], [("Content-Length", "")],
      [("Content-Length", "99999999999999999999")],
      [("Transfer-Encoding", "gzip, chunked")], [("Transfer-Encoding", "chunked, chunked")], [("Transfer-Encoding", "identity")],
      [("Transfer-Encoding", "chunked"), ("Transfer-Encoding", "chunked")], [("Transfer-Encoding", "xchunked")],
    ]
    for headers in refused {
      #expect("\(headers)") { try framing(headers) } throws: { ($0 as? Refusal)?.reason == "smuggling" }
    }
  }

  @Test func `chunk sizes`() throws {
    #expect(try HTTPParse.chunkSize(Array("1f".utf8), extensions: false) == 31)
    #expect(try HTTPParse.chunkSize(Array("A;name=value".utf8), extensions: true) == 10)
    for text in ["", "1g", "-1", "1 ", " 1", "0x1", "1;ext", "1234567890abcdef0"] {
      #expect(throws: Refusal.self, "\(text)") { try HTTPParse.chunkSize(Array(text.utf8), extensions: false) }
    }
  }

  @Test func `a target names a capability and a path on its upstream`() throws {
    #expect(try RequestTarget.parse("/anthropic/v1/messages?beta=true", method: "POST") == RequestTarget(capability: "anthropic", path: "/v1/messages", query: "beta=true"))
    #expect(try RequestTarget.parse("/openai", method: "GET") == RequestTarget(capability: "openai", path: "/", query: nil))
    #expect(try RequestTarget.parse("/a/b/", method: "GET").path == "/b/")
  }

  @Test(arguments: [
    ("http://evil.example/v1/messages", "GET", "absolute_uri"), ("https://api.anthropic.com/v1/messages", "POST", "absolute_uri"),
    ("evil.example:443", "CONNECT", "connect"), ("/api/v1", "CONNECT", "connect"), ("*", "OPTIONS", "malformed"),
    ("/api/../admin", "GET", "path"), ("/api/v1/./x", "GET", "path"), ("/api/v1/..", "GET", "path"), ("/api//v1", "GET", "path"),
    ("/api/%2e%2e/admin", "GET", "path"), ("/api/v1%2Ffiles", "GET", "path"), ("/api/v1/%5c", "GET", "path"), ("/api/%252e", "GET", "path"),
    ("/api/v1/%00", "GET", "path"), ("/api/v1/%zz", "GET", "malformed"), ("/api/v1/%4", "GET", "malformed"), ("/api/v1\\x", "GET", "malformed"),
    ("/api/v1#frag", "GET", "malformed"), ("/api/v 1", "GET", "malformed"), ("/api/v1/é", "GET", "malformed"), ("/", "GET", "unknown_capability"),
    ("//evil.example/x", "GET", "unknown_capability"),
  ])
  func `a target that could be read two ways is refused`(target: String, method: String, reason: String) {
    #expect { try RequestTarget.parse(target, method: method) } throws: { ($0 as? Refusal)?.reason == reason }
  }

  @Test func `path patterns`() {
    #expect(PathPattern("/v1/messages").matches("/v1/messages") && !PathPattern("/v1/messages").matches("/v1/messages/batches"))
    #expect(PathPattern("/v1/models/*").matches("/v1/models/claude") && !PathPattern("/v1/models/*").matches("/v1/models/a/b"))
    #expect(PathPattern("/v1/**").matches("/v1/a/b/c") && PathPattern("/v1/**").matches("/v1/") && !PathPattern("/v1/**").matches("/v2/a"))
    #expect(PathPattern("/v1/files/*/content").matches("/v1/files/f_1/content") && !PathPattern("/v1/files/*/content").matches("/v1/files/a/b/content"))
    #expect(PathPattern("/**").matches("/") && PathPattern("/*").matches("/") && !PathPattern("/v1/files").matches("/v1/filesystem"))
  }

  @Test(arguments: [
    ("127.0.0.1", "loopback"), ("127.8.9.1", "loopback"), ("169.254.169.254", "link-local"), ("10.1.2.3", "private"), ("172.16.0.1", "private"),
    ("172.31.255.255", "private"), ("192.168.1.1", "private"), ("100.64.0.1", "shared address space"), ("0.0.0.0", "this network"),
    ("224.0.0.1", "multicast"), ("255.255.255.255", "reserved"), ("192.0.2.1", "reserved"), ("198.18.0.1", "benchmarking"),
    ("::1", "loopback"), ("::", "unspecified"), ("fe80::1", "link-local"), ("fd00::1", "private"), ("ff02::1", "multicast"),
    ("::ffff:127.0.0.1", "IPv4-mapped loopback"), ("::ffff:169.254.169.254", "IPv4-mapped link-local"), ("64:ff9b::7f00:1", "NAT64 loopback"),
    ("2002:7f00:1::", "6to4 loopback"), ("2001:db8::1", "documentation"), ("2001::1", "reserved"), ("100::1", "reserved"),
  ])
  func `addresses that are not public are named`(address: String, why: String) throws {
    #expect(try #require(IPAddress(literal: address)).nonPublicReason == why)
  }

  @Test func `public addresses pass, and odd spellings never parse as literals`() throws {
    for address in ["1.1.1.1", "8.8.8.8", "172.15.0.1", "172.32.0.1", "100.63.0.1", "2606:4700:4700::1111", "::ffff:8.8.8.8"] {
      #expect(try #require(IPAddress(literal: address)).nonPublicReason == nil, "\(address)")
    }
    // Whatever the resolver makes of these, the result is classified as an address; none is a public one.
    for odd in ["2130706433", "0x7f.1", "127.1", "0x7f000001"] {
      let resolved = (try? HostResolver.resolve(odd)) ?? []
      #expect(resolved.allSatisfy { $0.nonPublicReason != nil }, "\(odd) resolved to \(resolved)")
    }
    #expect(try HostResolver.resolve("localhost").allSatisfy { $0.nonPublicReason == "loopback" })
  }

  @Test func `an echo is found across any split and nothing else is held back`() {
    let secret = Array("sk-secret-value".utf8)
    let stream = Array("before sk-secret and sk-secret-valu then sk-secret-value after".utf8)
    for cut in 1..<stream.count {
      var scanner = EchoScanner(secret)
      var out: [UInt8] = []
      var found = false
      for piece in [Array(stream[..<cut]), Array(stream[cut...])] {
        guard let clean = scanner.feed(piece) else {
          found = true
          break
        }
        out += clean
      }
      #expect(found, "cut at \(cut)")
      #expect(!EchoScanner.contains(out, secret))
    }
    var scanner = EchoScanner(secret)
    let harmless = Array("data: sk-sec".utf8)
    let first = scanner.feed(harmless) ?? []
    #expect(first == Array("data: ".utf8))
    #expect(first + scanner.finish() == harmless)
  }

  @Test func `an encoded echo of the secret is among the needles and is caught across a split`() {
    let secret = Array("sk-secret-value-01".utf8)
    let needles = SecretEcho.needles(secret)
    let base64 = Array(Data(secret).base64EncodedString().utf8)
    let hex = Array(secret.map { String(format: "%02x", $0) }.joined().utf8)
    let pct = Array(secret.map { String(format: "%%%02X", $0) }.joined().utf8)
    #expect(needles.contains(secret) && needles.contains(base64) && needles.contains(hex) && needles.contains(pct))
    // A base64 echo is found across any split, and nothing before it is held back for ever.
    for encoded in [base64, hex, pct] {
      let stream = Array("prefix ".utf8) + encoded + Array(" suffix".utf8)
      for cut in 1..<stream.count {
        var scanner = EchoScanner(needles)
        var found = false
        for piece in [Array(stream[..<cut]), Array(stream[cut...])] where scanner.feed(piece) == nil { found = true }
        #expect(found, "cut at \(cut)")
      }
    }
    // A clear-text body with none of the forms passes through whole.
    var scanner = EchoScanner(needles)
    let clean = Array("an ordinary response with no key in it".utf8)
    #expect((scanner.feed(clean) ?? []) + scanner.finish() == clean)
  }

  @Test func `gzip and deflate bodies inflate for scanning, brotli does not`() {
    let plain = Array("the quick brown fox jumps over the lazy dog, several times over".utf8)
    #expect(ResponseBody.inflate(Gzip.compress(plain), encoding: "gzip", cap: 1 << 20) == plain)
    #expect(ResponseBody.inflate(Gzip.compress(plain), encoding: "br", cap: 1 << 20) == nil)
    // A tiny cap makes even a legitimate body unscannable, so it is refused (nil), never truncated-and-passed.
    #expect(ResponseBody.inflate(Gzip.compress(plain), encoding: "gzip", cap: 4) == nil)
    #expect(ResponseBody.inflate(Array("not actually gzip".utf8), encoding: "gzip", cap: 1 << 20) == nil)
  }
}

@Suite struct EgressPolicyTests {
  private func rule(_ change: (inout EgressRule) -> Void) -> EgressPolicy {
    var rule = EgressRule(name: "api", upstream: "https://api.example.com", paths: ["/v1/**"])
    change(&rule)
    return EgressPolicy(rules: [rule])
  }

  @Test func `a rule compiles to a fixed upstream`() throws {
    let compiled = try EgressCompiler.compile(
      EgressPolicy(rules: [
        EgressRule(name: "anthropic", upstream: "https://api.anthropic.com", methods: ["POST"], paths: ["/v1/messages"], inject: .init(secret: "ANTHROPIC_API_KEY", header: "X-Api-Key")),
        EgressRule(name: "openai", upstream: "https://api.openai.com:8443/", paths: ["/v1/**"], inject: .init(secret: "OPENAI_API_KEY", header: "Authorization")),
      ]))
    let anthropic = try #require(compiled.rules["anthropic"])
    #expect(anthropic.tls && anthropic.host == "api.anthropic.com" && anthropic.port == 443 && anthropic.hostHeader == "api.anthropic.com")
    #expect(anthropic.injectHeader == "x-api-key" && anthropic.injectPrefix == "" && anthropic.strip.contains("x-api-key") && !anthropic.allowPrivate)
    let openai = try #require(compiled.rules["openai"])
    #expect(openai.hostHeader == "api.openai.com:8443" && openai.injectPrefix == "Bearer " && openai.methods == ["GET", "HEAD", "POST"])
    #expect(compiled.names == ["anthropic", "openai"] && compiled.warnings.isEmpty)
  }

  @Test func `rules that cannot be a capability are refused with a reason`() {
    let bad: [EgressPolicy] = [
      rule { $0.name = "Has Space" }, rule { $0.name = "" }, rule { $0.name = "../x" }, rule { $0.name = String(repeating: "a", count: 33) },
      rule { $0.upstream = "http://api.example.com" },  // clear text to a public host
      rule { $0.upstream = "ftp://api.example.com" }, rule { $0.upstream = "https://api.example.com/v1" },
      rule { $0.upstream = "https://user:pw@api.example.com" }, rule { $0.upstream = "https://*.example.com" },
      rule { $0.upstream = "https://api.example.com:0" }, rule { $0.upstream = "https://api.example.com:99999" }, rule { $0.upstream = "https://" },
      rule { $0.upstream = "https://::1" }, rule { $0.upstream = "https://api.example.com?x=1" },
      rule { $0.paths = [] }, rule { $0.paths = ["v1"] }, rule { $0.paths = ["/v1/ x"] },
      rule { $0.methods = ["CONNECT"] }, rule { $0.methods = ["TRACE"] }, rule { $0.methods = ["get"] }, rule { $0.methods = [] },
      rule { $0.inject = .init(secret: "bad name", header: "x-api-key") }, rule { $0.inject = .init(secret: "KEY", header: "Host") },
      rule { $0.inject = .init(secret: "KEY", header: "content-length") }, rule { $0.inject = .init(secret: "KEY", header: "x bad") },
      rule { $0.inject = .init(secret: "KEY", header: "x-api-key", prefix: "a\r\nb: ") },
      rule { $0.strip = ["bad header"] }, rule { $0.caFile = "relative.pem" }, rule { $0.caFile = "/nonexistent/ca.pem" },
      EgressPolicy(rules: [EgressRule(name: "a", upstream: "https://x.example", paths: ["/"]), EgressRule(name: "a", upstream: "https://y.example", paths: ["/"])]),
    ]
    for policy in bad {
      #expect("\(policy.rules.map(\.name)) \(policy.rules.first?.upstream ?? "")") { try EgressCompiler.compile(policy) } throws: {
        ($0 as? MoonpoolError)?.code == .invalid
      }
    }
  }

  @Test func `a tunnel rule compiles and keeps only what a blind passthrough can act on`() throws {
    let compiled = try EgressCompiler.compile(
      EgressPolicy(rules: [
        EgressRule(name: "anthropic", upstream: "https://api.anthropic.com", paths: ["/v1/**"], inject: .init(secret: "K", header: "x-api-key")),
        EgressRule.tunnel(host: "registry.npmjs.org"),
        EgressRule.tunnel(host: "127.0.0.1:8443", allowPrivateAddress: true),
      ]))
    // The base-URL capability stays keyed by name; the tunnels are keyed by host.
    #expect(compiled.rules.keys.sorted() == ["anthropic"] && compiled.tunnels.keys.sorted() == ["127.0.0.1", "registry.npmjs.org"])
    let npm = try #require(compiled.tunnels["registry.npmjs.org"])
    #expect(npm.tunnel && npm.host == "registry.npmjs.org" && npm.port == 443 && npm.injectHeader == nil && npm.paths.isEmpty && !npm.allowPrivate)
    #expect(compiled.tunnels["127.0.0.1"]?.port == 8443 && compiled.tunnels["127.0.0.1"]?.allowPrivate == true)
    #expect(compiled.names.contains("registry.npmjs.org") && compiled.tunnelHosts == ["127.0.0.1", "registry.npmjs.org"])

    // A tunnel rule round-trips through JSON as `{host, mode}`, and a tunnel reached from the SDK shape is
    // equal to the one the factory makes.
    let json = Data(#"{"host":"pypi.org","mode":"tunnel"}"#.utf8)
    #expect(try WireJSON.decode(EgressRule.self, from: json) == EgressRule.tunnel(host: "pypi.org"))
  }

  @Test func `a tunnel rule that asks for more than a blind tunnel can do is refused`() {
    let bad: [EgressPolicy] = [
      EgressPolicy(rules: [{ var r = EgressRule.tunnel(host: "registry.npmjs.org"); r.inject = .init(secret: "K", header: "x-api-key"); return r }()]),
      EgressPolicy(rules: [{ var r = EgressRule.tunnel(host: "registry.npmjs.org"); r.paths = ["/**"]; return r }()]),
      EgressPolicy(rules: [{ var r = EgressRule.tunnel(host: "registry.npmjs.org"); r.methods = ["GET"]; return r }()]),
      EgressPolicy(rules: [{ var r = EgressRule.tunnel(host: "registry.npmjs.org"); r.caFile = "/x.pem"; return r }()]),
      EgressPolicy(rules: [EgressRule.tunnel(host: "registry.npmjs.org:8443")]),  // non-443 without allowPrivateAddress
      EgressPolicy(rules: [EgressRule.tunnel(host: "")]),  // no host
      EgressPolicy(rules: [{ var r = EgressRule(name: "x", upstream: "https://x.example", paths: ["/"]); r.mode = "socks"; return r }()]),  // unknown mode
      // A tunnel host must not collide with a base-URL capability name.
      EgressPolicy(rules: [EgressRule(name: "localhost", upstream: "https://x.example", paths: ["/"]), EgressRule.tunnel(host: "localhost", allowPrivateAddress: true)]),
    ]
    for policy in bad {
      #expect("\(policy.rules.map { $0.host ?? $0.name })") { try EgressCompiler.compile(policy) } throws: { ($0 as? MoonpoolError)?.code == .invalid }
    }
  }

  @Test func `a rule at a private literal is accepted with a warning, and http only with the switch`() throws {
    let warned = try EgressCompiler.compile(rule { $0.upstream = "https://169.254.169.254" })
    #expect(warned.warnings.count == 1 && warned.warnings[0].contains("link-local"))
    let local = try EgressCompiler.compile(rule {
      $0.upstream = "http://127.0.0.1:8080"
      $0.allowPrivateAddress = true
    })
    #expect(local.warnings.isEmpty && local.rules["api"]?.tls == false && local.rules["api"]?.hostHeader == "127.0.0.1:8080")
    let six = try EgressCompiler.compile(rule { $0.upstream = "https://[2606:4700::1111]:8443" })
    #expect(six.rules["api"]?.host == "2606:4700::1111" && six.rules["api"]?.hostHeader == "[2606:4700::1111]:8443")
  }

  @Test func `secrets are files only the owner reads, and a list never holds a value`() async throws {
    let sandbox = try await Sandbox()
    let secrets = sandbox.pool.secrets
    try secrets.set("ANTHROPIC_API_KEY", value: "sk-ant-value")
    try secrets.set("OPENAI_API_KEY", value: "sk-first")
    try secrets.set("OPENAI_API_KEY", value: "sk-second")
    let directory = sandbox.home.appendingPathComponent("secrets")
    var info = stat()
    #expect(stat(directory.path, &info) == 0 && info.st_mode & 0o777 == 0o700)
    #expect(stat(directory.appendingPathComponent("OPENAI_API_KEY").path, &info) == 0 && info.st_mode & 0o777 == 0o600)
    #expect(secrets.list().map(\.name) == ["ANTHROPIC_API_KEY", "OPENAI_API_KEY"])
    #expect(!WireJSON.pretty(secrets.list()).contains("sk-"))
    #expect(secrets.value("OPENAI_API_KEY") == Array("sk-second".utf8))
    #expect(try secrets.delete("OPENAI_API_KEY") && !(try secrets.delete("OPENAI_API_KEY")))
    #expect(secrets.value("OPENAI_API_KEY") == nil)
    for (name, value) in [("../x", "v"), ("9KEY", "v"), ("KEY", ""), ("KEY", "short"), ("KEY", "line\nbreak"), ("KEY", "sk-ends-with-space "), ("KEY", "tab\there"), ("KEY", "caf\u{e9}")] {
      do {
        try secrets.set(name, value: value)
        Issue.record("\(name) should be refused")
      } catch let error as MoonpoolError {
        // The refusal names the secret and never repeats the value.
        #expect(error.code == .invalid && (value.count < 3 || !"\(error)".contains(value)))
      }
    }
  }
}

@Suite struct EgressBrokerTests {
  @Test func `the guest's credentials are replaced by the host's`() async throws {
    let fixture = try await EgressFixture()
    let guest = try fixture.dial()
    guest.send(
      "POST /api/v1/messages?beta=1 HTTP/1.1\r\n\(host)x-api-key: sk-attacker\r\nAuthorization: Bearer sk-attacker-2\r\nCookie: session=attacker\r\n"
        + "Proxy-Authorization: Basic YXR0YWNrZXI=\r\nX-Forwarded-For: 8.8.8.8\r\nanthropic-version: 2023-06-01\r\nAccept-Encoding: gzip\r\n"
        + "Content-Type: application/json\r\nContent-Length: 13\r\n\r\n{\"hello\":123}")
    let response = try #require(guest.response())
    #expect(response.status == 200 && response.text.contains(#""path":"/v1/messages""#))
    #expect(response.header("set-cookie") == nil)

    let seen = try #require(fixture.upstream.requests.first)
    #expect(seen.method == "POST" && seen.target == "/v1/messages?beta=1" && seen.bodyBytes == 13)
    #expect(seen.header("x-api-key") == [EgressFixture.secret])
    #expect(seen.header("authorization").isEmpty && seen.header("cookie").isEmpty && seen.header("proxy-authorization").isEmpty && seen.header("x-forwarded-for").isEmpty)
    #expect(seen.header("host") == ["127.0.0.1:\(fixture.upstream.port)"])
    #expect(seen.header("anthropic-version") == ["2023-06-01"] && seen.header("content-type") == ["application/json"])
    #expect(seen.header("accept-encoding") == ["identity"])
    #expect(!seen.headers.contains { $0.value.contains("attacker") })

    // The same connection carries the next request.
    guest.send("GET /api/v1/models HTTP/1.1\r\n\(host)\r\n")
    #expect(guest.response()?.status == 200)
    #expect(fixture.upstream.requests.count == 2 && fixture.upstream.requests[1].header("x-api-key") == [EgressFixture.secret])

    let status = fixture.vm.egressStatus
    #expect(status.capabilities.map(\.name) == ["api"] && status.capabilities[0].requests == 2 && status.capabilities[0].denied == 0)
    #expect(status.capabilities[0].bytesOut > 13 && status.capabilities[0].bytesIn > 20 && status.used.requests == 2)

    // The log has a line per request, and neither it nor the ledger holds the secret or the guest's key.
    let home = fixture.sandbox.home
    // The line is written when the request is over, which is just after the guest has its answer.
    var log = ""
    for _ in 0..<100 where log.split(separator: "\n").count < 2 {
      try await Task.sleep(for: .milliseconds(10))
      log = (try? String(contentsOf: home.appendingPathComponent("egress.log"), encoding: .utf8)) ?? ""
    }
    #expect(log.split(separator: "\n").count == 2 && log.contains(#""path":"/v1/messages""#) && log.contains(#""queryBytes":6"#))
    var info = stat()
    #expect(stat(home.appendingPathComponent("egress.log").path, &info) == 0 && info.st_mode & 0o777 == 0o600)
    let ledger = try String(contentsOf: home.appendingPathComponent("ledger.json"), encoding: .utf8)
    #expect(ledger.contains("API_KEY") && ledger.contains(#""name" : "api""#))
    for text in [log, ledger, WireJSON.pretty(status)] {
      #expect(!text.contains(EgressFixture.secret) && !text.contains("sk-attacker") && !text.contains("beta=1"))
    }
    await fixture.stop()
  }

  @Test func `query-string credentials are stripped on an injected host, kept on a tunnel`() async throws {
    let fixture = try await EgressFixture(rules: { upstream in
      [
        EgressFixture.rule(upstream),  // "api": injects x-api-key
        EgressRule(name: "pub", upstream: upstream.url, paths: ["/v1/**"], allowPrivateAddress: true),  // no inject
      ]
    })
    // On the injected host the guest's own query credentials go; ordinary parameters stay, in order.
    let injected = try #require(try fixture.exchange(
      "GET /api/v1/models?token=sk-attacker&beta=1&api_key=xyz&SIG=abc&keep=yes HTTP/1.1\r\n\(host)\r\n"))
    #expect(injected.status == 200)
    #expect(fixture.upstream.requests.last?.target == "/v1/models?beta=1&keep=yes")
    // A `;` separator does not smuggle a credential past the split.
    _ = try fixture.exchange("GET /api/v1/models?a=1;access_token=sk-x HTTP/1.1\r\n\(host)\r\n")
    #expect(fixture.upstream.requests.last?.target == "/v1/models?a=1")
    // When every parameter is a credential, the query is dropped entirely.
    _ = try fixture.exchange("GET /api/v1/models?key=sk-only HTTP/1.1\r\n\(host)\r\n")
    #expect(fixture.upstream.requests.last?.target == "/v1/models")

    // On a tunnel host (no injected identity) the query is forwarded untouched.
    _ = try fixture.exchange("GET /pub/v1/models?token=sk-mine&x=2 HTTP/1.1\r\n\(host)\r\n")
    #expect(fixture.upstream.requests.last?.target == "/v1/models?token=sk-mine&x=2")

    // The log records how many were stripped, never their names or values.
    let home = fixture.sandbox.home
    var log = ""
    for _ in 0..<100 where log.split(separator: "\n").count < 4 {
      try await Task.sleep(for: .milliseconds(10))
      log = (try? String(contentsOf: home.appendingPathComponent("egress.log"), encoding: .utf8)) ?? ""
    }
    #expect(log.contains(#""queryStripped":3"#) && !log.contains("sk-attacker") && !log.contains("token"))
    await fixture.stop()
  }

  @Test func `an authorization header gets the Bearer form`() async throws {
    let fixture = try await EgressFixture(rules: { upstream in
      [EgressRule(name: "openai", upstream: upstream.url, paths: ["/v1/**"], inject: .init(secret: "API_KEY", header: "Authorization"), strip: ["OpenAI-Organization"], allowPrivateAddress: true)]
    })
    let response = try fixture.exchange("POST /openai/v1/responses HTTP/1.1\r\n\(host)authorization: Bearer sk-attacker\r\nOpenAI-Organization: org-attacker\r\nContent-Length: 0\r\n\r\n")
    #expect(response?.status == 200)
    let seen = try #require(fixture.upstream.requests.first)
    #expect(seen.header("authorization") == ["Bearer \(EgressFixture.secret)"] && seen.header("openai-organization").isEmpty)
    await fixture.stop()
  }

  @Test func `bodies stream both ways, chunked or counted`() async throws {
    let fixture = try await EgressFixture()
    // Server-sent events arrive as chunks, one per event.
    let guest = try fixture.dial()
    guest.send("POST /api/v1/stream HTTP/1.1\r\n\(host)Content-Length: 2\r\n\r\n{}")
    let stream = try #require(guest.response())
    #expect(stream.status == 200 && stream.header("transfer-encoding") == "chunked" && stream.header("content-type") == "text/event-stream")
    #expect(stream.text == "data: {\"n\":0}\n\ndata: {\"n\":1}\n\ndata: {\"n\":2}\n\n")

    // A chunked upload is decoded and chunked again; 3 MB with a known sum arrives whole.
    let block = [UInt8](repeating: 7, count: 100_000)
    guest.send("POST /api/v1/upload HTTP/1.1\r\n\(host)Transfer-Encoding: chunked\r\nExpect: 100-continue\r\n\r\n")
    for _ in 0..<30 { guest.send(Array("186a0\r\n".utf8) + block + [13, 10]) }
    guest.send("0\r\nX-Trailer: dropped\r\n\r\n")
    let chunked = try #require(guest.response())
    #expect(chunked.text == #"{"bytes":3000000,"sum":21000000}"#)
    #expect(fixture.upstream.requests.last?.header("transfer-encoding") == ["chunked"] && fixture.upstream.requests.last?.header("x-trailer") == [])
    #expect(fixture.upstream.requests.last?.header("expect") == [])

    // A counted upload on the same connection.
    guest.send("POST /api/v1/upload HTTP/1.1\r\n\(host)Content-Length: 200000\r\n\r\n")
    guest.send(block + block)
    #expect(guest.response()?.text == #"{"bytes":200000,"sum":1400000}"#)

    // A response that ends when the upstream closes reaches the guest chunked, and HEAD has no body.
    guest.send("GET /api/v1/close HTTP/1.1\r\n\(host)\r\n")
    let closed = try #require(guest.response())
    #expect(closed.text == "until the close" && closed.header("transfer-encoding") == "chunked")
    guest.send("HEAD /api/v1/models HTTP/1.1\r\n\(host)Connection: close\r\n\r\n")
    let head = try #require(guest.response(head: true))
    #expect(head.status == 200 && head.header("connection") == "close" && guest.isClosed())
    await fixture.stop()
  }

  @Test func `everything outside the capability is refused, said why, and reported`() async throws {
    let fixture = try await EgressFixture(rules: { [EgressFixture.rule($0, paths: ["/v1/messages", "/v1/models/*"], methods: ["GET", "POST"])] })
    let cases: [(String, Int, String)] = [
      ("GET /other/v1/messages HTTP/1.1\r\n\(host)\r\n", 404, "unknown_capability"),
      ("DELETE /api/v1/messages HTTP/1.1\r\n\(host)\r\n", 403, "method"),
      ("POST /api/v1/files HTTP/1.1\r\n\(host)Content-Length: 0\r\n\r\n", 403, "path"),
      ("GET /api/v1/models/a/b HTTP/1.1\r\n\(host)\r\n", 403, "path"),
      ("GET /api/v1/messages/../files HTTP/1.1\r\n\(host)\r\n", 400, "path"),
      ("GET /api/v1/%2e%2e/files HTTP/1.1\r\n\(host)\r\n", 400, "path"),
      ("CONNECT api.anthropic.com:443 HTTP/1.1\r\nHost: api.anthropic.com:443\r\n\r\n", 405, "connect"),
      ("GET http://evil.example/api/v1/messages HTTP/1.1\r\nHost: evil.example\r\n\r\n", 400, "absolute_uri"),
      ("GET /api/v1/messages HTTP/1.1\r\nHost: evil.example\r\n\r\n", 421, "host"),
      ("GET /api/v1/messages HTTP/1.1\r\nHost: 127.0.0.1:\(fixture.upstream.port)\r\n\r\n", 421, "host"),
      ("GET /api/v1/messages HTTP/1.1\r\n\(host)Host: evil.example\r\n\r\n", 400, "smuggling"),
      ("GET /api/v1/messages HTTP/1.1\r\n\r\n", 400, "smuggling"),
      ("POST /api/v1/messages HTTP/1.1\r\n\(host)Content-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n", 400, "smuggling"),
      ("POST /api/v1/messages HTTP/1.1\r\n\(host)Content-Length: 4\r\nContent-Length: 40\r\n\r\nbody", 400, "smuggling"),
      ("POST /api/v1/messages HTTP/1.1\r\n\(host)Transfer-Encoding: chunked\r\n Content-Length: 4\r\n\r\n", 400, "smuggling"),
      ("POST /api/v1/messages HTTP/1.1\r\n\(host)Transfer-Encoding : chunked\r\n\r\n", 400, "smuggling"),
      ("POST /api/v1/messages HTTP/1.1\n\(host)\r\n", 400, "smuggling"),
      ("POST /api/v1/messages HTTP/1.1\r\n\(host)Transfer-Encoding: gzip, chunked\r\n\r\n", 400, "smuggling"),
      ("GET /api/v1/messages HTTP/1.0\r\n\(host)\r\n", 505, "malformed"),
      ("GET /api/v1/messages HTTP/1.1\r\n\(host)Expect: 200-ok\r\n\r\n", 417, "malformed"),
      ("GET /api/v1/messages HTTP/1.1\r\n\(host)X-Big: \(String(repeating: "a", count: 70_000))\r\n\r\n", 431, "malformed"),
    ]
    for (index, (raw, status, reason)) in cases.enumerated() {
      let response = try #require(try fixture.exchange(raw), "case \(index)")
      #expect(response.status == status && response.header("x-moonpool-denied") == reason, "case \(index): got \(response.status) \(response.text)")
      #expect(response.header("connection") == "close" && response.text.contains(#""message":"egress_denied: "#), "case \(index)")
    }
    // The upstream saw none of it.
    #expect(fixture.upstream.requests.isEmpty)
    // The sentence teaches: it names what is allowed.
    let unknown = try #require(try fixture.exchange("GET /npm/x HTTP/1.1\r\n\(host)\r\n"))
    #expect(unknown.text.contains("its capabilities: api") && unknown.text.contains("vm.setEgress"))
    let path = try #require(try fixture.exchange("GET /api/v1/files HTTP/1.1\r\n\(host)\r\n"))
    #expect(path.text.contains("allowed: /v1/messages, /v1/models/*"))

    let status = fixture.vm.egressStatus
    #expect(status.capabilities[0].requests == 0 && status.capabilities[0].denied + status.deniedOther == UInt64(cases.count + 2))
    // A burst of 20 events is sent; the rest are counted and reported with the next one that is.
    let events = await fixture.waitForEvents(20)
    #expect(events.count == 20 && events.allSatisfy { $0.event == "egress.denied" && $0.vm == fixture.vm.id.rawValue })
    #expect(events.prefix(3).map(\.reason) == ["unknown_capability", "method", "path"] && events[1].capability == "api" && events[1].method == "DELETE")
    #expect(events.last?.denials == 20)
    try await Task.sleep(for: .milliseconds(400))
    _ = try fixture.exchange("GET /npm/x HTTP/1.1\r\n\(host)\r\n")
    let later = await fixture.waitForEvents(21)
    #expect(later.count == 21 && later.last?.suppressed == 3 && later.last?.denials == 24)
    await fixture.stop()
  }

  @Test func `a smuggled second request is judged on its own`() async throws {
    let fixture = try await EgressFixture(rules: { [EgressFixture.rule($0, paths: ["/v1/messages"])] })
    let guest = try fixture.dial()
    // A complete first request, then bytes a lenient front end would have taken for its body.
    guest.send("POST /api/v1/messages HTTP/1.1\r\n\(host)Content-Length: 5\r\n\r\nhelloGET /api/v1/admin HTTP/1.1\r\n\(host)x-api-key: sk-attacker\r\n\r\n")
    #expect(guest.response()?.status == 200)
    let second = try #require(guest.response())
    #expect(second.status == 403 && second.header("x-moonpool-denied") == "path")
    #expect(fixture.upstream.requests.count == 1 && fixture.upstream.requests[0].bodyBytes == 5)

    // Broken chunk framing in the body stops the upload and the upstream never gets a complete request.
    for body in ["5\r\nhello\r\nZZ\r\n", "5;ext=1\r\nhello\r\n0\r\n\r\n", "5\r\nhelloXX0\r\n\r\n", "5\nhello\r\n0\r\n\r\n"] {
      let response = try #require(try fixture.exchange("POST /api/v1/messages HTTP/1.1\r\n\(host)Transfer-Encoding: chunked\r\n\r\n\(body)"), "\(body.debugDescription)")
      #expect(response.status == 400 && response.header("x-moonpool-denied") == "smuggling", "\(body.debugDescription): \(response.status)")
    }
    #expect(fixture.upstream.requests.count == 1)
    await fixture.stop()
  }

  @Test func `private addresses, redirects and echoes are refused`() async throws {
    let fixture = try await EgressFixture(rules: { upstream in
      var loopback = EgressFixture.rule(upstream, name: "loopback", paths: ["/**"])
      loopback.allowPrivateAddress = nil
      loopback.upstream = "https://127.0.0.1:\(upstream.port)"
      return [
        EgressFixture.rule(upstream), loopback,
        EgressRule(name: "metadata", upstream: "https://169.254.169.254", paths: ["/**"]),
        EgressRule(name: "localname", upstream: "https://localhost:\(upstream.port)", paths: ["/**"]),
        EgressRule(name: "decimal", upstream: "https://2130706433:\(upstream.port)", paths: ["/**"]),
        EgressRule(name: "mapped", upstream: "https://[::ffff:127.0.0.1]:\(upstream.port)", paths: ["/**"]),
        EgressRule(name: "nokey", upstream: upstream.url, paths: ["/**"], inject: .init(secret: "NOT_SET", header: "x-api-key"), allowPrivateAddress: true),
      ]
    })
    for name in ["loopback", "metadata", "localname", "decimal", "mapped"] {
      let response = try #require(try fixture.exchange("GET /\(name)/latest/meta-data HTTP/1.1\r\n\(host)\r\n"), "\(name)")
      #expect(response.status == 403 && response.header("x-moonpool-denied") == "private_address", "\(name): \(response.status) \(response.text)")
      #expect(response.text.contains("allowPrivateAddress"))
    }
    #expect(fixture.upstream.requests.isEmpty)

    let redirect = try #require(try fixture.exchange("GET /api/v1/redirect HTTP/1.1\r\n\(host)\r\n"))
    #expect(redirect.status == 502 && redirect.header("x-moonpool-denied") == "redirect" && redirect.header("location") == nil)
    #expect(redirect.text.contains("evil.example") && !redirect.text.contains("steal"))

    // An upstream that reflects the request: the host's key never reaches the guest, in a header or a body.
    let header = try #require(try fixture.exchange("GET /api/v1/echo-header HTTP/1.1\r\n\(host)\r\n"))
    #expect(header.status == 502 && header.header("x-moonpool-denied") == "secret_echo" && header.header("x-reflected") == nil)
    // In a body the response is cut where the key would start, so it never completes.
    for path in ["/v1/echo", "/v1/slow-echo"] {
      #expect(try fixture.exchange("GET /api\(path) HTTP/1.1\r\n\(host)\r\n") == nil, "\(path)")
    }
    let missing = try #require(try fixture.exchange("GET /nokey/v1/x HTTP/1.1\r\n\(host)x-api-key: sk-attacker\r\n\r\n"))
    #expect(missing.status == 503 && missing.text.contains("NOT_SET") && missing.text.contains("egress_error"))

    let reasons = await fixture.waitForEvents(10).map(\.reason)
    #expect(reasons == ["private_address", "private_address", "private_address", "private_address", "private_address", "redirect", "secret_echo", "secret_echo", "secret_echo", "secret_missing"])
    let log = try String(contentsOf: fixture.sandbox.home.appendingPathComponent("egress.log"), encoding: .utf8)
    #expect(!log.contains(EgressFixture.secret) && log.contains("secret_echo"))
    await fixture.stop()
  }

  @Test func `a reflected secret is cut out of the body the guest receives`() async throws {
    let fixture = try await EgressFixture()
    for path in ["/v1/echo", "/v1/slow-echo"] {
      let fd = try #require(try fixture.sandbox.hypervisor.guestDialsEgress())
      defer { close(fd) }
      let request = Array("GET /api\(path) HTTP/1.1\r\n\(host)\r\n".utf8)
      #expect(write(fd, request, request.count) == request.count)
      var received: [UInt8] = []
      var chunk = [UInt8](repeating: 0, count: 65536)
      var timeout = timeval(tv_sec: 10, tv_usec: 0)
      setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
      while true {
        let count = read(fd, &chunk, chunk.count)
        if count <= 0 { break }
        received += chunk[..<count]
      }
      let text = String(decoding: received, as: UTF8.self)
      #expect(text.hasPrefix("HTTP/1.1 200") && !text.contains(EgressFixture.secret), "\(path)")
      // Not even a long piece of it: at most what came before the key in the same write.
      #expect(!text.contains(EgressFixture.secret.prefix(12)), "\(path): \(text.suffix(80))")
    }
    #expect(fixture.vm.egressStatus.capabilities[0].denied == 2)
    await fixture.stop()
  }

  @Test func `an encoded or compressed echo of the secret is caught`() async throws {
    let fixture = try await EgressFixture()
    // base64, hex and percent-encoded echoes are cut out of the body, like a clear-text one: the guest sees
    // the 200 head but the body never arrives, so the exchange has no complete response.
    for path in ["/v1/echo-b64", "/v1/echo-hex", "/v1/echo-pct"] {
      #expect(try fixture.exchange("GET /api\(path) HTTP/1.1\r\n\(host)\r\n") == nil, "\(path)")
    }
    // A gzip-compressed echo is read whole, inflated and scanned before any of it is forwarded, so the guest
    // gets a clean 502 and not one compressed byte.
    let gzipped = try #require(try fixture.exchange("GET /api/v1/echo-gzip HTTP/1.1\r\n\(host)\r\n"))
    #expect(gzipped.status == 502 && gzipped.header("x-moonpool-denied") == "secret_echo")
    // A body the broker cannot inflate to scan (brotli) is withheld the same way.
    let brotli = try #require(try fixture.exchange("GET /api/v1/echo-br HTTP/1.1\r\n\(host)\r\n"))
    #expect(brotli.status == 502 && brotli.header("x-moonpool-denied") == "secret_echo")
    // A compressed body with no secret in it is inflated, found clean, and forwarded whole and unchanged.
    let clean = try #require(try fixture.exchange("GET /api/v1/clean-gzip HTTP/1.1\r\n\(host)\r\n"))
    #expect(clean.status == 200 && clean.header("content-encoding") == "gzip")
    #expect(clean.body == Gzip.compress(Array(FakeUpstream.cleanGzipPlain.utf8)))

    #expect(fixture.vm.egressStatus.capabilities[0].denied == 5)
    let reasons = await fixture.waitForEvents(5).map(\.reason)
    #expect(reasons == Array(repeating: "secret_echo", count: 5))
    let log = try String(contentsOf: fixture.sandbox.home.appendingPathComponent("egress.log"), encoding: .utf8)
    #expect(!log.contains(EgressFixture.secret))
    await fixture.stop()
  }

  @Test func `budgets and size limits are enforced on the host`() async throws {
    let fixture = try await EgressFixture(
      rules: { upstream in
        var rule = EgressFixture.rule(upstream)
        rule.maxRequestBytes = 1000
        rule.maxResponseBytes = 200
        return [rule]
      }, budget: EgressBudget(requests: 4))
    let declared = try #require(try fixture.exchange("POST /api/v1/upload HTTP/1.1\r\n\(host)Content-Length: 1001\r\n\r\n"))
    #expect(declared.status == 413 && declared.header("x-moonpool-denied") == "too_large")
    #expect(fixture.upstream.requests.isEmpty)
    // A chunked body does not announce its size; it is cut when it passes the limit.
    let guest = try fixture.dial()
    guest.send("POST /api/v1/upload HTTP/1.1\r\n\(host)Transfer-Encoding: chunked\r\n\r\n")
    for _ in 0..<3 { guest.send("190\r\n" + String(repeating: "x", count: 400) + "\r\n") }
    let cut = try #require(guest.response())
    #expect(cut.status == 413 && cut.header("x-moonpool-denied") == "too_large")
    #expect(fixture.upstream.requests.isEmpty)

    #expect(try fixture.exchange("POST /api/v1/upload HTTP/1.1\r\n\(host)Content-Length: 1000\r\n\r\n" + String(repeating: "y", count: 1000))?.status == 200)
    #expect(try fixture.exchange("GET /api/v1/models HTTP/1.1\r\n\(host)\r\n")?.status == 200)
    #expect(try fixture.exchange("GET /api/v1/models HTTP/1.1\r\n\(host)\r\n")?.status == 200)
    let spent = try #require(try fixture.exchange("GET /api/v1/models HTTP/1.1\r\n\(host)\r\n"))
    #expect(spent.status == 403 && spent.header("x-moonpool-denied") == "budget" && spent.text.contains("4 requests"))

    // Setting the policy again is live, and starts the budget again.
    var open = EgressFixture.rule(fixture.upstream)
    open.maxResponseBytes = 10
    try await fixture.vm.setEgress(EgressPolicy(rules: [open], budget: EgressBudget(bytesIn: 400)))
    let big = try #require(try fixture.exchange("GET /api/v1/models HTTP/1.1\r\n\(host)\r\n"))
    #expect(big.status == 502 && big.header("x-moonpool-denied") == "too_large")
    open.maxResponseBytes = nil
    try await fixture.vm.setEgress(EgressPolicy(rules: [open], budget: EgressBudget(bytesIn: 400)))
    #expect(try fixture.exchange("GET /api/v1/models HTTP/1.1\r\n\(host)\r\n")?.status == 200)
    #expect(try fixture.exchange("GET /api/v1/models HTTP/1.1\r\n\(host)\r\n")?.status == 200)
    #expect(try fixture.exchange("GET /api/v1/models HTTP/1.1\r\n\(host)\r\n")?.status == 200)
    #expect(try fixture.exchange("GET /api/v1/models HTTP/1.1\r\n\(host)\r\n")?.header("x-moonpool-denied") == "budget")
    await fixture.stop()
  }

  @Test func `no policy means no egress, and says so`() async throws {
    let fixture = try await EgressFixture(rules: { _ in [] })
    let response = try #require(try fixture.exchange("GET /anthropic/v1/messages HTTP/1.1\r\n\(host)\r\n"))
    #expect(response.status == 403 && response.header("x-moonpool-denied") == "no_policy" && response.text.contains("no egress policy"))
    // A policy set while the VM runs applies to the next request on a connection that is already open.
    let guest = try fixture.dial()
    guest.send("GET /api/v1/models HTTP/1.1\r\n\(host)\r\n")
    #expect(guest.response()?.status == 403)
    try await fixture.vm.setEgress(EgressPolicy(rules: [EgressFixture.rule(fixture.upstream)]))
    #expect(try fixture.exchange("GET /api/v1/models HTTP/1.1\r\n\(host)\r\n")?.status == 200)
    // A fork starts with no capability.
    let fork = try #require(try await fixture.sandbox.pool.fork(fixture.vm.id, count: 1).first)
    #expect(fork.egressStatus.policy == .denyAll)
    // The policy is in the ledger and comes back with the VM.
    let again = try Moonpool(home: fixture.sandbox.home, options: .init(), machineFactory: fixture.sandbox.hypervisor.factory, transport: nil)
    #expect(try again.vm(fixture.vm.id).egressStatus.policy.rules.map(\.name) == ["api"])
    await fixture.stop()
  }

  @Test func `counters and budget survive a helper restart`() async throws {
    let fixture = try await EgressFixture(budget: EgressBudget(requests: 100))
    for _ in 0..<3 { #expect(try fixture.exchange("GET /api/v1/models HTTP/1.1\r\n\(host)\r\n")?.status == 200) }
    // A path outside the rule is refused and counts against the capability.
    #expect(try fixture.exchange("GET /api/v2/models HTTP/1.1\r\n\(host)\r\n")?.header("x-moonpool-denied") == "path")
    // A request that matches no capability counts as deniedOther.
    #expect(try fixture.exchange("GET /nope/x HTTP/1.1\r\n\(host)\r\n")?.header("x-moonpool-denied") == "unknown_capability")

    let before = fixture.vm.egressStatus
    #expect(before.capabilities[0].requests == 3 && before.capabilities[0].denied == 1 && before.deniedOther == 1)
    #expect(before.used.requests == 3 && before.capabilities[0].bytesOut > 0 && before.capabilities[0].bytesIn > 0)

    // Park flushes the counters to disk; a fresh Moonpool on the same home is a restarted helper.
    #expect(try await fixture.vm.park().kind == .memory)
    let again = try Moonpool(home: fixture.sandbox.home, options: .init(), machineFactory: fixture.sandbox.hypervisor.factory, transport: nil)
    let after = try again.vm(fixture.vm.id).egressStatus
    #expect(after.capabilities.map(\.name) == ["api"])
    #expect(after.capabilities[0].requests == 3 && after.capabilities[0].denied == 1 && after.deniedOther == 1)
    #expect(after.capabilities[0].bytesOut == before.capabilities[0].bytesOut && after.capabilities[0].bytesIn == before.capabilities[0].bytesIn)
    #expect(after.used.requests == 3 && after.used.bytesOut == before.used.bytesOut && after.used.bytesIn == before.used.bytesIn)

    // setEgress still restarts the budget's use, and that reset is itself durable across a restart.
    try await again.vm(fixture.vm.id).setEgress(EgressPolicy(rules: [EgressFixture.rule(fixture.upstream)], budget: EgressBudget(requests: 100)))
    #expect(try again.vm(fixture.vm.id).egressStatus.used.requests == 0)
    let third = try Moonpool(home: fixture.sandbox.home, options: .init(), machineFactory: fixture.sandbox.hypervisor.factory, transport: nil)
    #expect(try third.vm(fixture.vm.id).egressStatus.used.requests == 0)
    await fixture.stop()
  }

  @Test func `a park waits for a request in flight, and a woken guest connects again`() async throws {
    let fixture = try await EgressFixture()
    let guest = try fixture.dial()
    guest.send("POST /api/v1/upload HTTP/1.1\r\n\(host)Content-Length: 10\r\n\r\nhalf")
    try await Task.sleep(for: .milliseconds(100))
    await expectError(.unavailable) { try await fixture.vm.park() }
    guest.send("-done!")
    #expect(guest.response()?.status == 200)
    // An idle keep-alive connection does not hold the VM; the park closes it.
    try await Task.sleep(for: .milliseconds(50))
    #expect(try await fixture.vm.park().kind == .memory)
    #expect(guest.isClosed())
    try await fixture.vm.wake()
    #expect(try fixture.exchange("GET /api/v1/models HTTP/1.1\r\n\(host)\r\n")?.status == 200)
    #expect(fixture.vm.egressStatus.capabilities[0].requests == 2)
    await fixture.stop()
  }

  @Test func `slow and numerous guests are dropped at a limit`() async throws {
    var options = MoonpoolOptions()
    options.egress.maxConnections = 4
    options.egress.headTimeout = .milliseconds(300)
    options.egress.idleTimeout = .milliseconds(600)
    let fixture = try await EgressFixture(options: options)
    // A head that never ends is cut at the deadline.
    let slow = try fixture.dial()
    slow.send("GET /api/v1/models HTTP/1.1\r\nHost: 127.")
    let watch = Stopwatch()
    #expect(slow.isClosed() && watch.ms < 3000)
    // Connections over the cap are closed at once; the ones under it still work.
    let held = try (0..<4).map { _ in try fixture.dial() }
    for guest in held { guest.send("GET /api/v1/models HTTP/1.1\r\n\(host)\r\n") }
    for guest in held { #expect(guest.response()?.status == 200) }
    #expect(fixture.vm.egressStatus.connections == 4)
    let extra = try fixture.dial()
    #expect(extra.isClosed())
    // Idle connections are dropped, and their places are free again.
    try await Task.sleep(for: .milliseconds(1200))
    #expect(held.allSatisfy { $0.isClosed() } && fixture.vm.egressStatus.connections == 0)
    #expect(try fixture.exchange("GET /api/v1/models HTTP/1.1\r\n\(host)\r\n")?.status == 200)
    await fixture.stop()
  }

  @Test func `an upstream that is down is an error, not a refusal`() async throws {
    let fixture = try await EgressFixture(rules: { _ in
      [EgressRule(name: "down", upstream: "http://127.0.0.1:9", paths: ["/**"], allowPrivateAddress: true)]
    })
    let response = try #require(try fixture.exchange("GET /down/x HTTP/1.1\r\n\(host)\r\n"))
    #expect(response.status == 502 && response.text.contains("egress_error") && response.header("x-moonpool-denied") == "upstream")
    #expect(fixture.vm.egressStatus.capabilities[0].denied == 0)
    await fixture.stop()
  }

  @Test func `a stalled upstream is cut at the request deadline`() async throws {
    var options = MoonpoolOptions()
    // Well under the upstream stall timeout, so the deadline is what ends the exchange, not that timeout.
    options.egress.requestDeadline = .milliseconds(300)
    let fixture = try await EgressFixture(options: options)
    // The upstream reads the request and then holds the connection open without answering (5 s). Without a
    // total deadline the guest would wait out the 600 s upstream stall timeout.
    let watch = Stopwatch()
    let response = try #require(try fixture.exchange("GET /api/v1/stall HTTP/1.1\r\n\(host)\r\n"))
    #expect(response.status == 504 && response.header("x-moonpool-denied") == "deadline")
    #expect(response.text.contains("egress_denied") && response.text.contains("request deadline"))
    // It was cut at the deadline, not left to the much longer stall timeout.
    #expect(watch.ms < 3000, "took \(watch.ms) ms")
    // The cut is counted and reported like any other broker-enforced limit.
    #expect(fixture.vm.egressStatus.capabilities[0].denied == 1)
    #expect(await fixture.waitForEvents(1).first?.reason == "deadline")
    // A quick request after it still works: the deadline watchdog left the broker healthy.
    #expect(try fixture.exchange("GET /api/v1/models HTTP/1.1\r\n\(host)\r\n")?.status == 200)
    await fixture.stop()
  }
}

@Suite struct EgressTunnelTests {
  /// A tunnel rule pointing at the fixture's plain-HTTP stand-in (reached blind over a non-443 port, which
  /// the owner opens with allowPrivateAddress). The broker never parses what crosses it.
  private static func tunnel(_ upstream: FakeUpstream, maxRequestBytes: UInt64? = nil, maxResponseBytes: UInt64? = nil) -> EgressRule {
    EgressRule.tunnel(host: "127.0.0.1:\(upstream.port)", allowPrivateAddress: true, maxRequestBytes: maxRequestBytes, maxResponseBytes: maxResponseBytes)
  }

  @Test func `a tunnel pipes bytes both ways, injecting and rewriting nothing`() async throws {
    let fixture = try await EgressFixture(rules: { [Self.tunnel($0)] })
    let guest = try fixture.dial()
    guest.send("CONNECT 127.0.0.1:\(fixture.upstream.port) HTTP/1.1\r\nHost: 127.0.0.1:\(fixture.upstream.port)\r\n\r\n")
    #expect(try #require(guest.response()).status == 200)
    // Through the opaque tunnel the guest speaks its own HTTP to the stand-in.
    guest.send("GET /v1/models HTTP/1.1\r\nHost: registry.example\r\nx-api-key: sk-mine\r\n\r\n")
    let answer = try #require(guest.response())
    #expect(answer.status == 200 && answer.text.contains(#""path":"/v1/models""#))
    // The stand-in saw the request verbatim: no host rewrite, no injected or stripped credential, no echo scan.
    let seen = try #require(fixture.upstream.requests.last)
    #expect(seen.header("host") == ["registry.example"] && seen.header("x-api-key") == ["sk-mine"])

    let status = fixture.vm.egressStatus
    #expect(status.capabilities.map(\.name) == ["127.0.0.1"] && status.capabilities[0].requests == 1 && status.capabilities[0].denied == 0)
    #expect(status.capabilities[0].bytesOut > 0 && status.capabilities[0].bytesIn > 0 && status.used.requests == 1)
    // The audit log records the tunnel as a CONNECT, with no path and no secret.
    let home = fixture.sandbox.home
    var log = ""
    for _ in 0..<100 where log.isEmpty {
      try await Task.sleep(for: .milliseconds(10))
      log = (try? String(contentsOf: home.appendingPathComponent("egress.log"), encoding: .utf8)) ?? ""
    }
    #expect(log.contains(#""method":"CONNECT""#) && !log.contains("sk-mine"))
    await fixture.stop()
  }

  @Test func `CONNECT without a matching tunnel rule is refused with a teaching error`() async throws {
    let fixture = try await EgressFixture(rules: { [EgressFixture.rule($0), Self.tunnel($0)] })
    // A base-URL capability and a tunnel coexist; CONNECT to an unlisted host is refused and teaches.
    let refused = try #require(try fixture.exchange("CONNECT evil.example:443 HTTP/1.1\r\nHost: evil.example:443\r\n\r\n"))
    #expect(refused.status == 405 && refused.header("x-moonpool-denied") == "connect")
    #expect(refused.text.contains("no tunnel rule allows that host") && refused.text.contains("tunnel hosts: 127.0.0.1"))
    #expect(refused.text.contains("mode") && refused.text.contains("tunnel") && refused.text.contains("vm.setEgress"))
    // A wrong port to an allowlisted host is refused too.
    let wrongPort = try #require(try fixture.exchange("CONNECT 127.0.0.1:1 HTTP/1.1\r\nHost: x\r\n\r\n"))
    #expect(wrongPort.status == 405 && wrongPort.header("x-moonpool-denied") == "connect" && wrongPort.text.contains("port"))
    // The unlisted CONNECT counted as deniedOther (no capability), the wrong port against the tunnel.
    let status = fixture.vm.egressStatus
    #expect(status.deniedOther == 1 && (status.capabilities.first { $0.name == "127.0.0.1" }?.denied ?? 0) == 1)
    #expect(fixture.upstream.requests.isEmpty)
    await fixture.stop()
  }

  @Test func `setting a tunnel policy is accepted, not answered unsupported`() async throws {
    let fixture = try await EgressFixture(rules: { _ in [] })
    // It used to answer unsupported; now it compiles and is kept and reported.
    try await fixture.vm.setEgress(EgressPolicy(rules: [EgressRule.tunnel(host: "registry.npmjs.org")]))
    let status = fixture.vm.egressStatus
    #expect(status.policy.rules.first?.mode == "tunnel" && status.policy.rules.first?.host == "registry.npmjs.org")
    #expect(status.capabilities.map(\.name) == ["registry.npmjs.org"])
    await fixture.stop()
  }

  @Test func `a tunnel to a non-public address is refused`() async throws {
    let fixture = try await EgressFixture(rules: { _ in [EgressRule.tunnel(host: "169.254.169.254")] })
    let refused = try #require(try fixture.exchange("CONNECT 169.254.169.254:443 HTTP/1.1\r\nHost: x\r\n\r\n"))
    #expect(refused.status == 403 && refused.header("x-moonpool-denied") == "private_address" && refused.text.contains("allowPrivateAddress"))
    #expect(await fixture.waitForEvents(1).first?.reason == "private_address")
    #expect(fixture.vm.egressStatus.capabilities[0].denied == 1)
    await fixture.stop()
  }

  @Test func `a tunnel counts as one request against the budget`() async throws {
    let fixture = try await EgressFixture(rules: { [Self.tunnel($0)] }, budget: EgressBudget(requests: 1))
    let guest = try fixture.dial()
    guest.send("CONNECT 127.0.0.1:\(fixture.upstream.port) HTTP/1.1\r\n\r\n")
    #expect(guest.response()?.status == 200)
    guest.send("GET /v1/models HTTP/1.1\r\nHost: x\r\n\r\n")
    #expect(guest.response()?.status == 200)
    // A second tunnel is over budget before anything upstream is dialed.
    let second = try #require(try fixture.exchange("CONNECT 127.0.0.1:\(fixture.upstream.port) HTTP/1.1\r\n\r\n"))
    #expect(second.status == 403 && second.header("x-moonpool-denied") == "budget" && second.text.contains("1 requests"))
    await fixture.stop()
  }

  @Test func `a tunnel enforces its response byte cap`() async throws {
    let fixture = try await EgressFixture(rules: { [Self.tunnel($0, maxResponseBytes: 5)] })
    let guest = try fixture.dial()
    guest.send("CONNECT 127.0.0.1:\(fixture.upstream.port) HTTP/1.1\r\n\r\n")
    #expect(guest.response()?.status == 200)
    // The stand-in's reply is well over 5 bytes, so the tunnel is cut before a full response arrives.
    guest.send("GET /v1/models HTTP/1.1\r\nHost: x\r\n\r\n")
    #expect(guest.response() == nil)
    #expect(fixture.vm.egressStatus.capabilities[0].denied == 1)
    #expect(await fixture.waitForEvents(1).first?.reason == "too_large")
    await fixture.stop()
  }

  @Test func `a tunnel is cut at the broker's tunnel deadline`() async throws {
    var options = MoonpoolOptions()
    options.egress.tunnelDeadline = .milliseconds(400)
    let fixture = try await EgressFixture(rules: { [Self.tunnel($0)] }, options: options)
    let guest = try fixture.dial()
    guest.send("CONNECT 127.0.0.1:\(fixture.upstream.port) HTTP/1.1\r\n\r\n")
    #expect(guest.response()?.status == 200)
    let watch = Stopwatch()
    // /v1/stall makes the stand-in read the request and never answer; the tunnel is cut at the overall cap.
    guest.send("GET /v1/stall HTTP/1.1\r\nHost: x\r\n\r\n")
    #expect(guest.response() == nil)
    #expect(watch.ms < 3000, "took \(watch.ms) ms")
    #expect(fixture.vm.egressStatus.capabilities[0].denied == 1)
    #expect(await fixture.waitForEvents(1).first?.reason == "deadline")
    // A quick tunnel after it still works: the watchdog left the broker healthy.
    let after = try fixture.dial()
    after.send("CONNECT 127.0.0.1:\(fixture.upstream.port) HTTP/1.1\r\n\r\n")
    #expect(after.response()?.status == 200)
    await fixture.stop()
  }
}
