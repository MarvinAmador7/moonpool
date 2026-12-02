import Foundation
import Moonpool
import MoonpoolWire

/// One client connection. After `hello` it is either a control connection (any number of requests, answered
/// by id, plus events if it asked for them) or it is taken over by the first `exec.start`, `copy.in`,
/// `copy.out` or `ws.export` it sends, and closed when that ends.
struct Connection: Sendable {
  let server: HelperServer
  let channel: FrameChannel

  private static let streamMethods: Set<String> = ["exec.start", "copy.in", "copy.out", "ws.export"]

  /// Methods of SPEC §3.2 and §3.4 that this build does not have yet, and what to do instead.
  private static let unsupported: [String: String] = [
    "bundle.in": "copy the bundle in with copy.in and run git in the guest with exec.start",
    "bundle.out": "run git bundle in the guest with exec.start and fetch the file with copy.out",
    "vm.manifest": "vm.list and capacity.get carry the limits that exist today",
    "egress.request": "a guest has no channel to ask through yet; the host changes a policy with vm.setEgress",
  ]

  func run() async {
    guard server.began(channel) else {
      channel.close()
      return
    }
    defer {
      server.ended(channel)
      channel.close()
    }
    var eventTask: Task<Void, Never>?
    defer { eventTask?.cancel() }

    // First frame: hello.
    do {
      guard case .request(let id, let method, let params) = try await channel.receiveMessage(timeoutMs: 10_000) else {
        return
      }
      guard method == "hello" else {
        try await channel.send(.failure(id: id, WireError(.invalid, "the first message must be hello, got \(method.prefix(40))", hint: #"send {"id":1,"method":"hello","params":{"sdk":"name/version","protocol":{"min":1,"max":1}}}"#)))
        return
      }
      let hello: SocketWire.HelloParams
      do { hello = try params.decode(SocketWire.HelloParams.self) } catch {
        try await channel.send(.failure(id: id, WireError(.invalid, "malformed hello: \(error)")))
        return
      }
      guard let version = SocketWire.protocolRange.negotiate(with: hello.protocol) else {
        let ours = SocketWire.protocolRange
        try await channel.send(
          .failure(
            id: id,
            WireError(
              .unsupported, "this helper speaks protocol \(ours.min) to \(ours.max) and the SDK speaks \(hello.protocol.min) to \(hello.protocol.max)",
              hint: "install matching versions of the SDK and moonpoold")))
        return
      }
      let result = SocketWire.HelloResult(helper: "moonpoold/\(server.config.version)", protocol: version, capabilities: HelperServer.capabilities)
      try await channel.send(.result(id: id, try JSONValue(encoding: result)))
      if hello.events == true { eventTask = forwardEvents() }
    } catch {
      return
    }

    while true {
      let frame: Frame?
      do { frame = try await channel.receive() } catch { return }
      guard let frame else { return }
      guard frame.type == .json, case .request(let id, let method, let params)? = try? WireMessage(frame: frame) else {
        // Bytes outside a stream, or something that is not a request: the connection is closed.
        return
      }
      if Self.streamMethods.contains(method) {
        // Events must not interleave with a stream's frames.
        eventTask?.cancel()
        await server.track {
          switch method {
          case "exec.start": await exec(id: id, params: params)
          case "copy.in": await copyIn(id: id, params: params)
          case "copy.out": await copyOut(id: id, params: params)
          default: await export(id: id, params: params)
          }
        }
        return
      }
      // Control requests run concurrently and answer by id.
      Task {
        let reply: WireMessage
        do {
          reply = .result(id: id, try await server.track { try await control(method, params) })
        } catch {
          reply = .failure(id: id, WireError.wrap(error))
        }
        try? await channel.send(reply)
      }
    }
  }

  private func forwardEvents() -> Task<Void, Never> {
    let events = server.pool.events()
    let denials = server.pool.egressEvents()
    let lost = server.pool.lostAtStart
    return Task {
      for id in lost {
        try? await channel.send(.event(name: "vm.lost", body: ["vm": .string(id.rawValue)]))
      }
      await withTaskGroup(of: Void.self) { group in
        group.addTask {
          for await event in events {
            guard !Task.isCancelled, let body = try? JSONValue(encoding: event) else { return }
            do { try await channel.send(.event(name: event.event, body: body)) } catch { return }
          }
        }
        group.addTask {
          for await event in denials {
            guard !Task.isCancelled, let body = try? JSONValue(encoding: event) else { return }
            do { try await channel.send(.event(name: event.event, body: body)) } catch { return }
          }
        }
        // One stream ending (the connection is gone) ends the other.
        await group.next()
        group.cancelAll()
      }
    }
  }

  // MARK: Control methods

  private func decode<T: Decodable>(_ params: JSONValue, _ type: T.Type, _ method: String) throws -> T {
    do { return try params.decode(type) } catch {
      throw WireError(.invalid, "bad params for \(method): \(Self.describe(error))")
    }
  }

  private static func describe(_ error: any Error) -> String {
    switch error {
    case DecodingError.keyNotFound(let key, _): "missing \(key.stringValue)"
    case DecodingError.typeMismatch(_, let context), DecodingError.valueNotFound(_, let context),
      DecodingError.dataCorrupted(let context):
      "\(context.codingPath.map(\.stringValue).joined(separator: ".")): \(context.debugDescription)"
    default: "\(error)"
    }
  }

  private func vm(_ params: JSONValue, _ method: String) throws -> VM {
    try server.pool.vm(VMID(try decode(params, SocketWire.VMRef.self, method).vm))
  }

  private func object(_ fields: [String: JSONValue], ms: Timing) throws -> JSONValue {
    var fields = fields
    fields["ms"] = try JSONValue(encoding: ms)
    return .object(fields)
  }

  private func lifecycle(_ result: LifecycleResult, kindKey: String? = nil) throws -> JSONValue {
    var fields: [String: JSONValue] = ["vm": try JSONValue(encoding: result.info)]
    if let kindKey, let kind = result.kind { fields[kindKey] = .string(kind.rawValue) }
    if let reason = result.fallbackReason { fields["reason"] = .string(reason) }
    return try object(fields, ms: result.ms)
  }

  private func control(_ method: String, _ params: JSONValue) async throws -> JSONValue {
    let watch = Stopwatch()
    let pool = server.pool
    let key = params["idemKey"]?.stringValue
    if let hint = Self.unsupported[method] {
      throw WireError(.unsupported, "\(method) is not supported by this helper yet", hint: hint)
    }

    switch method {
    // Read-only.
    case "template.list":
      return try object(["templates": try JSONValue(encoding: await pool.templates())], ms: Timing(helper: watch.ms))
    case "vm.list":
      struct Params: Decodable { var labels: [String: String]? }
      let labels = try decode(params, Params.self, method).labels ?? [:]
      return try object(["vms": try JSONValue(encoding: await pool.list(labels: labels))], ms: Timing(helper: watch.ms))
    case "vm.stats":
      let stats = try await vm(params, method).stats()
      return try object(["stats": try JSONValue(encoding: stats)], ms: Timing(helper: watch.ms))
    case "capacity.get":
      guard case .object(let fields) = try JSONValue(encoding: await pool.capacity()) else { throw WireError(.internal, "capacity") }
      return try object(fields, ms: Timing(helper: watch.ms))
    case "vm.ping":
      let done = try await vm(params, method).guestCall("ping")
      return try object([:], ms: done.ms)
    case "ws.diff", "ws.log", "ws.changedSince":
      return try await guest(method, params)
    case "vm.output":
      struct Params: Decodable {
        var ref: String
        var stream: String?
        var offset: UInt64?
        var limit: Int?
        var encoding: String?
      }
      let request = try decode(params, Params.self, method)
      guard ["utf8", "base64"].contains(request.encoding ?? "utf8") else { throw WireError(.invalid, "encoding must be utf8 or base64") }
      let page = try pool.outputs.read(
        ref: request.ref, stream: request.stream ?? "stdout", offset: request.offset ?? 0, limit: request.limit ?? OutputStore.maxPage,
        base64: request.encoding == "base64")
      guard case .object(let fields) = try JSONValue(encoding: page) else { throw WireError(.internal, "output page") }
      return try object(fields, ms: Timing(helper: watch.ms))
    case "secret.list":
      return try object(["secrets": try JSONValue(encoding: pool.secrets.list())], ms: Timing(helper: watch.ms))
    case "exec.signal", "exec.resize", "exec.closeStdin":
      struct Params: Decodable { var exec: String }
      let id = try decode(params, Params.self, method).exec
      try Self.checkExecControl(method, params)
      try await execControl(try server.exec(id), method, params)
      return try object([:], ms: Timing(helper: watch.ms))

    // Idempotent through the ledger: the key survives a helper restart.
    case "vm.create":
      let request = try decode(params, SocketWire.VMCreate.self, method)
      var spec = VMSpec(name: request.name, source: .template(request.template), kernel: request.kernel, idemKey: request.idemKey)
      if let cpus = request.cpus { spec.cpus = cpus }
      if let memory = request.memory { spec.memory = memory }
      if let labels = request.labels { spec.labels = labels }
      if let egress = request.egress { spec.egress = egress }
      if let seconds = request.deleteAfterSeconds {
        guard seconds >= 0, seconds <= 10 * 365 * 86400 else { throw WireError(.invalid, "deleteAfterSeconds must be between 0 and ten years") }
        spec.deleteAfter = .milliseconds(Int64(seconds * 1000))
      }
      let made = try await pool.createTimed(spec)
      return try object(
        ["vm": try JSONValue(encoding: try await made.vm.info), "created": .bool(made.created)],
        ms: Timing(helper: watch.ms, phases: ["clone": made.cloneMs]))
    case "template.create":
      let request = try decode(params, SocketWire.TemplateCreate.self, method)
      let source: TemplateSource
      if let disk = request.from.disk {
        guard disk.hasPrefix("/") else { throw WireError(.invalid, "from.disk must be an absolute path") }
        source = .disk(URL(fileURLWithPath: disk))
      } else if let id = request.from.vm {
        source = .vm(VMID(id))
      } else if let layout = request.from.ociLayout {
        source = .ociLayout(URL(fileURLWithPath: layout))
      } else if let ref = request.from.ociRef {
        source = .ociRef(ref)
      } else {
        throw WireError(.invalid, "template.create needs from.disk or from.vm")
      }
      let made = try await pool.ensureTemplate(request.name, from: source, key: request.key, idemKey: request.idemKey)
      return try object(["template": try JSONValue(encoding: made.template), "created": .bool(made.created)], ms: Timing(helper: watch.ms))

    default:
      break
    }

    // Everything else changes something and is remembered by its idemKey while the helper lives.
    return try await server.idem.run(key: key, method: method) { [self] in
      try await mutate(method, params, watch)
    }
  }

  private func mutate(_ method: String, _ params: JSONValue, _ watch: Stopwatch) async throws -> JSONValue {
    let pool = server.pool
    switch method {
    case "template.delete":
      try await pool.deleteTemplate(try decode(params, SocketWire.Named.self, method).name)
      return try object([:], ms: Timing(helper: watch.ms))
    case "vm.boot":
      return try lifecycle(try await vm(params, method).boot())
    case "vm.park":
      return try lifecycle(try await vm(params, method).park(), kindKey: "parked")
    case "vm.wake":
      return try lifecycle(try await vm(params, method).wake(), kindKey: "woke")
    case "vm.pause":
      return try lifecycle(try await vm(params, method).pause())
    case "vm.resume":
      return try lifecycle(try await vm(params, method).resume())
    case "vm.destroy":
      // Idempotent: destroying a VM that does not exist succeeds.
      let id = try decode(params, SocketWire.VMRef.self, method).vm
      if let vm = try? pool.vm(VMID(id)) { try await vm.destroy() }
      return try object([:], ms: Timing(helper: watch.ms))
    case "vm.extendTtl":
      struct Params: Decodable { var deleteAfterSeconds: Double? }
      let seconds = try decode(params, Params.self, method).deleteAfterSeconds
      let info = try await vm(params, method).extendTTL(seconds)
      return try object(["vm": try JSONValue(encoding: info)], ms: Timing(helper: watch.ms))
    case "vm.fork":
      struct Params: Decodable {
        var vm: String
        var count: Int?
        var live: Bool?
      }
      let request = try decode(params, Params.self, method)
      let forks = try await pool.fork(VMID(request.vm), count: request.count ?? 1, live: request.live ?? false)
      var infos: [VMInfo] = []
      for fork in forks { infos.append(try await fork.info) }
      return try object(["vms": try JSONValue(encoding: infos)], ms: Timing(helper: watch.ms))
    case "vm.checkpoint":
      struct Params: Decodable {
        var name: String
        var memory: Bool?
      }
      let request = try decode(params, Params.self, method)
      try await vm(params, method).checkpoint(request.name, memory: request.memory ?? false)
      return try object([:], ms: Timing(helper: watch.ms))
    case "vm.rollback":
      let name = try decode(params, SocketWire.Named.self, method).name
      return try lifecycle(try await vm(params, method).rollback(to: name))
    case "vm.setEgress":
      // {vm, rules: [EgressRule], budget?: {requests, bytesOut, bytesIn}}. No rules: nothing leaves the guest.
      let target = try vm(params, method)
      if let rules = params["rules"]?.arrayValue, rules.contains(where: { $0["name"] == nil && $0["mode"]?.stringValue != "tunnel" && ($0["host"] != nil || $0["mode"] != nil) }) {
        throw WireError(
          .unsupported, "rules of the form {host, mode} other than a tunnel (TLS termination, mode 2) are not supported by this helper",
          hint: #"this build has base-URL capabilities ({"name": "anthropic", "upstream": "https://api.anthropic.com", "inject": {"secret": "ANTHROPIC_API_KEY", "header": "x-api-key"}}) and tunnel rules ({"host": "registry.npmjs.org", "mode": "tunnel"})"#)
      }
      let policy = try decode(params, EgressPolicy.self, method)
      let warnings = try await target.setEgress(policy)
      return try object(
        ["egress": try JSONValue(encoding: target.egressStatus), "warnings": .array(warnings.map { .string($0) })], ms: Timing(helper: watch.ms))
    case "secret.set":
      // The value is in this request and in the file it is written to, and nowhere else: the reply, the
      // idempotency cache and every error name the secret only.
      struct Params: Decodable {
        var name: String
        var value: String
      }
      let request: Params
      do { request = try params.decode(Params.self) } catch {
        throw WireError(.invalid, "bad params for secret.set: it takes name and value, both strings")
      }
      try pool.secrets.set(request.name, value: request.value)
      return try object(["name": .string(request.name)], ms: Timing(helper: watch.ms))
    case "secret.delete":
      let name = try decode(params, SocketWire.Named.self, method).name
      return try object(["deleted": .bool(try pool.secrets.delete(name))], ms: Timing(helper: watch.ms))
    case "gc.run":
      let removed = await pool.gc()
      return try object(["destroyed": .array(removed.map { .string($0.rawValue) })], ms: Timing(helper: watch.ms))
    case "ws.open", "ws.begin", "ws.commit", "ws.rollback", "ws.branch":
      return try await guest(method, params)
    case "verify.run":
      // The result's own `ms` has the phases; nothing is added to it here.
      return try JSONValue(encoding: try await pool.verify(try decode(params, VerifyRequest.self, method)))
    default:
      throw WireError(.unsupported, "this helper has no method \(method.prefix(60))", hint: "the methods are listed in SPEC §3.2 and §3.4")
    }
  }

  /// Forwards a workspace call to the agent. The agent's reply is guest data: it is returned under
  /// `result`, apart from the helper's own fields.
  private func guest(_ method: String, _ params: JSONValue) async throws -> JSONValue {
    let vm = try vm(params, method)
    var forwarded = params
    forwarded["vm"] = nil
    forwarded["idemKey"] = nil
    let done = try await vm.guestCall(method, forwarded)
    return try object(["result": done.result], ms: done.ms)
  }

  /// Refuses a malformed signal or resize before anything is looked up or sent.
  private static func checkExecControl(_ method: String, _ params: JSONValue) throws {
    switch method {
    case "exec.signal":
      guard let signal = params["signal"]?.intValue, (1...64).contains(signal) else {
        throw WireError(.invalid, "exec.signal needs signal, a number from 1 to 64")
      }
    case "exec.resize":
      guard let cols = params["cols"]?.intValue, let rows = params["rows"]?.intValue, (1...10_000).contains(cols), (1...10_000).contains(rows) else {
        throw WireError(.invalid, "exec.resize needs cols and rows, each from 1 to 10000")
      }
    default:
      break
    }
  }

  private func execControl(_ session: any ExecSession, _ method: String, _ params: JSONValue) async throws {
    try Self.checkExecControl(method, params)
    switch method {
    case "exec.signal":
      try await session.signal(Int32(params["signal"]?.intValue ?? 0))
    case "exec.resize":
      try await session.resize(cols: Int(params["cols"]?.intValue ?? 0), rows: Int(params["rows"]?.intValue ?? 0))
    default:
      try await session.closeStdin()
    }
  }

  // MARK: Streams

  private func fail(_ id: UInt64, _ error: any Error) async {
    try? await channel.send(.failure(id: id, WireError.wrap(error)))
  }

  /// `exec.start`: the reply `{exec}` once the process runs, then stdout and stderr frames, then the exit
  /// event. Stdin frames, `exec.signal`, `exec.resize` and `exec.closeStdin` arrive on the same connection.
  private func exec(id: UInt64, params: JSONValue) async {
    let watch = Stopwatch()
    let session: any ExecSession
    // With `keepOutput`, what is streamed to the client is also kept on the host, up to
    // `outputCapBytes` (default 8 MiB) per stream, and the exit event names it in `outputRef`.
    var kept: OutputWriter?
    do {
      let request = try decode(params, ExecRequest.self, "exec.start")
      guard !request.argv.isEmpty else { throw WireError(.invalid, "exec.start needs a non-empty argv") }
      let target = try vm(params, "exec.start")
      if params["keepOutput"]?.boolValue == true {
        kept = try server.pool.outputs.create(cap: UInt64(max(1, request.outputCapBytes ?? 8 << 20)))
      }
      session = try await target.execSession(request)
    } catch {
      await fail(id, error)
      return
    }
    let execID = server.register(session)
    defer { server.unregister(execID) }

    // Client to guest. It starts before the reply: a process may read stdin before it prints anything.
    let input = Task {
      do {
        while let frame = try await channel.receive() {
          switch frame.type {
          case .stdin:
            if frame.payload.isEmpty { try await session.closeStdin() } else { try await session.write(frame.payload) }
          case .json:
            guard case .request(let controlID, let method, let body) = try WireMessage(frame: frame),
              ["exec.signal", "exec.resize", "exec.closeStdin"].contains(method)
            else { throw WireError(.invalid, "only stdin frames and exec.signal, exec.resize and exec.closeStdin are accepted during an exec") }
            do {
              try await execControl(session, method, body)
              try await channel.send(.result(id: controlID, [:]))
            } catch {
              try await channel.send(.failure(id: controlID, WireError.wrap(error)))
            }
          case .stdout, .stderr, .data:
            throw WireError(.invalid, "unexpected frame type \(frame.type.rawValue) during an exec")
          }
        }
      } catch {}
      // The client went away or broke the protocol. Dropping the guest connection kills the process.
      session.abort()
    }
    defer { input.cancel() }

    var acknowledged = false
    func acknowledge() async throws {
      guard !acknowledged else { return }
      acknowledged = true
      try await channel.send(.result(id: id, ["exec": .string(execID)]))
    }
    do {
      while true {
        switch try await session.next() {
        case .started:
          try await acknowledge()
        case .stdout(let data):
          try await acknowledge()
          try kept?.append(data, stderr: false)
          try await channel.send(Frame(type: .stdout, payload: data))
        case .stderr(let data):
          try await acknowledge()
          try kept?.append(data, stderr: true)
          try await channel.send(Frame(type: .stderr, payload: data))
        case .exit(var status):
          try await acknowledge()
          status.exec = execID
          status.outputRef = kept?.ref
          status.ms = Timing(helper: watch.ms, guest: status.cost?.wallMs)
          try await channel.send(.event("exit", status))
          return
        }
      }
    } catch {
      session.abort()
      await fail(id, error)
    }
  }

  /// `copy.in {vm, path, mode, size}`, then exactly `size` bytes in type-4 frames, then the reply.
  private func copyIn(id: UInt64, params: JSONValue) async {
    struct Params: Decodable {
      var path: String
      var mode: UInt16?
      var size: UInt64
    }
    do {
      let request = try decode(params, Params.self, "copy.in")
      let vm = try vm(params, "copy.in")
      let received = Locked<UInt64>(0)
      let channel = channel
      let timing = try await vm.copyIn(size: request.size, to: request.path, mode: request.mode ?? 0o644) {
        guard received.withLock({ $0 }) < request.size else { return nil }
        guard let frame = try await channel.receive(timeoutMs: 60_000) else {
          throw WireError(.unavailable, "the client closed the connection before sending all \(request.size) bytes")
        }
        guard frame.type == .data else {
          throw WireError(.invalid, "copy.in takes type-4 frames after the request, got type \(frame.type.rawValue)")
        }
        received.withLock { $0 += UInt64(frame.payload.count) }
        return frame.payload
      }
      try await channel.send(.result(id: id, try object(["bytes": .int(Int64(request.size))], ms: timing)))
    } catch {
      await fail(id, error)
    }
  }

  /// `copy.out {vm, path}`: the file's bytes in type-4 frames, then the reply with the count. With `dest`,
  /// the helper writes them to that new host file instead (`O_EXCL | O_NOFOLLOW`, mode forced) and sends
  /// only the reply. The guest's path is never resolved on the host.
  private func copyOut(id: UInt64, params: JSONValue) async {
    struct Params: Decodable {
      var path: String
      var dest: String?
      var mode: UInt16?
      var maxBytes: UInt64?
    }
    do {
      let request = try decode(params, Params.self, "copy.out")
      let vm = try vm(params, "copy.out")
      let done: (bytes: UInt64, ms: Timing)
      if let dest = request.dest {
        guard dest.hasPrefix("/") else { throw WireError(.invalid, "dest must be an absolute host path") }
        done = try await vm.copyOut(request.path, to: URL(fileURLWithPath: dest), mode: request.mode ?? 0o600, maxBytes: request.maxBytes)
      } else {
        let channel = channel
        done = try await vm.copyOut(request.path, maxBytes: request.maxBytes) { data in
          try await channel.send(Frame(type: .data, payload: data))
        }
      }
      try await channel.send(.result(id: id, try object(["bytes": .int(Int64(done.bytes))], ms: done.ms)))
    } catch {
      await fail(id, error)
    }
  }

  /// `ws.export {vm, ws, tx}`: the patch's bytes in type-4 frames, then the reply with the manifest.
  /// The patch is never unpacked on the host (SPEC §5.3, rule 5).
  private func export(id: UInt64, params: JSONValue) async {
    do {
      let vm = try vm(params, "ws.export")
      var forwarded = params
      forwarded["vm"] = nil
      forwarded["idemKey"] = nil
      let maxBytes = params["maxBytes"]?.intValue.flatMap { UInt64(exactly: $0) }
      forwarded["maxBytes"] = nil
      let channel = channel
      let done = try await vm.guestStream("ws.export", forwarded, maxBytes: maxBytes) { data in
        try await channel.send(Frame(type: .data, payload: data))
      }
      try await channel.send(.result(id: id, try object(["manifest": done.result, "bytes": .int(Int64(done.bytes))], ms: done.ms)))
    } catch {
      await fail(id, error)
    }
  }
}
