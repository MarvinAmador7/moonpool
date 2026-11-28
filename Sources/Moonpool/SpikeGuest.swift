import Foundation

/// The stand-in guest of `spikes/guest-init/init.c`: one text line per connection on vsock port 5000.
///
/// It exists so the VM lifecycle can be exercised before the Rust agent ships. A kernel bundle selects it
/// with `{"agent": "spike-line"}` in its `meta.json`. It has no framing, no byte counts and no isolation:
/// stdout and stderr arrive merged, and the exit code is a trailer the shell prints. Delete it with the spike.
struct SpikeLineAgent: GuestAgent {
  let transport: GuestTransport

  /// One request: connect, send a line (and optionally a body), read to the end.
  private func request(_ line: String, body: Data? = nil, timeoutMs: Int) async throws -> Data {
    guard line.utf8.count < 4000, !line.contains("\n") else {
      throw MoonpoolError(.invalid, "the stand-in guest takes one line of at most 4000 bytes")
    }
    let pipe = RawPipe(fd: try await transport.connect())
    defer { pipe.close() }
    try await pipe.write(Data((line + "\n").utf8))
    if let body {
      try await pipe.write(body)
      pipe.shutdownWrite()
    }
    var out = Data()
    let deadline = Stopwatch()
    while let chunk = try await pipe.read(timeoutMs: max(1, timeoutMs - Int(deadline.ms))) {
      out.append(chunk)
      guard out.count <= 64 << 20 else { throw MoonpoolError(.invalid, "the stand-in guest sent more than 64 MiB") }
    }
    return out
  }

  private func text(_ line: String, timeoutMs: Int) async throws -> String {
    String(decoding: try await request(line, timeoutMs: timeoutMs), as: UTF8.self)
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static func quote(_ word: String) -> String {
    "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }

  func hello(timeoutMs: Int) async throws -> GuestWire.HelloResult {
    guard try await text("P", timeoutMs: timeoutMs) == "pong" else {
      throw MoonpoolError(.unavailable, "the stand-in guest did not answer the ping")
    }
    return GuestWire.HelloResult(agent: "spike-init", protocol: 0)
  }

  func call(_ method: String, _ params: JSONValue, timeoutMs: Int) async throws -> GuestReply {
    let watch = Stopwatch()
    switch method {
    case "ping":
      _ = try await hello(timeoutMs: timeoutMs)
      return GuestReply(result: [:], roundTripMs: watch.ms)
    case "stats":
      let meminfo = try await text("X cat /proc/meminfo", timeoutMs: timeoutMs)
      var fields: [String: JSONValue] = [:]
      for line in meminfo.split(separator: "\n").prefix(64) {
        let parts = line.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2, let value = Int64(parts[1]) else { continue }
        if parts[0] == "MemAvailable:" { fields["memAvailableKb"] = .int(value) }
        if parts[0] == "MemTotal:" { fields["memTotalKb"] = .int(value) }
      }
      return GuestReply(result: .object(fields), roundTripMs: watch.ms)
    default:
      throw MoonpoolError(
        .unsupported, "\(method) needs the Moonpool agent; this VM boots the stand-in guest",
        hint: "install a kernel bundle whose initramfs carries moonpool-agent")
    }
  }

  func freeze(timeoutMs: Int) async throws { _ = try await request("X sync", timeoutMs: timeoutMs) }
  func thaw(timeoutMs: Int) async throws {}
  func shutdown(timeoutMs: Int) async throws { _ = try await request("X sync", timeoutMs: timeoutMs) }

  func handshake(_ handshake: GuestWire.Handshake, timeoutMs: Int) async throws {
    guard let entropy = Data(base64Encoded: handshake.entropy) else {
      throw MoonpoolError(.internal, "the handshake entropy is not base64")
    }
    let hex = entropy.map { String(format: "%02x", $0) }.joined()
    let reseed = try await text("E \(hex)", timeoutMs: timeoutMs)
    guard reseed == "add=0(0) reseed=0(0)" else {
      throw MoonpoolError(.internal, "the guest could not reseed its random generator: \(reseed.prefix(100))")
    }
    let clock = try await text("T \(handshake.wallClock / 1000)", timeoutMs: timeoutMs)
    guard clock == "ok" else { throw MoonpoolError(.internal, "the guest could not set its clock") }
  }

  static let trailerMark = "\u{1e}__MPX"

  func exec(_ request: ExecRequest) async throws -> any ExecSession {
    guard !request.argv.isEmpty else { throw MoonpoolError(.invalid, "argv is empty") }
    var command = request.argv.map(Self.quote).joined(separator: " ")
    if let env = request.env {
      command = env.sorted { $0.key < $1.key }.map { "\($0.key)=\(Self.quote($0.value))" }.joined(separator: " ") + " " + command
    }
    if let cwd = request.cwd { command = "cd \(Self.quote(cwd)) && " + command }
    // The trailer carries the exit code, because the stand-in has no other way to report it.
    let line = "X ( \(command) ); printf '\\036__MPX%d\\n' $?"
    guard line.utf8.count < 4000, !line.contains("\n") else {
      throw MoonpoolError(.invalid, "the stand-in guest takes one command line of at most 4000 bytes")
    }
    let pipe = RawPipe(fd: try await transport.connect())
    try await pipe.write(Data((line + "\n").utf8))
    return SpikeExecSession(pipe: pipe, timeoutMs: request.timeoutMs)
  }

  func copyIn(path: String, mode: UInt16, size: UInt64, source: @Sendable () async throws -> Data?, timeoutMs: Int) async throws -> GuestReply {
    let watch = Stopwatch()
    let pipe = RawPipe(fd: try await transport.connect())
    defer { pipe.close() }
    let quoted = Self.quote(path)
    try await pipe.write(Data("X cat > \(quoted) && chmod \(String(mode & 0o7777, radix: 8)) \(quoted) && wc -c < \(quoted)\n".utf8))
    var sent: UInt64 = 0
    while let chunk = try await source() {
      sent += UInt64(chunk.count)
      try await pipe.write(chunk)
    }
    guard sent == size else { throw MoonpoolError(.invalid, "the source held \(sent) bytes, not the \(size) announced") }
    pipe.shutdownWrite()
    var out = Data()
    while let chunk = try await pipe.read(timeoutMs: timeoutMs), out.count < 4096 { out.append(chunk) }
    let answer = String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    guard UInt64(answer) == size else {
      throw MoonpoolError(.internal, "the guest wrote \(answer.prefix(80)) instead of \(size) bytes")
    }
    return GuestReply(result: ["bytes": .int(Int64(size))], roundTripMs: watch.ms)
  }

  func copyOut(path: String, maxBytes: UInt64, sink: @Sendable (Data) async throws -> Void) async throws -> (bytes: UInt64, guestMs: Double?, roundTripMs: Double) {
    let watch = Stopwatch()
    let pipe = RawPipe(fd: try await transport.connect())
    defer { pipe.close() }
    try await pipe.write(Data("X cat \(Self.quote(path))\n".utf8))
    var received: UInt64 = 0
    while let chunk = try await pipe.read(timeoutMs: 60_000) {
      received += UInt64(chunk.count)
      guard received <= maxBytes else { throw MoonpoolError(.invalid, "copy.out sent more than the \(maxBytes) byte limit") }
      try await sink(chunk)
    }
    return (received, nil, watch.ms)
  }

  func stream(_ method: String, _ params: JSONValue, maxBytes: UInt64, sink: @Sendable (Data) async throws -> Void) async throws -> (result: JSONValue, bytes: UInt64, roundTripMs: Double) {
    _ = try await call(method, params, timeoutMs: 0)
    throw MoonpoolError(.unsupported, "\(method) needs the Moonpool agent")
  }

  func upload(_ method: String, _ params: JSONValue, source: @Sendable () async throws -> Data?, timeoutMs: Int) async throws -> (reply: GuestReply, bytes: UInt64) {
    throw MoonpoolError(.unsupported, "\(method) needs the Moonpool agent")
  }
}

/// A byte stream over a descriptor, with blocking I/O kept off the caller's executor.
final class RawPipe: @unchecked Sendable {
  private let fd: Int32
  private let closed = Locked(false)
  private let readQueue = DispatchQueue(label: "moonpool.raw.read")
  private let writeQueue = DispatchQueue(label: "moonpool.raw.write")

  init(fd: Int32) {
    self.fd = fd
    var on: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
  }

  deinit { Darwin.close(fd) }

  func close() {
    let wasClosed = closed.withLock { flag -> Bool in
      defer { flag = true }
      return flag
    }
    if !wasClosed { _ = shutdown(fd, SHUT_RDWR) }
  }

  func shutdownWrite() { _ = shutdown(fd, SHUT_WR) }

  /// The next bytes, or `nil` at the end of the stream.
  func read(timeoutMs: Int?) async throws -> Data? {
    let fd = fd
    return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data?, any Error>) in
      readQueue.async {
        if let timeoutMs {
          var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
          var ready: Int32
          repeat { ready = poll(&descriptor, 1, Int32(clamping: timeoutMs)) } while ready < 0 && errno == EINTR
          if ready == 0 {
            continuation.resume(throwing: MoonpoolError(.timeout, "the guest sent nothing for \(timeoutMs) ms"))
            return
          }
        }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var count: Int
        repeat { count = Darwin.read(fd, &buffer, buffer.count) } while count < 0 && errno == EINTR
        if count > 0 {
          continuation.resume(returning: Data(buffer[0..<count]))
        } else if count == 0 {
          continuation.resume(returning: nil)
        } else {
          continuation.resume(throwing: MoonpoolError(.unavailable, "read failed: \(String(cString: strerror(errno)))"))
        }
      }
    }
  }

  func write(_ data: Data) async throws {
    let fd = fd
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
      writeQueue.async {
        do {
          try HostFile.writeAll(fd: fd, data)
          continuation.resume()
        } catch {
          continuation.resume(throwing: MoonpoolError(.unavailable, "\(error)"))
        }
      }
    }
  }
}

/// An exec on the stand-in guest: merged output on stdout, exit code from the trailer.
final class SpikeExecSession: ExecSession, @unchecked Sendable {
  private let pipe: RawPipe
  private let timeoutMs: Int?
  private let started = Stopwatch()
  private struct Progress {
    var held = Data()
    var delivered: UInt64 = 0
    var ended = false
    var finished = false
    var announced = false
  }
  private let progress = Locked(Progress())
  /// The trailer is at most this long: the mark, an exit code and a newline.
  private static let holdBack = 16

  init(pipe: RawPipe, timeoutMs: Int?) {
    self.pipe = pipe
    self.timeoutMs = timeoutMs
  }

  deinit { pipe.close() }

  func next() async throws -> ExecEvent {
    while true {
      guard !progress.withLock({ $0.finished }) else { throw MoonpoolError(.invalid, "this exec has ended") }
      let first = progress.withLock { progress -> Bool in
        defer { progress.announced = true }
        return !progress.announced
      }
      if first { return .started }
      if progress.withLock({ $0.ended }) { return try finish() }
      var wait: Int?
      if let timeoutMs {
        let left = Double(timeoutMs) - started.ms
        guard left > 0 else {
          abort()
          return .exit(ExitStatus(code: nil, signal: "SIGKILL", timedOut: true, bytes: .init(stdout: progress.withLock { $0.delivered })))
        }
        wait = Int(left.rounded(.up))
      }
      let chunk: Data?
      do { chunk = try await pipe.read(timeoutMs: wait) } catch let error as MoonpoolError where error.code == .timeout {
        continue  // the loop turns the deadline into a timed-out exit
      }
      guard let chunk else {
        progress.withLock { $0.ended = true }
        pipe.close()
        continue
      }
      let out = progress.withLock { progress -> Data in
        progress.held.append(chunk)
        let release = max(0, progress.held.count - Self.holdBack)
        let out = Data(progress.held.prefix(release))
        progress.held = Data(progress.held.dropFirst(release))
        progress.delivered += UInt64(out.count)
        return out
      }
      if !out.isEmpty { return .stdout(out) }
    }
  }

  /// At the end of the stream, what was held back ends with the trailer, if the shell got to print it.
  private func finish() throws -> ExecEvent {
    try progress.withLock { progress in
      let mark = Data(SpikeLineAgent.trailerMark.utf8)
      guard let range = progress.held.range(of: mark, options: .backwards),
        let code = Int32(String(decoding: progress.held[range.upperBound...], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
      else {
        progress.finished = true
        throw MoonpoolError(.unavailable, "the guest closed the connection before the command reported its exit code")
      }
      let rest = Data(progress.held[..<range.lowerBound])
      if !rest.isEmpty {
        // Deliver the last bytes first; the exit follows on the next call.
        progress.held = Data(progress.held[range.lowerBound...])
        progress.delivered += UInt64(rest.count)
        return .stdout(rest)
      }
      progress.finished = true
      return .exit(ExitStatus(code: code, bytes: .init(stdout: progress.delivered)))
    }
  }

  func write(_ data: Data) async throws { try await pipe.write(data) }
  func closeStdin() async throws { pipe.shutdownWrite() }
  func signal(_ signal: Int32) async throws {
    throw MoonpoolError(.unsupported, "the stand-in guest cannot signal a process")
  }
  func resize(cols: Int, rows: Int) async throws {
    throw MoonpoolError(.unsupported, "the stand-in guest has no terminal")
  }
  func abort() {
    progress.withLock { $0.finished = true }
    pipe.close()
  }
}
