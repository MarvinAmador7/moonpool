import Foundation

/// How to reach the agent: a vsock port of a running machine, or a Unix socket in tests.
/// Each call returns a new connected descriptor that the caller owns.
package struct GuestTransport: Sendable {
  package var connect: @Sendable () async throws -> Int32
  package init(connect: @escaping @Sendable () async throws -> Int32) { self.connect = connect }

  /// A Unix socket at `path`, for a fake agent.
  package static func unixSocket(path: String) -> GuestTransport {
    GuestTransport { try UnixSocket.connect(path: path) }
  }
}

public enum ExecEvent: Sendable, Equatable {
  /// The agent accepted the request and the process is running. Sent at most once, before any output.
  case started
  case stdout(Data)
  case stderr(Data)
  /// The last event. The byte counts in it were checked against what arrived.
  case exit(ExitStatus)
}

/// One running exec. Pull events with `next()`; nothing is buffered beyond one frame, so a slow consumer
/// holds the guest back through the socket.
public protocol ExecSession: Sendable {
  /// The next event. After `.exit`, or after it throws, the session is over.
  func next() async throws -> ExecEvent
  func write(_ data: Data) async throws
  func closeStdin() async throws
  func signal(_ signal: Int32) async throws
  func resize(cols: Int, rows: Int) async throws
  /// Drops the connection. The agent kills the process when its connection goes away.
  func abort()
}

struct GuestReply: Sendable {
  var result: JSONValue
  /// How long the helper waited on the guest, connect included.
  var roundTripMs: Double
  /// The guest's own duration, when its result carries `ms`.
  var guestMs: Double? { result["ms"]?.doubleValue }
}

/// What the lifecycle code needs from the program inside the guest.
protocol GuestAgent: Sendable {
  func hello(timeoutMs: Int) async throws -> GuestWire.HelloResult
  func call(_ method: String, _ params: JSONValue, timeoutMs: Int) async throws -> GuestReply
  /// Sync and freeze the filesystems, before a pause.
  func freeze(timeoutMs: Int) async throws
  func thaw(timeoutMs: Int) async throws
  /// Advisory, best-effort guest memory compaction before a squeeze (SPEC §6). Never throws; a guest
  /// that does not support it is a no-op, so the caller can always issue it.
  func compact(timeoutMs: Int) async
  /// Ask the guest to sync and power off.
  func shutdown(timeoutMs: Int) async throws
  func handshake(_ handshake: GuestWire.Handshake, timeoutMs: Int) async throws
  func exec(_ request: ExecRequest) async throws -> any ExecSession
  /// Sends exactly `size` bytes from `source` to `path` in the guest.
  func copyIn(path: String, mode: UInt16, size: UInt64, source: @Sendable () async throws -> Data?, timeoutMs: Int) async throws -> GuestReply
  /// Streams the bytes of a guest file into `sink`. Returns the count, checked against the agent's.
  func copyOut(path: String, maxBytes: UInt64, sink: @Sendable (Data) async throws -> Void) async throws -> (bytes: UInt64, guestMs: Double?, roundTripMs: Double)
  /// A call whose answer is a JSON result followed by data frames (`ws.export`).
  func stream(_ method: String, _ params: JSONValue, maxBytes: UInt64, sink: @Sendable (Data) async throws -> Void) async throws -> (result: JSONValue, bytes: UInt64, roundTripMs: Double)
  /// A call that is followed by data frames, an empty one last, and answered after them (`ws.apply`).
  /// `timeoutMs` covers the whole exchange.
  func upload(_ method: String, _ params: JSONValue, source: @Sendable () async throws -> Data?, timeoutMs: Int) async throws -> (reply: GuestReply, bytes: UInt64)
}

extension GuestAgent {
  /// Default: a no-op. An agent whose guest answers `mem.compact` overrides this; a stand-in need not.
  func compact(timeoutMs: Int) async {}
}

/// The agent of SPEC §3.5: framed JSON and byte streams, one connection per request.
///
/// Everything read here comes from the guest and is hostile: frames are length-bounded by the parser, JSON
/// is at most one frame, and every byte count the agent states is checked against the bytes that arrived.
struct FramedGuestAgent: GuestAgent {
  let transport: GuestTransport

  static let requestID: UInt64 = 2

  /// Opens a connection and sends one request. Its reply is left for the caller.
  ///
  /// `hello` is not repeated here: the agent is greeted once after a boot and once after a restore, and
  /// answers every other connection directly.
  func open(_ method: String, _ params: JSONValue, timeoutMs: Int) async throws -> FrameChannel {
    let channel = FrameChannel(fd: try await transport.connect(), label: "guest")
    do {
      try await channel.send(.request(id: Self.requestID, method: method, params: params))
      return channel
    } catch {
      channel.close()
      throw error
    }
  }

  private func decode<T: Decodable>(_ type: T.Type, from value: JSONValue, what: String) throws -> T {
    do { return try value.decode(type) } catch {
      throw MoonpoolError(.internal, "the agent's \(what) is malformed: \(error)")
    }
  }

  func hello(timeoutMs: Int) async throws -> GuestWire.HelloResult {
    let channel = try await open("hello", try JSONValue(encoding: GuestWire.HelloParams()), timeoutMs: timeoutMs)
    defer { channel.close() }
    switch try await channel.receiveMessage(timeoutMs: timeoutMs) {
    case .result(Self.requestID, let value):
      let result = try decode(GuestWire.HelloResult.self, from: value, what: "hello")
      guard GuestWire.protocolRange.min...GuestWire.protocolRange.max ~= result.protocol else {
        throw MoonpoolError(
          .unsupported, "the agent speaks protocol \(result.protocol) and this helper speaks \(GuestWire.protocolRange.min) to \(GuestWire.protocolRange.max)",
          hint: "the agent and the helper ship together; rebuild the kernel bundle or upgrade the helper")
      }
      return result
    case .failure(Self.requestID, let error):
      throw error
    default:
      throw MoonpoolError(.internal, "the agent did not answer hello with a hello result")
    }
  }

  func call(_ method: String, _ params: JSONValue, timeoutMs: Int) async throws -> GuestReply {
    let watch = Stopwatch()
    let channel = try await open(method, params, timeoutMs: timeoutMs)
    defer { channel.close() }
    switch try await channel.receiveMessage(timeoutMs: timeoutMs) {
    case .result(Self.requestID, let value):
      return GuestReply(result: value, roundTripMs: watch.ms)
    case .failure(Self.requestID, let error):
      throw error
    default:
      throw MoonpoolError(.internal, "the agent answered \(method) with something that is not its reply")
    }
  }

  func freeze(timeoutMs: Int) async throws { _ = try await call("fs.freeze", [:], timeoutMs: timeoutMs) }
  func thaw(timeoutMs: Int) async throws { _ = try await call("fs.thaw", [:], timeoutMs: timeoutMs) }

  /// Issues `mem.compact` and swallows any failure: compaction is advisory (SPEC §6), so a guest that
  /// does not support it, or a VM that went away mid-call, must never surface as an error here.
  func compact(timeoutMs: Int) async { _ = try? await call("mem.compact", [:], timeoutMs: timeoutMs) }

  func shutdown(timeoutMs: Int) async throws {
    // The agent may power off before its reply leaves the guest. A lost connection is success here.
    do { _ = try await call("shutdown", [:], timeoutMs: timeoutMs) } catch let error as MoonpoolError
    where error.code == .unavailable {}
  }

  func handshake(_ handshake: GuestWire.Handshake, timeoutMs: Int) async throws {
    let reply = try await call("handshake", try JSONValue(encoding: handshake), timeoutMs: timeoutMs)
    // The agent echoes the generation it now runs as (SPEC §4.4, step 6).
    if let generation = reply.result["generation"]?.intValue, generation != Int64(handshake.generation) {
      throw MoonpoolError(.internal, "the agent answered the handshake with generation \(generation), expected \(handshake.generation)")
    }
  }

  func exec(_ request: ExecRequest) async throws -> any ExecSession {
    guard !request.argv.isEmpty else { throw MoonpoolError(.invalid, "argv is empty") }
    var request = request
    // To the agent, a cap of 0 means no cap. Say so the same way on both sides.
    if let cap = request.outputCapBytes, cap <= 0 { request.outputCapBytes = nil }
    let params = try JSONValue(encoding: request)
    guard try WireJSON.encode(params).count < WireLimits.maxPayload - 256 else {
      throw MoonpoolError(.invalid, "the exec request does not fit in one frame", hint: "pass large inputs with copy.in or stdin")
    }
    let watch = Stopwatch()
    let channel = try await open("exec.start", params, timeoutMs: 30_000)
    return FramedExecSession(channel: channel, request: request, started: watch)
  }

  func copyIn(path: String, mode: UInt16, size: UInt64, source: @Sendable () async throws -> Data?, timeoutMs: Int) async throws -> GuestReply {
    let watch = Stopwatch()
    let params = try JSONValue(encoding: GuestWire.CopyIn(path: path, mode: mode, size: size))
    let channel = try await open("copy.in", params, timeoutMs: timeoutMs)
    defer { channel.close() }
    var sent: UInt64 = 0
    do {
      while let chunk = try await source() {
        sent += UInt64(chunk.count)
        guard sent <= size else {
          throw MoonpoolError(.invalid, "the source holds more than the \(size) bytes announced")
        }
        var offset = chunk.startIndex
        while offset < chunk.endIndex {
          let end = min(chunk.endIndex, offset + WireLimits.maxPayload)
          try await channel.send(Frame(type: .data, payload: chunk[offset..<end]))
          offset = end
        }
      }
    } catch let error as MoonpoolError where error.code == .unavailable {
      // The agent may have refused the path and closed. Its error frame says why.
      if case .failure(Self.requestID, let refusal)? = try? await channel.receiveMessage(timeoutMs: 1000) { throw refusal }
      throw error
    }
    guard sent == size else {
      throw MoonpoolError(.invalid, "the source ended after \(sent) of the \(size) bytes announced")
    }
    switch try await channel.receiveMessage(timeoutMs: timeoutMs) {
    case .result(Self.requestID, let value):
      if let bytes = value["bytes"]?.intValue, bytes != Int64(size) {
        throw MoonpoolError(.internal, "the agent wrote \(bytes) bytes of the \(size) sent")
      }
      return GuestReply(result: value, roundTripMs: watch.ms)
    case .failure(Self.requestID, let error):
      throw error
    default:
      throw MoonpoolError(.internal, "the agent answered copy.in with something that is not its reply")
    }
  }

  func copyOut(path: String, maxBytes: UInt64, sink: @Sendable (Data) async throws -> Void) async throws -> (bytes: UInt64, guestMs: Double?, roundTripMs: Double) {
    let done = try await stream(
      "copy.out", try JSONValue(encoding: GuestWire.CopyOut(path: path)), maxBytes: maxBytes, sink: sink)
    return (done.bytes, done.result["ms"]?.doubleValue, done.roundTripMs)
  }

  func stream(_ method: String, _ params: JSONValue, maxBytes: UInt64, sink: @Sendable (Data) async throws -> Void) async throws -> (result: JSONValue, bytes: UInt64, roundTripMs: Double) {
    let watch = Stopwatch()
    let channel = try await open(method, params, timeoutMs: 30_000)
    defer { channel.close() }
    var received: UInt64 = 0
    var result: JSONValue = .null
    while true {
      guard let frame = try await channel.receive(timeoutMs: 60_000) else {
        throw MoonpoolError(.unavailable, "the agent closed the connection before the end of \(method), after \(received) bytes")
      }
      switch frame.type {
      case .data:
        received += UInt64(frame.payload.count)
        guard received <= maxBytes else {
          throw MoonpoolError(
            .invalid, "\(method) sent more than the \(maxBytes) byte limit", hint: "raise maxBytes if the file is expected to be this large")
        }
        try await sink(frame.payload)
      case .json:
        switch try WireMessage(frame: frame) {
        case .result(Self.requestID, let value):
          result = value
        case .failure(Self.requestID, let error):
          throw error
        case .event("end", let body):
          // The agent ends a stream it could not finish with the reason in the end event.
          if let failure = body["error"], !failure.isNull {
            let reason = (try? failure.decode(MoonpoolError.self)) ?? MoonpoolError(.internal, "the agent gave no reason")
            throw MoonpoolError(
              reason.code, "\(method) stopped after \(received) bytes: \(reason.message)", hint: "what arrived is incomplete and must not be used")
          }
          guard let claimed = body["bytes"]?.intValue, claimed >= 0 else {
            throw MoonpoolError(.internal, "the agent's end event has no byte count")
          }
          guard UInt64(claimed) == received else {
            throw MoonpoolError(.internal, "the agent says it sent \(claimed) bytes and \(received) arrived")
          }
          if result["ms"] == nil, let ms = body["ms"], case .object(var fields) = result.isNull ? JSONValue.object([:]) : result {
            fields["ms"] = ms
            result = .object(fields)
          }
          return (result, received, watch.ms)
        default:
          throw MoonpoolError(.internal, "unexpected message from the agent during \(method)")
        }
      case .stdin, .stdout, .stderr:
        throw MoonpoolError(.internal, "unexpected frame type \(frame.type.rawValue) from the agent during \(method)")
      }
    }
  }
}

extension FramedGuestAgent {
  func upload(_ method: String, _ params: JSONValue, source: @Sendable () async throws -> Data?, timeoutMs: Int) async throws -> (reply: GuestReply, bytes: UInt64) {
    let watch = Stopwatch()
    let channel = try await open(method, params, timeoutMs: timeoutMs)
    defer { channel.close() }
    // The agent may refuse the stream at its first bytes, or never read it at all. The reply is awaited
    // while the bytes are sent, and its deadline closes the channel, which also unblocks a stuck send.
    let answered = Locked(false)
    let reader = Task { () throws -> WireMessage in
      do {
        let message = try await channel.receiveMessage(timeoutMs: timeoutMs)
        answered.withLock { $0 = true }
        return message
      } catch {
        answered.withLock { $0 = true }
        channel.close()
        throw error
      }
    }
    defer { reader.cancel() }

    var sent: UInt64 = 0
    var complete = false
    var sendError: (any Error)?
    do {
      sending: while let chunk = try await source() {
        var offset = chunk.startIndex
        while offset < chunk.endIndex {
          if answered.withLock({ $0 }) { break sending }
          let end = min(chunk.endIndex, offset + WireLimits.maxPayload)
          try await channel.send(Frame(type: .data, payload: chunk[offset..<end]))
          sent += UInt64(end - offset)
          offset = end
        }
      }
      if !answered.withLock({ $0 }) {
        try await channel.send(Frame(type: .data))
        complete = true
      }
    } catch let error as MoonpoolError where error.code == .unavailable {
      sendError = error  // the agent hung up, or the deadline closed the channel; the reader knows which
    } catch {
      channel.close()
      throw error
    }

    let message: WireMessage
    do { message = try await reader.value } catch let error as MoonpoolError where error.code == .timeout {
      throw MoonpoolError(
        .timeout, "the agent did not answer \(method) within \(timeoutMs) ms (\(sent) bytes sent); the connection was dropped",
        hint: "treat the VM as suspect")
    } catch {
      throw sendError ?? error
    }
    switch message {
    case .failure(Self.requestID, let error):
      throw error
    case .result(Self.requestID, let value) where complete:
      return (GuestReply(result: value, roundTripMs: watch.ms), sent)
    case .result:
      throw MoonpoolError(.internal, "the agent answered \(method) before the stream ended, after \(sent) bytes")
    default:
      throw MoonpoolError(.internal, "the agent answered \(method) with something that is not its reply")
    }
  }
}

/// An exec over one §3.5 connection.
final class FramedExecSession: ExecSession, @unchecked Sendable {
  private let channel: FrameChannel
  private let request: ExecRequest
  private let started: Stopwatch
  private struct Progress {
    var stdout: UInt64 = 0
    var stderr: UInt64 = 0
    var finished = false
    var acked = false
    var nextID: UInt64 = 3
  }
  private let progress = Locked(Progress())
  /// The helper's own watchdog: the agent enforces `timeoutMs`, and this catches an agent that does not.
  private static let graceMs = 5_000

  init(channel: FrameChannel, request: ExecRequest, started: Stopwatch) {
    self.channel = channel
    self.request = request
    self.started = started
  }

  deinit { channel.close() }

  func next() async throws -> ExecEvent {
    do {
      return try await nextUnchecked()
    } catch {
      progress.withLock { $0.finished = true }
      channel.close()
      throw error
    }
  }

  private func nextUnchecked() async throws -> ExecEvent {
    while true {
      guard !progress.withLock({ $0.finished }) else {
        throw MoonpoolError(.invalid, "this exec has ended")
      }
      var wait: Int?
      if let timeout = request.timeoutMs {
        let left = Double(timeout + Self.graceMs) - started.ms
        guard left > 0 else { throw watchdogError(timeout) }
        wait = Int(left.rounded(.up))
      }
      let received: Frame?
      do {
        received = try await channel.receive(timeoutMs: wait)
      } catch let error as MoonpoolError where error.code == .timeout {
        throw watchdogError(request.timeoutMs ?? 0)
      }
      guard let frame = received else {
        throw MoonpoolError(.unavailable, "the agent closed the connection before the exec's exit event")
      }
      switch frame.type {
      case .stdout, .stderr:
        let total = progress.withLock { progress -> UInt64 in
          if frame.type == .stdout {
            progress.stdout += UInt64(frame.payload.count)
            return progress.stdout
          }
          progress.stderr += UInt64(frame.payload.count)
          return progress.stderr
        }
        if let cap = request.outputCapBytes, total > UInt64(max(0, cap)) {
          throw MoonpoolError(.internal, "the agent sent more than outputCapBytes (\(cap)) on one stream")
        }
        if frame.payload.isEmpty { continue }
        return frame.type == .stdout ? .stdout(frame.payload) : .stderr(frame.payload)
      case .json:
        switch try WireMessage(frame: frame) {
        case .failure(2, let error):
          throw error
        case .result(2, _):
          let first = progress.withLock { progress -> Bool in
            defer { progress.acked = true }
            return !progress.acked
          }
          if first { return .started }
        case .result, .failure:
          continue  // the reply to a signal or resize
        case .event("exit", let body):
          return .exit(try checkedExit(body))
        default:
          throw MoonpoolError(.internal, "unexpected message from the agent during an exec")
        }
      case .stdin, .data:
        throw MoonpoolError(.internal, "unexpected frame type \(frame.type.rawValue) from the agent during an exec")
      }
    }
  }

  private func watchdogError(_ timeout: Int) -> MoonpoolError {
    MoonpoolError(
      .timeout, "the exec did not end \(Self.graceMs) ms after its \(timeout) ms timeout; the connection was dropped",
      hint: "the agent should have killed it; treat the VM as suspect")
  }

  /// The exit event, with its byte counts checked against the bytes that arrived (SPEC §10, risk 6).
  private func checkedExit(_ body: JSONValue) throws -> ExitStatus {
    var status: ExitStatus
    do { status = try body.decode(ExitStatus.self) } catch {
      throw MoonpoolError(.internal, "the agent's exit event is malformed: \(error)")
    }
    let arrived = progress.withLock { progress -> StreamBytes in
      progress.finished = true
      return StreamBytes(stdout: progress.stdout, stderr: progress.stderr)
    }
    channel.close()
    var truncated = StreamBytes()
    for (name, claimed, got, path) in [
      ("stdout", status.bytes.stdout, arrived.stdout, \StreamBytes.stdout),
      ("stderr", status.bytes.stderr, arrived.stderr, \StreamBytes.stderr),
    ] {
      if claimed == got { continue }
      // Fewer bytes than the process wrote is only legitimate when the cap cut the stream exactly there.
      guard let cap = request.outputCapBytes, got == UInt64(max(0, cap)), claimed > got else {
        throw MoonpoolError(
          .internal, "output was lost: the agent counted \(claimed) \(name) bytes and \(got) arrived",
          hint: "run it again; if it repeats, the agent or the vsock path is dropping data")
      }
      truncated[keyPath: path] = claimed - got
    }
    status.truncated = truncated == StreamBytes() ? nil : truncated
    status.ms = nil
    status.exec = nil
    status.outputRef = nil
    return status
  }

  func write(_ data: Data) async throws {
    var offset = data.startIndex
    while offset < data.endIndex {
      let end = min(data.endIndex, offset + WireLimits.maxPayload)
      try await channel.send(Frame(type: .stdin, payload: data[offset..<end]))
      offset = end
    }
  }

  func closeStdin() async throws {
    try await channel.send(Frame(type: .stdin))
  }

  private func control(_ method: String, _ params: JSONValue) async throws {
    let id = progress.withLock { progress -> UInt64 in
      defer { progress.nextID += 1 }
      return progress.nextID
    }
    try await channel.send(.request(id: id, method: method, params: params))
  }

  func signal(_ signal: Int32) async throws {
    try await control("exec.signal", ["signal": .int(Int64(signal))])
  }

  func resize(cols: Int, rows: Int) async throws {
    try await control("exec.resize", ["cols": .int(Int64(cols)), "rows": .int(Int64(rows))])
  }

  func abort() {
    progress.withLock { $0.finished = true }
    channel.close()
  }
}
