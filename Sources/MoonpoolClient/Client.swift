import Foundation
@_exported import MoonpoolWire

/// A blocking client for the helper's socket (SPEC §3.2).
///
/// One `MoonpoolClient` is one control connection: one request at a time, answered in order. Each exec and
/// each copy opens a connection of its own, so they can run side by side. Calls block the calling thread;
/// keep them off the main thread and off Swift's cooperative pool when they may take long.
public final class MoonpoolClient: @unchecked Sendable {
  public struct Options: Sendable {
    /// The store. `nil` means `$MOONPOOL_HOME`, else `~/.moonpool`.
    public var home: URL?
    /// Reported to the helper in `hello`.
    public var sdk = "moonpool-swift/\(MoonpoolVersion.current)"
    /// Ask for `vm.state` and `vm.lost` events on the control connection.
    public var events = false
    /// The helper to start when nothing answers on the socket. `nil` looks for `moonpoold` next to this
    /// executable, then at `$MOONPOOL_HELPER`. Set `startHelper` to false to never start one.
    public var helperPath: String?
    public var startHelper = true
    /// Extra arguments for a helper this client starts.
    public var helperArguments: [String] = []

    public init() {}
  }

  public let home: URL
  public let socketPath: String
  public let hello: SocketWire.HelloResult
  private let options: Options
  private let channel: FrameChannel
  private let lock = NSLock()
  private var nextID: UInt64 = 2
  private var pendingEvents: [(name: String, body: JSONValue)] = []

  public static func defaultHome() -> URL {
    if let path = ProcessInfo.processInfo.environment["MOONPOOL_HOME"], !path.isEmpty { return URL(fileURLWithPath: path) }
    return URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".moonpool", isDirectory: true)
  }

  /// Connects to the helper, starting it first if it is not running.
  public init(_ options: Options = Options()) throws {
    self.options = options
    home = (options.home ?? Self.defaultHome()).standardizedFileURL
    socketPath = home.appendingPathComponent("run/moonpool.sock").path
    do {
      (channel, hello) = try Self.open(socketPath: socketPath, sdk: options.sdk, events: options.events)
    } catch let error as WireError where error.code == .unavailable && options.startHelper {
      try Self.spawnHelper(home: home, options: options, because: error)
      let deadline = Stopwatch()
      var last: any Error = error
      var connected: (FrameChannel, SocketWire.HelloResult)?
      while connected == nil, deadline.ms < 10_000 {
        do { connected = try Self.open(socketPath: socketPath, sdk: options.sdk, events: options.events) } catch {
          last = error
          usleep(20_000)
        }
      }
      guard let connected else {
        throw WireError(
          .unavailable, "started moonpoold but it did not answer on \(socketPath): \(last)",
          hint: "see \(home.path)/run/moonpoold.log")
      }
      (channel, hello) = connected
    }
  }

  deinit { channel.close() }

  public func close() { channel.close() }

  /// Opens a connection and exchanges `hello`.
  static func open(socketPath: String, sdk: String, events: Bool) throws -> (FrameChannel, SocketWire.HelloResult) {
    let channel = FrameChannel(fd: try UnixSocket.connect(path: socketPath), label: "client")
    do {
      let params = SocketWire.HelloParams(sdk: sdk, events: events ? true : nil)
      try channel.writeMessage(.request(id: 1, method: "hello", params: try JSONValue(encoding: params)))
      guard let frame = try channel.readFrame(timeoutMs: 10_000) else {
        throw WireError(.unavailable, "the helper closed the connection during hello")
      }
      switch try WireMessage(frame: frame) {
      case .result(1, let value):
        return (channel, try value.decode(SocketWire.HelloResult.self))
      case .failure(1, let error):
        throw error
      default:
        throw WireError(.internal, "the helper did not answer hello")
      }
    } catch {
      channel.close()
      throw error
    }
  }

  private func stream() throws -> FrameChannel {
    try Self.open(socketPath: socketPath, sdk: options.sdk, events: false).0
  }

  // MARK: Starting the helper

  static func helperPath(_ options: Options) -> String? {
    if let path = options.helperPath { return path }
    let sibling = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0])
      .resolvingSymlinksInPath().deletingLastPathComponent().appendingPathComponent("moonpoold").path
    if FileManager.default.isExecutableFile(atPath: sibling) { return sibling }
    if let path = ProcessInfo.processInfo.environment["MOONPOOL_HELPER"], !path.isEmpty { return path }
    return nil
  }

  /// Starts `moonpoold` in its own session, with its output in `<home>/run/moonpoold.log`.
  static func spawnHelper(home: URL, options: Options, because error: WireError) throws {
    guard let helper = helperPath(options) else {
      throw WireError(
        .unavailable, "no helper is serving \(home.path) and no moonpoold binary was found to start one (\(error.message))",
        hint: "start moonpoold --home \(home.path), or set MOONPOOL_HELPER to its path")
    }
    let run = home.appendingPathComponent("run", isDirectory: true)
    try? FileManager.default.createDirectory(at: run, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
    posix_spawn_file_actions_addopen(&actions, 1, run.appendingPathComponent("moonpoold.log").path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
    posix_spawn_file_actions_adddup2(&actions, 1, 2)
    var attributes: posix_spawnattr_t?
    posix_spawnattr_init(&attributes)
    defer { posix_spawnattr_destroy(&attributes) }
    // Its own session: a Ctrl-C in the client's terminal must not reach the helper and its VMs.
    posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
    let arguments = [helper, "--home", home.path] + options.helperArguments
    var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) }
    argv.append(nil)
    defer { for pointer in argv { free(pointer) } }
    var pid: pid_t = 0
    let status = posix_spawn(&pid, helper, &actions, &attributes, argv, environ)
    guard status == 0 else {
      throw WireError(.unavailable, "cannot start \(helper): \(String(cString: strerror(status)))")
    }
  }

  // MARK: Control connection

  /// One request and its result. Events that arrive in between are kept for `nextEvent`.
  @discardableResult
  public func call(_ method: String, _ params: JSONValue = [:]) throws -> JSONValue {
    lock.lock()
    defer { lock.unlock() }
    let id = nextID
    nextID += 1
    try channel.writeMessage(.request(id: id, method: method, params: params))
    while true {
      guard let frame = try channel.readFrame() else {
        throw WireError(.unavailable, "the helper closed the connection", hint: "it may have exited; connect again")
      }
      switch try WireMessage(frame: frame) {
      case .result(id, let value): return value
      case .failure(id, let error): throw error
      case .event(let name, let body): pendingEvents.append((name, body))
      default: continue
      }
    }
  }

  public func call<T: Decodable>(_ method: String, _ params: JSONValue = [:], as type: T.Type) throws -> T {
    try call(method, params).decode(type)
  }

  /// The next event, waiting up to `timeoutMs` (`nil` waits forever). Returns `nil` on a timeout.
  public func nextEvent(timeoutMs: Int? = nil) throws -> (name: String, body: JSONValue)? {
    lock.lock()
    defer { lock.unlock() }
    if !pendingEvents.isEmpty { return pendingEvents.removeFirst() }
    while true {
      let frame: Frame?
      do { frame = try channel.readFrame(timeoutMs: timeoutMs) } catch let error as WireError where error.code == .timeout {
        return nil
      }
      guard let frame else { throw WireError(.unavailable, "the helper closed the connection") }
      if case .event(let name, let body) = try WireMessage(frame: frame) { return (name, body) }
    }
  }

  // MARK: Exec

  /// Starts a process in a VM, on a connection of its own.
  ///
  /// With `keepOutput`, the helper also keeps both streams on the host (up to `outputCapBytes` each) and
  /// the exit status names them in `outputRef`, for `output(ref:)`.
  public func exec(vm: String, _ request: ExecRequest, keepOutput: Bool = false, idemKey: String? = nil) throws -> ClientExec {
    guard case .object(var params) = try JSONValue(encoding: request) else { throw WireError(.internal, "exec request") }
    params["vm"] = .string(vm)
    if keepOutput { params["keepOutput"] = true }
    if let idemKey { params["idemKey"] = .string(idemKey) }
    let channel = try stream()
    do {
      try channel.writeMessage(.request(id: 2, method: "exec.start", params: .object(params)))
    } catch {
      channel.close()
      throw error
    }
    return ClientExec(channel: channel)
  }

  /// Runs a process to its end and collects its output.
  public func run(vm: String, _ request: ExecRequest) throws -> (stdout: Data, stderr: Data, status: ExitStatus) {
    let exec = try exec(vm: vm, request)
    defer { exec.close() }
    var stdout = Data()
    var stderr = Data()
    while true {
      switch try exec.next() {
      case .started: continue
      case .stdout(let data): stdout.append(data)
      case .stderr(let data): stderr.append(data)
      case .exit(let status): return (stdout, stderr, status)
      }
    }
  }

  // MARK: Copy

  /// Sends `size` bytes read from `source` to `path` in the guest.
  @discardableResult
  public func copyIn(vm: String, to path: String, mode: UInt16 = 0o644, size: UInt64, source: () throws -> Data?) throws -> JSONValue {
    let channel = try stream()
    defer { channel.close() }
    try channel.writeMessage(
      .request(id: 2, method: "copy.in", params: ["vm": .string(vm), "path": .string(path), "mode": .int(Int64(mode)), "size": .int(Int64(size))]))
    var sent: UInt64 = 0
    do {
      while let chunk = try source() {
        sent += UInt64(chunk.count)
        guard sent <= size else { throw WireError(.invalid, "the source holds more than the \(size) bytes announced") }
        var offset = chunk.startIndex
        while offset < chunk.endIndex {
          let end = min(chunk.endIndex, offset + WireLimits.maxPayload)
          try channel.writeFrame(Frame(type: .data, payload: chunk[offset..<end]))
          offset = end
        }
      }
    } catch let error as WireError where error.code == .unavailable {
      // The helper may have refused and closed; its reply says why.
      if let frame = try? channel.readFrame(timeoutMs: 1000), case .failure(2, let refusal)? = try? WireMessage(frame: frame) { throw refusal }
      throw error
    }
    // Closing the connection here makes the helper abandon the copy.
    guard sent == size else { throw WireError(.invalid, "the source ended after \(sent) of the \(size) bytes announced") }
    return try reply(channel)
  }

  @discardableResult
  public func copyIn(vm: String, file: String, to path: String, mode: UInt16 = 0o644) throws -> JSONValue {
    guard let handle = FileHandle(forReadingAtPath: file) else { throw WireError(.notFound, "cannot read \(file)") }
    defer { try? handle.close() }
    let size = try handle.seekToEnd()
    try handle.seek(toOffset: 0)
    return try copyIn(vm: vm, to: path, mode: mode, size: size) {
      let chunk = try handle.read(upToCount: 512 * 1024) ?? Data()
      return chunk.isEmpty ? nil : chunk
    }
  }

  /// Copies a guest file into a new host file. The file is created here with `O_EXCL | O_NOFOLLOW` and
  /// mode `mode`; an existing path or a symlink is refused and a failed copy removes the file.
  @discardableResult
  public func copyOut(vm: String, _ path: String, to destination: String, mode: mode_t = 0o600, maxBytes: UInt64? = nil) throws -> JSONValue {
    var params: [String: JSONValue] = ["vm": .string(vm), "path": .string(path)]
    if let maxBytes { params["maxBytes"] = .int(Int64(clamping: maxBytes)) }
    return try receive("copy.out", .object(params), to: destination, mode: mode)
  }

  /// `ws.export`: the patch's bytes into a new host file, and the manifest in the result.
  ///
  /// The file is what `verify` takes as `patch`: everything `tx` changed since the workspace's base.
  @discardableResult
  public func export(vm: String, ws: String, tx: TxRef, to destination: String) throws -> JSONValue {
    try receive("ws.export", ["vm": .string(vm), "ws": .string(ws), "tx": tx.json], to: destination, mode: 0o600)
  }

  // MARK: Verification and kept output

  /// Clean-room verification (SPEC §3.4): the patch file is applied to a new VM cloned from the
  /// template, the checks run there, and the VM is destroyed. Blocks until the verdict.
  public func verify(_ request: VerifyRequest) throws -> VerifyResult {
    try call("verify.run", try JSONValue(encoding: request), as: VerifyResult.self)
  }

  /// One page of the output kept under an `outputRef`.
  public func output(ref: String, stream: String = "stdout", offset: UInt64 = 0, limit: Int? = nil, base64: Bool = false) throws -> OutputPage {
    var params: [String: JSONValue] = ["ref": .string(ref), "stream": .string(stream), "offset": .int(Int64(clamping: offset))]
    if let limit { params["limit"] = .int(Int64(limit)) }
    if base64 { params["encoding"] = "base64" }
    return try call("vm.output", .object(params), as: OutputPage.self)
  }

  private func receive(_ method: String, _ params: JSONValue, to destination: String, mode: mode_t) throws -> JSONValue {
    let fd = try HostFile.createExclusive(path: destination, mode: mode)
    defer { Darwin.close(fd) }
    do {
      let channel = try stream()
      defer { channel.close() }
      try channel.writeMessage(.request(id: 2, method: method, params: params))
      var received: Int64 = 0
      while true {
        guard let frame = try channel.readFrame() else { throw WireError(.unavailable, "the helper closed the connection during \(method)") }
        if frame.type == .data {
          received += Int64(frame.payload.count)
          try HostFile.writeAll(fd: fd, frame.payload)
          continue
        }
        switch try WireMessage(frame: frame) {
        case .result(2, let value):
          guard value["bytes"]?.intValue == received else {
            throw WireError(.internal, "the helper reported \(value["bytes"]?.intValue ?? -1) bytes and \(received) arrived")
          }
          return value
        case .failure(2, let error): throw error
        default: throw WireError(.internal, "unexpected message during \(method)")
        }
      }
    } catch {
      unlink(destination)
      throw error
    }
  }

  private func reply(_ channel: FrameChannel) throws -> JSONValue {
    guard let frame = try channel.readFrame() else { throw WireError(.unavailable, "the helper closed the connection before replying") }
    switch try WireMessage(frame: frame) {
    case .result(2, let value): return value
    case .failure(2, let error): throw error
    default: throw WireError(.internal, "unexpected message from the helper")
    }
  }
}

/// A running exec, on its own connection.
public final class ClientExec: @unchecked Sendable {
  public enum Event: Sendable, Equatable {
    /// The process is running. Carries the exec's id, which `exec.signal` on a control connection takes.
    case started(String)
    case stdout(Data)
    case stderr(Data)
    case exit(ExitStatus)
  }

  private let channel: FrameChannel
  private let lock = NSLock()
  private var nextID: UInt64 = 3

  init(channel: FrameChannel) { self.channel = channel }
  deinit { channel.close() }

  /// The next event. Throws the helper's error if the exec could not start or its output was lost.
  public func next() throws -> Event {
    while true {
      guard let frame = try channel.readFrame() else {
        throw WireError(.unavailable, "the helper closed the connection before the exec's exit event")
      }
      switch frame.type {
      case .stdout: return .stdout(frame.payload)
      case .stderr: return .stderr(frame.payload)
      case .json:
        switch try WireMessage(frame: frame) {
        case .result(2, let value): return .started(value["exec"]?.stringValue ?? "")
        case .failure(2, let error): throw error
        case .event("exit", let body): return .exit(try body.decode(ExitStatus.self))
        default: continue  // replies to signal, resize and closeStdin
        }
      case .stdin, .data:
        throw WireError(.internal, "unexpected frame type \(frame.type.rawValue) from the helper")
      }
    }
  }

  public func write(_ data: Data) throws {
    var offset = data.startIndex
    while offset < data.endIndex {
      let end = min(data.endIndex, offset + WireLimits.maxPayload)
      try channel.writeFrame(Frame(type: .stdin, payload: data[offset..<end]))
      offset = end
    }
  }

  /// An empty stdin frame closes the process's stdin.
  public func closeStdin() throws { try channel.writeFrame(Frame(type: .stdin)) }

  private func control(_ method: String, _ params: JSONValue) throws {
    lock.lock()
    let id = nextID
    nextID += 1
    lock.unlock()
    try channel.writeMessage(.request(id: id, method: method, params: params))
  }

  public func signal(_ signal: Int32) throws { try control("exec.signal", ["signal": .int(Int64(signal))]) }
  public func resize(cols: Int, rows: Int) throws { try control("exec.resize", ["cols": .int(Int64(cols)), "rows": .int(Int64(rows))]) }

  /// Drops the connection. The helper kills the process if it is still running.
  public func close() { channel.close() }
}
