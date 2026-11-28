import Foundation

// HTTP/1.1 as the broker reads it. Two peers, two levels of trust:
//
// - the guest is hostile (SPEC §5.2, rule 4), so its requests are parsed strictly and anything a second
//   parser could read differently is refused instead of repaired (§5.4, case 7);
// - the upstream is the host the owner chose, reached over TLS. Its responses are parsed with the same
//   code and bounded the same way, with the few allowances a real server needs.
//
// Nothing a peer sent is ever forwarded as raw header bytes: a message is parsed into parts and written
// again from the parts.

/// A refusal the guest is told about: an HTTP status, a stable reason word for the event, and a sentence
/// that says what was refused and what to do (SPEC §3.4, "errors teach").
struct Refusal: Error, Sendable {
  var status: Int
  var reason: String
  var message: String
  var hint: String?
  /// False for failures that are not a decision of the policy (the upstream is down, a timeout).
  var denied = true

  static func malformed(_ what: String) -> Refusal {
    Refusal(
      status: 400, reason: "malformed", message: "the request is not HTTP/1.1 as this proxy accepts it: \(what)",
      hint: "send an ordinary HTTP/1.1 request to http://127.0.0.1:3128/<capability>/<path>")
  }

  static func smuggling(_ what: String) -> Refusal {
    Refusal(
      status: 400, reason: "smuggling", message: "the request's framing is ambiguous and was refused: \(what)",
      hint: "send exactly one Content-Length, or Transfer-Encoding: chunked, never both")
  }
}

/// Why a relay stopped without an answer the guest can be given.
enum RelayStop: Error {
  /// The guest closed, or stopped sending or reading.
  case guest(String)
  case upstream(String)
}

struct HTTPHeader: Sendable, Equatable {
  /// As the peer wrote it.
  var name: String
  /// ISO-8859-1, so every byte of the original survives being written again.
  var value: String
  var lower: String { name.lowercased() }
}

enum HTTPLimits {
  static let head = 64 * 1024
  static let headers = 100
  static let target = 8 * 1024
  static let chunkLine = 256
  static let trailers = 8 * 1024
}

/// Bytes from a peer, with a deadline on every read.
protocol ByteSource: AnyObject {
  /// Up to `max` bytes; empty at end of stream. Throws `RelayStop`.
  func read(max: Int, timeoutMs: Int) throws -> [UInt8]
}

/// A source with a buffer in front, for reading heads and lines.
/// One thread uses it at a time; a request's body reader is handed to the thread that pumps it.
final class BufferedSource: @unchecked Sendable {
  let source: any ByteSource
  private var buffer: [UInt8] = []
  private var position = 0
  private(set) var ended = false

  init(_ source: any ByteSource) { self.source = source }

  var buffered: Int { buffer.count - position }

  private func fill(timeoutMs: Int) throws -> Bool {
    if ended { return false }
    if position > 0 {
      buffer.removeFirst(position)
      position = 0
    }
    let more = try source.read(max: 64 * 1024, timeoutMs: timeoutMs)
    if more.isEmpty {
      ended = true
      return false
    }
    buffer.append(contentsOf: more)
    return true
  }

  /// Waits for the first byte of a message. False when the peer closed instead.
  func waitForData(timeoutMs: Int) throws -> Bool {
    if buffered > 0 { return true }
    return try fill(timeoutMs: timeoutMs)
  }

  /// The bytes up to and including the first CRLF CRLF. `nil` when more than `limit` bytes hold none.
  /// Throws `RelayStop` when the stream ends first.
  func readHead(limit: Int, deadline: Deadline, who: String) throws -> [UInt8]? {
    // Offsets are relative to `position`, which `fill` moves to zero.
    var searched = 0
    while true {
      var index = position + max(0, searched - 3)
      while index + 3 < buffer.count {
        if buffer[index] == 13, buffer[index + 1] == 10, buffer[index + 2] == 13, buffer[index + 3] == 10 {
          let head = Array(buffer[position..<(index + 4)])
          guard head.count <= limit else { return nil }
          position = index + 4
          return head
        }
        index += 1
      }
      searched = buffered
      guard buffered <= limit else { return nil }
      guard try fill(timeoutMs: try deadline.remaining(who)) else {
        throw who == "guest" ? RelayStop.guest("closed inside a request head") : RelayStop.upstream("closed inside a response head")
      }
    }
  }

  /// One line without its CRLF. Throws a `Refusal` when it is longer than `limit` or ends in a bare LF.
  func readLine(limit: Int, timeoutMs: Int, who: String) throws -> [UInt8] {
    var scanned = 0
    while true {
      while position + scanned < buffer.count {
        let index = position + scanned
        if buffer[index] == 10 {
          guard scanned > 0, buffer[index - 1] == 13 else { throw Refusal.smuggling("a line ends in a bare LF") }
          let line = Array(buffer[position..<(index - 1)])
          position = index + 1
          return line
        }
        scanned += 1
        guard scanned <= limit + 1 else { throw Refusal.malformed("a line is longer than \(limit) bytes") }
      }
      guard buffered <= limit + 2 else { throw Refusal.malformed("a line is longer than \(limit) bytes") }
      guard try fill(timeoutMs: timeoutMs) else {
        throw who == "guest" ? RelayStop.guest("closed inside a body") : RelayStop.upstream("closed inside a body")
      }
    }
  }

  /// Up to `max` bytes of whatever comes next; empty at end of stream.
  func read(max: Int, timeoutMs: Int) throws -> [UInt8] {
    if buffered == 0 {
      guard try fill(timeoutMs: timeoutMs) else { return [] }
    }
    let count = min(max, buffered)
    let slice = Array(buffer[position..<(position + count)])
    position += count
    return slice
  }
}

/// A point in time a whole step must finish by.
struct Deadline {
  let end: UInt64
  init(ms: Int) { end = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, ms)) * 1_000_000 }

  func remaining(_ who: String) throws -> Int {
    let now = DispatchTime.now().uptimeNanoseconds
    guard now < end else {
      throw who == "guest" ? RelayStop.guest("took too long to send a request head") : RelayStop.upstream("took too long to answer")
    }
    return Int((end - now + 999_999) / 1_000_000)
  }
}

enum HTTPParse {
  private static let tokenBytes: Set<UInt8> = Set("!#$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ".utf8)

  static func isToken(_ text: some StringProtocol) -> Bool {
    !text.isEmpty && text.utf8.allSatisfy { tokenBytes.contains($0) }
  }

  /// Splits a head (ending in CRLF CRLF) into its first line and its headers.
  ///
  /// Refused, never repaired: a bare LF or a bare CR, a NUL or another control byte, a line that starts
  /// with a space or a tab (obs-fold), a space before the colon, a name that is not a token, an empty name,
  /// more than 100 headers.
  static func head(_ bytes: [UInt8]) throws(Refusal) -> (first: String, headers: [HTTPHeader]) {
    var lines: [ArraySlice<UInt8>] = []
    var start = 0
    var index = 0
    let end = bytes.count - 2  // the last CRLF only ends the block
    while index < end {
      let byte = bytes[index]
      if byte == 13 {
        guard index + 1 < bytes.count, bytes[index + 1] == 10 else { throw .smuggling("a bare CR in the head") }
        lines.append(bytes[start..<index])
        index += 2
        start = index
        continue
      }
      if byte == 10 { throw .smuggling("a bare LF in the head") }
      if byte == 0 || (byte < 32 && byte != 9) || byte == 127 { throw .malformed("a control byte in the head") }
      index += 1
    }
    guard let firstLine = lines.first, !firstLine.isEmpty else { throw .malformed("an empty line before the request line") }
    guard lines.count - 1 <= HTTPLimits.headers else { throw .malformed("more than \(HTTPLimits.headers) headers") }
    guard firstLine.allSatisfy({ $0 < 128 }) else { throw .malformed("a byte outside ASCII in the first line") }
    var headers: [HTTPHeader] = []
    headers.reserveCapacity(lines.count - 1)
    for line in lines.dropFirst() {
      guard let first = line.first else { throw .malformed("an empty line inside the head") }
      if first == 32 || first == 9 { throw .smuggling("a header line that starts with a space or a tab (obs-fold)") }
      guard let colon = line.firstIndex(of: 58) else { throw .malformed("a header line without a colon") }
      let name = line[line.startIndex..<colon]
      guard !name.isEmpty, name.allSatisfy({ tokenBytes.contains($0) }) else {
        throw .smuggling("a header name that is empty or holds a space or another byte that is not a token character")
      }
      var value = line[(colon + 1)...]
      while let byte = value.first, byte == 32 || byte == 9 { value = value.dropFirst() }
      while let byte = value.last, byte == 32 || byte == 9 { value = value.dropLast() }
      headers.append(HTTPHeader(name: String(decoding: name, as: UTF8.self), value: latin1(value)))
    }
    return (String(decoding: firstLine, as: UTF8.self), headers)
  }

  static func latin1(_ bytes: some Sequence<UInt8>) -> String {
    String(String.UnicodeScalarView(bytes.map { Unicode.Scalar($0) }))
  }

  /// The bytes of a string made by `latin1`. A scalar above U+00FF (our own text) becomes `?`.
  static func bytes(_ text: String) -> [UInt8] {
    text.unicodeScalars.map { $0.value < 256 ? UInt8($0.value) : 63 }
  }

  /// `METHOD SP target SP HTTP/1.1`, exactly.
  static func requestLine(_ line: String) throws(Refusal) -> (method: String, target: String) {
    let parts = line.split(separator: " ", omittingEmptySubsequences: false)
    guard parts.count == 3 else { throw .malformed("the request line must be METHOD, one space, the target, one space, HTTP/1.1") }
    guard parts[2] == "HTTP/1.1" else {
      throw Refusal(
        status: 505, reason: "malformed", message: "this proxy speaks HTTP/1.1 only, got \(String(parts[2].prefix(16)).debugDescription)",
        hint: "send HTTP/1.1")
    }
    let method = String(parts[0])
    guard (1...16).contains(method.utf8.count), method.utf8.allSatisfy({ (65...90).contains($0) }) else {
      throw .malformed("the method must be 1 to 16 capital letters")
    }
    return (method, String(parts[1]))
  }

  /// `HTTP/1.x SP 3 digits [SP reason]`.
  static func statusLine(_ line: String) throws -> (status: Int, reason: String, minor: Int) {
    let bytes = Array(line.utf8)
    guard bytes.count >= 12, line.hasPrefix("HTTP/1."), bytes[7] == 48 || bytes[7] == 49, bytes[8] == 32,
      bytes[9...11].allSatisfy({ (48...57).contains($0) }), bytes.count == 12 || bytes[12] == 32
    else { throw RelayStop.upstream("answered with something that is not an HTTP/1.x status line") }
    let status = Int(bytes[9] - 48) * 100 + Int(bytes[10] - 48) * 10 + Int(bytes[11] - 48)
    let reason = bytes.count > 13 ? String(decoding: bytes[13...].prefix(64), as: UTF8.self) : ""
    return (status, reason, Int(bytes[7] - 48))
  }

  /// How a message's body is delimited.
  enum Framing: Equatable {
    case none
    case length(UInt64)
    case chunked
    /// A response that ends when the upstream closes.
    case untilClose
  }

  /// A request's framing, RFC 9112 §6.3 read strictly: `Transfer-Encoding` with `Content-Length`, more than
  /// one of either, a `Content-Length` that is not plain digits and any transfer coding but `chunked` are
  /// refused.
  static func requestFraming(_ headers: [HTTPHeader]) throws(Refusal) -> Framing {
    let lengths = headers.filter { $0.lower == "content-length" }
    let codings = headers.filter { $0.lower == "transfer-encoding" }
    if !codings.isEmpty {
      guard lengths.isEmpty else { throw .smuggling("both Transfer-Encoding and Content-Length") }
      guard codings.count == 1 else { throw .smuggling("more than one Transfer-Encoding header") }
      guard codings[0].value.lowercased() == "chunked" else {
        throw .smuggling("Transfer-Encoding \(String(codings[0].value.prefix(40)).debugDescription); only chunked is accepted")
      }
      return .chunked
    }
    guard let length = lengths.first else { return .none }
    guard lengths.count == 1 else { throw .smuggling("more than one Content-Length header") }
    guard let value = contentLength(length.value) else {
      throw .smuggling("Content-Length \(String(length.value.prefix(40)).debugDescription) is not a plain decimal number")
    }
    return .length(value)
  }

  /// 1 to 18 ASCII digits and nothing else.
  static func contentLength(_ text: String) -> UInt64? {
    guard (1...18).contains(text.utf8.count), text.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
    return UInt64(text)
  }

  /// A response's framing (RFC 9112 §6.3). A response that cannot be delimited safely throws.
  static func responseFraming(_ headers: [HTTPHeader], status: Int, method: String) throws -> Framing {
    if method == "HEAD" || status == 204 || status == 304 || (100..<200).contains(status) { return .none }
    let lengths = headers.filter { $0.lower == "content-length" }
    let codings = headers.filter { $0.lower == "transfer-encoding" }
    if !codings.isEmpty {
      // A response with both is delimited by the chunking; one whose last coding is not chunked ends at close.
      let last = codings.last?.value.split(separator: ",").last?.trimmingCharacters(in: .whitespaces).lowercased()
      return last == "chunked" ? .chunked : .untilClose
    }
    if lengths.isEmpty { return .untilClose }
    let values = Set(lengths.map(\.value))
    guard values.count == 1, let value = contentLength(lengths[0].value) else {
      throw RelayStop.upstream("answered with a Content-Length that cannot be trusted")
    }
    return .length(value)
  }

  /// A chunk-size line: hex digits, at most 15. The guest gets no chunk extensions; the upstream may send them.
  static func chunkSize(_ line: [UInt8], extensions: Bool) throws(Refusal) -> UInt64 {
    var digits = line[...]
    if extensions, let semicolon = digits.firstIndex(of: 59) { digits = digits[..<semicolon] }
    while extensions, let last = digits.last, last == 32 || last == 9 { digits = digits.dropLast() }
    guard (1...15).contains(digits.count) else { throw .smuggling("a chunk size that is empty or too long") }
    var size: UInt64 = 0
    for byte in digits {
      let digit: UInt8
      switch byte {
      case 48...57: digit = byte - 48
      case 97...102: digit = byte - 87
      case 65...70: digit = byte - 55
      default: throw .smuggling("a chunk size that is not plain hex digits")
      }
      size = size << 4 | UInt64(digit)
    }
    return size
  }
}

/// Reads a body as its framing says and hands it out in pieces of at most 64 KiB.
final class BodyReader: @unchecked Sendable {
  private let source: BufferedSource
  private var framing: HTTPParse.Framing
  private let strict: Bool
  private let who: String
  private var left: UInt64 = 0
  private var inChunk = false
  private(set) var finished: Bool

  init(_ source: BufferedSource, framing: HTTPParse.Framing, strict: Bool, who: String) {
    self.source = source
    self.framing = framing
    self.strict = strict
    self.who = who
    finished = framing == .none || framing == .length(0)
    if case .length(let count) = framing { left = count }
  }

  private func stop(_ what: String) -> RelayStop { who == "guest" ? .guest(what) : .upstream(what) }

  /// The next piece; `nil` when the body is complete.
  func next(timeoutMs: Int) throws -> [UInt8]? {
    if finished { return nil }
    switch framing {
    case .none:
      return nil
    case .length:
      let piece = try source.read(max: Int(min(left, 64 * 1024)), timeoutMs: timeoutMs)
      guard !piece.isEmpty else { throw stop("closed \(left) bytes before the end of a body") }
      left -= UInt64(piece.count)
      if left == 0 { finished = true }
      return piece
    case .untilClose:
      let piece = try source.read(max: 64 * 1024, timeoutMs: timeoutMs)
      if piece.isEmpty {
        finished = true
        return nil
      }
      return piece
    case .chunked:
      if left == 0 {
        if inChunk {
          let after: [UInt8]
          do { after = try source.readLine(limit: 2, timeoutMs: timeoutMs, who: who) } catch is Refusal {
            throw Refusal.smuggling("a chunk is not followed by CRLF")
          }
          guard after.isEmpty else { throw Refusal.smuggling("a chunk is not followed by CRLF") }
          inChunk = false
        }
        let size = try HTTPParse.chunkSize(try source.readLine(limit: HTTPLimits.chunkLine, timeoutMs: timeoutMs, who: who), extensions: !strict)
        if size == 0 {
          // Trailers are read to their end and dropped: nothing after the body is forwarded as a header.
          var total = 0
          while true {
            let line = try source.readLine(limit: HTTPLimits.trailers, timeoutMs: timeoutMs, who: who)
            if line.isEmpty { break }
            total += line.count
            guard total <= HTTPLimits.trailers else { throw Refusal.malformed("the trailers are longer than \(HTTPLimits.trailers) bytes") }
          }
          finished = true
          return nil
        }
        left = size
        inChunk = true
      }
      let piece = try source.read(max: Int(min(left, 64 * 1024)), timeoutMs: timeoutMs)
      guard !piece.isEmpty else { throw stop("closed inside a chunk") }
      left -= UInt64(piece.count)
      return piece
    }
  }
}

/// The request target as the guest sent it, split and checked.
struct RequestTarget: Equatable {
  var capability: String
  /// The path on the upstream, starting with `/`.
  var path: String
  /// Without the `?`. Forwarded as it is.
  var query: String?

  private static let pathBytes: Set<UInt8> = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~!$&'()*+,;=:@/%".utf8)
  /// Escapes that a server may decode into a separator, a dot segment or another escape.
  private static let refusedEscapes: Set<String> = ["%2f", "%5c", "%2e", "%00", "%25", "%3f", "%23"]

  /// Origin-form only. Refused: an absolute URI, `*`, an authority, a fragment, a dot segment, an empty
  /// segment, a backslash, an escape of `/`, `\`, `.`, `%`, `?`, `#` or NUL, and any byte outside the URI set.
  static func parse(_ target: String, method: String) throws(Refusal) -> RequestTarget {
    if method == "CONNECT" {
      throw Refusal(
        status: 405, reason: "connect", message: "CONNECT is refused: this proxy does not tunnel",
        hint: "it is not an HTTP proxy for HTTPS_PROXY; point the tool's base URL at http://127.0.0.1:3128/<capability>")
    }
    guard target.utf8.count <= HTTPLimits.target else { throw .malformed("the request target is longer than \(HTTPLimits.target) bytes") }
    guard target.hasPrefix("/") else {
      if target.contains("://") {
        throw Refusal(
          status: 400, reason: "absolute_uri", message: "a request target with a scheme and a host is refused: the guest does not choose the upstream",
          hint: "request http://127.0.0.1:3128/<capability>/<path>; the capability decides the host")
      }
      throw .malformed("the request target must start with /")
    }
    let split = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
    let rawPath = split[0]
    let query = split.count > 1 ? String(split[1]) : nil
    guard rawPath.utf8.allSatisfy({ pathBytes.contains($0) }) else {
      throw .malformed("the path holds a byte that is not allowed in a URI path (a space, a backslash, #, or a byte outside ASCII)")
    }
    if let query {
      guard query.utf8.allSatisfy({ pathBytes.contains($0) || $0 == 63 }) else { throw .malformed("the query holds a byte that is not allowed in a URI") }
    }
    let bytes = Array(rawPath.utf8)
    var index = 0
    while index < bytes.count {
      if bytes[index] == 37 {
        guard index + 2 < bytes.count else { throw .malformed("a % that is not followed by two hex digits") }
        let escape = String(decoding: bytes[index...(index + 2)], as: UTF8.self).lowercased()
        guard escape.utf8.dropFirst().allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
          throw .malformed("a % that is not followed by two hex digits")
        }
        guard !refusedEscapes.contains(escape) else {
          throw Refusal(
            status: 400, reason: "path", message: "the path holds \(escape), an escape that a server may read as a separator or a dot segment",
            hint: "write the path as the API documents it, without escaping /, ., %, ? or #")
        }
        index += 3
      } else {
        index += 1
      }
    }
    var segments = rawPath.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
    guard let name = segments.first, !name.isEmpty else {
      throw Refusal(
        status: 404, reason: "unknown_capability", message: "the path names no capability",
        hint: "request http://127.0.0.1:3128/<capability>/<path>")
    }
    segments = segments.dropFirst()
    for (offset, segment) in segments.enumerated() {
      if segment == "." || segment == ".." {
        throw Refusal(
          status: 400, reason: "path", message: "the path holds a dot segment, which a server would resolve after this proxy matched it",
          hint: "write the path without . and .. segments")
      }
      if segment.isEmpty && offset != segments.count - 1 {
        throw Refusal(status: 400, reason: "path", message: "the path holds an empty segment (//)", hint: "write the path with single slashes")
      }
    }
    return RequestTarget(capability: String(name), path: "/" + segments.joined(separator: "/"), query: query)
  }
}

/// A path pattern of a rule: `*` matches any run of bytes inside one segment, `**` any run at all.
struct PathPattern: Sendable, Equatable {
  private enum Token: Equatable { case byte(UInt8), star, doubleStar }
  private let tokens: [Token]
  let text: String

  init(_ text: String) {
    self.text = text
    var tokens: [Token] = []
    for byte in text.utf8 {
      if byte == 42 {
        if tokens.last == .star { tokens[tokens.count - 1] = .doubleStar } else if tokens.last != .doubleStar { tokens.append(.star) }
      } else {
        tokens.append(.byte(byte))
      }
    }
    self.tokens = tokens
  }

  /// One pass per token over the path: time is pattern length times path length, with no backtracking.
  func matches(_ path: String) -> Bool {
    let bytes = Array(path.utf8)
    var current = [Bool](repeating: false, count: bytes.count + 1)
    current[0] = true
    for token in tokens {
      var next = [Bool](repeating: false, count: bytes.count + 1)
      switch token {
      case .byte(let byte):
        for index in 0..<bytes.count where current[index] && bytes[index] == byte { next[index + 1] = true }
      case .star:
        next[0] = current[0]
        for index in 1...max(1, bytes.count) where index <= bytes.count {
          next[index] = current[index] || (next[index - 1] && bytes[index - 1] != 47)
        }
      case .doubleStar:
        next[0] = current[0]
        for index in 1...max(1, bytes.count) where index <= bytes.count { next[index] = current[index] || next[index - 1] }
      }
      current = next
    }
    return current[bytes.count]
  }
}
