import Foundation

/// A small lock-protected box, for state shared between threads that is touched briefly.
public final class Locked<Value>: @unchecked Sendable {
  private let lock = NSLock()
  private var value: Value

  public init(_ value: Value) { self.value = value }

  public func withLock<R>(_ body: (inout Value) throws -> R) rethrows -> R {
    lock.lock()
    defer { lock.unlock() }
    return try body(&value)
  }
}

/// Frames over a stream file descriptor: a Unix socket, or a vsock connection from Virtualization.framework.
///
/// One reader at a time and any number of writers. The peer is treated as hostile: a malformed, oversized or
/// truncated frame throws and the caller closes the channel.
///
/// `close()` shuts the socket down, which wakes a blocked reader or writer. The descriptor itself is released
/// when the channel is deallocated, so a descriptor number is never reused under a thread that still holds it.
public final class FrameChannel: @unchecked Sendable {
  private let fd: Int32
  private let closed = Locked(false)
  private let readLock = NSLock()
  private let writeLock = NSLock()
  private var parser = FrameParser()  // guarded by readLock
  private let readQueue: DispatchQueue
  private let writeQueue: DispatchQueue

  /// Takes ownership of `fd`.
  public init(fd: Int32, label: String = "frames") {
    self.fd = fd
    readQueue = DispatchQueue(label: "moonpool.\(label).read")
    writeQueue = DispatchQueue(label: "moonpool.\(label).write")
    var on: Int32 = 1
    // A write to a closed peer must fail with EPIPE, not kill the process. Not every fd is a socket.
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
  }

  deinit { Darwin.close(fd) }

  public var isClosed: Bool { closed.withLock { $0 } }

  /// Shuts the connection down in both directions. Idempotent.
  public func close() {
    let wasClosed = closed.withLock { flag -> Bool in
      defer { flag = true }
      return flag
    }
    if !wasClosed { _ = shutdown(fd, SHUT_RDWR) }
  }

  // MARK: Blocking

  /// Reads one frame. Returns `nil` when the peer closed between frames.
  /// - Parameter timeoutMs: how long to wait for more bytes before throwing `timeout`; `nil` waits forever.
  public func readFrame(timeoutMs: Int? = nil) throws -> Frame? {
    readLock.lock()
    defer { readLock.unlock() }
    let deadline = timeoutMs.map { DispatchTime.now().uptimeNanoseconds + UInt64(max(0, $0)) * 1_000_000 }
    let capacity = 64 * 1024
    let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
    defer { buffer.deallocate() }
    while true {
      if let frame = try parser.next() { return frame }
      if isClosed { throw WireError(.unavailable, "the connection is closed") }
      if let deadline {
        let now = DispatchTime.now().uptimeNanoseconds
        guard now < deadline else { throw WireError(.timeout, "no frame arrived in \(timeoutMs ?? 0) ms") }
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let wait = Int32(min(UInt64(Int32.max), (deadline - now + 999_999) / 1_000_000))
        let ready = poll(&descriptor, 1, wait)
        if ready < 0 && errno == EINTR { continue }
        if ready == 0 { continue }  // the loop re-checks the deadline
      }
      let count = read(fd, buffer, capacity)
      if count > 0 {
        parser.append(UnsafeRawBufferPointer(start: buffer, count: count))
      } else if count == 0 {
        try parser.finish()
        return nil
      } else if errno != EINTR {
        throw WireError(.unavailable, "read failed: \(String(cString: strerror(errno)))")
      }
    }
  }

  public func writeFrame(_ frame: Frame) throws {
    let bytes = try frame.encoded()
    writeLock.lock()
    defer { writeLock.unlock() }
    try bytes.withUnsafeBytes { raw in
      var offset = 0
      while offset < raw.count {
        if isClosed { throw WireError(.unavailable, "the connection is closed") }
        let count = write(fd, raw.baseAddress! + offset, raw.count - offset)
        if count > 0 {
          offset += count
        } else if count < 0 && errno == EINTR {
          continue
        } else {
          throw WireError(.unavailable, "write failed: \(String(cString: strerror(errno)))")
        }
      }
    }
  }

  /// Writes bytes that are not a frame. Only test fixtures need this, to play a misbehaving peer.
  package func writeRawBytes(_ bytes: [UInt8]) {
    writeLock.lock()
    defer { writeLock.unlock() }
    try? HostFile.writeAll(fd: fd, Data(bytes))
  }

  /// Signals end of input to the peer and keeps the read side open.
  public func shutdownWrite() {
    _ = shutdown(fd, SHUT_WR)
  }

  // MARK: Async

  /// `readFrame` off the caller's executor. Cancelling the task closes the channel.
  public func receive(timeoutMs: Int? = nil) async throws -> Frame? {
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Frame?, any Error>) in
        readQueue.async {
          continuation.resume(with: Result { try self.readFrame(timeoutMs: timeoutMs) })
        }
      }
    } onCancel: {
      self.close()
    }
  }

  /// `writeFrame` off the caller's executor. Returns when the bytes are in the socket buffer, so a slow
  /// reader holds the sender back.
  public func send(_ frame: Frame) async throws {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
      writeQueue.async {
        continuation.resume(with: Result { try self.writeFrame(frame) })
      }
    }
  }

  public func send(_ message: WireMessage) async throws {
    try await send(try message.frame())
  }

  public func writeMessage(_ message: WireMessage) throws {
    try writeFrame(try message.frame())
  }

  /// Reads one frame and requires it to be a JSON message.
  public func receiveMessage(timeoutMs: Int? = nil) async throws -> WireMessage {
    guard let frame = try await receive(timeoutMs: timeoutMs) else {
      throw WireError(.unavailable, "the peer closed the connection before answering")
    }
    return try WireMessage(frame: frame)
  }
}

/// Unix stream sockets by path.
public enum UnixSocket {
  /// Connects to the socket at `path` and returns the descriptor.
  public static func connect(path: String) throws -> Int32 {
    try withShortPath(path) { short in
      let fd = socket(AF_UNIX, SOCK_STREAM, 0)
      guard fd >= 0 else { throw posix("socket") }
      var address = try sockaddr(short)
      let result = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: Darwin.sockaddr.self, capacity: 1) {
          Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
      }
      guard result == 0 else {
        let error = posix("connect to \(path)")
        Darwin.close(fd)
        throw error
      }
      setCloseOnExec(fd)
      return fd
    }
  }

  /// Binds and listens at `path`, mode 0600. Put it in a 0700 directory. The caller holds a lock that makes
  /// removing a stale socket safe.
  public static func listen(path: String, backlog: Int32 = 128) throws -> Int32 {
    unlink(path)
    return try withShortPath(path) { short in
      let fd = socket(AF_UNIX, SOCK_STREAM, 0)
      guard fd >= 0 else { throw posix("socket") }
      var address = try sockaddr(short)
      // The umask is process-wide, so it is left alone. The socket is made private right after the bind;
      // the helper's socket also sits in a 0700 directory, which closes the window in between.
      let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: Darwin.sockaddr.self, capacity: 1) {
          Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
      }
      guard bound == 0, chmod(short, 0o600) == 0, Darwin.listen(fd, backlog) == 0 else {
        let error = posix("bind \(path)")
        Darwin.close(fd)
        throw error
      }
      setCloseOnExec(fd)
      return fd
    }
  }

  /// A connected pair, for tests and in-process transports.
  public static func pair() throws -> (Int32, Int32) {
    var fds: [Int32] = [0, 0]
    guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw posix("socketpair") }
    setCloseOnExec(fds[0])
    setCloseOnExec(fds[1])
    return (fds[0], fds[1])
  }

  public static func setCloseOnExec(_ fd: Int32) {
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
  }

  private static func posix(_ what: String) -> WireError {
    WireError(.unavailable, "\(what) failed: \(String(cString: strerror(errno)))")
  }

  private static var maxPathLength: Int { MemoryLayout.size(ofValue: sockaddr_un().sun_path) - 1 }

  private static func sockaddr(_ path: String) throws -> sockaddr_un {
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    guard bytes.count <= maxPathLength else {
      throw WireError(.invalid, "socket path is longer than \(maxPathLength) bytes: \(path)")
    }
    withUnsafeMutableBytes(of: &address.sun_path) { raw in
      raw.copyBytes(from: bytes)
    }
    return address
  }

  /// `sun_path` holds 103 bytes. For a longer path, go through a short-lived symlink to its directory.
  private static func withShortPath<R>(_ path: String, _ body: (String) throws -> R) throws -> R {
    guard path.utf8.count > maxPathLength else { return try body(path) }
    let url = URL(fileURLWithPath: path)
    let link = "/tmp/mp-\(UInt64.random(in: 0...UInt64.max))"
    guard symlink(url.deletingLastPathComponent().path, link) == 0 else { throw posix("symlink \(link)") }
    defer { unlink(link) }
    return try body(link + "/" + url.lastPathComponent)
  }
}

/// Files the host creates to receive bytes from a guest.
public enum HostFile {
  /// Creates `path` for writing and fails if anything is already there, a symlink included
  /// (`O_EXCL | O_NOFOLLOW`). The mode is forced to `mode` whatever the umask says (SPEC §5.3, rule 4).
  public static func createExclusive(path: String, mode: mode_t = 0o600) throws -> Int32 {
    let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else {
      let code = errno
      let reason = String(cString: strerror(code))
      if code == EEXIST {
        throw WireError(
          .invalid, "\(path) already exists", hint: "choose a path that does not exist; the helper never overwrites")
      }
      throw WireError(.invalid, "cannot create \(path): \(reason)")
    }
    guard fchmod(fd, mode & 0o777) == 0 else {
      close(fd)
      unlink(path)
      throw WireError(.internal, "cannot set the mode of \(path)")
    }
    return fd
  }

  public static func writeAll(fd: Int32, _ data: Data) throws {
    try data.withUnsafeBytes { raw in
      var offset = 0
      while offset < raw.count {
        let count = write(fd, raw.baseAddress! + offset, raw.count - offset)
        if count > 0 {
          offset += count
        } else if count < 0 && errno == EINTR {
          continue
        } else {
          throw WireError(.internal, "write failed: \(String(cString: strerror(errno)))")
        }
      }
    }
  }
}
