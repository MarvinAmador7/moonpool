import Foundation
import Testing

@testable import MoonpoolWire

/// A fixed-seed generator, so a failing fuzz case can be replayed.
struct SplitMix64: RandomNumberGenerator {
  var state: UInt64
  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }
}

func header(_ length: UInt32, type: UInt8) -> [UInt8] {
  [UInt8(length >> 24), UInt8(length >> 16 & 0xff), UInt8(length >> 8 & 0xff), UInt8(length & 0xff), type]
}

@Suite struct FrameTests {
  @Test(arguments: FrameType.allCases)
  func `a frame survives a round trip`(type: FrameType) throws {
    let frame = Frame(type: type, payload: Data([1, 2, 3, 0, 255]))
    let bytes = try frame.encoded()
    #expect(bytes.count == 5 + 5)
    #expect(Array(bytes.prefix(5)) == [0, 0, 0, 6, type.rawValue])
    #expect(try Frame.parseAll(bytes) == [frame])
  }

  @Test func `an empty payload is a frame of length 1`() throws {
    let bytes = try Frame(type: .stdin).encoded()
    #expect(Array(bytes) == [0, 0, 0, 1, 1])
    #expect(try Frame.parseAll(bytes) == [Frame(type: .stdin)])
  }

  @Test func `the largest frame is accepted and one byte more is refused`() throws {
    let largest = Frame(type: .data, payload: Data(count: WireLimits.maxPayload))
    #expect(try Frame.parseAll(try largest.encoded()) == [largest])
    #expect(throws: FrameError.tooLong(length: WireLimits.maxFrameLength + 1)) {
      try Frame(type: .data, payload: Data(count: WireLimits.maxPayload + 1)).encoded()
    }
    var parser = FrameParser()
    parser.append(header(UInt32(WireLimits.maxFrameLength + 1), type: 4))
    #expect(throws: FrameError.tooLong(length: WireLimits.maxFrameLength + 1)) { try parser.next() }
  }

  @Test func `an oversized length is refused from the header alone`() {
    var parser = FrameParser()
    parser.append([0xff, 0xff, 0xff, 0xff])
    #expect(throws: FrameError.tooLong(length: 0xffff_ffff)) { try parser.next() }
    // The parser stays failed and holds nothing.
    parser.append([0, 0, 0, 1, 0])
    #expect(throws: FrameError.tooLong(length: 0xffff_ffff)) { try parser.next() }
    #expect(parser.bufferedCount <= 5)
  }

  @Test func `a zero length is refused`() {
    var parser = FrameParser()
    parser.append([0, 0, 0, 0])
    #expect(throws: FrameError.emptyFrame) { try parser.next() }
  }

  @Test(arguments: [UInt8(5), 6, 0x7f, 0x80, 0xff])
  func `an unknown type is refused before its payload arrives`(type: UInt8) {
    var parser = FrameParser()
    parser.append(header(1000, type: type))
    #expect(throws: FrameError.unknownType(type)) { try parser.next() }
  }

  @Test func `a stream that ends inside a frame is truncated`() throws {
    let bytes = try Frame(type: .stdout, payload: Data(repeating: 7, count: 100)).encoded()
    for cut in 1..<bytes.count {
      var parser = FrameParser()
      parser.append(bytes.prefix(cut))
      #expect(try parser.next() == nil)
      #expect(throws: FrameError.self) { try parser.finish() }
      #expect(throws: FrameError.self) { try Frame.parseAll(bytes.prefix(cut)) }
    }
  }

  @Test func `frames arrive whole however the bytes are split`() throws {
    var generator = SplitMix64(state: 42)
    var expected: [Frame] = []
    var stream = Data()
    for _ in 0..<200 {
      let type = FrameType.allCases.randomElement(using: &generator)!
      let size = Int.random(in: 0...3000, using: &generator)
      let frame = Frame(type: type, payload: Data((0..<size).map { _ in UInt8.random(in: 0...255, using: &generator) }))
      expected.append(frame)
      stream.append(try frame.encoded())
    }
    for chunk in [1, 2, 3, 5, 7, 4096, 65536] {
      var parser = FrameParser()
      var got: [Frame] = []
      var offset = 0
      while offset < stream.count {
        let end = min(stream.count, offset + chunk)
        // A slice with a non-zero start index: the parser must not assume zero-based data.
        parser.append(stream[offset..<end])
        offset = end
        while let frame = try parser.next() { got.append(frame) }
      }
      try parser.finish()
      #expect(got == expected)
    }
  }

  @Test func `random bytes never trap the parser`() {
    var generator = SplitMix64(state: 7)
    for _ in 0..<20_000 {
      let size = Int.random(in: 0...64, using: &generator)
      var bytes = (0..<size).map { _ in UInt8.random(in: 0...255, using: &generator) }
      // Half the cases get a plausible header, so the body paths are reached too.
      if size >= 5, Bool.random(using: &generator) {
        bytes[0] = 0
        bytes[1] = 0
        bytes[2] = 0
        bytes[3] = UInt8.random(in: 0...70, using: &generator)
        bytes[4] = UInt8.random(in: 0...6, using: &generator)
      }
      var parser = FrameParser()
      parser.append(bytes)
      do {
        while let frame = try parser.next() {
          #expect(frame.payload.count <= WireLimits.maxPayload)
          if frame.type == .json { _ = try? WireMessage(frame: frame) }
        }
        try parser.finish()
      } catch {
        // Typed throws: the only way out of the parser is a FrameError.
        let _: FrameError = error
      }
    }
  }

  @Test func `mutated valid frames never trap the parser or the decoder`() throws {
    var generator = SplitMix64(state: 99)
    let message = WireMessage.request(id: 1, method: "exec.start", params: ["argv": ["true"], "env": ["A": "b"]])
    let valid = try message.frame().encoded()
    for _ in 0..<20_000 {
      var bytes = Array(valid)
      for _ in 0..<Int.random(in: 1...4, using: &generator) {
        bytes[Int.random(in: 0..<bytes.count, using: &generator)] = UInt8.random(in: 0...255, using: &generator)
      }
      if Bool.random(using: &generator) { bytes.removeLast(Int.random(in: 0..<bytes.count, using: &generator)) }
      var parser = FrameParser()
      parser.append(bytes)
      while let frame = try? parser.next() {
        _ = try? WireMessage(frame: frame)
      }
    }
  }
}

@Suite struct MessageTests {
  func decode(_ json: String) throws -> WireMessage {
    try WireMessage(frame: Frame(type: .json, payload: Data(json.utf8)))
  }

  @Test func `each message shape decodes`() throws {
    #expect(try decode(#"{"id":7,"method":"ping","params":{}}"#) == .request(id: 7, method: "ping", params: [:]))
    #expect(try decode(#"{"id":7,"method":"ping"}"#) == .request(id: 7, method: "ping", params: [:]))
    #expect(try decode(#"{"id":7,"result":{"ok":true}}"#) == .result(id: 7, ["ok": true]))
    #expect(
      try decode(#"{"id":7,"error":{"code":"not_found","message":"no VM x","hint":"list them"}}"#)
        == .failure(id: 7, WireError(.notFound, "no VM x", hint: "list them")))
    #expect(
      try decode(#"{"event":"exit","code":0,"bytes":{"stdout":3,"stderr":0}}"#)
        == .event(name: "exit", body: ["event": "exit", "code": 0, "bytes": ["stdout": 3, "stderr": 0]]))
  }

  @Test func `an unknown error code becomes internal and keeps its message`() throws {
    #expect(
      try decode(#"{"id":1,"error":{"code":"egress_denied","message":"nope"}}"#)
        == .failure(id: 1, WireError(.internal, "nope")))
  }

  @Test(arguments: [
    "", "{", "[]", "null", "7", #""x""#, "{}", #"{"id":1}"#, #"{"id":-1,"method":"x"}"#, #"{"id":"a","method":"x"}"#,
    #"{"id":1,"method":7}"#, #"{"event":7}"#, #"{"id":1.5,"result":1}"#, #"{"id":1,"error":"x"}"#,
    "\u{0}\u{1}", #"{"id":18446744073709551616,"method":"x"}"#,
  ])
  func `a malformed message is invalid, never a trap`(json: String) {
    #expect(throws: WireError.self) { try decode(json) }
  }

  @Test func `deeply nested JSON is refused without a crash`() {
    let depth = 100_000
    let json = String(repeating: "[", count: depth) + String(repeating: "]", count: depth)
    #expect(throws: WireError.self) { try decode(#"{"id":1,"result":"# + json + "}") }
  }

  @Test func `invalid UTF-8 is refused`() {
    let frame = Frame(type: .json, payload: Data([0x7b, 0x22, 0xff, 0xfe, 0x22, 0x3a, 0x31, 0x7d]))
    #expect(throws: WireError.self) { try WireMessage(frame: frame) }
  }

  @Test func `a non-JSON frame is not a message`() {
    #expect(throws: WireError.self) { try WireMessage(frame: Frame(type: .stdout, payload: Data("{}".utf8))) }
  }

  @Test func `messages survive a round trip`() throws {
    let messages: [WireMessage] = [
      .request(id: 1, method: "vm.create", params: ["name": "a", "cpus": 2, "memory": ["maxMb": 512]]),
      .result(id: 2, ["ms": ["helper": 1.25], "list": [1, "two", nil, false]]),
      .failure(id: 3, WireError(.noCapacity, "full", hint: "park one")),
      .event(name: "vm.state", body: ["event": "vm.state", "vm": "vm-1", "state": "running"]),
    ]
    for message in messages {
      #expect(try WireMessage(frame: try message.frame()) == message)
    }
  }

  @Test func `a message too large for one frame is refused when sent`() {
    let big = WireMessage.result(id: 1, .string(String(repeating: "a", count: WireLimits.maxPayload)))
    #expect(throws: WireError.self) { try big.frame() }
  }

  @Test func `protocol ranges negotiate the highest common version`() {
    #expect(ProtocolRange(min: 1, max: 3).negotiate(with: ProtocolRange(min: 2, max: 5)) == 3)
    #expect(ProtocolRange(min: 1, max: 1).negotiate(with: ProtocolRange(min: 2, max: 5)) == nil)
  }

  @Test func `typed models decode leniently and bound what they keep`() throws {
    let exit = try JSONValue.object([
      "code": nil, "signal": 9, "timedOut": true, "bytes": ["stdout": 10, "stderr": 0],
    ]).decode(ExitStatus.self)
    #expect(exit.code == nil && exit.signal == "9" && exit.timedOut && exit.bytes.stdout == 10)
    #expect(throws: (any Error).self) { try JSONValue.object(["code": 0]).decode(ExitStatus.self) }
    #expect(throws: (any Error).self) {
      try JSONValue.object(["code": 0, "bytes": ["stdout": -1, "stderr": 0]]).decode(ExitStatus.self)
    }
    let hello = try JSONValue.object(["agent": .string(String(repeating: "x", count: 5000)), "protocol": 1])
      .decode(GuestWire.HelloResult.self)
    #expect(hello.agent.count == 128 && hello.generation == 0)
    let memory = try JSONValue.object(["maxMb": 512]).decode(Memory.self)
    #expect(memory.max == .mib(512) && memory.floor == .mib(256))
  }
}

@Suite struct ChannelTests {
  @Test func `frames cross a socket pair and a close is a clean end`() async throws {
    let (a, b) = try UnixSocket.pair()
    let left = FrameChannel(fd: a)
    let right = FrameChannel(fd: b)
    try await left.send(Frame(type: .stdout, payload: Data("hello".utf8)))
    try await left.send(.request(id: 1, method: "ping", params: [:]))
    #expect(try await right.receive() == Frame(type: .stdout, payload: Data("hello".utf8)))
    #expect(try await right.receiveMessage() == .request(id: 1, method: "ping", params: [:]))
    left.close()
    #expect(try await right.receive() == nil)
  }

  @Test func `a read times out`() async throws {
    let (a, b) = try UnixSocket.pair()
    let left = FrameChannel(fd: a)
    let right = FrameChannel(fd: b)
    await #expect(throws: WireError.self) { try await right.receive(timeoutMs: 30) }
    _ = left
  }

  @Test func `a peer that closes inside a frame is an error`() async throws {
    let (a, b) = try UnixSocket.pair()
    let right = FrameChannel(fd: b)
    let partial: [UInt8] = [0, 0, 0, 10, 2, 1, 2]
    #expect(write(a, partial, partial.count) == partial.count)
    close(a)
    await #expect(throws: FrameError.self) { try await right.receive() }
  }

  @Test func `an exclusive file refuses an existing path and a symlink`() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("mp-wire-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("out").path
    let fd = try HostFile.createExclusive(path: path, mode: 0o640)
    close(fd)
    var info = stat()
    #expect(stat(path, &info) == 0 && info.st_mode & 0o777 == 0o640)
    #expect(throws: WireError.self) { try HostFile.createExclusive(path: path) }
    let link = directory.appendingPathComponent("link").path
    #expect(symlink(directory.appendingPathComponent("target").path, link) == 0)
    #expect(throws: WireError.self) { try HostFile.createExclusive(path: link) }
    #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("target").path))
  }
}
