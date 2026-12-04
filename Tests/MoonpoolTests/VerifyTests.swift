import Foundation
import MoonpoolTestSupport
import Testing

@testable import Moonpool

/// Clean-room verification against a fake hypervisor and a fake agent that can lie (SPEC §5.2, rule 2).
@Suite struct VerifyTests {
  /// Options that make a silent guest fail fast.
  static var quick: MoonpoolOptions {
    var options = MoonpoolOptions()
    options.verifyGrace = .milliseconds(200)
    options.callTimeout = .milliseconds(500)
    options.bootTimeout = .milliseconds(400)
    return options
  }

  func patchFile(_ sandbox: Sandbox, _ bytes: Data = FakeAgent.patch(), name: String = "attempt.mppatch") throws -> String {
    let url = sandbox.home.appendingPathComponent(name)
    try bytes.write(to: url)
    return url.path
  }

  /// The verification VM is gone: not in the ledger, not counted, no disk left.
  func expectNothingLeft(_ sandbox: Sandbox, sourceLocation: SourceLocation = #_sourceLocation) async {
    #expect(await sandbox.pool.list().isEmpty, sourceLocation: sourceLocation)
    #expect(sandbox.pool.runningCount == 0, sourceLocation: sourceLocation)
    let disks = (try? FileManager.default.contentsOfDirectory(atPath: sandbox.home.appendingPathComponent("vms").path)) ?? []
    #expect(disks.isEmpty, sourceLocation: sourceLocation)
  }

  @Test func `a patch is applied to a new VM, the checks run in order and the VM is destroyed`() async throws {
    let sandbox = try await Sandbox()
    let bytes = FakeAgent.patch(body: Data((0..<700_000).map { UInt8(truncatingIfNeeded: $0 &* 7) }))
    let request = VerifyRequest(
      template: "base", patch: try patchFile(sandbox, bytes), base: "base-0", checks: [["echo", "typecheck ok"], ["stderr", "warn"], ["exit", "0"]],
      env: ["CI": "true"], cpus: 1, memoryMb: 512, runAll: true)
    let result = try await sandbox.pool.verify(request)

    // The second check exits 3, so the verdict is a failure, with all three reported.
    #expect(!result.passed && result.error == nil && result.checks.count == 3)
    #expect(result.checks.map(\.code) == [0, 3, 0] && result.checks.map(\.argv) == request.checks)
    #expect(result.checks[0].stdoutTail == "typecheck ok\n" && result.checks[1].stderrTail == "warn\n")
    #expect(result.checks[0].cost?.cpuMs == 0.5 && result.checks[0].ms > 0)
    #expect(result.base == "base-0" && result.patchBytes == UInt64(bytes.count) && result.applied?["entries"] == 1)
    #expect(result.ms.phases?.keys.sorted() == ["apply", "boot", "checks", "clone", "destroy"])
    #expect(result.vmSeconds >= 0 && result.ms.helper > 0)

    // The guest got the file's bytes, unchanged, and the checks ran as the default user in the workspace.
    let state = sandbox.agent.state.withLock { $0 }
    #expect(state.applied == [bytes])
    #expect(state.calls == ["handshake", "ws.open", "ws.apply", "exec.start", "exec.start", "exec.start"])
    #expect(state.execs.allSatisfy { $0.user == nil && $0.cwd == "/work/repo" && $0.ws == "ws-1" && $0.env == ["CI": "true"] })
    #expect(state.execs.allSatisfy { ($0.timeoutMs ?? 0) > 0 && $0.outputCapBytes == 8 << 20 && $0.stdin != true })

    // The full output is on the host, under the home.
    let page = try sandbox.pool.outputs.read(ref: result.checks[0].outputRef)
    #expect(page.text == "typecheck ok\n" && page.eof && page.size == 13)
    #expect(try sandbox.pool.outputs.read(ref: result.checks[1].outputRef, stream: "stderr").text == "warn\n")
    #expect(FileManager.default.fileExists(atPath: sandbox.home.appendingPathComponent("outputs/\(result.checks[0].outputRef).stdout").path))

    #expect(sandbox.hypervisor.calls == ["create", "start", "stop"])
    await expectNothingLeft(sandbox)
  }

  @Test func `every check passing is the only way to pass, and the first failure stops the rest`() async throws {
    let sandbox = try await Sandbox()
    let patch = try patchFile(sandbox)
    let passed = try await sandbox.pool.verify(VerifyRequest(template: "base", patch: patch, checks: [["true"], ["echo", "ok"]]))
    #expect(passed.passed && passed.error == nil && passed.checks.count == 2)

    let failed = try await sandbox.pool.verify(VerifyRequest(template: "base", patch: patch, checks: [["true"], ["exit", "1"], ["echo", "never"]]))
    #expect(!failed.passed && failed.error == nil && failed.checks.map(\.code) == [0, 1])
    #expect(sandbox.agent.state.withLock { $0.execs.count } == 4)

    // A check the guest killed at the deadline is a failed check, and the budget is one for all of them.
    let slow = try await sandbox.pool.verify(VerifyRequest(template: "base", patch: patch, checks: [["sleep", "5000"], ["true"]], timeoutMs: 300))
    #expect(!slow.passed && slow.checks.count == 1 && slow.checks[0].timedOut && slow.checks[0].code == nil)

    // Without a patch the checks run on the template as it is.
    let baseline = try await sandbox.pool.verify(VerifyRequest(template: "base", checks: [["pwd"]], cwd: "/work"))
    #expect(baseline.passed && baseline.checks[0].stdoutTail == "/work" && baseline.patchBytes == nil && baseline.applied == nil)
    await expectNothingLeft(sandbox)
  }

  @Test func `the base is the new guest's, and a mismatch fails the verification before any check`() async throws {
    let sandbox = try await Sandbox()
    // The caller repeats a base that the attempt reported; the template's is another.
    let claimed = try await sandbox.pool.verify(
      VerifyRequest(template: "base", patch: try patchFile(sandbox), base: "git:0123456789abcdef", checks: [["true"]]))
    #expect(!claimed.passed && claimed.checks.isEmpty && claimed.base == "base-0")
    #expect(claimed.error?.code == .invalid && claimed.error?.message.contains("base mismatch") == true)
    #expect(claimed.error?.message.contains("git:0123456789abcdef") == true && claimed.error?.message.contains("base-0") == true)
    #expect(sandbox.agent.state.withLock { $0.applied.isEmpty && $0.execs.isEmpty })

    // The patch itself names another base: the new guest refuses it, and the helper never read it.
    let other = try patchFile(sandbox, FakeAgent.patch(base: "base-9"), name: "other.mppatch")
    let refused = try await sandbox.pool.verify(VerifyRequest(template: "base", patch: other, checks: [["true"]]))
    #expect(!refused.passed && refused.checks.isEmpty && refused.error?.code == .invalid)
    #expect(refused.error?.message.contains("refused the patch") == true && refused.error?.message.contains("base-9") == true)

    // Bytes that are not a patch are the guest's to refuse, too.
    let junk = try patchFile(sandbox, Data("PK\u{3}\u{4} definitely a zip".utf8), name: "junk")
    let garbage = try await sandbox.pool.verify(VerifyRequest(template: "base", patch: junk, checks: [["true"]]))
    #expect(!garbage.passed && garbage.error?.message.contains("MPPATCH1") == true)
    #expect(sandbox.agent.state.withLock { $0.execs.isEmpty })
    await expectNothingLeft(sandbox)
  }

  @Test func `a request that cannot be verified is refused before a VM exists`() async throws {
    let sandbox = try await Sandbox()
    let patch = try patchFile(sandbox)
    let pool = sandbox.pool
    await expectError(.notFound) { _ = try await pool.verify(VerifyRequest(template: "missing", patch: patch, checks: [["true"]])) }
    await expectError(.notFound) { _ = try await pool.verify(VerifyRequest(template: "base", patch: patch + ".nope", checks: [["true"]])) }
    await expectError(.invalid) { _ = try await pool.verify(VerifyRequest(template: "base", patch: "relative.mppatch", checks: [["true"]])) }
    await expectError(.invalid) { _ = try await pool.verify(VerifyRequest(template: "base", patch: patch, checks: [])) }
    await expectError(.invalid) { _ = try await pool.verify(VerifyRequest(template: "base", patch: patch, checks: [["true"], []])) }
    await expectError(.invalid) { _ = try await pool.verify(VerifyRequest(template: "base", patch: patch, path: "work/repo", checks: [["true"]])) }
    await expectError(.invalid) { _ = try await pool.verify(VerifyRequest(template: "base", patch: patch, checks: [["true"]], timeoutMs: 0)) }
    await expectError(.invalid) { _ = try await pool.verify(VerifyRequest(template: "base", patch: sandbox.home.path, checks: [["true"]])) }
    // A symlink is not followed, even to a real patch.
    let link = sandbox.home.appendingPathComponent("link.mppatch").path
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: patch)
    await expectError(.invalid) { _ = try await pool.verify(VerifyRequest(template: "base", patch: link, checks: [["true"]])) }
    #expect(sandbox.hypervisor.calls.isEmpty)
    await expectNothingLeft(sandbox)
  }

  @Test func `an agent that says the patch applied and then never answers a check does not pass`() async throws {
    let sandbox = try await Sandbox(options: Self.quick)
    sandbox.agent.setFault(.silentExec)
    let watch = Stopwatch()
    // The budget must outlast boot + the (fake) apply so the timeout lands in the hanging check, not
    // earlier — generous here because a saturated CI runner makes even the fakes slow (this suite has
    // run 25x slower on GitHub's macOS runner than locally).
    let result = try await sandbox.pool.verify(
      VerifyRequest(template: "base", patch: try patchFile(sandbox), checks: [["true"], ["true"]], timeoutMs: 3000))
    #expect(!result.passed && result.checks.isEmpty && result.applied?["entries"] == 1)
    #expect(result.error?.code == .timeout && result.error?.message.contains("check 1 of 2") == true)
    #expect(watch.ms < 20000)
    #expect(sandbox.hypervisor.calls.last == "stop")
    await expectNothingLeft(sandbox)
  }

  @Test func `an agent that answers the apply without reading the patch does not pass`() async throws {
    let sandbox = try await Sandbox(options: Self.quick)
    sandbox.agent.setFault(.applyWithoutReading)
    let big = FakeAgent.patch(body: Data(repeating: 0x61, count: 6 << 20))
    let result = try await sandbox.pool.verify(VerifyRequest(template: "base", patch: try patchFile(sandbox, big), checks: [["true"]]))
    #expect(!result.passed && result.checks.isEmpty && result.error != nil)
    #expect(sandbox.agent.state.withLock { $0.execs.isEmpty })
    await expectNothingLeft(sandbox)
  }

  @Test func `an agent that stops answering during the apply is a timeout, not a pass`() async throws {
    let sandbox = try await Sandbox(options: Self.quick)
    let patch = try patchFile(sandbox)
    // The boot (hello, handshake, ws.open) is answered; ws.apply never is. The agent enforces this fault
    // itself, so nothing races to flip it to silent after the handshake the way a task did (which, under
    // load, let the apply through and made verify pass).
    sandbox.agent.setFault(.silentOnApply)
    let result = try await sandbox.pool.verify(VerifyRequest(template: "base", patch: patch, checks: [["true"]], timeoutMs: 2000))
    #expect(!result.passed && result.checks.isEmpty && result.error?.code == .timeout)
    await expectNothingLeft(sandbox)
  }

  @Test func `output above the cap is cut on the host and counted, and an agent that ignores the cap fails the check`() async throws {
    let sandbox = try await Sandbox(options: Self.quick)
    let patch = try patchFile(sandbox)
    let capped = try await sandbox.pool.verify(
      VerifyRequest(template: "base", patch: patch, checks: [["spew", "300000"]], outputCapBytes: 1000))
    let check = try #require(capped.checks.first)
    #expect(capped.passed && check.bytes.stdout == 300_000 && check.truncated == StreamBytes(stdout: 299_000))
    #expect(try sandbox.pool.outputs.read(ref: check.outputRef).size == 1000)
    #expect(check.stdoutTail.utf8.count <= 4096)

    // Paging: an offset, a limit, the end, and past the end.
    let page = try sandbox.pool.outputs.read(ref: check.outputRef, offset: 990, limit: 4)
    #expect(page.text == "xxxx" && page.offset == 990 && !page.eof)
    #expect(try sandbox.pool.outputs.read(ref: check.outputRef, offset: 990, limit: 100, base64: true).base64 == Data(repeating: 0x78, count: 10).base64EncodedString())
    let past = try sandbox.pool.outputs.read(ref: check.outputRef, offset: 5000)
    #expect(past.bytes == 0 && past.eof && past.offset == 1000)

    sandbox.agent.setFault(.ignoreCap)
    let flooded = try await sandbox.pool.verify(
      VerifyRequest(template: "base", patch: patch, checks: [["spew", "3000000"], ["true"]], outputCapBytes: 1000))
    #expect(!flooded.passed && flooded.checks.isEmpty && flooded.error?.code == .internal)
    let ref = try #require(flooded.error?.hint?.split(separator: " ").last.map(String.init))
    #expect(try sandbox.pool.outputs.read(ref: ref).size <= 1000)
    await expectNothingLeft(sandbox)
  }

  @Test func `a VM that is lost in the middle of a check is vm_lost, with the output so far`() async throws {
    let sandbox = try await Sandbox(options: Self.quick)
    let result = try await sandbox.pool.verify(
      VerifyRequest(template: "base", patch: try patchFile(sandbox), checks: [["echo", "first"], ["poweroff"], ["true"]]))
    #expect(!result.passed && result.checks.map(\.code) == [0])
    #expect(result.error?.code == .vmLost && result.error?.message.contains("check 2 of 3") == true)
    let ref = try #require(result.error?.hint?.split(separator: " ").last.map(String.init))
    #expect(try sandbox.pool.outputs.read(ref: ref).text == "going down\n")
    #expect(sandbox.agent.state.withLock { $0.execs.count } == 2)
    await expectNothingLeft(sandbox)
  }

  @Test func `a verification VM that does not boot is an error, and is destroyed`() async throws {
    let sandbox = try await Sandbox(options: Self.quick)
    let patch = try patchFile(sandbox)
    let pool = sandbox.pool
    sandbox.hypervisor.behavior.withLock { $0.failStart = true }
    await expectError(.internal) { _ = try await pool.verify(VerifyRequest(template: "base", patch: patch, checks: [["true"]])) }
    await expectNothingLeft(sandbox)
    sandbox.hypervisor.behavior.withLock { $0.failStart = false }
    sandbox.agent.setFault(.silent)
    await expectError(.timeout) { _ = try await pool.verify(VerifyRequest(template: "base", patch: patch, checks: [["true"]])) }
    await expectNothingLeft(sandbox)
    #expect(sandbox.agent.state.withLock { $0.execs.isEmpty && $0.applied.isEmpty })
  }

  @Test func `kept output is named by a ref, never by a path, and the oldest goes when the store is full`() async throws {
    var options = MoonpoolOptions()
    options.outputStoreCap = 2500
    let sandbox = try await Sandbox(options: options)
    let outputs = sandbox.pool.outputs
    for bad in ["../ledger.json", "out-../../../etc/passwd", "out-ABCDEFGHIJKLMNOP", "", "out-aaaaaaaaaaaaaaaa/x"] {
      #expect(throws: MoonpoolError.self) { _ = try outputs.read(ref: bad) }
    }
    await expectError(.notFound) { _ = try outputs.read(ref: "out-aaaaaaaaaaaaaaaa") }
    await expectError(.invalid) { _ = try outputs.read(ref: "out-aaaaaaaaaaaaaaaa", stream: "ledger") }

    var refs: [String] = []
    for _ in 0..<4 {
      let writer = try outputs.create(cap: 1000, tail: 8)
      try writer.append(Data(repeating: 0x6f, count: 1500), stderr: false)
      #expect(writer.droppedBytes.stdout == 500 && writer.tailText(stderr: false) == "oooooooo")
      refs.append(writer.ref)
      try await Task.sleep(for: .milliseconds(20))
    }
    _ = try outputs.create(cap: 1, tail: 0)
    // 2,500 bytes hold two streams of 1,000: the two oldest are gone.
    await expectError(.notFound) { _ = try outputs.read(ref: refs[0]) }
    await expectError(.notFound) { _ = try outputs.read(ref: refs[1]) }
    #expect(try outputs.read(ref: refs[3]).size == 1000)
    var info = stat()
    #expect(stat(sandbox.home.appendingPathComponent("outputs").path, &info) == 0 && info.st_mode & 0o777 == 0o700)
    #expect(stat(sandbox.home.appendingPathComponent("outputs/\(refs[3]).stdout").path, &info) == 0 && info.st_mode & 0o777 == 0o600)
  }

  @Test func `verify sends protected paths to ws.apply: node_modules by default, an override, or none`() async throws {
    let sandbox = try await Sandbox()
    let patch = try patchFile(sandbox)
    func lastProtected() -> JSONValue { sandbox.agent.state.withLock { $0.appliedProtected.last ?? .null } }

    _ = try await sandbox.pool.verify(VerifyRequest(template: "base", patch: patch, checks: [["true"]]))
    #expect(lastProtected() == .array([.string("node_modules")]))

    _ = try await sandbox.pool.verify(
      VerifyRequest(template: "base", patch: patch, checks: [["true"]], protectedPaths: ["node_modules", "vendor"]))
    #expect(lastProtected() == .array([.string("node_modules"), .string("vendor")]))

    _ = try await sandbox.pool.verify(
      VerifyRequest(template: "base", patch: patch, checks: [["true"]], protectedPaths: []))
    #expect(lastProtected() == .array([]))

    // An absolute protected path is refused before any VM is created.
    await expectError(.invalid) {
      _ = try await sandbox.pool.verify(
        VerifyRequest(template: "base", patch: patch, checks: [["true"]], protectedPaths: ["/etc"]))
    }
    await expectNothingLeft(sandbox)
  }
}
