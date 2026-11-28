import Foundation

/// The frame types shared by the socket protocol (SPEC §3.2) and the guest protocol (§3.5).
public enum FrameType: UInt8, Sendable, CaseIterable {
  /// A JSON message.
  case json = 0
  /// Bytes for the stdin of the exec bound to this connection. An empty frame closes stdin.
  case stdin = 1
  case stdout = 2
  case stderr = 3
  /// Copy or patch data.
  case data = 4
}

public enum WireLimits {
  /// The largest value the length field may hold. The length counts the type byte and the payload.
  public static let maxFrameLength = 1 << 20
  /// The largest payload one frame can carry.
  public static let maxPayload = maxFrameLength - 1
  /// Bytes before the payload: the `u32` length and the type byte.
  public static let headerSize = 5
}

/// One frame: `u32 length (big-endian) | u8 type | payload`.
public struct Frame: Sendable, Equatable {
  public var type: FrameType
  public var payload: Data

  public init(type: FrameType, payload: Data = Data()) {
    self.type = type
    self.payload = payload
  }

  /// The bytes of this frame on the wire. Throws when the payload is larger than one frame may carry.
  public func encoded() throws(FrameError) -> Data {
    guard payload.count <= WireLimits.maxPayload else { throw .tooLong(length: payload.count + 1) }
    let length = UInt32(payload.count + 1)
    var out = Data(capacity: WireLimits.headerSize + payload.count)
    out.append(UInt8(truncatingIfNeeded: length >> 24))
    out.append(UInt8(truncatingIfNeeded: length >> 16))
    out.append(UInt8(truncatingIfNeeded: length >> 8))
    out.append(UInt8(truncatingIfNeeded: length))
    out.append(type.rawValue)
    out.append(payload)
    return out
  }
}

/// Why a byte stream is not a valid sequence of frames. Any of these closes the connection.
public enum FrameError: Error, Equatable, Sendable, CustomStringConvertible {
  /// The length field was zero: a frame always has a type byte.
  case emptyFrame
  /// The length field was above `WireLimits.maxFrameLength`.
  case tooLong(length: Int)
  case unknownType(UInt8)
  /// The stream ended inside a frame.
  case truncated(have: Int, need: Int)

  public var description: String {
    switch self {
    case .emptyFrame: "frame length is 0; a frame carries at least its type byte"
    case .tooLong(let length): "frame length \(length) is above the \(WireLimits.maxFrameLength) byte limit"
    case .unknownType(let type): "unknown frame type \(type)"
    case .truncated(let have, let need): "stream ended inside a frame (\(have) of \(need) bytes)"
    }
  }
}

/// An incremental frame parser. Feed it bytes as they arrive and take frames out.
///
/// It never traps on any input and never buffers more than one frame plus what the caller appended.
/// After it throws, the stream is unusable: the caller closes the connection.
public struct FrameParser: Sendable {
  private var buffer: [UInt8] = []
  private var offset = 0
  private var failed: FrameError?

  public init() {}

  /// Bytes received and not yet returned as frames.
  public var bufferedCount: Int { buffer.count - offset }

  public mutating func append(_ bytes: some Sequence<UInt8>) {
    compact()
    buffer.append(contentsOf: bytes)
  }

  public mutating func append(_ bytes: UnsafeRawBufferPointer) {
    compact()
    buffer.append(contentsOf: bytes)
  }

  /// The next whole frame, or `nil` when more bytes are needed.
  public mutating func next() throws(FrameError) -> Frame? {
    if let failed { throw failed }
    let available = buffer.count - offset
    guard available >= 4 else { return nil }
    let length =
      Int(buffer[offset]) << 24 | Int(buffer[offset + 1]) << 16 | Int(buffer[offset + 2]) << 8
      | Int(buffer[offset + 3])
    guard length >= 1 else { throw fail(.emptyFrame) }
    guard length <= WireLimits.maxFrameLength else { throw fail(.tooLong(length: length)) }
    // Reject an unknown type as soon as its byte arrives, without waiting for the payload.
    guard available >= 5 else { return nil }
    guard let type = FrameType(rawValue: buffer[offset + 4]) else {
      throw fail(.unknownType(buffer[offset + 4]))
    }
    guard available >= 4 + length else { return nil }
    let start = offset + 5
    let end = offset + 4 + length
    let payload = Data(buffer[start..<end])
    offset = end
    return Frame(type: type, payload: payload)
  }

  /// Call when the stream ends. Throws if it ended inside a frame.
  public func finish() throws(FrameError) {
    if let failed { throw failed }
    let available = buffer.count - offset
    guard available > 0 else { return }
    var need = WireLimits.headerSize
    if available >= 4 {
      let length =
        Int(buffer[offset]) << 24 | Int(buffer[offset + 1]) << 16 | Int(buffer[offset + 2]) << 8
        | Int(buffer[offset + 3])
      need = 4 + length
    }
    throw .truncated(have: available, need: need)
  }

  private mutating func fail(_ error: FrameError) -> FrameError {
    failed = error
    buffer = []
    offset = 0
    return error
  }

  private mutating func compact() {
    guard offset > 0 else { return }
    if offset == buffer.count {
      buffer.removeAll(keepingCapacity: true)
    } else {
      buffer.removeFirst(offset)
    }
    offset = 0
  }
}

extension Frame {
  /// Parses a buffer that must hold exactly a sequence of whole frames.
  public static func parseAll(_ data: Data) throws(FrameError) -> [Frame] {
    var parser = FrameParser()
    parser.append(data)
    var frames: [Frame] = []
    while let frame = try parser.next() { frames.append(frame) }
    try parser.finish()
    return frames
  }
}
