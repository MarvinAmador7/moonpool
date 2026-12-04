import Foundation
import Moonpool
import MoonpoolWire

/// A guest agent that speaks SPEC §3.5 over a Unix socket, for tests of the guest client and the helper.
///
/// It runs no processes: `exec.start` interprets a few argv shapes (`echo`, `cat`, `exit`, `stderr`, `spew`,
/// `sleep`, `env`, `pwd`, and `poweroff`, which stops the guest in the middle of the exec). Files live in memory. `fault` makes it break the protocol in one chosen way.
public final class FakeAgent: @unchecked Sendable {
  public enum Fault: Sendable, Equatable {
    case none
    /// The exit event (or the copy's end event) states one byte more than was sent.
    case overstateBytes
    /// A header that announces a frame above the limit.
    case oversizedFrame
    /// Close in the middle of a frame.
    case truncatedFrame
    /// Close without the exit event.
    case noExitEvent
    /// Ignore `outputCapBytes` and send everything.
    case ignoreCap
    case unknownFrameType
    /// Answer hello with a protocol version nobody speaks.
    case futureProtocol
    /// Never answer.
    case silent
    /// Answer the boot (hello, handshake, `ws.open`) but take `ws.apply` and never answer it. A
    /// deterministic stand-in for "the guest stopped answering during the apply", with no task racing to
    /// flip the agent to `.silent` after the handshake.
    case silentOnApply
    /// Ignore `timeoutMs` and the kill that should follow.
    case ignoreTimeout
    /// Take `exec.start` and never answer it. Everything else works.
    case silentExec
    /// End `ws.export` with an end event that carries an error, as the agent does when it cannot finish.
    case streamEndsWithError
    /// Answer `ws.apply` with success before reading the patch.
    case applyWithoutReading
  }

  public struct File: Sendable, Equatable {
    public var data: Data
    public var mode: UInt16
    public init(data: Data, mode: UInt16) {
      self.data = data
      self.mode = mode
    }
  }

  public struct State: Sendable {
    public var fault = Fault.none
    public var generation: UInt64 = 0
    public var frozen = false
    public var files: [String: File] = [:]
    public var handshakes: [GuestWire.Handshake] = []
    public var calls: [String] = []
    public var shutdowns = 0
    public var connections = 0
    /// What `ws.open` reports as the workspace's base.
    public var base = "base-0"
    /// Every stream `ws.apply` received, whole.
    public var applied: [Data] = []
    /// The `protected` parameter of every `ws.apply`.
    public var appliedProtected: [JSONValue] = []
    public var execs: [ExecRequest] = []
  }

  public let path: String
  public let state = Locked(State())
  /// Called when the agent is told to shut down, so a fake machine can report the guest as stopped.
  public let onShutdown = Locked<(@Sendable () -> Void)?>(nil)
  private let listener: Int32
  private let directory: URL
  /// Tracks the accept thread and every serve thread, so teardown waits for them instead of leaving them
  /// (and their descriptors) lingering into the next test — the churn that made connections flake on CI.
  private let threads = DispatchGroup()
  private let stopped = Locked(false)

  public init() throws {
    directory = FileManager.default.temporaryDirectory.appendingPathComponent("mp-agent-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    path = directory.appendingPathComponent("agent.sock").path
    listener = try UnixSocket.listen(path: path)
    let listener = listener
    let threads = self.threads
    let stopped = self.stopped
    threads.enter()
    let accepting = Thread { [weak self] in
      defer { threads.leave() }
      while true {
        let fd = accept(listener, nil, nil)
        if fd < 0 {
          // Keep accepting through transient errors; stop only when the listener is closed (close()).
          if errno == EINTR || errno == ECONNABORTED || errno == EAGAIN { continue }
          return
        }
        guard let self, !stopped.withLock({ $0 }) else {
          close(fd)
          return
        }
        self.state.withLock { $0.connections += 1 }
        threads.enter()
        let connection = Thread { [weak self] in
          defer { threads.leave() }
          let channel = FrameChannel(fd: fd, label: "fake-agent")
          guard let self else {
            channel.close()
            return
          }
          self.serve(channel)
        }
        connection.stackSize = 1 << 20
        connection.start()
      }
    }
    accepting.start()
  }

  /// Stops the listener and waits briefly for the accept and serve threads to finish, so a test does not
  /// leave them and their descriptors lingering into the next one. Idempotent; called from deinit.
  public func stop() {
    let already = stopped.withLock { flag -> Bool in defer { flag = true }; return flag }
    guard !already else { return }
    shutdown(listener, SHUT_RDWR)
    close(listener)
    // A `.silent` serve sleeps on purpose; don't block teardown on it — just don't accumulate across tests.
    _ = threads.wait(timeout: .now() + .seconds(2))
    try? FileManager.default.removeItem(at: directory)
  }

  deinit { stop() }

  package var transport: GuestTransport { .unixSocket(path: path) }

  public func setFault(_ fault: Fault) { state.withLock { $0.fault = fault } }

  // MARK: One connection

  private func reply(_ channel: FrameChannel, _ id: UInt64, _ result: JSONValue) {
    try? channel.writeMessage(.result(id: id, result))
  }

  private func fail(_ channel: FrameChannel, _ id: UInt64, _ code: ErrorCode, _ message: String) {
    try? channel.writeMessage(.failure(id: id, WireError(code, message)))
  }

  private func serve(_ channel: FrameChannel) {
    defer { channel.close() }
    let fault = state.withLock { $0.fault }
    if fault == .silent {
      _ = try? channel.readFrame(timeoutMs: 10_000)
      Thread.sleep(forTimeInterval: 10)
      return
    }
    // One request per connection here. `hello` is a request like any other, as in the real agent.
    guard let frame = try? channel.readFrame(timeoutMs: 5000), let message = try? WireMessage(frame: frame),
      case .request(let id, let method, let params) = message
    else { return }
    if method == "hello" {
      let generation = state.withLock { $0.generation }
      reply(channel, id, [
        "agent": "fake-agent/1", "protocol": fault == .futureProtocol ? 99 : 1, "generation": .int(Int64(generation)), "bootMs": 12.5,
        "frozen": .bool(state.withLock { $0.frozen }), "rootfs": true,
      ])
      return
    }
    state.withLock { $0.calls.append(method) }

    if fault == .oversizedFrame {
      var header: [UInt8] = [0x7f, 0xff, 0xff, 0xff, 2]
      header.append(contentsOf: [UInt8](repeating: 0x41, count: 64))
      writeRaw(channel, header)
      return
    }
    if fault == .unknownFrameType {
      writeRaw(channel, [0, 0, 0, 2, 9, 0])
      return
    }

    let frozen = state.withLock { $0.frozen }
    if frozen, !["handshake", "fs.thaw", "fs.freeze"].contains(method) {
      fail(channel, id, .unavailable, "the agent is frozen until the handshake completes")
      return
    }

    switch method {
    case "ping":
      reply(channel, id, ["ms": 0.01])
    case "stats":
      reply(channel, id, ["memAvailableKb": 400_000, "memTotalKb": 500_000])
    case "fs.freeze":
      state.withLock { $0.frozen = true }
      reply(channel, id, [:])
    case "fs.thaw":
      state.withLock { $0.frozen = false }
      reply(channel, id, [:])
    case "handshake":
      guard let handshake = try? params.decode(GuestWire.Handshake.self),
        let entropy = Data(base64Encoded: handshake.entropy), entropy.count == 64
      else {
        fail(channel, id, .invalid, "bad handshake")
        return
      }
      state.withLock {
        $0.handshakes.append(handshake)
        $0.generation = handshake.generation
        $0.frozen = false
      }
      reply(channel, id, ["generation": .int(Int64(handshake.generation))])
    case "shutdown":
      state.withLock { $0.shutdowns += 1 }
      reply(channel, id, [:])
      onShutdown.withLock { $0 }?()
    case "exec.start":
      exec(channel, id, params, fault)
    case "copy.in":
      copyIn(channel, id, params)
    case "copy.out":
      copyOut(channel, id, params, fault)
    case "ws.open":
      reply(channel, id, ["ws": "ws-1", "base": .string(state.withLock { $0.base }), "path": params["path"] ?? .null])
    case "ws.apply":
      if fault == .silentOnApply { Thread.sleep(forTimeInterval: 10); return }
      apply(channel, id, params, fault)
    case "ws.begin":
      reply(channel, id, ["tx": params["name"] ?? "tx", "ms": 1.5])
    case "ws.diff", "ws.changedSince":
      reply(channel, id, ["changes": [["path": "src/a.ts", "kind": "modified", "bytes": 12]]])
    case "ws.log":
      reply(channel, id, ["log": [["id": "1", "name": "try-null-check", "parent": nil, "changed": 1]]])
    case "ws.commit", "ws.rollback":
      reply(channel, id, ["ok": true, "echo": params])
    case "ws.branch":
      let count = params["count"]?.intValue ?? 0
      reply(channel, id, ["branches": .array((0..<max(0, min(count, 64))).map { .string("b\($0)") }), "echo": params])
    case "ws.export":
      let tar = Data("fake-tar-bytes".utf8)
      reply(channel, id, ["base": "base-0", "deleted": [], "entries": 1, "bytes": .int(Int64(tar.count))])
      try? channel.writeFrame(Frame(type: .data, payload: tar))
      var end: JSONValue = ["bytes": .int(Int64(tar.count))]
      if fault == .streamEndsWithError { end["error"] = ["code": "io", "message": "export stopped: fake"] }
      try? channel.writeMessage(.event(name: "end", body: end))
    default:
      fail(channel, id, .unsupported, "the fake agent has no method \(method)")
    }
  }

  private func writeRaw(_ channel: FrameChannel, _ bytes: [UInt8]) {
    channel.writeRawBytes(bytes)
  }

  // MARK: exec

  private func exec(_ channel: FrameChannel, _ id: UInt64, _ params: JSONValue, _ fault: Fault) {
    guard let request = try? params.decode(ExecRequest.self), let program = request.argv.first else {
      fail(channel, id, .invalid, "bad exec.start")
      return
    }
    let known = ["echo", "cat", "exit", "stderr", "spew", "sleep", "env", "pwd", "true", "poweroff"]
    guard known.contains(program) else {
      fail(channel, id, .notFound, "\(program): no such program in the fake agent")
      return
    }
    state.withLock { $0.execs.append(request) }
    if fault == .silentExec {
      Thread.sleep(forTimeInterval: 10)
      return
    }
    reply(channel, id, [:])
    if program == "poweroff" {
      // The guest dies under the exec: some output, then the connection drops with no exit event.
      try? channel.writeFrame(Frame(type: .stdout, payload: Data("going down\n".utf8)))
      onShutdown.withLock { $0 }?()
      return
    }
    let started = Stopwatch()
    var out: UInt64 = 0
    var err: UInt64 = 0
    var sentOut: UInt64 = 0
    var code: Int32? = 0
    var signal: String?
    var timedOut = false
    let cap = fault == .ignoreCap ? nil : request.outputCapBytes

    func send(_ type: FrameType, _ data: Data) {
      if type == .stdout { out += UInt64(data.count) } else { err += UInt64(data.count) }
      var payload = data
      if type == .stdout, let cap {
        let room = max(0, Int(UInt64(cap)) - Int(sentOut))
        payload = data.prefix(room)
      }
      if type == .stdout { sentOut += UInt64(payload.count) }
      if !payload.isEmpty || data.isEmpty { try? channel.writeFrame(Frame(type: type, payload: Data(payload))) }
    }

    switch program {
    case "echo":
      send(.stdout, Data((request.argv.dropFirst().joined(separator: " ") + "\n").utf8))
    case "stderr":
      send(.stderr, Data((request.argv.dropFirst().joined(separator: " ") + "\n").utf8))
      code = 3
    case "exit":
      code = Int32(request.argv.dropFirst().first ?? "0") ?? 0
    case "env":
      send(.stdout, Data(((request.env ?? [:])[request.argv.dropFirst().first ?? ""] ?? "").utf8))
    case "pwd":
      send(.stdout, Data((request.cwd ?? "/").utf8))
    case "spew":
      var left = Int(request.argv.dropFirst().first ?? "0") ?? 0
      let chunk = Data(repeating: 0x78, count: 64 * 1024)
      while left > 0 {
        let size = min(left, chunk.count)
        send(.stdout, chunk.prefix(size))
        left -= size
      }
    case "cat":
      // Echo stdin until the empty frame that closes it.
      loop: while let frame = try? channel.readFrame(timeoutMs: 10_000) {
        switch frame.type {
        case .stdin:
          if frame.payload.isEmpty { break loop }
          send(.stdout, frame.payload)
        case .json:
          if case .request(let signalID, "exec.signal", let body)? = try? WireMessage(frame: frame) {
            reply(channel, signalID, [:])
            code = nil
            signal = "SIG\(body["signal"]?.intValue ?? 0)"
            break loop
          }
        default:
          break loop
        }
      }
    case "sleep":
      let total = Double(request.argv.dropFirst().first ?? "0") ?? 0
      while started.ms < total {
        if let timeout = request.timeoutMs, fault != .ignoreTimeout, started.ms >= Double(timeout) {
          timedOut = true
          code = nil
          signal = "SIGKILL"
          break
        }
        if let frame = try? channel.readFrame(timeoutMs: 5),
          case .request(let signalID, "exec.signal", let body)? = try? WireMessage(frame: frame)
        {
          reply(channel, signalID, [:])
          code = nil
          signal = "SIG\(body["signal"]?.intValue ?? 0)"
          break
        }
      }
    default:
      break
    }

    switch fault {
    case .noExitEvent:
      return
    case .truncatedFrame:
      writeRaw(channel, [0, 0, 0, 50, 0, 0x7b])
      return
    default:
      break
    }
    if fault == .overstateBytes { out += 1 }
    try? channel.writeMessage(
      .event(
        name: "exit",
        body: [
          "code": code.map { .int(Int64($0)) } ?? .null, "signal": signal.map { .string($0) } ?? .null,
          "timedOut": .bool(timedOut),
          "bytes": ["stdout": .int(Int64(out)), "stderr": .int(Int64(err))],
          "cost": ["wallMs": .double(started.ms), "cpuMs": 0.5, "peakRssMb": 1, "diskWrittenMb": 0],
        ]))
  }

  // MARK: patches

  /// A stream in the shape `ws.export` gives it: the magic, the manifest's length, the manifest, a body.
  public static func patch(base: String = "base-0", body: Data = Data("fake-tar-bytes".utf8)) -> Data {
    let manifest = Data(#"{"base":"\#(base)","deleted":[],"entries":1,"bytes":\#(body.count)}"#.utf8)
    var stream = Data("MPPATCH1".utf8)
    withUnsafeBytes(of: UInt32(manifest.count).bigEndian) { stream.append(contentsOf: $0) }
    return stream + manifest + body
  }

  private func apply(_ channel: FrameChannel, _ id: UInt64, _ params: JSONValue, _ fault: Fault) {
    state.withLock { $0.appliedProtected.append(params["protected"] ?? .null) }
    if fault == .applyWithoutReading {
      reply(channel, id, ["entries": 1, "deleted": 0, "bytes": 14])
      return
    }
    var stream = Data()
    while true {
      guard let frame = try? channel.readFrame(timeoutMs: 5000), frame.type == .data else { return }
      if frame.payload.isEmpty { break }
      stream.append(frame.payload)
    }
    state.withLock { $0.applied.append(stream) }
    guard stream.count >= 12, stream.prefix(8) == Data("MPPATCH1".utf8) else {
      fail(channel, id, .invalid, "this is not a Moonpool patch (it does not start with MPPATCH1)")
      return
    }
    let length = stream.dropFirst(8).prefix(4).reduce(0) { $0 << 8 | Int($1) }
    let body = stream.dropFirst(12)
    guard length <= body.count, let manifest = try? WireJSON.decode(JSONValue.self, from: Data(body.prefix(length))) else {
      fail(channel, id, .invalid, "the patch manifest is not valid JSON")
      return
    }
    let base = state.withLock { $0.base }
    guard manifest["base"]?.stringValue == base || params["force"] == true else {
      fail(channel, id, .invalid, "this patch was made against base '\(manifest["base"]?.stringValue ?? "")' and this workspace's base is '\(base)'")
      return
    }
    reply(channel, id, ["entries": manifest["entries"] ?? 0, "deleted": 0, "bytes": .int(Int64(body.count - length)), "ms": 0.5])
  }

  // MARK: copy

  private func copyIn(_ channel: FrameChannel, _ id: UInt64, _ params: JSONValue) {
    guard let request = try? params.decode(GuestWire.CopyIn.self) else {
      fail(channel, id, .invalid, "bad copy.in")
      return
    }
    guard !request.path.hasPrefix("/proc") else {
      fail(channel, id, .invalid, "cannot write under /proc")
      return
    }
    var data = Data()
    while UInt64(data.count) < request.size {
      guard let frame = try? channel.readFrame(timeoutMs: 5000), frame.type == .data else { return }
      data.append(frame.payload)
    }
    guard UInt64(data.count) == request.size else {
      fail(channel, id, .invalid, "more bytes than announced")
      return
    }
    state.withLock { $0.files[request.path] = File(data: data, mode: request.mode) }
    reply(channel, id, ["bytes": .int(Int64(data.count))])
  }

  private func copyOut(_ channel: FrameChannel, _ id: UInt64, _ params: JSONValue, _ fault: Fault) {
    guard let request = try? params.decode(GuestWire.CopyOut.self) else {
      fail(channel, id, .invalid, "bad copy.out")
      return
    }
    guard let file = state.withLock({ $0.files[request.path] }) else {
      fail(channel, id, .notFound, "\(request.path): no such file")
      return
    }
    var offset = 0
    while offset < file.data.count {
      let end = min(file.data.count, offset + 256 * 1024)
      try? channel.writeFrame(Frame(type: .data, payload: Data(file.data[offset..<end])))
      offset = end
    }
    if fault == .noExitEvent { return }
    let claimed = Int64(file.data.count) + (fault == .overstateBytes ? 1 : 0)
    try? channel.writeMessage(.event(name: "end", body: ["bytes": .int(claimed)]))
  }
}
