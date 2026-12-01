import Foundation

/// Limits and timeouts of the broker. The defaults suit a model API: answers that take minutes and
/// stream, uploads of many megabytes.
public struct EgressOptions: Sendable {
  /// Guest connections one VM may hold open. One more is closed at once.
  public var maxConnections = 64
  /// How long a guest has to send a complete request head once it started one.
  public var headTimeout: Duration = .seconds(30)
  /// How long an idle keep-alive connection is kept.
  public var idleTimeout: Duration = .seconds(90)
  /// How long the guest may send or read nothing in the middle of a body.
  public var guestStallTimeout: Duration = .seconds(120)
  public var connectTimeout: Duration = .seconds(15)
  /// How long an upstream may send nothing, before its answer and inside it.
  public var upstreamStallTimeout: Duration = .seconds(600)
  /// The most a single brokered request and its response may take, start to end: from the moment the
  /// request is read off a guest connection until its last response byte is written back. A request still
  /// in flight at this deadline is cut — the upstream connection is dropped and the guest is told — so a
  /// guest cannot hold a park or stop back by keeping one request open for ever. The per-read and idle
  /// timeouts above bound each step; this bounds the whole exchange. It is larger than those by design, to
  /// leave room for a long, legitimate streamed answer.
  public var requestDeadline: Duration = .seconds(120)
  /// The most a single blind tunnel (a CONNECT passthrough, §5.1 mode 3) may stay open, start to end, even
  /// while bytes keep flowing. A tunnel carries many HTTP requests over one TLS connection, so a large,
  /// legitimate download can outlast `requestDeadline`; this bounds the whole tunnel instead. A tunnel still
  /// open at this deadline is cut, so a guest cannot hold a park or stop back by keeping a tunnel open for
  /// ever. A tunnel idle (no bytes either way) for `guestStallTimeout` is cut sooner. Both are host-side.
  public var tunnelDeadline: Duration = .seconds(300)
  /// `<home>/egress.log` is rotated once (to `egress.log.1`) at this size.
  public var auditLogCap: UInt64 = 64 << 20
  /// On an injected host, a compressed response body is read whole and inflated so it can be scanned for the
  /// secret in the clear. This caps both the compressed bytes read and the inflated bytes produced; a body
  /// (or its inflation) past it cannot be scanned safely and is withheld with `secret_echo`. It bounds a
  /// decompression bomb.
  public var maxDecodedScanBytes = 8 << 20
  /// The counters and the budget's use are persisted per VM so they survive a helper restart. A write is
  /// opportunistic: at most one every this often from the request path, plus a forced write when the VM's
  /// policy is set and when its connections are torn down (stop, park, destroy). Lowering it trades a little
  /// more disk writing for fewer counts lost to a crash between flushes.
  public var statsFlushInterval: Duration = .seconds(2)

  public init() {}
}

/// Fans `egress.denied` out to whoever subscribed.
final class EgressEventHub: Sendable {
  private let subscribers = Locked<[UUID: AsyncStream<EgressEvent>.Continuation]>([:])

  func subscribe() -> AsyncStream<EgressEvent> {
    let id = UUID()
    let (stream, continuation) = AsyncStream.makeStream(of: EgressEvent.self, bufferingPolicy: .bufferingNewest(1024))
    subscribers.withLock { $0[id] = continuation }
    continuation.onTermination = { [subscribers] _ in subscribers.withLock { $0[id] = nil } }
    return stream
  }

  func emit(_ event: EgressEvent) {
    let targets = subscribers.withLock { Array($0.values) }
    for target in targets { target.yield(event) }
  }
}

/// What every VM's broker shares: the secrets, the audit log and the event stream.
final class EgressHost: Sendable {
  /// The Moonpool home. A VM's counters and budget are persisted under `vms/<id>/`.
  let home: URL
  let secrets: SecretStore
  let audit: EgressAudit
  let hub = EgressEventHub()
  let options: EgressOptions

  init(home: URL, options: EgressOptions) {
    self.home = home
    secrets = SecretStore(home: home)
    audit = EgressAudit(home: home, cap: options.auditLogCap)
    self.options = options
  }
}

/// The capability broker of one VM (SPEC §5.2, rule 3). It owns the VM's policy and counters and serves
/// the connections the guest's forwarder opens to vsock port 3.
///
/// The policy lives here, on the host. Nothing in the guest holds control state: a guest that rewrites its
/// own forwarder gains nothing, because every byte it sends is parsed here as hostile input.
final class VMEgress: Sendable {
  private struct State {
    var compiled = CompiledPolicy()
    var counters: [String: EgressCounters] = [:]
    var deniedOther: UInt64 = 0
    var used = EgressBudget(requests: 0, bytesOut: 0, bytesIn: 0)
    var connections: [ObjectIdentifier: GuestSocket] = [:]
    var denials: UInt64 = 0
    // Events are limited to a burst of 20 and 5 a second per VM; the rest are counted.
    var eventTokens = 20.0
    var eventClock = DispatchTime.now().uptimeNanoseconds
    var suppressed: UInt64 = 0
    /// Counters or budget changed since the last write to disk.
    var dirty = false
    var lastFlush: UInt64 = 0
  }

  /// The counters and budget persisted per VM, so `vm.stats.egress` and the budget's use survive a restart.
  private struct Persisted: Codable {
    var counters: [String: EgressCounters] = [:]
    var deniedOther: UInt64 = 0
    var used = EgressBudget(requests: 0, bytesOut: 0, bytesIn: 0)
  }

  let vm: String
  let host: EgressHost
  private let state = Locked(State())
  /// Serializes writes of the persisted counters, so two flushes never race on the temporary file.
  private let flushLock = Locked(())
  /// `<home>/vms/<id>/egress.counters`, removed with the VM.
  private var statsURL: URL { host.home.appendingPathComponent("vms/\(vm)/egress.counters") }
  /// Counts a request against the VM while it is in flight, so a park cannot cut it (SPEC §4.1).
  private let takeToken: @Sendable () -> InflightToken

  init(vm: String, host: EgressHost, takeToken: @escaping @Sendable () -> InflightToken) {
    self.vm = vm
    self.host = host
    self.takeToken = takeToken
    load()
  }

  // MARK: Policy

  /// Replaces the policy, live. It applies to requests that start from now on; one in flight finishes under
  /// the rule it started with. The budget's use starts again from zero (SPEC §5), and that reset is made
  /// durable at once so a restart does not bring back the old use.
  @discardableResult
  func setPolicy(_ policy: EgressPolicy) throws -> [String] {
    let compiled = try EgressCompiler.compile(policy)
    let snapshot = state.withLock { state -> Persisted in
      state.compiled = compiled
      state.used = EgressBudget(requests: 0, bytesOut: 0, bytesIn: 0)
      state.dirty = false
      state.lastFlush = DispatchTime.now().uptimeNanoseconds
      return Persisted(counters: state.counters, deniedOther: state.deniedOther, used: state.used)
    }
    write(snapshot)
    return compiled.warnings
  }

  /// Installs a policy from the ledger at startup without touching the counters or the budget's use, which
  /// `load()` has already restored from disk. Used in place of `setPolicy` when a VM is reconstructed, so a
  /// restart keeps the use a `setPolicy` would otherwise reset.
  @discardableResult
  func installPolicy(_ policy: EgressPolicy) throws -> [String] {
    let compiled = try EgressCompiler.compile(policy)
    state.withLock { $0.compiled = compiled }
    return compiled.warnings
  }

  var policy: CompiledPolicy { state.withLock { $0.compiled } }

  var status: EgressStatus {
    state.withLock { state in
      EgressStatus(
        policy: state.compiled.policy,
        capabilities: state.compiled.names.map { state.counters[$0] ?? EgressCounters(name: $0) },
        deniedOther: state.deniedOther, used: state.used, connections: state.connections.count)
    }
  }

  // MARK: Counters and budget

  /// Why the budget allows no further request, or `nil`.
  func budgetExhausted() -> String? {
    state.withLock { state in
      guard let budget = state.compiled.policy.budget else { return nil }
      if let limit = budget.requests, (state.used.requests ?? 0) >= limit { return "its \(limit) requests" }
      if let limit = budget.bytesOut, (state.used.bytesOut ?? 0) >= limit { return "its \(limit) bytes of upload" }
      if let limit = budget.bytesIn, (state.used.bytesIn ?? 0) >= limit { return "its \(limit) bytes of download" }
      return nil
    }
  }

  func countRequest(_ capability: String) {
    state.withLock { state in
      state.counters[capability, default: EgressCounters(name: capability)].requests += 1
      state.used.requests = (state.used.requests ?? 0) + 1
      state.dirty = true
    }
  }

  /// Adds to the counters. False when the VM's byte budget is now spent.
  func spend(_ capability: String, out: UInt64 = 0, in received: UInt64 = 0) -> Bool {
    state.withLock { state in
      state.counters[capability, default: EgressCounters(name: capability)].bytesOut += out
      state.counters[capability, default: EgressCounters(name: capability)].bytesIn += received
      state.used.bytesOut = (state.used.bytesOut ?? 0) + out
      state.used.bytesIn = (state.used.bytesIn ?? 0) + received
      state.dirty = true
      guard let budget = state.compiled.policy.budget else { return true }
      if let limit = budget.bytesOut, state.used.bytesOut! > limit { return false }
      if let limit = budget.bytesIn, state.used.bytesIn! > limit { return false }
      return true
    }
  }

  /// Records a refusal and tells the host, unless this VM's events are coming too fast.
  func denied(capability: String?, known: Bool, reason: String, method: String?, path: String?, message: String) {
    let event = state.withLock { state -> EgressEvent? in
      state.denials += 1
      state.dirty = true
      if known, let capability { state.counters[capability, default: EgressCounters(name: capability)].denied += 1 } else { state.deniedOther += 1 }
      let now = DispatchTime.now().uptimeNanoseconds
      state.eventTokens = min(20, state.eventTokens + Double(now - state.eventClock) / 1e9 * 5)
      state.eventClock = now
      guard state.eventTokens >= 1 else {
        state.suppressed += 1
        return nil
      }
      state.eventTokens -= 1
      defer { state.suppressed = 0 }
      return EgressEvent(
        vm: vm, capability: capability.map { String($0.prefix(64)) }, reason: reason, method: method.map { String($0.prefix(16)) },
        path: path.map { String($0.prefix(256)) }, message: String(message.prefix(600)), denials: state.denials,
        suppressed: state.suppressed > 0 ? state.suppressed : nil)
    }
    if let event { host.hub.emit(event) }
  }

  // MARK: Connections

  /// Takes a connection the guest opened to vsock port 3. Owns `fd` from here on.
  func accept(fd: Int32) {
    let socket = GuestSocket(fd: fd)
    let admitted = state.withLock { state -> Bool in
      guard state.connections.count < host.options.maxConnections else { return false }
      state.connections[ObjectIdentifier(socket)] = socket
      return true
    }
    guard admitted else {
      socket.close()
      return
    }
    let thread = Thread { [self] in
      EgressConnection(egress: self, socket: socket).run()
      // The place is free before the guest can see the close and open another.
      state.withLock { $0.connections[ObjectIdentifier(socket)] = nil }
      socket.close()
    }
    thread.name = "moonpool.egress.\(vm)"
    thread.stackSize = 512 * 1024
    thread.start()
  }

  /// Drops every guest connection, when the machine stops or is parked. The counters and budget are flushed
  /// to disk here too, so a clean stop, park or destroy leaves them durable.
  func closeConnections() {
    let open = state.withLock { Array($0.connections.values) }
    for socket in open { socket.close() }
    flush(force: true)
  }

  func beginRequest() -> InflightToken { takeToken() }

  // MARK: Persistence

  /// Loads the counters and budget persisted for this VM, if any. Called once at construction, before any
  /// policy is installed, so a restart brings back what `vm.stats.egress` and the budget had.
  private func load() {
    guard let data = try? Data(contentsOf: statsURL), let saved = try? WireJSON.decode(Persisted.self, from: data) else { return }
    state.withLock { state in
      state.counters = saved.counters
      state.deniedOther = saved.deniedOther
      state.used = saved.used
    }
  }

  /// Writes the counters and budget if they changed. `force` writes now; otherwise at most once per
  /// `statsFlushInterval`. Called opportunistically from the request path and forced on policy set and on
  /// teardown. The write is atomic (temporary file then rename), so a crash never leaves a half-written file.
  func flush(force: Bool) {
    let interval = UInt64(max(0, host.options.statsFlushInterval / .nanoseconds(1)))
    let snapshot = state.withLock { state -> Persisted? in
      guard state.dirty else { return nil }
      let now = DispatchTime.now().uptimeNanoseconds
      if !force, now &- state.lastFlush < interval { return nil }
      state.lastFlush = now
      state.dirty = false
      return Persisted(counters: state.counters, deniedOther: state.deniedOther, used: state.used)
    }
    if let snapshot { write(snapshot) }
  }

  private func write(_ snapshot: Persisted) {
    guard let data = try? WireJSON.encode(snapshot) else { return }
    flushLock.withLock { _ in
      let directory = statsURL.deletingLastPathComponent()
      // The VM's directory is gone once it is destroyed; a write that races that loss is simply dropped.
      guard FileManager.default.fileExists(atPath: directory.path) else { return }
      let temporary = directory.appendingPathComponent(".egress.counters.tmp")
      unlink(temporary.path)
      let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
      guard fd >= 0 else { return }
      defer { close(fd) }
      guard (try? HostFile.writeAll(fd: fd, data)) != nil, rename(temporary.path, statsURL.path) == 0 else {
        unlink(temporary.path)
        return
      }
    }
  }
}

/// One guest connection: requests in sequence, each answered before the next is read.
final class EgressConnection {
  private let egress: VMEgress
  private let socket: GuestSocket
  private let source: BufferedSource
  private let options: EgressOptions
  /// Held while a request is in flight. It is let go just before the last bytes of the answer are written:
  /// a caller that sees its guest finish a request and parks at once must not find that request counted.
  private var token: InflightToken?

  init(egress: VMEgress, socket: GuestSocket) {
    self.egress = egress
    self.socket = socket
    source = BufferedSource(socket)
    options = egress.host.options
  }

  private func ms(_ duration: Duration) -> Int { Int(duration / .milliseconds(1)) }

  func run() {
    while true {
      do {
        guard try source.waitForData(timeoutMs: ms(options.idleTimeout)) else { return }
      } catch {
        return
      }
      token = egress.beginRequest()
      let keep = serve()
      token?.end()
      // Persist the counters and budget opportunistically, throttled, so a clean restart keeps them.
      egress.flush(force: false)
      if !keep { return }
    }
  }

  // MARK: One request

  /// What is known about the request so far, for the log, the counters and the event.
  private struct Record {
    var capability: String?
    var known = false
    var method: String?
    var path: String?
    var queryBytes: Int?
    /// Credential query parameters stripped on an injected host, or `nil` when none were.
    var queryStripped: Int?
    var upstream: String?
    var bytesOut: UInt64 = 0
    var bytesIn: UInt64 = 0
    var status = 0
    var reason: String?
    /// The response's status line has gone to the guest; nothing else can be said to it.
    var answered = false
  }

  /// How the body pump ended.
  private enum PumpEnd { case done, refused(Refusal), stopped }

  /// The total request deadline (SPEC §5.2). When it fires it drops the upstream and stops reading from the
  /// guest, so the blocked step throws and the request ends; `fired` tells `serve` to cut was the deadline.
  private struct Deadlined { var armed = true; var fired = false }

  private func serve() -> Bool {
    let watch = Stopwatch()
    var record = Record()
    var keep = false
    // A watchdog on the whole exchange. It drops the upstream (so an upstream read or send fails) and stops
    // the guest's read side (so a body read fails), while leaving the guest's write side open so the refusal
    // below can still reach it. The `armed` flag, taken under the same lock the watchdog takes, keeps a late
    // firing from touching the next request on a reused keep-alive connection.
    let state = Locked(Deadlined())
    let upstreamBox = Locked<UpstreamConnection?>(nil)
    let work = DispatchWorkItem { [socket] in
      state.withLock { state in
        guard state.armed else { return }
        state.fired = true
        upstreamBox.withLock { $0 }?.cancel()
        socket.stopReading()
      }
    }
    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(max(1, ms(options.requestDeadline))), execute: work)
    defer {
      state.withLock { $0.armed = false }
      work.cancel()
    }
    // A blind tunnel outlives the per-request deadline on purpose and runs its own idle and overall caps,
    // so it disarms this watchdog once it commits to the passthrough.
    let disarmRequestDeadline: () -> Void = {
      state.withLock { $0.armed = false }
      work.cancel()
    }
    func deadlineRefusal() -> Refusal {
      Refusal(
        status: 504, reason: "deadline",
        message: "the request to capability '\(record.capability ?? "?")' did not complete within the broker's request deadline and was cut",
        hint: "a single brokered request and its response must finish end to end within the deadline; the host sets it (requestDeadline)")
    }
    do {
      keep = try relay(&record, upstream: upstreamBox, disarmRequestDeadline: disarmRequestDeadline)
    } catch let refusal as Refusal {
      if !record.answered { refuse(refusal, &record) }
    } catch let stop as RelayStop {
      let fired = state.withLock { $0.fired }
      switch stop {
      case .guest(let what):
        if fired, !record.answered {
          refuse(deadlineRefusal(), &record)
        } else {
          record.reason = fired ? "deadline" : "guest: \(what)"
          record.status = record.status == 0 ? 499 : record.status
        }
      case .upstream(let what):
        if !record.answered {
          if fired {
            refuse(deadlineRefusal(), &record)
          } else {
            let name = record.capability ?? "?"
            refuse(
              Refusal(
                status: 502, reason: "upstream", message: "the upstream of capability '\(name)' \(what)",
                hint: "this is a failure between the host and the upstream, not a refusal; it may work if tried again", denied: false),
              &record)
          }
        } else if fired {
          // The answer had started, so it is cut mid-stream; the host still hears the deadline in the log.
          record.reason = "deadline"
        } else {
          record.reason = "upstream: \(what)"
        }
      }
    } catch {
      record.reason = "internal"
    }
    egress.host.audit.append(
      EgressAudit.Line(
        at: Date(), vm: egress.vm, capability: record.capability.map { String($0.prefix(64)) }, method: record.method,
        path: record.path.map { String($0.prefix(256)) }, queryBytes: record.queryBytes, queryStripped: record.queryStripped,
        status: record.status, reason: record.reason,
        upstream: record.upstream, bytesOut: record.bytesOut, bytesIn: record.bytesIn, ms: watch.ms))
    return keep
  }

  /// Writes a refusal to the guest, records it and, for a decision of the policy, raises the event.
  private func refuse(_ refusal: Refusal, _ record: inout Record) {
    record.status = refusal.status
    record.reason = refusal.reason
    if refusal.denied || refusal.reason == "secret_missing" {
      egress.denied(
        capability: record.capability, known: record.known, reason: refusal.reason, method: record.method, path: record.path,
        message: refusal.message)
    }
    let word = refusal.denied ? "egress_denied" : "egress_error"
    var text = "\(word): \(refusal.message)"
    if let hint = refusal.hint { text += ". \(hint)" }
    // One body that both the Anthropic and the OpenAI clients show to the model: each reads error.message.
    let body: JSONValue = [
      "type": "error",
      "error": ["type": .string(word), "code": .string(refusal.reason), "message": .string(text)],
    ]
    let payload = (try? WireJSON.encode(body)) ?? Data("{}".utf8)
    var head = "HTTP/1.1 \(refusal.status) \(Self.reasonPhrase(refusal.status))\r\n"
    head += "content-type: application/json\r\ncontent-length: \(payload.count)\r\nconnection: close\r\n"
    head += "x-moonpool-denied: \(refusal.reason)\r\n\r\n"
    token?.end()
    try? socket.write(Array(head.utf8) + Array(payload), timeoutMs: 5000)
    socket.drain()
  }

  private static func reasonPhrase(_ status: Int) -> String {
    switch status {
    case 400: "Bad Request"
    case 403: "Forbidden"
    case 404: "Not Found"
    case 405: "Method Not Allowed"
    case 413: "Content Too Large"
    case 417: "Expectation Failed"
    case 421: "Misdirected Request"
    case 431: "Request Header Fields Too Large"
    case 502: "Bad Gateway"
    case 503: "Service Unavailable"
    case 504: "Gateway Timeout"
    case 505: "HTTP Version Not Supported"
    default: "Error"
    }
  }

  private func relay(_ record: inout Record, upstream upstreamBox: Locked<UpstreamConnection?>, disarmRequestDeadline: () -> Void) throws -> Bool {
    // 1. The head, strictly.
    guard let head = try source.readHead(limit: HTTPLimits.head, deadline: Deadline(ms: ms(options.headTimeout)), who: "guest") else {
      throw Refusal(
        status: 431, reason: "malformed", message: "the request head is larger than \(HTTPLimits.head) bytes",
        hint: "send fewer or shorter headers")
    }
    let (first, headers) = try HTTPParse.head(head)
    let (method, rawTarget) = try HTTPParse.requestLine(first)
    record.method = method
    // CONNECT is a blind tunnel, not a base-URL request: it is matched by host against the tunnel allowlist
    // and piped through without the broker ever seeing inside the TLS (§5.1, mode 3).
    if method == "CONNECT" {
      return try tunnel(authority: rawTarget, headers: headers, record: &record, upstream: upstreamBox, disarmRequestDeadline: disarmRequestDeadline)
    }
    let target = try RequestTarget.parse(rawTarget, method: method)
    record.capability = target.capability
    record.path = target.path
    record.queryBytes = target.query?.utf8.count

    // 2. The Host header names this proxy. The upstream is chosen by the capability, never by the guest.
    let hosts = headers.filter { $0.lower == "host" }
    guard hosts.count == 1 else { throw Refusal.smuggling(hosts.isEmpty ? "no Host header" : "more than one Host header") }
    guard ["127.0.0.1:3128", "localhost:3128"].contains(hosts[0].value.lowercased()) else {
      throw Refusal(
        status: 421, reason: "host", message: "Host \(String(hosts[0].value.prefix(80)).debugDescription) is refused: the capability in the path decides the upstream, not the Host header",
        hint: "request http://127.0.0.1:3128/<capability>/<path>")
    }
    let framing = try HTTPParse.requestFraming(headers)
    let expects = headers.filter { $0.lower == "expect" }
    guard expects.allSatisfy({ $0.value.lowercased() == "100-continue" }) else {
      throw Refusal(status: 417, reason: "malformed", message: "the Expect header asks for something other than 100-continue", hint: nil)
    }

    // 3. The policy.
    let policy = egress.policy
    guard !policy.names.isEmpty else {
      throw Refusal(
        status: 403, reason: "no_policy", message: "this VM has no egress policy, so nothing outside it can be reached: no API, no registry, no name resolution",
        hint: "Retrying or trying other addresses will not change that; ask the host to grant a capability (vm.setEgress)")
    }
    guard let rule = policy.rules[target.capability] else {
      throw Refusal(
        status: 404, reason: "unknown_capability",
        message: "'\(target.capability.prefix(40))' is not a capability of this VM; its capabilities: \(policy.names.joined(separator: ", "))",
        hint: "The first path segment after http://127.0.0.1:3128/ names the capability. Ask the host to add a rule for anything else (vm.setEgress)")
    }
    record.known = true
    guard rule.methods.contains(method) else {
      throw Refusal(
        status: 403, reason: "method", message: "\(method) is not allowed on capability '\(rule.rule.name)'; allowed methods: \(rule.methods.joined(separator: ", "))",
        hint: "Ask the host to extend the rule if the task needs it")
    }
    guard rule.paths.contains(where: { $0.matches(target.path) }) else {
      throw Refusal(
        status: 403, reason: "path",
        message: "\(target.path.prefix(120)) is not an allowed path of capability '\(rule.rule.name)'; allowed: \(rule.rule.paths.prefix(16).joined(separator: ", "))",
        hint: "Ask the host to extend the rule if the task needs it")
    }
    if let spent = egress.budgetExhausted() {
      throw Refusal(
        status: 403, reason: "budget", message: "this VM has used \(spent) of egress budget", hint: "The budget is set by the host; ask it for more (vm.setEgress)")
    }
    if case .length(let size) = framing, let limit = rule.rule.maxRequestBytes, size > limit {
      throw Refusal(
        status: 413, reason: "too_large", message: "a request body of \(size) bytes is above the \(limit) bytes capability '\(rule.rule.name)' allows",
        hint: "Send less, or ask the host to raise maxRequestBytes")
    }
    var secret: [UInt8]?
    if let inject = rule.rule.inject {
      guard let value = egress.host.secrets.value(inject.secret) else {
        throw Refusal(
          status: 503, reason: "secret_missing", message: "capability '\(rule.rule.name)' needs the host's secret \(inject.secret), which is not set",
          hint: "Only the host can set it (mp secret set \(inject.secret)); a key of your own would be removed", denied: false)
      }
      secret = value
    }

    // 4. The address: resolved here, checked, and then connected to as that exact address.
    let addresses = try HostResolver.resolve(rule.host)
    if !rule.allowPrivate {
      let own = HostResolver.ownAddresses()
      for address in addresses {
        let why = address.nonPublicReason ?? (own.contains(address) ? "this host's own" : nil)
        if let why {
          throw Refusal(
            status: 403, reason: "private_address",
            message: "capability '\(rule.rule.name)' points at \(address), a \(why) address, and the broker connects to public addresses only",
            hint: "The host can allow it for this rule with allowPrivateAddress")
        }
      }
    }
    var upstream: UpstreamConnection?
    var lastError: any Error = RelayStop.upstream("has no address")
    for address in addresses.prefix(3) {
      let candidate = UpstreamConnection(
        address: address, port: rule.port, tls: rule.tls ? .init(serverName: rule.host, anchors: rule.anchors) : nil)
      do {
        try candidate.start(timeoutMs: ms(options.connectTimeout))
        upstream = candidate
        break
      } catch {
        lastError = error
      }
    }
    guard let upstream else { throw lastError }
    // From here the deadline watchdog can reach the upstream, so a stall after connect drops this connection.
    upstreamBox.withLock { $0 = upstream }
    defer { upstream.cancel() }
    record.upstream = "\(upstream.address)"

    // 5. The request, written again from its parts. The guest's credentials go; the host's identity is added.
    var nominated = Set<String>()
    for header in headers where header.lower == "connection" {
      for name in header.value.split(separator: ",") { nominated.insert(name.trimmingCharacters(in: .whitespaces).lowercased()) }
    }
    let guestCloses = nominated.contains("close")
    // On a host with an injected identity the guest's own query-string credentials are stripped, the same way
    // its credential headers are: the guest does not choose the identity a request is made with. On a tunnel
    // or plain host (no inject) the query is forwarded untouched.
    var forwardQuery = target.query
    if secret != nil, let query = target.query {
      let (clean, removed) = EgressNames.stripCredentialParams(query)
      if removed > 0 {
        forwardQuery = clean.isEmpty ? nil : clean
        record.queryStripped = removed
      }
    }
    var out = "\(method) \(target.path)\(forwardQuery.map { "?" + $0 } ?? "") HTTP/1.1\r\nHost: \(rule.hostHeader)\r\n"
    for header in headers {
      let lower = header.lower
      if EgressNames.hopHeaders.contains(lower) || EgressNames.credentialHeaders.contains(lower) || EgressNames.forwardingHeaders.contains(lower)
        || rule.strip.contains(lower) || nominated.contains(lower) || (secret != nil && lower == "accept-encoding")
      {
        continue
      }
      out += "\(header.name): \(header.value)\r\n"
    }
    var requestHead = HTTPParse.bytes(out)
    if let secret, let header = rule.injectHeader {
      requestHead += Array("\(header): \(rule.injectPrefix)".utf8) + secret + [13, 10]
      // So that an upstream which reflects a request back can be noticed in what it sends.
      requestHead += Array("Accept-Encoding: identity\r\n".utf8)
    }
    switch framing {
    case .length(let size): requestHead += Array("Content-Length: \(size)\r\n".utf8)
    case .chunked: requestHead += Array("Transfer-Encoding: chunked\r\n".utf8)
    case .none, .untilClose: break
    }
    requestHead += Array("Connection: close\r\n\r\n".utf8)

    egress.countRequest(rule.rule.name)
    if !expects.isEmpty {
      try socket.write(Array("HTTP/1.1 100 Continue\r\n\r\n".utf8), timeoutMs: ms(options.guestStallTimeout))
    }
    let stall = ms(options.upstreamStallTimeout)
    try upstream.send(requestHead, timeoutMs: stall)
    record.bytesOut += UInt64(requestHead.count)
    guard egress.spend(rule.rule.name, out: UInt64(requestHead.count)) else { throw Self.overBudget }

    // 6. The body goes up on a thread of its own, so an upstream that answers early is still heard.
    let body = BodyReader(source, framing: framing, strict: true, who: "guest")
    let pumpEnd = Locked<PumpEnd?>(nil)
    let pumpDone = DispatchSemaphore(value: 0)
    let pumped = Locked<UInt64>(0)
    var pumping = false
    if !body.finished {
      pumping = true
      let name = rule.rule.name
      let limit = rule.rule.maxRequestBytes
      let guestStall = ms(options.guestStallTimeout)
      let chunked = framing == .chunked
      let egress = egress
      let thread = Thread {
        var end = PumpEnd.done
        do {
          var total: UInt64 = 0
          while let piece = try body.next(timeoutMs: guestStall) {
            total += UInt64(piece.count)
            if let limit, total > limit {
              throw Refusal(
                status: 413, reason: "too_large", message: "the request body passed the \(limit) bytes capability '\(name)' allows",
                hint: "Send less, or ask the host to raise maxRequestBytes")
            }
            let wire = chunked ? Array(String(piece.count, radix: 16).utf8) + [13, 10] + piece + [13, 10] : piece
            try upstream.send(wire, timeoutMs: stall)
            pumped.withLock { $0 += UInt64(wire.count) }
            guard egress.spend(name, out: UInt64(wire.count)) else { throw Self.overBudget }
          }
          if chunked {
            try upstream.send(Array("0\r\n\r\n".utf8), timeoutMs: stall)
            pumped.withLock { $0 += 5 }
          }
        } catch let refusal as Refusal {
          end = .refused(refusal)
          upstream.cancel()
        } catch {
          end = .stopped
          upstream.cancel()
        }
        pumpEnd.withLock { $0 = end }
        pumpDone.signal()
      }
      thread.name = "moonpool.egress.body"
      thread.stackSize = 512 * 1024
      thread.start()
    }
    /// Waits for the pump. With `abandon`, the guest connection is closed first so the pump cannot wait on it.
    func finishPump(abandon: Bool) -> PumpEnd {
      guard pumping else { return .done }
      pumping = false
      if abandon {
        upstream.cancel()
        if pumpDone.wait(timeout: .now() + .milliseconds(200)) != .success {
          socket.stopReading()
          pumpDone.wait()
        }
      } else {
        pumpDone.wait()
      }
      record.bytesOut += pumped.withLock { $0 }
      return pumpEnd.withLock { $0 } ?? .stopped
    }

    // 7. The response.
    do {
      let keep = try respond(upstream: upstream, rule: rule, secret: secret, method: method, guestCloses: guestCloses, record: &record)
      // An upstream that answered before the body was all sent has ended the exchange: no reuse.
      let early = pumping && pumpEnd.withLock({ $0 }) == nil
      let end = finishPump(abandon: early)
      if case .done = end, !early { return keep && body.finished }
      if case .refused(let refusal) = end {
        // The answer has gone to the guest already; the host still hears why the upload was cut.
        record.reason = refusal.reason
        egress.denied(capability: rule.rule.name, known: true, reason: refusal.reason, method: method, path: record.path, message: refusal.message)
      }
      return false
    } catch {
      // A refusal from the pump (bad framing, a limit) is the reason the upstream connection died.
      let end = finishPump(abandon: true)
      if case .refused(let refusal) = end { throw refusal }
      throw error
    }
  }

  private static let overBudget = Refusal(
    status: 403, reason: "budget", message: "this VM's egress byte budget is spent; the request was cut",
    hint: "The budget is set by the host; ask it for more (vm.setEgress)")

  /// Reads the upstream's answer and writes it to the guest. Returns whether the guest connection can
  /// carry another request.
  private func respond(
    upstream: UpstreamConnection, rule: CompiledRule, secret: [UInt8]?, method: String, guestCloses: Bool, record: inout Record
  ) throws -> Bool {
    let name = rule.rule.name
    let stall = ms(options.upstreamStallTimeout)
    let guestStall = ms(options.guestStallTimeout)
    let reader = BufferedSource(upstream)
    var status = 0
    var reason = ""
    var headers: [HTTPHeader] = []
    var interim = 0
    while true {
      guard let head = try reader.readHead(limit: HTTPLimits.head, deadline: Deadline(ms: stall), who: "upstream") else {
        throw RelayStop.upstream("answered with a head larger than \(HTTPLimits.head) bytes")
      }
      record.bytesIn += UInt64(head.count)
      guard egress.spend(name, in: UInt64(head.count)) else { throw Self.overBudget }
      let parsed: (first: String, headers: [HTTPHeader])
      do { parsed = try HTTPParse.head(head) } catch { throw RelayStop.upstream("answered with a head that is not valid HTTP") }
      (status, reason, _) = try HTTPParse.statusLine(parsed.first)
      headers = parsed.headers
      if status == 101 { throw RelayStop.upstream("tried to switch protocols, which this proxy does not relay") }
      guard (100..<200).contains(status) else { break }
      interim += 1
      guard interim <= 8 else { throw RelayStop.upstream("sent too many interim responses") }
    }

    // A redirect is not followed and not passed on: where a request goes is the rule's decision.
    if (300..<400).contains(status) && status != 304 {
      let location = headers.first { $0.lower == "location" }?.value ?? ""
      throw Refusal(
        status: 502, reason: "redirect",
        message: "the upstream of capability '\(name)' answered \(status) with a redirect\(Self.redirectHost(location).map { " to \($0)" } ?? ""), and the broker neither follows nor passes on redirects",
        hint: "Request the final address directly if a capability covers it")
    }
    // The secret and the encodings an echo of it could hide in (base64, hex, percent-encoding).
    let needles = secret.map { SecretEcho.needles($0) }
    func secretEcho(_ where_: String) -> Refusal {
      Refusal(
        status: 502, reason: "secret_echo", message: "the upstream of capability '\(name)' sent the host's credential back in \(where_), so the response was withheld",
        hint: "This endpoint reflects requests; it cannot be used through the broker")
    }
    if let needles {
      let echoed = headers.contains { EchoScanner.containsAny(HTTPParse.bytes($0.value), needles) || EchoScanner.containsAny(Array($0.name.utf8), needles) }
      if echoed || EchoScanner.containsAny(Array(reason.utf8), needles) { throw secretEcho("a response header") }
    }
    let framing = try HTTPParse.responseFraming(headers, status: status, method: method)
    if case .length(let size) = framing, let limit = rule.rule.maxResponseBytes, size > limit {
      throw Refusal(
        status: 502, reason: "too_large", message: "the upstream of capability '\(name)' answered with \(size) bytes, above the \(limit) bytes the capability allows",
        hint: "Ask for less, or ask the host to raise maxResponseBytes")
    }

    var nominated = Set<String>()
    for header in headers where header.lower == "connection" {
      for item in header.value.split(separator: ",") { nominated.insert(item.trimmingCharacters(in: .whitespaces).lowercased()) }
    }
    let cleanReason = String(reason.unicodeScalars.filter { $0.value >= 32 && $0.value < 127 })
    var out = "HTTP/1.1 \(status) \(cleanReason)\r\n"
    for header in headers where !EgressNames.responseDrop.contains(header.lower) && !nominated.contains(header.lower) {
      out += "\(header.name): \(header.value)\r\n"
    }
    let chunkedOut: Bool
    switch framing {
    case .none: chunkedOut = false
    case .length(let size):
      out += "Content-Length: \(size)\r\n"
      chunkedOut = false
    case .chunked, .untilClose:
      out += "Transfer-Encoding: chunked\r\n"
      chunkedOut = true
    }
    if method == "HEAD", let length = headers.first(where: { $0.lower == "content-length" }), HTTPParse.contentLength(length.value) != nil {
      out += "Content-Length: \(length.value)\r\n"
    }
    if guestCloses { out += "Connection: close\r\n" }
    out += "\r\n"
    let body = BodyReader(reader, framing: framing, strict: false, who: "upstream")

    // On an injected host a compressed body cannot be scanned as it streams (the secret would reach the guest
    // in compressed form, which it could inflate itself), so it is read whole, inflated and scanned in the
    // clear before any of it is forwarded. The broker asks upstreams for `identity`; a body that comes back
    // compressed anyway is read this way, bounded, and withheld if it cannot be inflated and scanned safely.
    let contentEncoding = headers.last { $0.lower == "content-encoding" }?.value.trimmingCharacters(in: .whitespaces).lowercased()
    if let needles, let encoding = contentEncoding, encoding != "identity", !encoding.isEmpty {
      let cap = options.maxDecodedScanBytes
      var buffer: [UInt8] = []
      while true {
        let next: [UInt8]?
        do { next = try body.next(timeoutMs: stall) } catch is Refusal { throw RelayStop.upstream("sent a body with broken chunking") }
        guard let piece = next else { break }
        record.bytesIn += UInt64(piece.count)
        if let limit = rule.rule.maxResponseBytes, UInt64(buffer.count) + UInt64(piece.count) > limit {
          throw Refusal(
            status: 502, reason: "too_large", message: "the upstream of capability '\(name)' answered with more than the \(limit) bytes the capability allows",
            hint: "Ask for less, or ask the host to raise maxResponseBytes")
        }
        guard egress.spend(name, in: UInt64(piece.count)) else { throw Self.overBudget }
        buffer += piece
        if buffer.count > cap { throw secretEcho("a compressed body too large to scan safely") }
      }
      token?.end()
      guard let inflated = ResponseBody.inflate(buffer, encoding: encoding, cap: cap) else {
        throw secretEcho("a \(encoding) body the broker could not inflate to scan")
      }
      if EchoScanner.containsAny(inflated, needles) || EchoScanner.containsAny(buffer, needles) { throw secretEcho("a compressed response body") }
      record.status = status
      record.answered = true
      try socket.write(HTTPParse.bytes(out), timeoutMs: guestStall)
      if !buffer.isEmpty {
        let wire = chunkedOut ? Array(String(buffer.count, radix: 16).utf8) + [13, 10] + buffer + [13, 10] : buffer
        try socket.write(wire, timeoutMs: guestStall)
      }
      if chunkedOut { try socket.write(Array("0\r\n\r\n".utf8), timeoutMs: guestStall) }
      return !guestCloses
    }

    record.status = status
    record.answered = true
    if body.finished { token?.end() }
    try socket.write(HTTPParse.bytes(out), timeoutMs: guestStall)

    var scanner = needles.map { EchoScanner($0) }
    var total: UInt64 = 0
    func forward(_ piece: [UInt8]) throws {
      guard !piece.isEmpty else { return }
      let wire = chunkedOut ? Array(String(piece.count, radix: 16).utf8) + [13, 10] + piece + [13, 10] : piece
      try socket.write(wire, timeoutMs: guestStall)
    }
    while true {
      let next: [UInt8]?
      do { next = try body.next(timeoutMs: stall) } catch is Refusal { throw RelayStop.upstream("sent a body with broken chunking") }
      guard let piece = next else { break }
      total += UInt64(piece.count)
      record.bytesIn += UInt64(piece.count)
      if let limit = rule.rule.maxResponseBytes, total > limit {
        record.reason = "too_large"
        egress.denied(capability: name, known: true, reason: "too_large", method: method, path: record.path, message: "the response passed the \(limit) bytes capability '\(name)' allows and was cut")
        return false
      }
      guard egress.spend(name, in: UInt64(piece.count)) else {
        record.reason = "budget"
        egress.denied(capability: name, known: true, reason: "budget", method: method, path: record.path, message: Self.overBudget.message)
        return false
      }
      // The last piece of a counted body: the request is over once it is written.
      if body.finished { token?.end() }
      if scanner != nil {
        guard let clean = scanner!.feed(piece) else {
          // The connection is cut here: the bytes of the secret never reach the guest.
          record.reason = "secret_echo"
          egress.denied(
            capability: name, known: true, reason: "secret_echo", method: method, path: record.path,
            message: "the upstream of capability '\(name)' sent the host's credential back in a response body; the response was cut before it")
          return false
        }
        try forward(clean)
      } else {
        try forward(piece)
      }
    }
    token?.end()
    if scanner != nil { try forward(scanner!.finish()) }
    if chunkedOut { try socket.write(Array("0\r\n\r\n".utf8), timeoutMs: guestStall) }
    return !guestCloses
  }

  // MARK: Tunnel (CONNECT, §5.1 mode 3)

  /// A blind TLS passthrough. The broker matches the CONNECT target host against the tunnel allowlist, pins
  /// its address exactly as base-URL mode does, replies `200 Connection established`, and then pipes bytes
  /// both ways without ever decrypting them. It enforces the byte caps, the budget and its own idle and
  /// overall deadlines. It does NOT and CANNOT inject or strip a credential, scan for a secret echo, or see
  /// the HTTP method or path inside the stream — those are opaque. A tunnel is safe only because its host is
  /// credential-neutral (§5.3, rule 3), which is the owner's choice in allowing the rule, not something the
  /// broker enforces inside the tunnel.
  private func tunnel(
    authority rawTarget: String, headers: [HTTPHeader], record: inout Record, upstream upstreamBox: Locked<UpstreamConnection?>,
    disarmRequestDeadline: () -> Void
  ) throws -> Bool {
    let (host, port) = try Self.connectAuthority(rawTarget)
    // A CONNECT has no body; a framing header on it is smuggling.
    guard try HTTPParse.requestFraming(headers) == .none else {
      throw Refusal.smuggling("a CONNECT request declares a body, which a tunnel never carries")
    }

    let policy = egress.policy
    guard !policy.names.isEmpty else {
      throw Refusal(
        status: 403, reason: "no_policy", message: "this VM has no egress policy, so nothing outside it can be reached: no API, no registry, no name resolution",
        hint: "Retrying or trying other addresses will not change that; ask the host to grant a capability (vm.setEgress)")
    }
    guard let rule = policy.tunnels[host] else {
      let known = policy.tunnelHosts.isEmpty ? "" : "; tunnel hosts: \(policy.tunnelHosts.joined(separator: ", "))"
      throw Refusal(
        status: 405, reason: "connect",
        message: "CONNECT to '\(host):\(port)' is refused: no tunnel rule allows that host\(known)",
        hint: #"A tunnel rule ({"host": "\#(host)", "mode": "tunnel"}) lets a VM reach a credential-neutral host such as a package registry; base-URL capabilities are reached at http://127.0.0.1:3128/<capability>, not through CONNECT. Ask the host (vm.setEgress)"#)
    }
    record.capability = rule.rule.name
    record.known = true
    guard port == rule.port else {
      throw Refusal(
        status: 405, reason: "connect", message: "CONNECT to '\(host):\(port)' is refused: tunnel '\(rule.rule.name)' reaches port \(rule.port) only",
        hint: "package registries serve HTTPS on 443; other ports are not tunnelled")
    }
    if let spent = egress.budgetExhausted() {
      throw Refusal(
        status: 403, reason: "budget", message: "this VM has used \(spent) of egress budget", hint: "The budget is set by the host; ask it for more (vm.setEgress)")
    }

    // The address: resolved here, checked, and connected to as that exact address — the same pinning as
    // base-URL mode, including refusing a non-public or the host's own address unless the rule allows it.
    let addresses = try HostResolver.resolve(rule.host)
    if !rule.allowPrivate {
      let own = HostResolver.ownAddresses()
      for address in addresses {
        let why = address.nonPublicReason ?? (own.contains(address) ? "this host's own" : nil)
        if let why {
          throw Refusal(
            status: 403, reason: "private_address",
            message: "tunnel '\(rule.rule.name)' points at \(address), a \(why) address, and the broker connects to public addresses only",
            hint: "The host can allow it for this rule with allowPrivateAddress")
        }
      }
    }
    var upstream: UpstreamConnection?
    var lastError: any Error = RelayStop.upstream("has no address")
    for address in addresses.prefix(3) {
      // Raw TCP: the guest's own TLS is carried end to end, so the broker terminates nothing.
      let candidate = UpstreamConnection(address: address, port: rule.port, tls: nil)
      do {
        try candidate.start(timeoutMs: ms(options.connectTimeout))
        upstream = candidate
        break
      } catch {
        lastError = error
      }
    }
    guard let upstream else { throw lastError }
    // Committed to the tunnel now: stop the per-request deadline and run the tunnel's own idle and overall
    // caps instead. From here the exchange is bounded by `pipe`, not by `requestDeadline`.
    disarmRequestDeadline()
    upstreamBox.withLock { $0 = upstream }
    defer { upstream.cancel() }
    record.upstream = "\(upstream.address)"

    egress.countRequest(rule.rule.name)
    try socket.write(Array("HTTP/1.1 200 Connection established\r\n\r\n".utf8), timeoutMs: ms(options.guestStallTimeout))
    record.status = 200
    record.answered = true
    return pipe(upstream: upstream, rule: rule, record: &record)
  }

  /// Pipes an established tunnel both ways until either side closes, a byte cap or the budget is reached, or
  /// an idle or overall deadline fires. Bytes are counted even though their content is opaque. Returns
  /// `false` always: a CONNECT consumes its connection.
  private func pipe(upstream: UpstreamConnection, rule: CompiledRule, record: inout Record) -> Bool {
    let name = rule.rule.name
    let maxUp = rule.rule.maxRequestBytes
    let maxDown = rule.rule.maxResponseBytes
    let idleNs = UInt64(max(1, ms(options.guestStallTimeout))) * 1_000_000
    let overallNs = UInt64(max(1, ms(options.tunnelDeadline))) * 1_000_000
    let start = DispatchTime.now().uptimeNanoseconds
    let lastActivity = Locked(start)
    let cutReason = Locked<String?>(nil)
    let stop = Locked(false)
    let setCut: @Sendable (String) -> Void = { reason in cutReason.withLock { if $0 == nil { $0 = reason } } }
    let touch: @Sendable () -> Void = { lastActivity.withLock { $0 = DispatchTime.now().uptimeNanoseconds } }

    // Idle + overall watchdog. It cancels the upstream, which ends the upstream->guest pump and triggers the
    // teardown below (which records the cut and then closes the guest socket).
    let watchdog = Thread {
      while !stop.withLock({ $0 }) {
        Thread.sleep(forTimeInterval: 0.2)
        let now = DispatchTime.now().uptimeNanoseconds
        if now &- start >= overallNs || now &- lastActivity.withLock({ $0 }) >= idleNs {
          setCut("deadline")
          // Cancelling the upstream ends the upstream->guest pump, which then runs the teardown below. The
          // guest socket is not closed here: the teardown records the cut before the guest sees the close.
          upstream.cancel()
          return
        }
      }
    }
    watchdog.name = "moonpool.egress.tunnel.watchdog"
    watchdog.stackSize = 256 * 1024
    watchdog.start()

    let sentUp = Locked<UInt64>(0)
    let g2uDone = DispatchSemaphore(value: 0)
    let stall = ms(options.upstreamStallTimeout)
    let guestStall = ms(options.guestStallTimeout)
    // Guest -> upstream, on its own thread. Any bytes the guest sent right after CONNECT are already in
    // `source`'s buffer and are read first.
    let g2u = Thread { [source, egress] in
      do {
        while true {
          let piece = try source.read(max: 64 * 1024, timeoutMs: guestStall)
          if piece.isEmpty { break }
          touch()
          let total = sentUp.withLock { $0 += UInt64(piece.count); return $0 }
          if let maxUp, total > maxUp {
            setCut("too_large")
            break
          }
          guard egress.spend(name, out: UInt64(piece.count)) else {
            setCut("budget")
            break
          }
          try upstream.send(piece, timeoutMs: stall)
        }
      } catch {}
      upstream.cancel()
      g2uDone.signal()
    }
    g2u.name = "moonpool.egress.tunnel"
    g2u.stackSize = 512 * 1024
    g2u.start()

    // Upstream -> guest, on this thread.
    var received: UInt64 = 0
    do {
      while true {
        let piece = try upstream.read(max: 64 * 1024, timeoutMs: stall)
        if piece.isEmpty { break }
        touch()
        received += UInt64(piece.count)
        if let maxDown, received > maxDown {
          setCut("too_large")
          break
        }
        guard egress.spend(name, in: UInt64(piece.count)) else {
          setCut("budget")
          break
        }
        try socket.write(piece, timeoutMs: guestStall)
      }
    } catch {}

    // Tear down. The outcome is recorded first, before the guest can observe the close, so a caller that
    // sees its tunnel end also sees the counter and the event. Then the guest socket is closed — a single
    // full shutdown done here, which both ends the guest->upstream pump's read and lets the guest see EOF.
    stop.withLock { $0 = true }
    upstream.cancel()
    record.bytesIn += received
    if let reason = cutReason.withLock({ $0 }) {
      record.reason = reason
      let message: String
      switch reason {
      case "too_large":
        message = "tunnel '\(name)' passed a byte cap and was cut"
      case "budget":
        message = Self.overBudget.message
      default:
        message = "tunnel '\(name)' was cut at the broker's tunnel deadline (idle or overall)"
      }
      egress.denied(capability: name, known: true, reason: reason, method: "CONNECT", path: nil, message: message)
    }
    socket.close()
    g2uDone.wait()
    record.bytesOut += sentUp.withLock { $0 }
    return false
  }

  /// Parses a CONNECT target: authority-form `host:port` only. No scheme, path, userinfo, query or fragment.
  private static func connectAuthority(_ target: String) throws(Refusal) -> (host: String, port: UInt16) {
    guard target.utf8.count <= HTTPLimits.target else { throw .malformed("the CONNECT target is too long") }
    guard !target.contains("/"), !target.contains("@"), !target.contains("?"), !target.contains("#") else {
      throw Refusal(status: 400, reason: "connect", message: "a CONNECT target must be host:port and nothing else", hint: "for example CONNECT registry.npmjs.org:443")
    }
    let host: Substring
    let portText: Substring
    if target.hasPrefix("[") {
      guard let close = target.firstIndex(of: "]") else { throw .malformed("the IPv6 literal in the CONNECT target has no closing bracket") }
      host = target[target.index(after: target.startIndex)..<close]
      let after = target[target.index(after: close)...]
      guard after.hasPrefix(":") else {
        throw Refusal(status: 400, reason: "connect", message: "a CONNECT target must be host:port", hint: "for example CONNECT [2606:4700::1111]:443")
      }
      portText = after.dropFirst()
      guard case .v6? = IPAddress(literal: String(host)) else { throw .malformed("the CONNECT target brackets something that is not an IPv6 address") }
    } else {
      guard let colon = target.lastIndex(of: ":") else {
        throw Refusal(status: 400, reason: "connect", message: "a CONNECT target must be host:port", hint: "for example CONNECT registry.npmjs.org:443")
      }
      host = target[..<colon]
      portText = target[target.index(after: colon)...]
    }
    guard let port = UInt16(portText), port > 0 else {
      throw Refusal(status: 400, reason: "connect", message: "the port in the CONNECT target is not a number from 1 to 65535", hint: nil)
    }
    let lowered = host.lowercased()
    let hostBytes = Set("abcdefghijklmnopqrstuvwxyz0123456789.-:".utf8)
    guard (1...253).contains(lowered.utf8.count), lowered.utf8.allSatisfy({ hostBytes.contains($0) }), !lowered.hasPrefix("."), !lowered.hasPrefix("-") else {
      throw Refusal(status: 400, reason: "connect", message: "the host in the CONNECT target is not a host name or an IP address", hint: nil)
    }
    if lowered.contains(":"), !target.hasPrefix("[") {
      throw Refusal(status: 400, reason: "connect", message: "an IPv6 address in a CONNECT target must be in brackets", hint: "for example CONNECT [2606:4700::1111]:443")
    }
    return (lowered, port)
  }

  /// The host of a `Location`, cut and cleaned, for the message. Never the path or the query.
  private static func redirectHost(_ location: String) -> String? {
    guard let range = location.range(of: "://") else { return nil }
    let host = location[range.upperBound...].prefix { $0 != "/" && $0 != "?" && $0 != "#" && $0 != "@" }
    let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-:[]")
    let clean = String(host.prefix(80).filter { allowed.contains($0) })
    return clean.isEmpty ? nil : clean
  }
}
