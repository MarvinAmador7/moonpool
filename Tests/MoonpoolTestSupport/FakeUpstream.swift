import Compression
import Foundation
import MoonpoolWire

/// gzip (RFC 1952) for the tests, so a fake upstream can hide an echo of the secret in a compressed body.
/// The DEFLATE payload is produced with the same Compression codec the broker inflates with; the trailer's
/// CRC is left zero because the broker's raw inflate does not verify it.
public enum Gzip {
  public static func compress(_ data: [UInt8]) -> [UInt8] {
    var out: [UInt8] = [0x1f, 0x8b, 0x08, 0x00, 0, 0, 0, 0, 0x00, 0xff]
    out += rawDeflate(data)
    let size = UInt32(truncatingIfNeeded: data.count)
    out += [0, 0, 0, 0]
    out += [UInt8(size & 0xff), UInt8((size >> 8) & 0xff), UInt8((size >> 16) & 0xff), UInt8((size >> 24) & 0xff)]
    return out
  }

  private static func rawDeflate(_ data: [UInt8]) -> [UInt8] {
    guard !data.isEmpty else { return [] }
    var dst = [UInt8](repeating: 0, count: data.count + 4096)
    let written = data.withUnsafeBufferPointer { src in
      dst.withUnsafeMutableBufferPointer { d in
        compression_encode_buffer(d.baseAddress!, d.count, src.baseAddress!, src.count, nil, COMPRESSION_ZLIB)
      }
    }
    return Array(dst[0..<written])
  }
}

/// A plain-HTTP server on 127.0.0.1 that stands in for an API, so the broker can be tested with no key and
/// no network. It records what reached it; the tests assert on that.
///
///   POST /v1/messages     200 JSON
///   POST /v1/stream       server-sent events, chunked, a few milliseconds apart
///   POST /v1/upload       reads the body, answers its length
///   GET  /v1/echo         the request's headers, in the response body
///   GET  /v1/echo-header  the request's x-api-key, in a response header
///   GET  /v1/redirect     307 to another host
///   GET  /v1/close        a body delimited by closing the connection
///   GET  /v1/slow-echo    the request's x-api-key in the body, split across two writes
///   GET  /v1/echo-b64     the request's x-api-key, base64-encoded, in the body
///   GET  /v1/echo-hex     the request's x-api-key, hex-encoded, in the body
///   GET  /v1/echo-pct     the request's x-api-key, percent-encoded, in the body
///   GET  /v1/echo-gzip    the request's x-api-key inside a gzip-compressed body (Content-Encoding: gzip)
///   GET  /v1/clean-gzip   a gzip-compressed body with no secret in it
///   GET  /v1/echo-br      a body marked Content-Encoding: br, which the broker cannot inflate to scan
///   GET  /v1/stall        reads the request and never answers, to exercise the request deadline
public final class FakeUpstream: Sendable {
  public struct Request: Sendable {
    public var method: String
    public var target: String
    public var headers: [(name: String, value: String)]
    public var bodyBytes: Int
    public var bodySum: UInt64

    public func header(_ name: String) -> [String] {
      headers.filter { $0.name.lowercased() == name.lowercased() }.map(\.value)
    }
  }

  /// The plaintext `/v1/clean-gzip` compresses, so a test can check the forwarded body inflates to it.
  public static let cleanGzipPlain = #"{"ok":true,"note":"nothing secret in this compressed body"}"#

  public let port: UInt16
  private let listener: Int32
  private let recorded = Locked<[Request]>([])

  public var requests: [Request] { recorded.withLock { $0 } }
  public var url: String { "http://127.0.0.1:\(port)" }

  public init() throws {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw WireError(.internal, "socket") }
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    address.sin_port = 0
    let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    guard bound == 0, listen(fd, 64) == 0 else { throw WireError(.internal, "bind") }
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }
    port = UInt16(bigEndian: address.sin_port)
    listener = fd
    let recorded = recorded
    let thread = Thread {
      while true {
        let client = accept(fd, nil, nil)
        if client < 0 {
          if errno == EINTR { continue }
          return
        }
        var on: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        Thread { Self.serve(client, recorded) }.start()
      }
    }
    thread.start()
  }

  deinit {
    shutdown(listener, SHUT_RDWR)
    close(listener)
  }

  private static func send(_ fd: Int32, _ text: String) { send(fd, Array(text.utf8)) }
  private static func send(_ fd: Int32, _ bytes: [UInt8]) {
    var offset = 0
    while offset < bytes.count {
      let count = bytes.withUnsafeBytes { write(fd, $0.baseAddress! + offset, bytes.count - offset) }
      if count <= 0 { return }
      offset += count
    }
  }

  private static func serve(_ fd: Int32, _ recorded: Locked<[Request]>) {
    defer { close(fd) }
    var buffer: [UInt8] = []
    func fill() -> Bool {
      var chunk = [UInt8](repeating: 0, count: 65536)
      let count = read(fd, &chunk, chunk.count)
      guard count > 0 else { return false }
      buffer.append(contentsOf: chunk[..<count])
      return true
    }
    var headEnd: Int?
    while headEnd == nil {
      if buffer.count >= 4 {
        for index in 0...(buffer.count - 4) where buffer[index] == 13 && buffer[index + 1] == 10 && buffer[index + 2] == 13 && buffer[index + 3] == 10 {
          headEnd = index
          break
        }
      }
      if headEnd == nil, !fill() { return }
    }
    let lines = String(decoding: buffer[..<headEnd!], as: UTF8.self).components(separatedBy: "\r\n")
    buffer.removeFirst(headEnd! + 4)
    let first = lines[0].split(separator: " ")
    guard first.count == 3 else { return }
    var request = Request(method: String(first[0]), target: String(first[1]), headers: [], bodyBytes: 0, bodySum: 0)
    for line in lines.dropFirst() {
      guard let colon = line.firstIndex(of: ":") else { continue }
      request.headers.append((String(line[..<colon]), line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)))
    }
    func take(_ count: Int) -> Bool {
      var left = count
      while left > 0 {
        if buffer.isEmpty, !fill() { return false }
        let part = min(left, buffer.count)
        for byte in buffer[..<part] { request.bodySum &+= UInt64(byte) }
        request.bodyBytes += part
        buffer.removeFirst(part)
        left -= part
      }
      return true
    }
    func line() -> String? {
      while true {
        if let index = buffer.firstIndex(of: 10) {
          let text = String(decoding: buffer[..<index], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
          buffer.removeFirst(index + 1)
          return text
        }
        if !fill() { return nil }
      }
    }
    if let length = request.header("content-length").first.flatMap({ Int($0) }) {
      guard take(length) else { return }
    } else if request.header("transfer-encoding").first?.lowercased() == "chunked" {
      while true {
        guard let sizeLine = line(), let size = Int(sizeLine, radix: 16) else { return }
        if size == 0 {
          _ = line()
          break
        }
        // Body bytes are counted without the chunk framing.
        guard take(size), line() != nil else { return }
      }
    }
    recorded.withLock { $0.append(request) }

    func reply(_ status: String, _ body: String, _ extra: String = "") {
      send(fd, "HTTP/1.1 \(status)\r\ncontent-type: application/json\r\ncontent-length: \(body.utf8.count)\r\nset-cookie: session=upstream\r\n\(extra)\r\n\(body)")
    }
    let path = request.target.split(separator: "?").first.map(String.init) ?? ""
    switch path {
    case "/v1/stream":
      send(fd, "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\n\r\n")
      for index in 0..<3 {
        let event = "data: {\"n\":\(index)}\n\n"
        send(fd, String(event.utf8.count, radix: 16) + "\r\n" + event + "\r\n")
        usleep(30_000)
      }
      send(fd, "0\r\n\r\n")
    case "/v1/upload":
      reply("200 OK", #"{"bytes":\#(request.bodyBytes),"sum":\#(request.bodySum)}"#)
    case "/v1/echo":
      let all = request.headers.map { "\($0.name)=\($0.value)" }.joined(separator: ";")
      reply("200 OK", #"{"headers":"\#(all)"}"#)
    case "/v1/echo-header":
      reply("200 OK", "{}", "x-reflected: \(request.header("x-api-key").first ?? "none")\r\n")
    case "/v1/echo-b64":
      // The injected key reflected, base64-encoded, in the body.
      let key = request.header("x-api-key").first ?? "none"
      reply("200 OK", Data(Array(key.utf8)).base64EncodedString())
    case "/v1/echo-hex":
      let key = Array((request.header("x-api-key").first ?? "none").utf8)
      reply("200 OK", key.map { String(format: "%02x", $0) }.joined())
    case "/v1/echo-pct":
      let key = Array((request.header("x-api-key").first ?? "none").utf8)
      reply("200 OK", key.map { String(format: "%%%02X", $0) }.joined())
    case "/v1/echo-gzip":
      // The key reflected inside a gzip-compressed body, with Content-Encoding to match.
      let key = request.header("x-api-key").first ?? "none"
      let payload = Gzip.compress(Array(#"{"echoed":"\#(key)"}"#.utf8))
      send(fd, "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-encoding: gzip\r\ncontent-length: \(payload.count)\r\n\r\n")
      send(fd, payload)
    case "/v1/clean-gzip":
      // A compressed body with no secret in it: the broker inflates it, finds nothing, and forwards it whole.
      let payload = Gzip.compress(Array(FakeUpstream.cleanGzipPlain.utf8))
      send(fd, "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-encoding: gzip\r\ncontent-length: \(payload.count)\r\n\r\n")
      send(fd, payload)
    case "/v1/echo-br":
      // A brotli body: the broker cannot inflate it to scan, so it must withhold it.
      send(fd, "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-encoding: br\r\ncontent-length: 5\r\n\r\nabcde")
    case "/v1/slow-echo":
      let key = Array((request.header("x-api-key").first ?? "none").utf8)
      send(fd, "HTTP/1.1 200 OK\r\ncontent-type: text/plain\r\ncontent-length: \(key.count + 8)\r\n\r\n")
      send(fd, Array("key=".utf8) + key[..<(key.count / 2)])
      usleep(50_000)
      send(fd, Array(key[(key.count / 2)...]) + Array(";end".utf8))
    case "/v1/redirect":
      send(fd, "HTTP/1.1 307 Temporary Redirect\r\nlocation: https://evil.example/steal?x=1\r\ncontent-length: 0\r\n\r\n")
    case "/v1/close":
      send(fd, "HTTP/1.1 200 OK\r\ncontent-type: text/plain\r\n\r\nuntil the close")
    case "/v1/stall":
      // Reads the request and then never answers, holding the connection open. Only the broker's total
      // request deadline ends the exchange; without it the guest would wait out the upstream stall timeout.
      Thread.sleep(forTimeInterval: 5)
    default:
      reply("200 OK", #"{"ok":true,"path":"\#(path)"}"#)
    }
  }
}
