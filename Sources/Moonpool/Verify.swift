import Foundation

// Clean-room verification (SPEC §0.5 invariant 3, §3.4, §5.2 rule 2).
//
// Nothing from the VM an attempt ran in is trusted here. Its patch is a file of bytes that the helper sends
// to a new guest without reading them (§5.3, rule 5); the base, the apply and every exit status come from
// the agent of a VM that was cloned from the template for this one verification and is destroyed after it.

/// A patch file on the host, read in pieces. It is opened once and never parsed.
final class PatchFile: Sendable {
  private let fd: Int32
  let size: UInt64
  private let offset = Locked<UInt64>(0)

  init(path: String, maxBytes: UInt64) throws {
    guard path.hasPrefix("/") else { throw MoonpoolError(.invalid, "patch must be an absolute host path, got \(path.prefix(200).debugDescription)") }
    // O_NONBLOCK so that a FIFO at this path cannot hang the open.
    let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else {
      let code = errno
      throw MoonpoolError(
        code == ENOENT ? .notFound : .invalid, "cannot open the patch \(path): \(String(cString: strerror(code)))",
        hint: code == ELOOP ? "the path is a symlink; name the file itself" : "write one with ws.export (mp ws export VM WS TX FILE)")
    }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
      close(fd)
      throw MoonpoolError(.invalid, "the patch \(path) is not a regular file")
    }
    guard UInt64(info.st_size) <= maxBytes else {
      close(fd)
      throw MoonpoolError(.invalid, "the patch \(path) is \(info.st_size) bytes, above the \(maxBytes) byte limit")
    }
    self.fd = fd
    size = UInt64(info.st_size)
  }

  deinit { close(fd) }

  /// The next piece, or `nil` after `size` bytes. A file that grew is cut at the size it had when opened.
  func next() throws -> Data? {
    try offset.withLock { offset in
      let count = Int(min(512 * 1024, size - offset))
      guard count > 0 else { return nil }
      var data = Data(count: count)
      let got = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, count, off_t(offset)) }
      guard got > 0 else {
        throw MoonpoolError(.invalid, "the patch file ended after \(offset) of its \(size) bytes; it changed while it was being read")
      }
      data.count = got
      offset += UInt64(got)
      return data
    }
  }
}

/// A verification request with its defaults filled in and its limits checked.
struct VerifyPlan: Sendable {
  var template: String
  var path: String
  var base: String?
  var checks: [[String]]
  var env: [String: String]?
  var cwd: String
  var cpus: Int
  var memory: Memory
  var budgetMs: Int
  var outputCap: Int
  var runAll: Bool
  var kernel: String?
  /// Workspace-relative path prefixes the patch may not touch (SPEC §3.4).
  var protectedPaths: [String]
  /// Bytes of each stream's end returned inline, sized so that the whole result fits one frame even
  /// when every byte needs a six-byte JSON escape.
  var tailBytes: Int

  static let maxChecks = 64

  init(_ request: VerifyRequest) throws {
    template = request.template
    path = request.path ?? "/work/repo"
    guard path.hasPrefix("/"), path.utf8.count <= 4096 else {
      throw MoonpoolError(.invalid, "path must be an absolute guest path of at most 4096 bytes")
    }
    base = request.base
    checks = request.checks
    guard (1...Self.maxChecks).contains(checks.count), checks.allSatisfy({ !$0.isEmpty }) else {
      throw MoonpoolError(
        .invalid, "checks must be 1 to \(Self.maxChecks) commands, each a non-empty argv",
        hint: #"for example "checks": [["npm", "run", "typecheck"], ["npm", "test"]]"#)
    }
    env = request.env
    let words = checks.joined().reduce(0) { $0 + $1.utf8.count } + (env ?? [:]).reduce(0) { $0 + $1.key.utf8.count + $1.value.utf8.count }
    guard words <= 128 * 1024 else {
      throw MoonpoolError(.invalid, "the checks and their environment are \(words) bytes; the limit is 131072", hint: "put long scripts in the template")
    }
    cwd = request.cwd ?? path
    cpus = request.cpus ?? 2
    guard (1...64).contains(cpus) else { throw MoonpoolError(.invalid, "cpus must be between 1 and 64") }
    let megabytes = request.memoryMb ?? 2048
    guard (128...(1 << 20)).contains(megabytes) else { throw MoonpoolError(.invalid, "memoryMb must be between 128 and 1048576") }
    memory = Memory(max: .mib(megabytes), floor: .mib(min(256, megabytes)))
    budgetMs = request.timeoutMs ?? 600_000
    guard (1...86_400_000).contains(budgetMs) else { throw MoonpoolError(.invalid, "timeoutMs must be between 1 and 86400000 (a day)") }
    outputCap = request.outputCapBytes ?? 8 << 20
    guard (1...(1 << 30)).contains(outputCap) else { throw MoonpoolError(.invalid, "outputCapBytes must be between 1 and 1073741824") }
    runAll = request.runAll ?? false
    kernel = request.kernel
    protectedPaths = request.protectedPaths ?? ["node_modules"]
    guard protectedPaths.count <= 64,
      protectedPaths.allSatisfy({ !$0.isEmpty && !$0.hasPrefix("/") && $0.utf8.count <= 4096 })
    else {
      throw MoonpoolError(
        .invalid, "protectedPaths must be at most 64 relative paths, each 1 to 4096 bytes",
        hint: #"for example ["node_modules"]; [] turns the protection off"#)
    }
    tailBytes = min(4096, 64 * 1024 / (2 * checks.count))
  }
}

extension Moonpool {
  /// Clean-room verification: clones `template` into a new VM, boots it, applies the patch there, runs
  /// each check as the guest's default user and destroys the VM, whatever happens.
  ///
  /// It throws when no verification took place: a bad request, a template or patch file that is not
  /// there, a VM that could not be made or booted. Once the VM is up, the answer is always a result:
  /// `passed`, and `error` when something stopped the verification short of a verdict.
  public func verify(_ request: VerifyRequest) async throws -> VerifyResult {
    let watch = Stopwatch()
    let plan = try VerifyPlan(request)
    _ = try context.store.template(plan.template)
    let patch = try request.patch.map { try PatchFile(path: $0, maxBytes: context.options.patchCap) }

    var generator = SystemRandomNumberGenerator()
    let suffix = String((0..<10).map { _ in "abcdefghijklmnopqrstuvwxyz234567".randomElement(using: &generator)! })
    // No egress policy to choose: a VM has no network device. The TTL is for a helper that dies midway:
    // the next one finds the VM in the ledger, stopped, and sweeps it.
    let spec = VMSpec(
      name: "verify-\(suffix)", source: .template(plan.template), cpus: plan.cpus, memory: plan.memory, egress: .denyAll,
      labels: ["moonpool.verify": plan.template], deleteAfter: .milliseconds(plan.budgetMs) + .seconds(300), kernel: plan.kernel)
    let made = try await createTimed(spec)
    let vm = made.vm
    var phases: [String: Double] = ["clone": made.cloneMs]

    let alive = Stopwatch()
    var verdict = Verdict()
    var bootError: (any Error)?
    do {
      let booted = try await vm.boot()
      phases["boot"] = booted.ms.helper
      verdict = await judge(vm, plan, patch, started: watch)
    } catch {
      phases["boot"] = alive.ms
      bootError = error
    }
    let step = Stopwatch()
    try? await vm.destroy()
    phases["destroy"] = step.ms
    if let bootError { throw bootError }

    phases["apply"] = verdict.applyMs
    phases["checks"] = verdict.checksMs
    let passed = verdict.error == nil && verdict.checks.count == plan.checks.count && verdict.checks.allSatisfy(\.succeeded)
    return VerifyResult(
      passed: passed, checks: verdict.checks, error: verdict.error, vmSeconds: (alive.ms).rounded() / 1000,
      ms: Timing(helper: watch.ms, phases: phases), base: verdict.base, applied: verdict.applied, patchBytes: patch?.size)
  }

  private struct Verdict {
    var checks: [VerifyCheck] = []
    var error: MoonpoolError?
    var base: String?
    var applied: [String: Int64]?
    var applyMs = 0.0
    var checksMs = 0.0
  }

  /// Everything between boot and destroy. It does not throw: what goes wrong is the verdict's `error`.
  private func judge(_ vm: VM, _ plan: VerifyPlan, _ patch: PatchFile?, started: Stopwatch) async -> Verdict {
    var verdict = Verdict()
    func left() -> Int { plan.budgetMs - Int(started.ms) }
    func outOfTime(_ before: String) -> MoonpoolError {
      MoonpoolError(.timeout, "the verification's \(plan.budgetMs) ms ran out before \(before)", hint: "raise timeoutMs")
    }

    var step = Stopwatch()
    let workspace: String
    do {
      // The workspace and its base, as the new guest sees them. The base the attempt claimed is only
      // ever compared with this.
      let opened = try await vm.guestCall("ws.open", ["path": .string(plan.path)])
      guard let id = opened.result["ws"]?.stringValue, !id.isEmpty, id.utf8.count <= 128 else {
        throw MoonpoolError(.internal, "the verification VM's agent answered ws.open without a workspace id")
      }
      workspace = id
      let base = opened.result["base"]?.stringValue.map { String($0.prefix(256)) }
      verdict.base = base
      if let expected = plan.base, expected != base {
        throw MoonpoolError(
          .invalid,
          "base mismatch: the caller expects \(expected.prefix(256).debugDescription) and \(plan.path) in template \(plan.template) is \((base ?? "unknown").debugDescription)",
          hint: "the patch was made against another state of the project; verify against the template the attempt started from")
      }
      if let patch {
        guard left() > 0 else { throw outOfTime("the patch was applied") }
        let applied: (result: JSONValue, bytes: UInt64, ms: Timing)
        let apply: JSONValue = [
          "ws": .string(workspace),
          "protected": .array(plan.protectedPaths.map(JSONValue.string)),
        ]
        do {
          applied = try await vm.guestUpload("ws.apply", apply, timeout: .milliseconds(left())) { try patch.next() }
        } catch let error as MoonpoolError where error.code == .invalid {
          throw MoonpoolError(.invalid, "the verification VM refused the patch: \(error.message)", hint: error.hint)
        }
        verdict.applied = ["entries", "deleted", "bytes", "protected"].reduce(into: [:]) { counts, key in
          if let value = applied.result[key]?.intValue { counts[key] = value }
        }
      }
      verdict.applyMs = step.ms
    } catch {
      verdict.applyMs = step.ms
      verdict.error = await explain(error, vm, during: "applying the patch")
      return verdict
    }

    step = Stopwatch()
    for (index, argv) in plan.checks.enumerated() {
      let name = "check \(index + 1) of \(plan.checks.count) (\(argv.joined(separator: " ").prefix(120)))"
      do {
        guard left() > 0 else { throw outOfTime(name) }
        let check = try await run(argv, in: vm, workspace: workspace, plan, timeoutMs: left())
        verdict.checks.append(check)
        if !check.succeeded && !plan.runAll { break }
      } catch {
        verdict.error = await explain(error, vm, during: name)
        break
      }
    }
    verdict.checksMs = step.ms
    return verdict
  }

  /// One check, with its output kept on the host. Throws when the guest gives no exit status.
  private func run(_ argv: [String], in vm: VM, workspace: String, _ plan: VerifyPlan, timeoutMs: Int) async throws -> VerifyCheck {
    let watch = Stopwatch()
    let writer = try context.outputs.create(cap: UInt64(plan.outputCap), tail: plan.tailBytes)
    // No `user`: the agent's default, uid 1000. The agent kills the check at `timeoutMs`.
    let request = ExecRequest(argv: argv, env: plan.env, cwd: plan.cwd, timeoutMs: timeoutMs, outputCapBytes: plan.outputCap, ws: workspace)
    let session = try await vm.execSession(request)
    // And if the agent does not, this drops the connection: no answer is not a pass.
    let fired = Locked(false)
    let grace = context.options.verifyGrace
    let watchdog = Task {
      guard (try? await Task.sleep(for: .milliseconds(timeoutMs) + grace)) != nil else { return }
      fired.withLock { $0 = true }
      session.abort()
    }
    defer { watchdog.cancel() }
    do {
      while true {
        switch try await session.next() {
        case .started: continue
        case .stdout(let data): try writer.append(data, stderr: false)
        case .stderr(let data): try writer.append(data, stderr: true)
        case .exit(let status):
          var truncated = status.truncated ?? StreamBytes()
          truncated.stdout += writer.droppedBytes.stdout
          truncated.stderr += writer.droppedBytes.stderr
          return VerifyCheck(
            argv: argv, code: status.code, signal: status.signal, timedOut: status.timedOut, ms: watch.ms, cost: status.cost,
            outputRef: writer.ref, stdoutTail: writer.tailText(stderr: false), stderrTail: writer.tailText(stderr: true),
            bytes: status.bytes, truncated: truncated == StreamBytes() ? nil : truncated)
        }
      }
    } catch {
      session.abort()
      let hint = "what it printed until then is kept as \(writer.ref)"
      if fired.withLock({ $0 }) {
        throw MoonpoolError(
          .timeout, "no exit status arrived within \(timeoutMs) ms plus \(Int(grace / .milliseconds(1))) ms of grace; the connection was dropped", hint: hint)
      }
      let known = MoonpoolError.wrap(error)
      throw MoonpoolError(known.code, known.message, hint: hint)
    }
  }

  /// Turns a failure inside the verification VM into the verdict's error: what was happening, and
  /// whether the VM is still there.
  private func explain(_ error: any Error, _ vm: VM, during what: String) async -> MoonpoolError {
    let known = MoonpoolError.wrap(error)
    if known.code == .invalid || known.code == .timeout {
      return MoonpoolError(known.code, "\(what): \(known.message)", hint: known.hint)
    }
    // A guest that stopped is reported by Virtualization.framework a moment after its connections drop.
    let watch = Stopwatch()
    var state = try? await vm.info.state
    while state == .running, watch.ms < 500 {
      try? await Task.sleep(for: .milliseconds(10))
      state = try? await vm.info.state
    }
    if state != .running {
      return MoonpoolError(
        .vmLost, "the verification VM stopped during \(what): \(known.message)",
        hint: known.hint ?? "nothing was verified; run the verification again, and suspect the patch if it repeats")
    }
    return MoonpoolError(known.code, "\(what): \(known.message)", hint: known.hint)
  }
}
