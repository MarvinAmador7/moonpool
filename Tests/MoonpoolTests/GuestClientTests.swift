import Foundation
import MoonpoolTestSupport
import Testing

@testable import Moonpool

/// Drains an exec session into its parts.
func drain(_ session: any ExecSession) async throws -> (stdout: Data, stderr: Data, status: MoonpoolWire.ExitStatus) {
  var stdout = Data()
  var stderr = Data()
  while true {
    switch try await session.next() {
    case .started: continue
    case .stdout(let data): stdout.append(data)
    case .stderr(let data): stderr.append(data)
    case .exit(let status): return (stdout, stderr, status)
    }
  }
}

func expectError(_ code: ErrorCode, _ body: () async throws -> Void, sourceLocation: SourceLocation = #_sourceLocation) async {
  do {
    try await body()
    Issue.record("expected \(code.rawValue), but nothing was thrown", sourceLocation: sourceLocation)
  } catch let error as MoonpoolError {
    #expect(error.code == code, "\(error)", sourceLocation: sourceLocation)
  } catch {
    Issue.record("expected \(code.rawValue), got \(error)", sourceLocation: sourceLocation)
  }
}

@Suite struct GuestClientTests {
  let fake: FakeAgent
  let agent: FramedGuestAgent

  init() throws {
    fake = try FakeAgent()
    agent = FramedGuestAgent(transport: fake.transport)
  }

  @Test func `hello reports the agent, and a call gets its reply`() async throws {
    let hello = try await agent.hello(timeoutMs: 2000)
    #expect(hello.agent == "fake-agent/1" && hello.protocol == 1 && hello.generation == 0 && hello.bootMs == 12.5 && hello.rootfs == true)
    let reply = try await agent.call("ping", [:], timeoutMs: 2000)
    #expect(reply.guestMs == 0.01)
    #expect(reply.roundTripMs > 0)
    let stats = try await agent.call("stats", [:], timeoutMs: 2000)
    #expect(stats.result["memAvailableKb"]?.intValue == 400_000)
  }

  @Test func `an agent from the future is refused as unsupported`() async {
    fake.setFault(.futureProtocol)
    await expectError(.unsupported) { _ = try await agent.hello(timeoutMs: 2000) }
  }

  @Test func `a silent agent is a timeout`() async {
    fake.setFault(.silent)
    await expectError(.timeout) { _ = try await agent.hello(timeoutMs: 100) }
  }

  @Test func `an unknown method keeps the agent's error`() async {
    await expectError(.unsupported) { _ = try await agent.call("nope", [:], timeoutMs: 2000) }
  }

  @Test func `exec streams stdout and the exit event`() async throws {
    let session = try await agent.exec(ExecRequest(argv: ["echo", "hello", "world"]))
    let done = try await drain(session)
    #expect(String(decoding: done.stdout, as: UTF8.self) == "hello world\n")
    #expect(done.status.code == 0 && done.status.bytes == StreamBytes(stdout: 12, stderr: 0))
    #expect(done.status.cost?.cpuMs == 0.5)
    await expectError(.invalid) { _ = try await session.next() }
  }

  @Test func `exec carries stderr, the exit code, env and cwd`() async throws {
    var done = try await drain(try await agent.exec(ExecRequest(argv: ["stderr", "oops"])))
    #expect(String(decoding: done.stderr, as: UTF8.self) == "oops\n" && done.status.code == 3)
    done = try await drain(try await agent.exec(ExecRequest(argv: ["exit", "42"])))
    #expect(done.status.code == 42 && done.stdout.isEmpty)
    done = try await drain(try await agent.exec(ExecRequest(argv: ["env", "KEY"], env: ["KEY": "value"])))
    #expect(String(decoding: done.stdout, as: UTF8.self) == "value")
    done = try await drain(try await agent.exec(ExecRequest(argv: ["pwd"], cwd: "/work/repo")))
    #expect(String(decoding: done.stdout, as: UTF8.self) == "/work/repo")
  }

  @Test func `the memory and pid limits reach the agent in the exec request`() async throws {
    _ = try await drain(try await agent.exec(ExecRequest(argv: ["true"], memoryMb: 256, maxPids: 64)))
    // Absent limits stay absent: today's behaviour is no cap.
    _ = try await drain(try await agent.exec(ExecRequest(argv: ["true"])))
    let execs = fake.state.withLock { $0.execs }
    #expect(execs.count == 2)
    #expect(execs[0].memoryMb == 256 && execs[0].maxPids == 64)
    #expect(execs[1].memoryMb == nil && execs[1].maxPids == nil)
  }

  @Test func `ws.branch carries cpusEach to the agent`() async throws {
    let capped = try await agent.call("ws.branch", ["ws": "ws-1", "count": 8, "cpusEach": 1.0], timeoutMs: 2000)
    #expect(capped.result["branches"]?.arrayValue?.count == 8)
    #expect(capped.result["echo"]?["cpusEach"]?.doubleValue == 1.0)
    // A fractional cap round-trips as a number.
    let half = try await agent.call("ws.branch", ["ws": "ws-1", "count": 2, "cpusEach": 0.5], timeoutMs: 2000)
    #expect(half.result["echo"]?["cpusEach"]?.doubleValue == 0.5)
    // Absent cpusEach stays absent: no cap, as before.
    let uncapped = try await agent.call("ws.branch", ["ws": "ws-1", "count": 2], timeoutMs: 2000)
    #expect(uncapped.result["echo"]?["cpusEach"] == nil)
  }

  @Test func `stdin reaches the process and an empty frame closes it`() async throws {
    let session = try await agent.exec(ExecRequest(argv: ["cat"], stdin: true))
    let payload = Data((0..<(3 << 20)).map { UInt8(truncatingIfNeeded: $0) })  // three frames' worth
    async let done = drain(session)
    try await session.write(payload)
    try await session.closeStdin()
    let result = try await done
    #expect(result.stdout == payload)
    #expect(result.status.bytes.stdout == UInt64(payload.count))
  }

  @Test func `a signal ends the process`() async throws {
    let session = try await agent.exec(ExecRequest(argv: ["sleep", "5000"]))
    try await session.signal(15)
    let done = try await drain(session)
    #expect(done.status.code == nil && done.status.signal == "SIG15")
  }

  @Test func `the guest's timeout is reported`() async throws {
    let done = try await drain(try await agent.exec(ExecRequest(argv: ["sleep", "5000"], timeoutMs: 50)))
    #expect(done.status.timedOut && done.status.code == nil)
  }

  @Test func `a program the agent cannot start is its error, not an exit`() async {
    await expectError(.notFound) { _ = try await drain(try await agent.exec(ExecRequest(argv: ["nope"]))) }
  }

  @Test func `large output arrives whole and the counts match`() async throws {
    let done = try await drain(try await agent.exec(ExecRequest(argv: ["spew", "5000000"])))
    #expect(done.stdout.count == 5_000_000 && done.status.bytes.stdout == 5_000_000 && done.status.truncated == nil)
  }

  @Test func `output cut at the cap is reported as truncated`() async throws {
    let done = try await drain(try await agent.exec(ExecRequest(argv: ["spew", "300000"], outputCapBytes: 100_000)))
    #expect(done.stdout.count == 100_000)
    #expect(done.status.bytes.stdout == 300_000 && done.status.truncated == StreamBytes(stdout: 200_000, stderr: 0))
  }

  // Everything below is the agent misbehaving. Each must end in an error, never in a wrong result or a trap.

  @Test func `a byte count that does not match what arrived fails the exec`() async {
    fake.setFault(.overstateBytes)
    await expectError(.internal) { _ = try await drain(try await agent.exec(ExecRequest(argv: ["echo", "x"]))) }
  }

  @Test func `output past the cap fails the exec`() async {
    fake.setFault(.ignoreCap)
    await expectError(.internal) {
      _ = try await drain(try await agent.exec(ExecRequest(argv: ["spew", "300000"], outputCapBytes: 1000)))
    }
  }

  @Test func `an oversized frame from the agent closes the connection`() async {
    fake.setFault(.oversizedFrame)
    await #expect(throws: FrameError.self) { _ = try await drain(try await agent.exec(ExecRequest(argv: ["echo", "x"]))) }
    await #expect(throws: FrameError.self) { _ = try await agent.call("ping", [:], timeoutMs: 2000) }
  }

  @Test func `an unknown frame type from the agent closes the connection`() async {
    fake.setFault(.unknownFrameType)
    await #expect(throws: FrameError.unknownType(9)) { _ = try await agent.call("ping", [:], timeoutMs: 2000) }
  }

  @Test func `a frame cut short is an error`() async {
    fake.setFault(.truncatedFrame)
    await #expect(throws: FrameError.self) { _ = try await drain(try await agent.exec(ExecRequest(argv: ["echo", "x"]))) }
  }

  @Test func `a connection closed before the exit event is an error`() async {
    fake.setFault(.noExitEvent)
    await expectError(.unavailable) { _ = try await drain(try await agent.exec(ExecRequest(argv: ["echo", "x"]))) }
  }

  @Test func `an exec that outlives its timeout is cut by the helper's watchdog`() async {
    fake.setFault(.ignoreTimeout)
    // The watchdog waits timeoutMs plus a 5 s grace; the fake sleeps longer than both.
    await expectError(.timeout) {
      _ = try await drain(try await agent.exec(ExecRequest(argv: ["sleep", "9000"], timeoutMs: 100)))
    }
  }

  @Test func `copy in and out round trip, with the count checked`() async throws {
    let payload = Data((0..<2_500_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
    let chunks = Locked([payload.prefix(1_000_000), payload.dropFirst(1_000_000)])
    _ = try await agent.copyIn(path: "/work/in.bundle", mode: 0o640, size: UInt64(payload.count), source: {
      chunks.withLock { $0.isEmpty ? nil : Data($0.removeFirst()) }
    }, timeoutMs: 5000)
    #expect(fake.state.withLock { $0.files["/work/in.bundle"] } == FakeAgent.File(data: payload, mode: 0o640))
    let received = Locked(Data())
    let out = try await agent.copyOut(path: "/work/in.bundle", maxBytes: 1 << 30) { data in received.withLock { $0.append(data) } }
    #expect(out.bytes == UInt64(payload.count) && received.withLock { $0 } == payload)
  }

  @Test func `copy in refuses a source that is not the size announced`() async {
    for (announced, actual) in [(10, 5), (5, 10)] {
      let sent = Locked(false)
      await expectError(.invalid) {
        _ = try await agent.copyIn(path: "/x", mode: 0o644, size: UInt64(announced), source: {
          sent.withLock { done -> Data? in
            defer { done = true }
            return done ? nil : Data(count: actual)
          }
        }, timeoutMs: 2000)
      }
    }
  }

  @Test func `the agent's refusal of a copy is its error`() async {
    await expectError(.notFound) { _ = try await agent.copyOut(path: "/missing", maxBytes: 100) { _ in } }
    let sent = Locked(false)
    await expectError(.invalid) {
      _ = try await agent.copyIn(path: "/proc/x", mode: 0o644, size: 3, source: {
        sent.withLock { done -> Data? in
          defer { done = true }
          return done ? nil : Data(count: 3)
        }
      }, timeoutMs: 2000)
    }
  }

  @Test func `copy out fails when the count is wrong, the end is missing or the limit is passed`() async {
    fake.state.withLock { $0.files["/f"] = .init(data: Data(count: 4096), mode: 0o644) }
    await expectError(.invalid) { _ = try await agent.copyOut(path: "/f", maxBytes: 4095) { _ in } }
    fake.setFault(.overstateBytes)
    await expectError(.internal) { _ = try await agent.copyOut(path: "/f", maxBytes: 1 << 20) { _ in } }
    fake.setFault(.noExitEvent)
    await expectError(.unavailable) { _ = try await agent.copyOut(path: "/f", maxBytes: 1 << 20) { _ in } }
  }

  @Test func `workspace calls pass through and export streams the patch`() async throws {
    let opened = try await agent.call("ws.open", ["path": "/work/repo"], timeoutMs: 2000)
    #expect(opened.result["ws"]?.stringValue == "ws-1" && opened.result["base"]?.stringValue == "base-0")
    let began = try await agent.call("ws.begin", ["ws": "ws-1", "name": "try-null-check"], timeoutMs: 2000)
    #expect(began.result["tx"]?.stringValue == "try-null-check" && began.guestMs == 1.5)
    let patch = Locked(Data())
    let exported = try await agent.stream("ws.export", ["ws": "ws-1", "tx": "try-null-check"], maxBytes: 1 << 20) { data in
      patch.withLock { $0.append(data) }
    }
    #expect(exported.result["entries"]?.intValue == 1 && exported.bytes == 14)
    #expect(patch.withLock { $0 } == Data("fake-tar-bytes".utf8))
  }
}
