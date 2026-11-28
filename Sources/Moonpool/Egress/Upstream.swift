import Foundation
import Network
import Security

/// One connection to an upstream, to one address the broker already checked, with blocking calls for the
/// connection's own thread. Every call has a deadline; a call that misses it cancels the connection.
///
/// Reads are pulled one at a time and a send returns when the stack has taken the bytes, so a slow peer on
/// either side holds the other back and nothing is buffered without bound.
final class UpstreamConnection: ByteSource, @unchecked Sendable {
  struct TLS: Sendable {
    /// The name the certificate must be valid for. Also sent as SNI, unless it is an IP literal.
    var serverName: String
    /// DER certificates. When present they are the only trust anchors.
    var anchors: [Data]?
  }

  private let connection: NWConnection
  private let queue = DispatchQueue(label: "moonpool.egress.upstream")
  private let state = Locked<(ended: Bool, cancelled: Bool)>((false, false))
  let address: IPAddress

  init(address: IPAddress, port: UInt16, tls: TLS?) {
    self.address = address
    let host: NWEndpoint.Host
    switch address {
    case .v4(let bytes): host = .ipv4(IPv4Address(Data(bytes))!)
    case .v6(let bytes): host = .ipv6(IPv6Address(Data(bytes))!)
    }
    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true
    tcp.connectionTimeout = 15
    let parameters: NWParameters
    if let tls {
      let options = NWProtocolTLS.Options()
      let security = options.securityProtocolOptions
      if IPAddress(literal: tls.serverName) == nil {
        sec_protocol_options_set_tls_server_name(security, tls.serverName)
      }
      sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
      // HTTP/1.1 only: this code does not speak HTTP/2.
      sec_protocol_options_add_tls_application_protocol(security, "http/1.1")
      let name = tls.serverName
      let anchors = tls.anchors
      // Verification is spelled out here, so it does not depend on what the framework would do for an
      // address endpoint: the chain must be valid for `name` under the TLS server policy.
      sec_protocol_options_set_verify_block(
        security,
        { _, trust, complete in
          let reference = sec_trust_copy_ref(trust).takeRetainedValue()
          SecTrustSetPolicies(reference, SecPolicyCreateSSL(true, name as CFString))
          if let anchors {
            let certificates = anchors.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
            SecTrustSetAnchorCertificates(reference, certificates as CFArray)
            SecTrustSetAnchorCertificatesOnly(reference, true)
          }
          var error: CFError?
          complete(SecTrustEvaluateWithError(reference, &error))
        }, queue)
      parameters = NWParameters(tls: options, tcp: tcp)
    } else {
      parameters = NWParameters(tls: nil, tcp: tcp)
    }
    // The broker decides where a connection goes. A system proxy or PAC file must not.
    parameters.preferNoProxies = true
    connection = NWConnection(host: host, port: NWEndpoint.Port(rawValue: port)!, using: parameters)
  }

  deinit { connection.cancel() }

  private final class Waiter<Value>: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let slot = Locked<Result<Value, any Error>?>(nil)

    func fulfil(_ result: Result<Value, any Error>) {
      let first = slot.withLock { current -> Bool in
        guard current == nil else { return false }
        current = result
        return true
      }
      if first { semaphore.signal() }
    }

    func wait(ms: Int) -> Result<Value, any Error>? {
      guard semaphore.wait(timeout: .now() + .milliseconds(max(1, ms))) == .success else { return nil }
      return slot.withLock { $0 }
    }
  }

  /// Connects and, with TLS, completes the handshake.
  func start(timeoutMs: Int) throws {
    let waiter = Waiter<Void>()
    connection.stateUpdateHandler = { state in
      switch state {
      case .ready: waiter.fulfil(.success(()))
      case .failed(let error): waiter.fulfil(.failure(RelayStop.upstream("refused the connection (\(Self.describe(error)))")))
      case .waiting(let error): waiter.fulfil(.failure(RelayStop.upstream("cannot be reached (\(Self.describe(error)))")))
      case .cancelled: waiter.fulfil(.failure(RelayStop.upstream("the connection was cancelled")))
      default: break
      }
    }
    connection.start(queue: queue)
    guard let result = waiter.wait(ms: timeoutMs) else {
      cancel()
      throw RelayStop.upstream("did not accept a connection within \(timeoutMs / 1000) s")
    }
    do { try result.get() } catch {
      cancel()
      throw error
    }
    connection.stateUpdateHandler = nil
  }

  /// A network error without addresses or other detail that is not ours to show a guest.
  static func describe(_ error: NWError) -> String {
    switch error {
    case .posix(let code): return String(cString: strerror(code.rawValue))
    case .tls(let status): return "TLS failed, code \(status)"
    case .dns: return "name resolution failed"
    default: return "network error"
    }
  }

  func send(_ bytes: [UInt8], timeoutMs: Int) throws {
    guard !bytes.isEmpty else { return }
    let waiter = Waiter<Void>()
    connection.send(
      content: Data(bytes),
      completion: .contentProcessed { error in
        if let error { waiter.fulfil(.failure(RelayStop.upstream("stopped reading (\(Self.describe(error)))"))) } else { waiter.fulfil(.success(())) }
      })
    guard let result = waiter.wait(ms: timeoutMs) else {
      cancel()
      throw RelayStop.upstream("did not take data for \(timeoutMs / 1000) s")
    }
    try result.get()
  }

  func read(max: Int, timeoutMs: Int) throws -> [UInt8] {
    if state.withLock({ $0.ended }) { return [] }
    let waiter = Waiter<(Data?, Bool)>()
    connection.receive(minimumIncompleteLength: 1, maximumLength: max) { data, _, complete, error in
      if let data, !data.isEmpty {
        waiter.fulfil(.success((data, complete)))
      } else if let error {
        waiter.fulfil(.failure(RelayStop.upstream("failed while answering (\(Self.describe(error)))")))
      } else {
        waiter.fulfil(.success((nil, true)))
      }
    }
    guard let result = waiter.wait(ms: timeoutMs) else {
      cancel()
      throw RelayStop.upstream("sent nothing for \(timeoutMs / 1000) s")
    }
    let (data, complete) = try result.get()
    if complete { state.withLock { $0.ended = true } }
    return data.map { Array($0) } ?? []
  }

  func cancel() {
    let first = state.withLock { state -> Bool in
      defer { state.cancelled = true }
      return !state.cancelled
    }
    if first { connection.cancel() }
  }
}

/// The guest's side of a connection: the descriptor Virtualization.framework handed over for a vsock
/// connection to port 3. Non-blocking with `poll`, so a guest that stops reading or sending is dropped at a
/// deadline instead of holding a thread for ever.
final class GuestSocket: ByteSource, @unchecked Sendable {
  private let fd: Int32
  private let closed = Locked(false)
  private let readStopped = Locked(false)

  /// Takes ownership of `fd`.
  init(fd: Int32) {
    self.fd = fd
    var on: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
  }

  deinit { Darwin.close(fd) }

  /// Shuts the connection down, which wakes a thread waiting on it. Idempotent.
  func close() {
    let first = closed.withLock { flag -> Bool in
      defer { flag = true }
      return !flag
    }
    if first { _ = shutdown(fd, SHUT_RDWR) }
  }

  /// Makes a thread that waits for the guest's bytes give up, and leaves the way to the guest open.
  func stopReading() {
    readStopped.withLock { $0 = true }
    _ = shutdown(fd, SHUT_RD)
  }

  private func wait(_ events: Int32, timeoutMs: Int, what: String) throws {
    let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(1, timeoutMs)) * 1_000_000
    while true {
      if closed.withLock({ $0 }) { throw RelayStop.guest("the connection was closed") }
      if events == POLLIN, readStopped.withLock({ $0 }) { throw RelayStop.guest("the request was abandoned") }
      let now = DispatchTime.now().uptimeNanoseconds
      guard now < deadline else { throw RelayStop.guest("\(what) for \(timeoutMs / 1000) s") }
      var descriptor = pollfd(fd: fd, events: Int16(events), revents: 0)
      // In slices of a second: `close` and `stopReading` wake a waiter through shutdown, and this is the
      // net under them.
      let ready = poll(&descriptor, 1, Int32(min(1000, (deadline - now + 999_999) / 1_000_000)))
      if ready > 0 { return }
      if ready < 0 && errno != EINTR { throw RelayStop.guest("poll failed") }
    }
  }

  /// Reads and drops what the guest is still sending, for a moment, so that an answer written just before
  /// the close is not lost to a reset.
  func drain(maxBytes: Int = 1 << 20, timeoutMs: Int = 300) {
    _ = shutdown(fd, SHUT_WR)
    var left = maxBytes
    let deadline = Deadline(ms: timeoutMs)
    while left > 0, let remaining = try? deadline.remaining("guest"), let piece = try? read(max: 64 * 1024, timeoutMs: remaining), !piece.isEmpty {
      left -= piece.count
    }
  }

  func read(max: Int, timeoutMs: Int) throws -> [UInt8] {
    var buffer = [UInt8](repeating: 0, count: max)
    while true {
      if readStopped.withLock({ $0 }) { throw RelayStop.guest("the request was abandoned") }
      let count = Darwin.read(fd, &buffer, max)
      if count > 0 {
        buffer.removeLast(max - count)
        return buffer
      }
      if count == 0 { return [] }
      if errno == EAGAIN || errno == EWOULDBLOCK {
        try wait(POLLIN, timeoutMs: timeoutMs, what: "sent nothing")
      } else if errno != EINTR {
        throw RelayStop.guest("read failed: \(String(cString: strerror(errno)))")
      }
    }
  }

  func write(_ bytes: [UInt8], timeoutMs: Int) throws {
    var offset = 0
    while offset < bytes.count {
      let count = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + offset, bytes.count - offset) }
      if count > 0 {
        offset += count
      } else if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
        try wait(POLLOUT, timeoutMs: timeoutMs, what: "read nothing")
      } else if count < 0 && errno == EINTR {
        continue
      } else {
        throw RelayStop.guest("write failed: \(String(cString: strerror(errno)))")
      }
    }
  }
}
