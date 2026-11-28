import Foundation

/// The error codes of SPEC §3.2. The guest protocol uses the same set.
public enum ErrorCode: String, Codable, Sendable, CaseIterable {
  case notFound = "not_found"
  case invalid
  case unsupported
  case noCapacity = "no_capacity"
  case timeout
  case unavailable
  case vmLost = "vm_lost"
  case `internal`
}

/// An error as it travels in `{id, error: {code, message, hint}}`, and the error type the library throws.
///
/// The message says what was refused and the hint says what to do about it (SPEC §3.4, "errors teach").
public struct WireError: Error, Codable, Sendable, Equatable, CustomStringConvertible {
  public var code: ErrorCode
  public var message: String
  public var hint: String?

  public init(_ code: ErrorCode, _ message: String, hint: String? = nil) {
    self.code = code
    self.message = message
    self.hint = hint
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    // A peer may use a code this build does not know. The agent's own codes map onto the eight of
    // SPEC §3.2; anything else keeps its message and is called internal.
    let raw = try container.decodeIfPresent(String.self, forKey: .code) ?? ""
    code = ErrorCode(rawValue: raw) ?? Self.agentCodes[raw] ?? .internal
    message = try container.decodeIfPresent(String.self, forKey: .message) ?? raw
    hint = try container.decodeIfPresent(String.self, forKey: .hint)
  }

  /// The codes `moonpool-agent` answers with (guest/proto/src/msg.rs), as the socket protocol's codes.
  static let agentCodes: [String: ErrorCode] = [
    "bad_request": .invalid, "unknown_method": .unsupported, "exists": .invalid, "invalid_state": .invalid,
    "no_rootfs": .unavailable, "exec_failed": .invalid, "unsupported_protocol": .unsupported, "io": .internal,
    "handshake_failed": .internal,
  ]

  public var description: String {
    if let hint { "\(code.rawValue): \(message) (\(hint))" } else { "\(code.rawValue): \(message)" }
  }

  /// Any error as a `WireError`: itself if it is one, `internal` otherwise.
  public static func wrap(_ error: any Error) -> WireError {
    if let error = error as? WireError { return error }
    if let error = error as? FrameError { return WireError(.invalid, error.description) }
    if error is DecodingError { return WireError(.invalid, "malformed message: \(error)") }
    if error is CancellationError { return WireError(.unavailable, "the request was cancelled") }
    return WireError(.internal, "\(error)")
  }
}

/// A type-0 frame, decoded. One shape serves both protocols:
///
/// - a request `{id, method, params}`;
/// - a reply `{id, result}` or `{id, error: {code, message, hint}}`;
/// - an event `{event, ...}` with its fields next to the name (`{event: "exit", code, ...}`).
public enum WireMessage: Sendable, Equatable {
  case request(id: UInt64, method: String, params: JSONValue)
  case result(id: UInt64, JSONValue)
  case failure(id: UInt64, WireError)
  /// `body` is the whole object, including the `event` member.
  case event(name: String, body: JSONValue)
}

extension WireMessage: Codable {
  private enum Key: String, CodingKey { case id, method, params, result, error, event }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: Key.self)
    if container.contains(.event) {
      let name = try container.decode(String.self, forKey: .event)
      self = .event(name: name, body: try JSONValue(from: decoder))
      return
    }
    let id = try container.decode(UInt64.self, forKey: .id)
    if container.contains(.method) {
      let method = try container.decode(String.self, forKey: .method)
      let params = try container.decodeIfPresent(JSONValue.self, forKey: .params) ?? .object([:])
      self = .request(id: id, method: method, params: params)
    } else if container.contains(.error) {
      self = .failure(id: id, try container.decode(WireError.self, forKey: .error))
    } else if container.contains(.result) {
      self = .result(id: id, try container.decode(JSONValue.self, forKey: .result))
    } else {
      throw DecodingError.dataCorrupted(
        .init(codingPath: decoder.codingPath, debugDescription: "a message needs method, result, error or event"))
    }
  }

  public func encode(to encoder: any Encoder) throws {
    switch self {
    case .request(let id, let method, let params):
      var container = encoder.container(keyedBy: Key.self)
      try container.encode(id, forKey: .id)
      try container.encode(method, forKey: .method)
      try container.encode(params, forKey: .params)
    case .result(let id, let result):
      var container = encoder.container(keyedBy: Key.self)
      try container.encode(id, forKey: .id)
      try container.encode(result, forKey: .result)
    case .failure(let id, let error):
      var container = encoder.container(keyedBy: Key.self)
      try container.encode(id, forKey: .id)
      try container.encode(error, forKey: .error)
    case .event(let name, let body):
      var object = body.objectValue ?? [:]
      object["event"] = .string(name)
      try JSONValue.object(object).encode(to: encoder)
    }
  }
}

extension WireMessage {
  /// Decodes a type-0 frame. Throws `WireError(.invalid)` for anything that is not a message.
  public init(frame: Frame) throws(WireError) {
    guard frame.type == .json else {
      throw WireError(.invalid, "expected a JSON frame, got type \(frame.type.rawValue)")
    }
    do {
      self = try WireJSON.decode(WireMessage.self, from: frame.payload)
    } catch {
      throw WireError.wrap(error)
    }
  }

  /// This message as a type-0 frame. Throws when it would not fit in one frame.
  public func frame() throws(WireError) -> Frame {
    let data: Data
    do { data = try WireJSON.encode(self) } catch { throw WireError(.internal, "cannot encode message: \(error)") }
    guard data.count <= WireLimits.maxPayload else {
      throw WireError(.invalid, "message of \(data.count) bytes does not fit in one frame")
    }
    return Frame(type: .json, payload: data)
  }

  public static func event(_ name: String, _ fields: some Encodable) throws -> WireMessage {
    .event(name: name, body: try JSONValue(encoding: fields))
  }
}

/// `{min, max}`: the protocol versions one side speaks.
public struct ProtocolRange: Codable, Sendable, Equatable {
  public var min: Int
  public var max: Int

  public init(min: Int, max: Int) {
    self.min = min
    self.max = max
  }

  /// The highest version both sides speak, if any.
  public func negotiate(with other: ProtocolRange) -> Int? {
    let low = Swift.max(min, other.min)
    let high = Swift.min(max, other.max)
    return low <= high ? high : nil
  }
}

/// Durations in milliseconds, as every helper result carries them.
///
/// `helper` is the whole request as the helper measured it. `guest` is what the guest reported for its own
/// part, when it reports one. `guestRoundTrip` is how long the helper waited on the guest, connect included.
public struct Timing: Codable, Sendable, Equatable {
  public var helper: Double
  public var guest: Double?
  public var guestRoundTrip: Double?
  /// Named parts of `helper`, for lifecycle calls (`clone`, `start`, `agent`, `save`, ...).
  public var phases: [String: Double]?

  public init(helper: Double = 0, guest: Double? = nil, guestRoundTrip: Double? = nil, phases: [String: Double]? = nil) {
    self.helper = helper
    self.guest = guest
    self.guestRoundTrip = guestRoundTrip
    self.phases = phases
  }
}

/// A monotonic stopwatch in milliseconds.
public struct Stopwatch: Sendable {
  private let start = DispatchTime.now().uptimeNanoseconds
  public init() {}
  public var ms: Double {
    let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
    return (elapsed * 1000).rounded() / 1000
  }
}
