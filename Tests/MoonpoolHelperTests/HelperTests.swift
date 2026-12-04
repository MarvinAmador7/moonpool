import Foundation
import Moonpool
import MoonpoolClient
import MoonpoolHelper
import MoonpoolTestSupport
import Testing

/// Runs blocking client code off the cooperative pool.
@discardableResult
func blocking<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
  try await withCheckedThrowingContinuation { continuation in
    DispatchQueue.global().async { continuation.resume(with: Result { try body() }) }
  }
}

func expectCode(_ code: ErrorCode, _ body: @escaping @Sendable () throws -> Void, sourceLocation: SourceLocation = #_sourceLocation) async {
  do {
    try await blocking(body)
    Issue.record("expected \(code.rawValue), but nothing was thrown", sourceLocation: sourceLocation)
  } catch let error as WireError {
    #expect(error.code == code, "\(error)", sourceLocation: sourceLocation)
  } catch {
    Issue.record("expected \(code.rawValue), got \(error)", sourceLocation: sourceLocation)
  }
}

/// A helper serving a sandbox home, with a fake hypervisor and a fake agent behind it.
final class Fixture: Sendable {
  let sandbox: Sandbox
  let server: HelperServer

  init(config: HelperConfig? = nil, options: MoonpoolOptions = .init()) async throws {
    var options = options
    // HelperTests exercises the socket protocol, not memory reclaim (that has its own suite, ReclaimTests).
    // With reclaim on, every server boots a throwaway reclaim-probe VM whose events pollute this suite's
    // event stream and whose teardown races the home's removal, so keep it off here.
    options.reclaim.enabled = false
    sandbox = try await Sandbox(options: options)
    var config = config ?? HelperConfig()
    if config.idleExit == .seconds(120) { config.idleExit = nil }
    server = HelperServer(pool: sandbox.pool, config: config)
    try server.start()
  }

  var options: MoonpoolClient.Options {
    var options = MoonpoolClient.Options()
    options.home = sandbox.home
    options.startHelper = false
    return options
  }

  func client(events: Bool = false) async throws -> MoonpoolClient {
    var options = options
    options.events = events
    return try await blocking { [options] in try MoonpoolClient(options) }
  }

  /// A VM that is created and booted, by id.
  func bootedVM(_ client: MoonpoolClient, name: String = "alpha") async throws -> String {
    try await blocking {
      let created = try client.call("vm.create", ["name": .string(name), "template": "base", "cpus": 1, "memory": ["maxMb": 512]])
      let id = try #require(created["vm"]?["id"]?.stringValue)
      try client.call("vm.boot", ["vm": .string(id)])
      return id
    }
  }

  func stop() async { await server.stop(reason: "test over") }

  /// Stops the fixture from a plain (non-async) `defer`. A direct `await` in a `defer` body needs Swift
  /// 6.4, but CI builds on the stable toolchain (6.3), so the stop runs in a `Task` the defer fires — which
  /// holds the fixture alive until the stop finishes and its home is removed. Idempotent with `stop()`, so
  /// a test that also calls `await stop()` explicitly keeps its deterministic cleanup; this is the safety
  /// net for early returns and throws. Do not "simplify" it back to `defer { await stop() }`: that fails to
  /// compile on 6.3.
  func stopFromDefer() { Task { await stop() } }
}

@Suite struct HelperTests {
  @Test func `the socket is private and hello names the helper`() async throws {
    let fixture = try await Fixture()
    defer { fixture.stopFromDefer() }
    var info = stat()
    #expect(stat(fixture.server.socketPath, &info) == 0 && info.st_mode & 0o777 == 0o600 && info.st_mode & S_IFMT == S_IFSOCK)
    #expect(stat(fixture.sandbox.home.appendingPathComponent("run").path, &info) == 0 && info.st_mode & 0o777 == 0o700)
    let client = try await fixture.client()
    #expect(client.hello.helper.hasPrefix("moonpoold/") && client.hello.protocol == 1)
    #expect(client.hello.capabilities.contains("saveRestore") && !client.hello.capabilities.contains("tlsTerminate"))
    // Both the default disk fork and the experimental live fork are advertised (SPEC §3.2, §4.3).
    #expect(client.hello.capabilities.contains("diskFork") && client.hello.capabilities.contains("fork"))
    await fixture.stop()
    #expect(!FileManager.default.fileExists(atPath: fixture.server.socketPath))
  }

  @Test func `a live fork over the socket returns running children, each with its own id`() async throws {
    let fixture = try await Fixture()
    defer { fixture.stopFromDefer() }
    let client = try await fixture.client()
    let id = try await fixture.bootedVM(client)
    try await blocking {
      let forked = try client.call("vm.fork", ["vm": .string(id), "count": 2, "live": true])
      let vms = try #require(forked["vms"]?.arrayValue)
      #expect(vms.count == 2)
      let childIds = vms.compactMap { $0["id"]?.stringValue }
      #expect(Set(childIds).count == 2 && !childIds.contains(id))
      for child in vms {
        #expect(child["state"] == "running")
        #expect(child["labels"]?["moonpool.fork"] == "live" && child["labels"]?["moonpool.forkOf"] == .string(id))
      }
      // Parent and both children are now running.
      #expect(try client.call("vm.list")["vms"]?.arrayValue?.count == 3)
    }
    await fixture.stop()
  }

  @Test func `a connection that does not start with a good hello is refused`() async throws {
    let fixture = try await Fixture()
    defer { fixture.stopFromDefer() }
    let path = fixture.server.socketPath
    func exchange(_ message: WireMessage) async throws -> WireMessage {
      let channel = FrameChannel(fd: try UnixSocket.connect(path: path))
      try await channel.send(message)
      return try await channel.receiveMessage(timeoutMs: 2000)
    }
    guard case .failure(7, let wrongFirst) = try await exchange(.request(id: 7, method: "vm.list", params: [:])) else {
      Issue.record("expected a failure")
      return
    }
    #expect(wrongFirst.code == .invalid && wrongFirst.hint?.contains("hello") == true)
    guard case .failure(1, let future) = try await exchange(.request(id: 1, method: "hello", params: ["sdk": "x", "protocol": ["min": 5, "max": 9]])) else {
      Issue.record("expected a failure")
      return
    }
    #expect(future.code == .unsupported)
    guard case .failure(1, let malformed) = try await exchange(.request(id: 1, method: "hello", params: ["sdk": 7])) else {
      Issue.record("expected a failure")
      return
    }
    #expect(malformed.code == .invalid)

    // Garbage and an oversized header close the connection and leave the helper serving.
    for bytes: [UInt8] in [[0xff, 0xff, 0xff, 0xff, 0, 1, 2], [0, 0, 0, 0], [0, 0, 0, 3, 9, 1, 1], Array("GET / HTTP/1.1\r\n\r\n".utf8)] {
      let fd = try UnixSocket.connect(path: path)
      #expect(write(fd, bytes, bytes.count) == bytes.count)
      var buffer = [UInt8](repeating: 0, count: 64)
      #expect(read(fd, &buffer, 64) == 0)
      close(fd)
    }
    let client = try await fixture.client()
    #expect(try await blocking { try client.call("capacity.get")["budgetMb"]?.intValue != nil })
    await fixture.stop()
  }

  @Test func `create, boot, exec, park, wake and destroy, each with its durations`() async throws {
    let fixture = try await Fixture()
    defer { fixture.stopFromDefer() }
    let client = try await fixture.client()
    try await blocking {
      #expect(try client.call("template.list")["templates"]?.arrayValue?.first?["name"]?.stringValue == "base")

      let params: JSONValue = ["name": "alpha", "template": "base", "cpus": 1, "memory": ["maxMb": 512, "floorMb": 128], "labels": ["run": "r1"], "deleteAfterSeconds": 3600, "idemKey": "create-1"]
      let created = try client.call("vm.create", params)
      let id = try #require(created["vm"]?["id"]?.stringValue)
      #expect(created["created"] == true && created["vm"]?["state"] == "stopped" && created["vm"]?["deleteAt"]?.stringValue != nil)
      #expect(created["ms"]?["helper"]?.doubleValue != nil && created["ms"]?["phases"]?["clone"]?.doubleValue != nil)
      let again = try client.call("vm.create", params)
      #expect(again["created"] == false && again["vm"]?["id"]?.stringValue == id)

      let booted = try client.call("vm.boot", ["vm": .string(id)])
      #expect(booted["vm"]?["state"] == "running" && booted["ms"]?["guest"]?.doubleValue == 12.5)
      #expect(booted["ms"]?["phases"]?["start"]?.doubleValue != nil)

      let ran = try client.run(vm: id, ExecRequest(argv: ["echo", "hello"]))
      #expect(String(decoding: ran.stdout, as: UTF8.self) == "hello\n" && ran.status.code == 0)
      let ms = try #require(ran.status.ms)
      #expect(ms.helper > 0 && ms.guest != nil && ran.status.exec?.hasPrefix("x-") == true)

      #expect(try client.call("vm.ping", ["vm": .string(id)])["ms"]?["guest"]?.doubleValue == 0.01)
      #expect(try client.call("vm.stats", ["vm": .string(id)])["stats"]?["guest"]?["memAvailableKb"]?.intValue == 400_000)
      #expect(try client.call("capacity.get")["usedMb"]?.intValue == 512)
      #expect(try client.call("vm.list", ["labels": ["run": "r1"]])["vms"]?.arrayValue?.count == 1)
      #expect(try client.call("vm.list", ["labels": ["run": "other"]])["vms"]?.arrayValue?.isEmpty == true)

      let parked = try client.call("vm.park", ["vm": .string(id)])
      #expect(parked["parked"] == "memory" && parked["vm"]?["state"] == "parked" && parked["ms"]?["phases"]?["save"]?.doubleValue != nil)
      let woke = try client.call("vm.wake", ["vm": .string(id)])
      #expect(woke["woke"] == "memory" && woke["vm"]?["generation"]?.intValue == 1 && woke["ms"]?["phases"]?["restore"]?.doubleValue != nil)

      #expect(try client.call("vm.pause", ["vm": .string(id)])["vm"]?["state"] == "paused")
      #expect(try client.call("vm.resume", ["vm": .string(id)])["vm"]?["state"] == "running")
      #expect(try client.call("vm.extendTtl", ["vm": .string(id), "deleteAfterSeconds": 10])["vm"]?["deleteAt"]?.stringValue != nil)
      #expect(try client.call("gc.run")["destroyed"]?.arrayValue?.isEmpty == true)

      try client.call("vm.destroy", ["vm": .string(id)])
      try client.call("vm.destroy", ["vm": .string(id)])
      #expect(try client.call("vm.list")["vms"]?.arrayValue?.isEmpty == true)
    }
    await fixture.stop()
  }

  @Test func `a park that falls back to disk says so over the socket`() async throws {
    let fixture = try await Fixture()
    defer { fixture.stopFromDefer() }
    let client = try await fixture.client()
    let id = try await fixture.bootedVM(client)
    fixture.sandbox.hypervisor.behavior.withLock { $0.failSave = true }
    try await blocking {
      let parked = try client.call("vm.park", ["vm": .string(id)])
      #expect(parked["parked"] == "disk" && parked["reason"]?.stringValue?.contains("locked") == true)
      #expect(try client.call("vm.wake", ["vm": .string(id)])["woke"] == "disk")
    }
    await fixture.stop()
  }

  @Test func `an exec streams both ways on its own connection`() async throws {
    let fixture = try await Fixture()
    defer { fixture.stopFromDefer() }
    let client = try await fixture.client()
    let id = try await fixture.bootedVM(client)
    try await blocking {
      let exec = try client.exec(vm: id, ExecRequest(argv: ["cat"], stdin: true))
      // The reply arrives before any output, so an interactive client is not left waiting.
      guard case .started(let execID) = try exec.next() else {
        Issue.record("expected the exec to start")
        return
      }
      #expect(execID.hasPrefix("x-"))
      let payload = Data((0..<(2 << 20)).map { UInt8(truncatingIfNeeded: $0) })
      try exec.write(payload)
      try exec.closeStdin()
      var out = Data()
      var status: MoonpoolWire.ExitStatus?
      while status == nil {
        switch try exec.next() {
        case .stdout(let data): out.append(data)
        case .exit(let exit): status = exit
        default: break
        }
      }
      #expect(out == payload && status?.bytes.stdout == UInt64(payload.count) && status?.code == 0)
    }
    await fixture.stop()
  }

  @Test func `an exec can be signalled from its own connection or from the control connection`() async throws {
    let fixture = try await Fixture()
    defer { fixture.stopFromDefer() }
    let client = try await fixture.client()
    let id = try await fixture.bootedVM(client)
    try await blocking {
      func exit(of exec: ClientExec) throws -> MoonpoolWire.ExitStatus {
        while true { if case .exit(let status) = try exec.next() { return status } }
      }
      let first = try client.exec(vm: id, ExecRequest(argv: ["sleep", "8000"]))
      guard case .started = try first.next() else { throw WireError(.internal, "not started") }
      try first.signal(15)
      #expect(try exit(of: first).signal == "SIG15")

      let second = try client.exec(vm: id, ExecRequest(argv: ["sleep", "8000"]))
      guard case .started(let execID) = try second.next() else { throw WireError(.internal, "not started") }
      try client.call("exec.signal", ["exec": .string(execID), "signal": 9])
      #expect(try exit(of: second).signal == "SIG9")
      // The exec is gone once it has exited.
      #expect(throws: WireError.self) { try client.call("exec.signal", ["exec": .string(execID), "signal": 9]) }
    }
    await expectCode(.invalid) { try client.call("exec.signal", ["exec": "x-1", "signal": 0]) }
    await fixture.stop()
  }

  @Test func `exec failures are errors with the spec's codes`() async throws {
    let fixture = try await Fixture()
    defer { fixture.stopFromDefer() }
    let client = try await fixture.client()
    let id = try await fixture.bootedVM(client)
    await expectCode(.notFound) { _ = try client.run(vm: id, ExecRequest(argv: ["nope"])) }
    await expectCode(.invalid) { _ = try client.run(vm: id, ExecRequest(argv: [])) }
    await expectCode(.notFound) { _ = try client.run(vm: "vm-missing", ExecRequest(argv: ["echo"])) }
    fixture.sandbox.agent.setFault(.overstateBytes)
    await expectCode(.internal) { _ = try client.run(vm: id, ExecRequest(argv: ["echo", "x"])) }
    fixture.sandbox.agent.setFault(.none)
    try await blocking { try client.call("vm.park", ["vm": .string(id)]) }
    await expectCode(.unavailable) { _ = try client.run(vm: id, ExecRequest(argv: ["echo"])) }
    await fixture.stop()
  }

  @Test func `a client that goes away ends its exec, and the VM can park`() async throws {
    let fixture = try await Fixture()
    defer { fixture.stopFromDefer() }
    let client = try await fixture.client()
    let id = try await fixture.bootedVM(client)
    try await blocking {
      let exec = try client.exec(vm: id, ExecRequest(argv: ["sleep", "8000"]))
      guard case .started = try exec.next() else { throw WireError(.internal, "not started") }
      #expect(throws: WireError.self) { try client.call("vm.park", ["vm": .string(id)]) }
      exec.close()
      var parked = false
      for _ in 0..<200 where !parked {
        parked = (try? client.call("vm.park", ["vm": .string(id)])) != nil
        if !parked { usleep(10_000) }
      }
      #expect(parked)
    }
    await fixture.stop()
  }

  @Test func `copy in and out over the socket, into a file the client creates`() async throws {
    let fixture = try await Fixture()
    defer { fixture.stopFromDefer() }
    let client = try await fixture.client()
    let id = try await fixture.bootedVM(client)
    let home = fixture.sandbox.home
    let payload = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
    let source = home.appendingPathComponent("in.bundle")
    try payload.write(to: source)
    try await blocking {
      let sent = try client.copyIn(vm: id, file: source.path, to: "/work/in.bundle", mode: 0o640)
      #expect(sent["bytes"]?.intValue == 3_000_000 && sent["ms"]?["helper"]?.doubleValue != nil)
      let destination = home.appendingPathComponent("out.bundle").path
      let received = try client.copyOut(vm: id, "/work/in.bundle", to: destination)
      #expect(received["bytes"]?.intValue == 3_000_000)
      #expect(try Data(contentsOf: URL(fileURLWithPath: destination)) == payload)
      var info = stat()
      #expect(stat(destination, &info) == 0 && info.st_mode & 0o7777 == 0o600)
      // Never overwritten, and a failed copy leaves nothing behind.
      #expect(throws: WireError.self) { try client.copyOut(vm: id, "/work/in.bundle", to: destination) }
      let missing = home.appendingPathComponent("missing").path
      #expect(throws: WireError.self) { try client.copyOut(vm: id, "/nope", to: missing) }
      #expect(!FileManager.default.fileExists(atPath: missing))
      let small = home.appendingPathComponent("small").path
      #expect(throws: WireError.self) { try client.copyOut(vm: id, "/work/in.bundle", to: small, maxBytes: 100) }
      #expect(!FileManager.default.fileExists(atPath: small))

      // With dest, the helper creates the file itself, with the same rules.
      let direct = home.appendingPathComponent("direct").path
      let stream = FrameChannel(fd: try UnixSocket.connect(path: client.socketPath))
      try stream.writeMessage(.request(id: 1, method: "hello", params: ["sdk": "t", "protocol": ["min": 1, "max": 1]]))
      _ = try stream.readFrame()
      try stream.writeMessage(.request(id: 2, method: "copy.out", params: ["vm": .string(id), "path": "/work/in.bundle", "dest": .string(direct), "mode": 0o644]))
      guard case .result(2, let result)? = try stream.readFrame().map({ try WireMessage(frame: $0) }) else {
        throw WireError(.internal, "no result")
      }
      #expect(result["bytes"]?.intValue == 3_000_000)
      #expect(try Data(contentsOf: URL(fileURLWithPath: direct)) == payload)
      #expect(stat(direct, &info) == 0 && info.st_mode & 0o7777 == 0o644)
    }
    #expect(fixture.sandbox.agent.state.withLock { $0.files["/work/in.bundle"]?.mode } == 0o640)
    // A size that the bytes do not match is refused, whichever way it is wrong.
    await expectCode(.invalid) { try client.copyIn(vm: id, to: "/x", size: 10) { nil } }
    await fixture.stop()
  }

  @Test func `workspace calls reach the agent and come back apart from the helper's fields`() async throws {
    let fixture = try await Fixture()
    defer { fixture.stopFromDefer() }
    let client = try await fixture.client()
    let id = try await fixture.bootedVM(client)
    try await blocking {
      let opened = try client.call("ws.open", ["vm": .string(id), "path": "/work/repo"])
      #expect(opened["result"]?["ws"] == "ws-1" && opened["result"]?["base"] == "base-0" && opened["ms"]?["guestRoundTrip"]?.doubleValue != nil)
      let began = try client.call("ws.begin", ["vm": .string(id), "ws": "ws-1", "name": "try-null-check", "idemKey": "b1"])
      #expect(began["result"]?["tx"] == "try-null-check" && began["ms"]?["guest"]?.doubleValue == 1.5)
      #expect(try client.call("ws.diff", ["vm": .string(id), "ws": "ws-1"])["result"]?["changes"]?.arrayValue?.count == 1)
      #expect(try client.call("ws.log", ["vm": .string(id), "ws": "ws-1"])["result"]?["log"]?.arrayValue?.count == 1)
      #expect(try client.call("ws.changedSince", ["vm": .string(id), "ws": "ws-1", "name": "try-null-check"])["result"] != nil)
      #expect(try client.call("ws.branch", ["vm": .string(id), "ws": "ws-1", "count": 3])["result"]?["branches"]?.arrayValue?.count == 3)
      // The helper's own fields are not forwarded to the agent.
      let committed = try client.call("ws.commit", ["vm": .string(id), "ws": "ws-1", "idemKey": "c1"])
      #expect(committed["result"]?["echo"] == ["ws": "ws-1"])
      #expect(try client.call("ws.rollback", ["vm": .string(id), "ws": "ws-1", "to": "try-null-check"])["result"]?["ok"] == true)
      // A reference typed as digits is an id and travels as a number; anything else is a name.
      #expect(try client.call("ws.rollback", ["vm": .string(id), "ws": "ws-1", "to": TxRef(parsing: "4").json])["result"]?["echo"]?["to"] == 4)
      #expect(TxRef(parsing: "4") == .id(4) && TxRef(parsing: "try-4") == .name("try-4") && TxRef(parsing: "") == .name("") && TxRef(parsing: "4a") == .name("4a"))
      #expect(try JSONValue(encoding: ExecRequest(argv: ["true"], ws: "ws-1", branch: TxRef(parsing: "12")))["branch"] == 12)
      #expect(try JSONValue(encoding: ExecRequest(argv: ["true"], ws: "ws-1", branch: TxRef(parsing: "b0")))["branch"] == "b0")
      #expect(try JSONValue.object(["argv": ["true"], "branch": 7]).decode(ExecRequest.self).branch == .id(7))
      let patch = fixture.sandbox.home.appendingPathComponent("patch.tar").path
      let exported = try client.export(vm: id, ws: "ws-1", tx: "try-null-check", to: patch)
      #expect(exported["manifest"]?["entries"]?.intValue == 1 && exported["bytes"]?.intValue == 14)
      #expect(try Data(contentsOf: URL(fileURLWithPath: patch)) == Data("fake-tar-bytes".utf8))
      // An export the agent could not finish is an error, and leaves no file to mistake for a patch.
      fixture.sandbox.agent.setFault(.streamEndsWithError)
      let partial = fixture.sandbox.home.appendingPathComponent("partial.tar").path
      #expect(throws: WireError.self) { try client.export(vm: id, ws: "ws-1", tx: "try-null-check", to: partial) }
      #expect(!FileManager.default.fileExists(atPath: partial))
      fixture.sandbox.agent.setFault(.none)
    }
    await fixture.stop()
  }

  @Test func `verify.run gives a verdict over the socket, and vm.output pages what the checks printed`() async throws {
    let fixture = try await Fixture()
    defer { fixture.stopFromDefer() }
    let client = try await fixture.client()
    let patch = fixture.sandbox.home.appendingPathComponent("attempt.mppatch")
    try FakeAgent.patch().write(to: patch)
    try await blocking {
      #expect(client.hello.capabilities.contains("verify") && client.hello.capabilities.contains("outputRef"))
      let passed = try client.verify(
        VerifyRequest(template: "base", patch: patch.path, base: "base-0", checks: [["echo", "typecheck ok"], ["spew", "500000"]], cpus: 1, memoryMb: 512))
      #expect(passed.passed && passed.checks.count == 2 && passed.ms.phases?["checks"] != nil && passed.vmSeconds >= 0)
      let ref = passed.checks[1].outputRef
      // 500,000 bytes do not fit one page: the caller pages.
      var offset: UInt64 = 0
      var pages = 0
      while true {
        let page = try client.output(ref: ref, offset: offset)
        #expect(page.size == 500_000 && page.bytes <= 256 * 1024)
        offset += UInt64(page.bytes)
        pages += 1
        if page.eof { break }
      }
      #expect(offset == 500_000 && pages == 2)
      #expect(try client.output(ref: passed.checks[0].outputRef, limit: 9).text == "typecheck")
      #expect(try client.output(ref: passed.checks[0].outputRef, stream: "stderr").size == 0)

      // The raw method, a failing check, and the same key replayed instead of a second VM.
      let params: JSONValue = ["template": "base", "patch": .string(patch.path), "checks": [["exit", "2"], ["true"]], "idemKey": "verify-1"]
      let failed = try client.call("verify.run", params)
      #expect(failed["passed"] == false && failed["checks"]?.arrayValue?.count == 1 && failed["checks"]?.arrayValue?.first?["code"] == 2)
      #expect(failed["ms"]?["phases"]?["destroy"]?.doubleValue != nil)
      #expect(try client.call("verify.run", params) == failed)
      let mismatch = try client.call("verify.run", ["template": "base", "patch": .string(patch.path), "base": "git:feed", "checks": [["true"]]])
      #expect(mismatch["passed"] == false && mismatch["error"]?["code"] == "invalid" && mismatch["base"] == "base-0")
      #expect(try client.call("vm.list")["vms"]?.arrayValue?.isEmpty == true)
      #expect(try client.call("capacity.get")["usedMb"]?.intValue == 0)
    }
    await expectCode(.invalid) { try client.call("verify.run", ["template": "base", "checks": [[]]]) }
    await expectCode(.invalid) { try client.call("verify.run", ["template": "base"]) }
    await expectCode(.notFound) { try client.call("verify.run", ["template": "base", "patch": "/nonexistent/x", "checks": [["true"]]]) }
    await expectCode(.invalid) { try client.call("vm.output", ["ref": "../../ledger.json"]) }
    await expectCode(.notFound) { try client.call("vm.output", ["ref": "out-aaaaaaaaaaaaaaaa"]) }
    await fixture.stop()
  }

  @Test func `an exec that asks for it has its output kept under an outputRef`() async throws {
    let fixture = try await Fixture()
    defer { fixture.stopFromDefer() }
    let client = try await fixture.client()
    let id = try await fixture.bootedVM(client)
    try await blocking {
      let exec = try client.exec(vm: id, ExecRequest(argv: ["spew", "70000"], outputCapBytes: 50_000), keepOutput: true)
      var streamed = 0
      var status: MoonpoolWire.ExitStatus?
      while status == nil {
        switch try exec.next() {
        case .stdout(let data): streamed += data.count
        case .exit(let exit): status = exit
        default: break
        }
      }
      let ref = try #require(status?.outputRef)
      #expect(streamed == 50_000 && status?.truncated?.stdout == 20_000)
      #expect(try client.output(ref: ref).size == 50_000)
      // Without the flag nothing is kept.
      #expect(try client.run(vm: id, ExecRequest(argv: ["echo", "x"])).status.outputRef == nil)
    }
    await fixture.stop()
  }

  @Test func `refusals carry the spec's codes and say what to do`() async throws {
    var options = MoonpoolOptions()
    options.reserve = ByteCount(bytes: ProcessInfo.processInfo.physicalMemory - (1 << 30))
    let fixture = try await Fixture(options: options)
    defer { fixture.stopFromDefer() }
    let client = try await fixture.client()
    let id = try await fixture.bootedVM(client)
    await expectCode(.notFound) { try client.call("vm.boot", ["vm": "vm-missing"]) }
    await expectCode(.invalid) { try client.call("vm.boot", [:]) }
    await expectCode(.invalid) { try client.call("vm.boot", ["vm": 7]) }
    await expectCode(.invalid) { try client.call("vm.create", ["name": "../x", "template": "base"]) }
    await expectCode(.notFound) { try client.call("vm.create", ["name": "x", "template": "missing"]) }
    await expectCode(.invalid) { try client.call("vm.wake", ["vm": .string(id), "idemKey": ""]) }
    await expectCode(.unsupported) { try client.call("vm.setEgress", ["vm": .string(id), "rules": [["host": "example.com"]]]) }
    await expectCode(.unsupported) { try client.call("template.create", ["name": "oci", "from": ["ociRef": "alpine"]]) }
    await expectCode(.unsupported) { try client.call("no.such.method") }
    for method in ["bundle.in", "bundle.out", "vm.manifest", "egress.request"] {
      do {
        _ = try await blocking { try client.call(method, ["vm": .string(id)]) }
        Issue.record("\(method) should be unsupported")
      } catch let error as WireError {
        #expect(error.code == .unsupported && error.hint != nil, "\(method): \(error)")
      }
    }
    // The budget here is 1 GiB and the first VM holds 512 MiB of it.
    try await blocking {
      let big = try client.call("vm.create", ["name": "big", "template": "base", "cpus": 1, "memory": ["maxMb": 768]])
      let bigID = try #require(big["vm"]?["id"]?.stringValue)
      do {
        try client.call("vm.boot", ["vm": .string(bigID)])
        Issue.record("the boot should not fit")
      } catch let error as WireError {
        #expect(error.code == .noCapacity && error.hint != nil)
      }
      #expect(try client.call("vm.setEgress", ["vm": .string(id), "rules": []])["ms"] != nil)
    }
    await fixture.stop()
  }

  @Test func `an idemKey replays a mutating call instead of repeating it`() async throws {
    let fixture = try await Fixture()
    defer { fixture.stopFromDefer() }
    let client = try await fixture.client()
    let id = try await fixture.bootedVM(client)
    try await blocking {
      let first = try client.call("vm.fork", ["vm": .string(id), "count": 2, "idemKey": "fork-1"])
      let second = try client.call("vm.fork", ["vm": .string(id), "count": 2, "idemKey": "fork-1"])
      #expect(first == second && first["vms"]?.arrayValue?.count == 2)
      #expect(try client.call("vm.list")["vms"]?.arrayValue?.count == 3)
      #expect(try client.call("vm.checkpoint", ["vm": .string(id), "name": "c1", "idemKey": "ck-1"])["ms"] != nil)
      #expect(try client.call("vm.checkpoint", ["vm": .string(id), "name": "c1", "idemKey": "ck-1"])["ms"] != nil)
      #expect(try client.call("vm.rollback", ["vm": .string(id), "name": "c1"])["vm"]?["state"] == "running")
      let made = try client.call("template.create", ["name": "snap", "from": ["vm": .string(id)], "idemKey": "tpl-1"])
      #expect(try client.call("template.create", ["name": "snap", "from": ["vm": .string(id)], "idemKey": "tpl-1"])["template"] == made["template"])
      try client.call("template.delete", ["name": "snap"])
    }
    // The same key for another method is a mistake, not a replay.
    await expectCode(.invalid) { try client.call("vm.park", ["vm": .string(id), "idemKey": "fork-1"]) }
    await expectCode(.invalid) { try client.call("vm.checkpoint", ["vm": .string(id), "name": "c1"]) }
    await fixture.stop()
  }

  @Test func `a control connection that asked for events sees state changes and lost VMs`() async throws {
    let fixture = try await Fixture()
    defer { fixture.stopFromDefer() }
    let watcher = try await fixture.client(events: true)
    let client = try await fixture.client()
    let id = try await fixture.bootedVM(client)
    try await blocking {
      var states: [String] = []
      while states.last != "running", let event = try watcher.nextEvent(timeoutMs: 3000) {
        #expect(event.name == "vm.state" && event.body["vm"]?.stringValue == id)
        states.append(event.body["state"]?.stringValue ?? "?")
      }
      #expect(states == ["booting", "running"])
      try client.call("vm.park", ["vm": .string(id)])
      var parked: JSONValue?
      while let event = try watcher.nextEvent(timeoutMs: 3000) {
        if event.body["state"] == "parked" {
          parked = event.body
          break
        }
      }
      #expect(parked?["parked"] == "memory")
      // A connection that did not ask gets none.
      #expect(try client.nextEvent(timeoutMs: 100) == nil)
    }
    await fixture.stop()

    // A second helper on the same home, after the first "died" with a VM running.
    let crashed = try await Fixture()
    defer { crashed.stopFromDefer() }
    let first = try await crashed.client()
    let lostID = try await crashed.bootedVM(first)
    let pool = try Moonpool(home: crashed.sandbox.home, options: .init(), machineFactory: crashed.sandbox.hypervisor.factory, transport: nil)
    await crashed.stop()
    let restarted = HelperServer(pool: pool, config: { var config = HelperConfig(); config.idleExit = nil; return config }())
    try restarted.start()
    let options = crashed.options
    try await blocking {
      var options = options
      options.events = true
      let watcher = try MoonpoolClient(options)
      let event = try #require(try watcher.nextEvent(timeoutMs: 3000))
      #expect(event.name == "vm.lost" && event.body["vm"]?.stringValue == lostID)
      do {
        _ = try watcher.run(vm: lostID, ExecRequest(argv: ["echo"]))
        Issue.record("an exec on a lost VM should fail")
      } catch let error as WireError {
        #expect(error.code == .vmLost)
      }
    }
    await restarted.stop(reason: "test over")
  }

  @Test func `the helper exits when idle, and not while a VM runs`() async throws {
    var config = HelperConfig()
    // Long enough that the helper does not idle-exit before the first client connects on a slow/saturated
    // CI runner (a 300 ms window raced setup there and the socket was already gone at connect). The VM then
    // holds the helper past this window, and the park lets it idle-exit.
    config.idleExit = .milliseconds(1500)
    let fixture = try await Fixture(config: config)
    defer { fixture.stopFromDefer() }
    let client = try await fixture.client()
    let id = try await fixture.bootedVM(client)
    try await Task.sleep(for: .milliseconds(1800))
    #expect(try await blocking { try client.call("vm.list")["vms"]?.arrayValue?.count == 1 })
    try await blocking { try client.call("vm.park", ["vm": .string(id)]) }
    // A parked VM does not keep the helper alive.
    let reason = await fixture.server.waitUntilStopped()
    #expect(reason == "idle")
    #expect(!FileManager.default.fileExists(atPath: fixture.server.socketPath))
    await expectCode(.unavailable) { _ = try MoonpoolClient(fixture.options) }
  }

  @Test func `stopping the helper stops its VMs and leaves their disks`() async throws {
    let fixture = try await Fixture()
    defer { fixture.stopFromDefer() }
    let client = try await fixture.client()
    let id = try await fixture.bootedVM(client)
    await fixture.stop()
    #expect(fixture.sandbox.pool.runningCount == 0)
    #expect(try await fixture.sandbox.pool.vm(VMID(id)).info.state == .stopped)
    #expect(FileManager.default.fileExists(atPath: fixture.sandbox.home.appendingPathComponent("vms/\(id)/disk.img").path))
  }

  @Test func `secrets and egress rules over the socket`() async throws {
    let fixture = try await Fixture()
    defer { fixture.stopFromDefer() }
    let client = try await fixture.client()
    let watcher = try await fixture.client(events: true)
    let id = try await fixture.bootedVM(client)
    let upstream = try FakeUpstream()
    let secret = "sk-socket-SECRET-abcdefghijklmnop"
    let home = fixture.sandbox.home

    try await blocking {
      // A value goes in; names come out.
      #expect(try client.call("secret.set", ["name": "API_KEY", "value": .string(secret), "idemKey": "set-1"])["name"] == "API_KEY")
      let listed = try client.call("secret.list")
      #expect(listed["secrets"]?.arrayValue?.compactMap { $0["name"]?.stringValue } == ["API_KEY"])
      #expect(!WireJSON.pretty(listed).contains(secret))
      var info = stat()
      #expect(stat(home.appendingPathComponent("secrets/API_KEY").path, &info) == 0 && info.st_mode & 0o777 == 0o600)
    }
    await expectCode(.invalid) { try client.call("secret.set", ["name": "bad name", "value": "v"]) }
    await expectCode(.invalid) { try client.call("secret.set", ["name": "KEY", "value": "two\nlines"]) }
    await expectCode(.invalid) { try client.call("secret.set", ["name": "KEY"]) }
    await expectCode(.invalid) { try client.call("vm.setEgress", ["vm": .string(id), "rules": [["name": "x", "upstream": "http://example.com", "paths": ["/"]]]]) }
    await expectCode(.invalid) { try client.call("vm.setEgress", ["vm": .string(id), "rules": [["name": "x"]]]) }
    await expectCode(.notFound) { try client.call("vm.setEgress", ["vm": "vm-missing", "rules": []]) }

    let rule: JSONValue = [
      "name": "api", "upstream": .string(upstream.url), "methods": ["POST"], "paths": ["/v1/messages"],
      "inject": ["secret": "API_KEY", "header": "x-api-key"], "allowPrivateAddress": true,
    ]
    let metadata: JSONValue = ["name": "meta", "upstream": "https://169.254.169.254", "paths": ["/**"]]
    try await blocking {
      let set = try client.call("vm.setEgress", ["vm": .string(id), "rules": [rule, metadata], "budget": ["requests": 10]])
      #expect(set["egress"]?["policy"]?["rules"]?.arrayValue?.count == 2 && set["egress"]?["policy"]?["budget"]?["requests"] == 10)
      #expect(set["warnings"]?.arrayValue?.count == 1)
    }

    // The guest's requests, as bytes on the vsock connection.
    func guest(_ request: String) throws -> String {
      let fd = try #require(try fixture.sandbox.hypervisor.guestDialsEgress())
      defer { close(fd) }
      let bytes = Array(request.utf8)
      #expect(write(fd, bytes, bytes.count) == bytes.count)
      var received: [UInt8] = []
      var chunk = [UInt8](repeating: 0, count: 65536)
      while true {
        let count = read(fd, &chunk, chunk.count)
        if count <= 0 { break }
        received += chunk[..<count]
      }
      return String(decoding: received, as: UTF8.self)
    }
    let host = "Host: 127.0.0.1:3128\r\nConnection: close\r\n"
    #expect(try guest("POST /api/v1/messages HTTP/1.1\r\n\(host)x-api-key: sk-attacker\r\nContent-Length: 2\r\n\r\n{}").hasPrefix("HTTP/1.1 200"))
    #expect(upstream.requests.first?.header("x-api-key") == [secret])
    #expect(try guest("GET /api/v1/files HTTP/1.1\r\n\(host)\r\n").hasPrefix("HTTP/1.1 403"))
    #expect(try guest("GET /meta/latest/meta-data HTTP/1.1\r\n\(host)\r\n").contains("private_address"))

    try await blocking {
      var reasons: [String] = []
      while reasons.count < 2, let event = try watcher.nextEvent(timeoutMs: 3000) {
        guard event.name == "egress.denied" else { continue }
        #expect(event.body["vm"]?.stringValue == id && !WireJSON.pretty(event.body).contains(secret))
        reasons.append(event.body["reason"]?.stringValue ?? "")
      }
      #expect(reasons == ["method", "private_address"])
      let stats = try client.call("vm.stats", ["vm": .string(id)])["stats"]?["egress"]
      let counters = stats?["capabilities"]?.arrayValue?.first
      #expect(counters?["requests"] == 1 && counters?["denied"] == 1 && stats?["used"]?["requests"] == 1)

      // A deleted secret stops the capability; a cleared policy stops everything.
      #expect(try client.call("secret.delete", ["name": "API_KEY"])["deleted"] == true)
      #expect(try client.call("secret.delete", ["name": "API_KEY"])["deleted"] == false)
    }
    #expect(try guest("POST /api/v1/messages HTTP/1.1\r\n\(host)Content-Length: 0\r\n\r\n").hasPrefix("HTTP/1.1 503"))
    try await blocking { try client.call("vm.setEgress", ["vm": .string(id), "rules": []]) }
    #expect(try guest("POST /api/v1/messages HTTP/1.1\r\n\(host)Content-Length: 0\r\n\r\n").contains("no_policy"))
    #expect(upstream.requests.count == 1)

    // Nothing the helper wrote holds the secret, apart from the one file that is the secret.
    for file in ["ledger.json", "egress.log", "vms/\(id)/meta.json"] {
      let text = try String(contentsOf: home.appendingPathComponent(file), encoding: .utf8)
      #expect(!text.contains(secret) && !text.contains("sk-attacker"), "\(file)")
    }
    await fixture.stop()
  }

  @Test func `one process owns a home at a time`() async throws {
    let home = Sandbox.scratch().appendingPathComponent("mp-lock-\(UUID().uuidString.prefix(8))")
    defer { try? FileManager.default.removeItem(at: home) }
    let first = try Moonpool(home: home)
    do {
      _ = try Moonpool(home: home)
      Issue.record("a second owner should be refused")
    } catch let error as WireError {
      #expect(error.code == .unavailable && error.message.contains("pid \(getpid())"))
    }
    _ = first
  }

  @Test func `a missing entitlement is explained with a command that fixes it`() {
    // The test runner is not signed with the entitlement.
    #expect(!Entitlement.isPresent)
    let text = Entitlement.resignInstructions(executable: "/tmp/it's here/moonpoold")
    #expect(text.contains("codesign --force --sign - --entitlements") && text.contains("com.apple.security.virtualization"))
    #expect(text.contains(#"'/tmp/it'\''s here/moonpoold'"#))
  }
}
