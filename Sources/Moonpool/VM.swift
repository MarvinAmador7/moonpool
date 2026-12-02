import Foundation

/// Fans VM events out to whoever subscribed.
final class EventHub: Sendable {
  private let subscribers = Locked<[UUID: AsyncStream<VMEvent>.Continuation]>([:])

  func subscribe() -> AsyncStream<VMEvent> {
    let id = UUID()
    let (stream, continuation) = AsyncStream.makeStream(of: VMEvent.self, bufferingPolicy: .bufferingNewest(1024))
    subscribers.withLock { $0[id] = continuation }
    continuation.onTermination = { [subscribers] _ in subscribers.withLock { $0[id] = nil } }
    return stream
  }

  func emit(_ event: VMEvent) {
    let targets = subscribers.withLock { Array($0.values) }
    for target in targets { target.yield(event) }
  }
}

/// What every VM of one `Moonpool` shares.
final class PoolContext: Sendable {
  let store: Store
  let options: MoonpoolOptions
  let machineFactory: MachineFactory
  /// Tests replace the vsock transport with one that reaches a fake agent.
  let transportOverride: (@Sendable (VMInfo) -> GuestTransport)?
  let hub = EventHub()
  /// The secrets, the audit log and the events of the egress broker.
  let egress: EgressHost
  let outputs: OutputStore
  let vms = Locked<[String: VM]>([:])
  /// Held for as long as this pool lives.
  let lock: HomeLock?

  init(store: Store, options: MoonpoolOptions, machineFactory: @escaping MachineFactory, transportOverride: (@Sendable (VMInfo) -> GuestTransport)?, lock: HomeLock?) {
    self.lock = lock
    outputs = OutputStore(home: store.home, totalCap: options.outputStoreCap)
    egress = EgressHost(home: store.home, options: options.egress)
    self.store = store
    self.options = options
    self.machineFactory = machineFactory
    self.transportOverride = transportOverride
  }
}

/// Counts one request against its VM until it ends, so a park cannot cut it (SPEC §4.1).
final class InflightToken: Sendable {
  private let ended = Locked(false)
  private let onEnd: @Sendable () -> Void

  init(onEnd: @escaping @Sendable () -> Void) { self.onEnd = onEnd }
  deinit { end() }

  func end() {
    let first = ended.withLock { flag -> Bool in
      defer { flag = true }
      return !flag
    }
    if first { onEnd() }
  }
}

/// An exec session that releases its VM's in-flight count when it ends.
final class TrackedExecSession: ExecSession, Sendable {
  private let base: any ExecSession
  private let token: InflightToken

  init(base: any ExecSession, token: InflightToken) {
    self.base = base
    self.token = token
  }

  func next() async throws -> ExecEvent {
    do {
      let event = try await base.next()
      if case .exit = event { token.end() }
      return event
    } catch {
      token.end()
      throw error
    }
  }
  func write(_ data: Data) async throws { try await base.write(data) }
  func closeStdin() async throws { try await base.closeStdin() }
  func signal(_ signal: Int32) async throws { try await base.signal(signal) }
  func resize(cols: Int, rows: Int) async throws { try await base.resize(cols: cols, rows: rows) }
  func abort() {
    base.abort()
    token.end()
  }
}

/// One VM: its disk, its machine while it runs, and the agent inside it.
///
/// Lifecycle calls (boot, park, wake, pause, resume, checkpoint, rollback, destroy) run one at a time.
/// Execs and copies run concurrently while the VM is running.
public actor VM {
  public nonisolated let id: VMID
  private let context: PoolContext
  private var machine: (any MachineBackend)?
  private var agent: (any GuestAgent)?
  private var state: VMState
  private let inflightCount = Locked(0)
  private var machineEpoch = 0
  /// The balloon target the helper last set, while the VM runs: `max` right after a boot or wake, lower once
  /// the squeeze loop has reclaimed memory (SPEC §6). `nil` when the VM is not running. Reported in `stats`.
  private var balloonTarget: UInt64?
  /// Set when the guest stops while a lifecycle call is in progress; that call decides what it means.
  private var stoppedDuringTransition: String?
  private var destroyed = false
  /// The capability broker for this VM's guest (SPEC §5.2, rule 3).
  private nonisolated let egress: VMEgress

  private var locked = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  init(record: VMRecord, context: PoolContext) {
    id = VMID(record.info.id)
    self.context = context
    state = record.info.state
    let counter = inflightCount
    egress = VMEgress(vm: record.info.id, host: context.egress) {
      counter.withLock { $0 += 1 }
      return InflightToken { counter.withLock { $0 = max(0, $0 - 1) } }
    }
    // A policy in the ledger was valid when it was set. If it no longer compiles (a caFile is gone),
    // the VM starts with no capability rather than with part of one. Installing it keeps the counters and
    // budget `VMEgress` restored from disk, so a restart does not reset the budget the way `setEgress` does.
    if let policy = record.egress { _ = try? egress.installPolicy(policy) }
  }

  // MARK: Plumbing

  private var store: Store { context.store }
  private var options: MoonpoolOptions { context.options }

  private func exclusive<T: Sendable>(_ body: () async throws -> T) async throws -> T {
    if locked {
      await withCheckedContinuation { waiters.append($0) }
    } else {
      locked = true
    }
    defer {
      // A guest that stopped during the call and was not dealt with by it is dealt with now.
      if let why = stoppedDuringTransition, machine != nil, state == .running || state == .paused {
        machine = nil
        agent = nil
        balloonTarget = nil
        stoppedDuringTransition = nil
        store.release(id.rawValue)
        setState(.stopped, reason: why)
      }
      if waiters.isEmpty { locked = false } else { waiters.removeFirst().resume() }
    }
    guard !destroyed else { throw Store.noVM(id.rawValue) }
    return try await body()
  }

  private func record() throws -> VMRecord {
    guard !destroyed, let record = store.record(id.rawValue) else { throw Store.noVM(id.rawValue) }
    return record
  }

  /// The VM as the ledger has it, with the state as it is right now.
  public var info: VMInfo {
    get throws {
      var info = try record().info
      info.state = state
      if state != .parked { info.parked = nil }
      return info
    }
  }

  /// Transitional states live in memory; the ledger only ever holds a state a restart can act on.
  private func setState(_ new: VMState, parked: ParkKind? = nil, reason: String? = nil, change: ((inout VMRecord) -> Void)? = nil) {
    state = new
    switch new {
    case .stopped, .running, .paused, .parked:
      _ = try? store.update(id.rawValue) { record in
        record.info.state = new
        record.info.parked = new == .parked ? parked : nil
        change?(&record)
      }
    case .booting, .parking, .waking:
      break
    }
    context.hub.emit(VMEvent(event: "vm.state", vm: id.rawValue, state: new, parked: new == .parked ? parked : nil, reason: reason))
  }

  private func machineConfig(_ record: VMRecord, kernel: KernelBundle, identifier: Data?) -> MachineConfig {
    machineEpoch += 1
    stoppedDuringTransition = nil
    let epoch = machineEpoch
    return MachineConfig(
      kernel: kernel.image, initramfs: kernel.initramfs, cmdline: kernel.cmdline, cpus: record.info.cpus,
      memoryBytes: record.info.memory.max.bytes, disk: store.disk(id.rawValue), consoleLog: store.consoleLog(id.rawValue),
      consoleLogCap: options.consoleLogCap, machineIdentifier: identifier,
      onStop: { [weak self] reason in
        Task { await self?.machineStopped(reason: reason, epoch: epoch) }
      },
      onEgressConnection: { [egress] fd in egress.accept(fd: fd) })
  }

  private func makeAgent(_ record: VMRecord, kernel: KernelBundle, machine: any MachineBackend) -> any GuestAgent {
    let transport =
      context.transportOverride?(record.info)
      ?? GuestTransport { try await machine.connect(port: kernel.port) }
    switch kernel.agent {
    case .moonpool: return FramedGuestAgent(transport: transport)
    case .spikeLine: return SpikeLineAgent(transport: transport)
    }
  }

  private func machineStopped(reason: String?, epoch: Int) {
    guard epoch == machineEpoch, machine != nil else { return }
    let why = reason ?? "the guest powered off"
    if locked {
      stoppedDuringTransition = why
      return
    }
    guard state == .running || state == .paused else { return }
    machine = nil
    agent = nil
    balloonTarget = nil
    egress.closeConnections()
    store.release(id.rawValue)
    setState(.stopped, reason: why)
  }

  private func discardMachine() async {
    if let machine {
      // Force stop, but never wait forever. A guest that resets in a loop can leave the hypervisor's
      // stop() pending indefinitely; waiting on it here would hold this actor's exclusive lock open and
      // wedge every later boot, park and destroy on the VM. If it does not finish in time it is
      // abandoned (left running detached) so the lock is always released.
      let stopped = await bounded(options.stopTimeout) { try? await machine.stop() }
      if !stopped {
        context.hub.emit(VMEvent(
          event: "vm.warning", vm: id.rawValue, state: state, parked: nil,
          reason: "the hypervisor did not stop \(id) within \(ms(options.stopTimeout)) ms; abandoning it"))
      }
    }
    machine = nil
    agent = nil
    balloonTarget = nil
    // The guest's ends are gone with the machine; a restored guest opens new connections.
    egress.closeConnections()
    machineEpoch += 1
    stoppedDuringTransition = nil
  }

  /// Runs `op`, but gives up waiting for it after `limit`. An operation that never returns is left to
  /// run detached rather than awaited, so it can never hold this actor's lock open. Returns whether
  /// `op` finished within `limit`.
  @discardableResult
  private func bounded(_ limit: Duration, _ op: @escaping @Sendable () async -> Void) async -> Bool {
    await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
      let resumed = Locked(false)
      @Sendable func finish(_ ok: Bool) {
        let first = resumed.withLock { done -> Bool in
          if done { return false }
          done = true
          return true
        }
        if first { cont.resume(returning: ok) }
      }
      Task { await op(); finish(true) }
      Task { try? await Task.sleep(for: limit); finish(false) }
    }
  }

  private func ms(_ duration: Duration) -> Int { Int(duration / .milliseconds(1)) }

  /// Polls `hello` until the agent answers, the guest stops or the time runs out.
  private func waitForAgent(_ agent: any GuestAgent, timeout: Duration) async throws -> GuestWire.HelloResult {
    let watch = Stopwatch()
    let limit = Double(ms(timeout))
    var last: any Error = MoonpoolError(.timeout, "no attempt was made")
    while true {
      if let stopped = stoppedDuringTransition {
        throw MoonpoolError(
          .unavailable, "the guest stopped before its agent answered: \(stopped)",
          hint: "its console is at \(store.consoleLog(id.rawValue).path)")
      }
      do {
        return try await agent.hello(timeoutMs: max(50, min(2000, Int(limit - watch.ms))))
      } catch let error as MoonpoolError where error.code == .unsupported {
        throw error  // a protocol mismatch will not fix itself
      } catch {
        last = error
      }
      guard watch.ms < limit else {
        throw MoonpoolError(
          .timeout, "the agent did not answer within \(Int(limit)) ms (last error: \(last))",
          hint: "its console is at \(store.consoleLog(id.rawValue).path)")
      }
      try? await Task.sleep(for: .milliseconds(2))
    }
  }

  private func requireRunning() throws -> any GuestAgent {
    let record = try record()
    if state == .running, let agent { return agent }
    let name = "VM \(id) (\(record.info.name))"
    switch state {
    case .parked:
      throw MoonpoolError(.unavailable, "\(name) is parked", hint: "wake it with vm.wake")
    case .paused:
      throw MoonpoolError(.unavailable, "\(name) is paused", hint: "resume it with vm.resume")
    case .stopped where record.info.lost:
      throw MoonpoolError(
        .vmLost, "\(name) was running when the helper stopped; its processes are gone and its disk is intact",
        hint: "boot it again with vm.boot")
    case .stopped:
      throw MoonpoolError(.unavailable, "\(name) is not running", hint: "boot it with vm.boot")
    case .booting, .parking, .waking, .running:
      throw MoonpoolError(.unavailable, "\(name) is \(state.rawValue)", hint: "wait for the transition to finish and try again")
    }
  }

  /// The count is behind a lock, not on the actor, so it drops the instant a request ends: a caller that
  /// awaits an exec and then parks must not find its own exec still counted.
  private func takeToken() -> InflightToken {
    let counter = inflightCount
    counter.withLock { $0 += 1 }
    return InflightToken { counter.withLock { $0 = max(0, $0 - 1) } }
  }

  private var inflight: Int { inflightCount.withLock { $0 } }

  /// Requests in flight right now, for the squeeze loop's idleness test (SPEC §6). Behind the same lock as
  /// the in-flight count, so it never lies about an exec that is still open.
  nonisolated var activeRequests: Int { inflightCount.withLock { $0 } }

  private func requireQuiet(_ what: String) throws {
    guard inflight == 0 else {
      throw MoonpoolError(
        .unavailable, "cannot \(what) VM \(id): \(inflight) request\(inflight == 1 ? " is" : "s are") in flight",
        hint: "open vsock connections do not survive it; wait for the execs and copies to end, or signal them")
    }
  }

  // MARK: Boot

  /// Cold boot. Returns when the agent answers.
  @discardableResult
  public func boot() async throws -> LifecycleResult {
    try await exclusive {
      let watch = Stopwatch()
      let record = try record()
      switch state {
      case .running:
        return LifecycleResult(info: try info, ms: Timing(helper: watch.ms))
      case .paused:
        throw MoonpoolError(.invalid, "VM \(id) is paused, not stopped", hint: "resume it with vm.resume")
      case .parked where record.info.parked == .memory:
        throw MoonpoolError(
          .invalid, "VM \(id) is parked with its memory", hint: "wake it with vm.wake; a boot would discard its processes")
      case .stopped, .parked:
        break
      case .booting, .parking, .waking:
        throw MoonpoolError(.internal, "VM \(id) is \(state.rawValue) outside a lifecycle call")
      }
      var timing = try await coldBoot()
      timing.helper = watch.ms
      return LifecycleResult(info: try info, ms: timing)
    }
  }

  private func coldBoot() async throws -> Timing {
    let record = try record()
    let kernel = try store.kernel(record.info.kernel)
    try store.reserve(id.rawValue, memory: record.info.memory, cpus: record.info.cpus)
    let previous = (state, record.info.parked)
    setState(.booting)
    var phases: [String: Double] = [:]
    do {
      var watch = Stopwatch()
      let machine = try await context.machineFactory(machineConfig(record, kernel: kernel, identifier: nil))
      self.machine = machine
      try store.writePrivate(machine.machineIdentifier, to: store.machineIdentifierFile(id.rawValue))
      phases["config"] = watch.ms
      watch = Stopwatch()
      try await machine.start()
      phases["start"] = watch.ms
      watch = Stopwatch()
      let agent = makeAgent(record, kernel: kernel, machine: machine)
      let hello = try await waitForAgent(agent, timeout: options.bootTimeout)
      phases["agent"] = watch.ms
      if hello.rootfs == false {
        throw MoonpoolError(
          .unavailable, "the agent could not mount the VM's disk as its root filesystem: \(hello.rootfsError ?? "no reason given")",
          hint: "the template must be a raw ext4 image; its console is at \(store.consoleLog(id.rawValue).path)")
      }
      // The guest has no clock source of its own at boot (it starts at the epoch), and no identity yet.
      // The handshake of §4.4 sets both; with the generation unchanged it is not a restore.
      watch = Stopwatch()
      try await agent.handshake(handshake(record, generation: record.info.generation), timeoutMs: ms(options.handshakeTimeout))
      phases["handshake"] = watch.ms
      self.agent = agent
      balloonTarget = record.info.memory.max.bytes
      setState(.running) { $0.info.lost = false }
      return Timing(guest: hello.bootMs, phases: phases)
    } catch {
      await discardMachine()
      store.release(id.rawValue)
      setState(previous.0, parked: previous.1, reason: "boot failed")
      throw error
    }
  }

  // MARK: Park and wake (SPEC §4.2)

  /// Saves the VM and stops it. `.memory` keeps its processes; `.disk` means the state could not be saved,
  /// the VM was shut down cleanly and a wake will be a cold boot.
  @discardableResult
  public func park() async throws -> LifecycleResult {
    try await exclusive {
      let watch = Stopwatch()
      let record = try record()
      if state == .parked {
        return LifecycleResult(info: try info, kind: record.info.parked, ms: Timing(helper: watch.ms))
      }
      guard state == .running, let machine, let agent else { _ = try requireRunning(); throw MoonpoolError(.internal, "unreachable") }
      try requireQuiet("park")
      setState(.parking)
      var phases: [String: Double] = [:]
      var step = Stopwatch()
      let callMs = ms(options.callTimeout)

      // 1. Sync and freeze, so the disk is consistent at the instant of the pause.
      do {
        try await agent.freeze(timeoutMs: callMs)
      } catch {
        setState(.running, reason: "park failed")
        throw error
      }
      phases["freeze"] = step.ms

      // 2. Squeeze, for a smaller state file.
      if options.balloonBeforePark {
        step = Stopwatch()
        await machine.setBalloonTarget(record.info.memory.floor.bytes)
        await settleFootprint(machine)
        phases["balloon"] = step.ms
      }

      // 3. Pause, save, fsync, stop.
      step = Stopwatch()
      do {
        try await machine.pause()
      } catch {
        try? await agent.thaw(timeoutMs: callMs)
        setState(.running, reason: "park failed")
        throw error
      }
      phases["pause"] = step.ms

      let stateFile = store.stateFile(id.rawValue)
      let temporary = stateFile.appendingPathExtension("tmp")
      try? FileManager.default.removeItem(at: stateFile)
      try? FileManager.default.removeItem(at: temporary)
      var kind = ParkKind.memory
      var fallback: String?
      step = Stopwatch()
      do {
        try await machine.saveState(to: temporary)
        chmod(temporary.path, 0o600)
        guard rename(temporary.path, stateFile.path) == 0 else {
          throw MoonpoolError(.internal, "cannot move the state file into place")
        }
      } catch {
        // 5. The state cannot be saved here (locked screen, unsupported device). Shut down cleanly instead.
        kind = .disk
        fallback = "\(error)"
        try? FileManager.default.removeItem(at: temporary)
      }
      phases["save"] = step.ms

      step = Stopwatch()
      if kind == .disk {
        if (try? await machine.resume()) != nil {
          try? await agent.thaw(timeoutMs: callMs)
          try? await agent.shutdown(timeoutMs: callMs)
          if agent.powersOff { await waitForGuestStop(.seconds(5)) }
        }
      }
      Self.fsyncFile(store.disk(id.rawValue))
      await discardMachine()
      phases["stop"] = step.ms

      store.release(id.rawValue)
      setState(.parked, parked: kind, reason: fallback)
      return LifecycleResult(info: try info, kind: kind, fallbackReason: fallback, ms: Timing(helper: watch.ms, phases: phases))
    }
  }

  private func settleFootprint(_ machine: any MachineBackend) async {
    guard let pid = await machine.hostPid() else { return }
    var last = HostProcess.physFootprint(pid: pid) ?? 0
    for _ in 0..<20 {
      try? await Task.sleep(for: .milliseconds(100))
      let now = HostProcess.physFootprint(pid: pid) ?? 0
      // Settled: less than 1% and less than 4 MiB of change in 100 ms.
      if last >= now, last - now < max(4 << 20, last / 100) { return }
      last = now
    }
  }

  private func waitForGuestStop(_ limit: Duration) async {
    let watch = Stopwatch()
    while stoppedDuringTransition == nil, watch.ms < Double(ms(limit)) {
      try? await Task.sleep(for: .milliseconds(10))
    }
  }

  private static func fsyncFile(_ url: URL) {
    let fd = open(url.path, O_RDONLY | O_CLOEXEC)
    guard fd >= 0 else { return }
    fsync(fd)
    close(fd)
  }

  /// Brings a parked VM back. `kind` says how: `.memory` restored its processes, `.disk` was a cold boot.
  @discardableResult
  public func wake() async throws -> LifecycleResult {
    try await exclusive {
      let watch = Stopwatch()
      let record = try record()
      switch state {
      case .running:
        return LifecycleResult(info: try info, ms: Timing(helper: watch.ms))
      case .parked:
        break
      case .stopped:
        throw MoonpoolError(.invalid, "VM \(id) is stopped, not parked", hint: "boot it with vm.boot")
      case .paused:
        throw MoonpoolError(.invalid, "VM \(id) is paused, not parked", hint: "resume it with vm.resume")
      case .booting, .parking, .waking:
        throw MoonpoolError(.internal, "VM \(id) is \(state.rawValue) outside a lifecycle call")
      }
      if record.info.parked != .memory {
        var timing = try await coldBoot()
        timing.helper = watch.ms
        return LifecycleResult(info: try info, kind: .disk, ms: timing)
      }

      let kernel = try store.kernel(record.info.kernel)
      try store.reserve(id.rawValue, memory: record.info.memory, cpus: record.info.cpus)
      setState(.waking)
      let stateFile = store.stateFile(id.rawValue)
      let generation = record.info.generation + 1
      var phases: [String: Double] = [:]
      do {
        var step = Stopwatch()
        guard let identifier = try? Data(contentsOf: store.machineIdentifierFile(id.rawValue)) else {
          throw MoonpoolError(.internal, "the machine identifier of the saved state is missing")
        }
        let machine = try await context.machineFactory(machineConfig(record, kernel: kernel, identifier: identifier))
        self.machine = machine
        phases["config"] = step.ms
        step = Stopwatch()
        try await machine.restoreState(from: stateFile)
        phases["restore"] = step.ms
        step = Stopwatch()
        try await machine.resume()
        // The saved state holds the balloon as the park left it; give the guest its memory back.
        if options.balloonBeforePark { await machine.setBalloonTarget(record.info.memory.max.bytes) }
        balloonTarget = record.info.memory.max.bytes
        phases["resume"] = step.ms
        step = Stopwatch()
        let agent = makeAgent(record, kernel: kernel, machine: machine)
        _ = try await waitForAgent(agent, timeout: options.handshakeTimeout)
        try await agent.handshake(handshake(record, generation: generation), timeoutMs: ms(options.handshakeTimeout))
        phases["handshake"] = step.ms
        self.agent = agent
        // The disk moves on from here; the state must never be paired with it again (SPEC §4.1).
        try? FileManager.default.removeItem(at: stateFile)
        setState(.running) { $0.info.generation = generation }
        return LifecycleResult(info: try info, kind: .memory, ms: Timing(helper: watch.ms, phases: phases))
      } catch {
        // 6. The state was rejected or the agent did not come back. Cold boot from the same disk.
        let reason = "\(error)"
        await discardMachine()
        try? FileManager.default.removeItem(at: stateFile)
        setState(.parked, parked: .disk, reason: reason)
        do {
          var timing = try await coldBoot()
          timing.helper = watch.ms
          timing.phases = (timing.phases ?? [:]).merging(phases.mapKeys { "failed." + $0 }) { first, _ in first }
          return LifecycleResult(info: try info, kind: .disk, fallbackReason: reason, ms: timing)
        } catch {
          store.release(id.rawValue)
          throw error
        }
      }
    }
  }

  private func handshake(_ record: VMRecord, generation: UInt64, fork: Bool = false) -> GuestWire.Handshake {
    GuestWire.Handshake(
      generation: generation, fork: fork, entropy: Self.entropy(), wallClock: (Date().timeIntervalSince1970 * 1000).rounded(),
      identity: .init(hostname: record.info.name, machineId: record.guestMachineId))
  }

  private static func entropy() -> String {
    var generator = SystemRandomNumberGenerator()
    return Data((0..<64).map { _ in UInt8.random(in: 0...255, using: &generator) }).base64EncodedString()
  }

  // MARK: Pause and resume

  @discardableResult
  public func pause() async throws -> LifecycleResult {
    try await exclusive {
      let watch = Stopwatch()
      if state == .paused { return LifecycleResult(info: try info, ms: Timing(helper: watch.ms)) }
      guard state == .running, let machine else { _ = try requireRunning(); throw MoonpoolError(.internal, "unreachable") }
      try await machine.pause()
      setState(.paused)
      return LifecycleResult(info: try info, ms: Timing(helper: watch.ms))
    }
  }

  @discardableResult
  public func resume() async throws -> LifecycleResult {
    try await exclusive {
      let watch = Stopwatch()
      if state == .running { return LifecycleResult(info: try info, ms: Timing(helper: watch.ms)) }
      guard state == .paused, let machine else {
        throw MoonpoolError(.invalid, "VM \(id) is \(state.rawValue), not paused", hint: state == .parked ? "wake it with vm.wake" : "boot it with vm.boot")
      }
      try await machine.resume()
      setState(.running)
      return LifecycleResult(info: try info, ms: Timing(helper: watch.ms))
    }
  }

  // MARK: Destroy

  /// Stops the VM and deletes its disk, state and ledger entry. Idempotent.
  public func destroy() async throws {
    if destroyed { return }
    _ = try? await exclusive {
      await discardMachine()
      store.release(id.rawValue)
      try? store.remove(id.rawValue)
      destroyed = true
      state = .stopped
      context.vms.withLock { $0[id.rawValue] = nil }
      context.hub.emit(VMEvent(event: "vm.state", vm: id.rawValue, state: .stopped, parked: nil, reason: "destroyed"))
    }
  }

  /// Stops a running VM without saving anything, for the helper's own exit. The disk stays.
  func halt(reason: String) async {
    _ = try? await exclusive {
      guard machine != nil else { return }
      if state == .running, let agent { try? await agent.freeze(timeoutMs: 2000) }
      await discardMachine()
      store.release(id.rawValue)
      setState(.stopped, reason: reason)
    }
  }

  // MARK: Lifetime

  /// Moves `deleteAt` to `seconds` from now. `nil` removes it.
  public func extendTTL(_ seconds: Double?) throws -> VMInfo {
    _ = try record()
    if let seconds, !(seconds >= 0 && seconds <= 10 * 365 * 86400) {
      throw MoonpoolError(.invalid, "deleteAfterSeconds must be between 0 and ten years")
    }
    try store.update(id.rawValue) { $0.info.deleteAt = seconds.map { Date().addingTimeInterval($0) } }
    return try info
  }

  // MARK: Exec

  /// Starts a process in the guest and returns the session that streams it.
  public func execSession(_ request: ExecRequest) async throws -> any ExecSession {
    let agent = try requireRunning()
    let token = takeToken()
    do {
      return TrackedExecSession(base: try await agent.exec(request), token: token)
    } catch {
      token.end()
      throw error
    }
  }

  public func exec(_ argv: [String], _ options: ExecOptions = .init()) async throws -> GuestProcess {
    GuestProcess(session: try await execSession(options.request(argv: argv)))
  }

  /// Runs a process to its end and returns both streams, each cut at `cap` bytes.
  public func run(_ argv: [String], _ options: ExecOptions = .init(), cap: Int = 1 << 20) async throws -> ExecResult {
    let watch = Stopwatch()
    var options = options
    options.outputCap = options.outputCap ?? cap
    let session = try await execSession(options.request(argv: argv))
    var stdout = Data()
    var stderr = Data()
    while true {
      switch try await session.next() {
      case .started: continue
      case .stdout(let data): stdout.append(data)
      case .stderr(let data): stderr.append(data)
      case .exit(let status):
        return ExecResult(
          status: status, stdout: stdout, stderr: stderr,
          ms: Timing(helper: watch.ms, guest: status.cost?.wallMs, guestRoundTrip: watch.ms))
      }
    }
  }

  // MARK: Agent calls

  /// One request to the agent and its JSON reply. The reply is guest data: at most one frame, untrusted.
  public func guestCall(_ method: String, _ params: JSONValue = [:]) async throws -> (result: JSONValue, ms: Timing) {
    let watch = Stopwatch()
    let agent = try requireRunning()
    let token = takeToken()
    defer { token.end() }
    let reply = try await agent.call(method, params, timeoutMs: ms(options.callTimeout))
    return (reply.result, Timing(helper: watch.ms, guest: reply.guestMs, guestRoundTrip: reply.roundTripMs))
  }

  // MARK: Copy

  /// Writes exactly `size` bytes from `source` to `path` in the guest.
  @discardableResult
  public func copyIn(size: UInt64, to path: String, mode: UInt16 = 0o644, source: @Sendable () async throws -> Data?) async throws -> Timing {
    let watch = Stopwatch()
    guard !path.isEmpty, path.utf8.count <= 4096 else { throw MoonpoolError(.invalid, "the guest path must be 1 to 4096 bytes") }
    let agent = try requireRunning()
    let token = takeToken()
    defer { token.end() }
    let reply = try await agent.copyIn(path: path, mode: mode & 0o7777, size: size, source: source, timeoutMs: ms(options.callTimeout))
    return Timing(helper: watch.ms, guest: reply.guestMs, guestRoundTrip: reply.roundTripMs)
  }

  @discardableResult
  public func copyIn(_ data: Data, to path: String, mode: UInt16 = 0o644) async throws -> Timing {
    let sent = Locked(false)
    return try await copyIn(size: UInt64(data.count), to: path, mode: mode) {
      sent.withLock { done -> Data? in
        defer { done = true }
        return done ? nil : data
      }
    }
  }

  /// Streams a guest file's bytes into `sink`. The host resolves no path: it only receives bytes.
  @discardableResult
  public func copyOut(_ path: String, maxBytes: UInt64? = nil, sink: @Sendable (Data) async throws -> Void) async throws -> (bytes: UInt64, ms: Timing) {
    let watch = Stopwatch()
    guard !path.isEmpty, path.utf8.count <= 4096 else { throw MoonpoolError(.invalid, "the guest path must be 1 to 4096 bytes") }
    let agent = try requireRunning()
    let token = takeToken()
    defer { token.end() }
    let done = try await agent.copyOut(path: path, maxBytes: maxBytes ?? options.copyOutCap, sink: sink)
    return (done.bytes, Timing(helper: watch.ms, guest: done.guestMs, guestRoundTrip: done.roundTripMs))
  }

  /// Copies a guest file into a new host file that the caller chose. The file is created with
  /// `O_EXCL | O_NOFOLLOW` and mode `mode`; nothing of the guest file but its bytes is carried over
  /// (SPEC §5.3, rule 4). A failed copy removes the file.
  @discardableResult
  public func copyOut(_ path: String, to destination: URL, mode: UInt16 = 0o600, maxBytes: UInt64? = nil) async throws -> (bytes: UInt64, ms: Timing) {
    let fd = try HostFile.createExclusive(path: destination.path, mode: mode_t(mode))
    defer { close(fd) }
    do {
      return try await copyOut(path, maxBytes: maxBytes) { data in
        try HostFile.writeAll(fd: fd, data)
      }
    } catch {
      unlink(destination.path)
      throw error
    }
  }

  /// A call whose answer is a JSON result and a stream of bytes (`ws.export`).
  public func guestStream(_ method: String, _ params: JSONValue, maxBytes: UInt64? = nil, sink: @Sendable (Data) async throws -> Void) async throws -> (result: JSONValue, bytes: UInt64, ms: Timing) {
    let watch = Stopwatch()
    let agent = try requireRunning()
    let token = takeToken()
    defer { token.end() }
    let done = try await agent.stream(method, params, maxBytes: maxBytes ?? options.copyOutCap, sink: sink)
    return (done.result, done.bytes, Timing(helper: watch.ms, guest: done.result["ms"]?.doubleValue, guestRoundTrip: done.roundTripMs))
  }

  /// A call followed by a stream of bytes from `source`, answered when the stream has ended (`ws.apply`).
  /// The bytes go to the guest as they are; nothing here reads them.
  public func guestUpload(_ method: String, _ params: JSONValue, timeout: Duration? = nil, source: @Sendable () async throws -> Data?) async throws -> (result: JSONValue, bytes: UInt64, ms: Timing) {
    let watch = Stopwatch()
    let agent = try requireRunning()
    let token = takeToken()
    defer { token.end() }
    let done = try await agent.upload(method, params, source: source, timeoutMs: max(1, ms(timeout ?? options.callTimeout)))
    return (done.reply.result, done.bytes, Timing(helper: watch.ms, guest: done.reply.guestMs, guestRoundTrip: done.reply.roundTripMs))
  }

  // MARK: Disk snapshots

  /// Runs `body` while the disk image is consistent and not changing: directly when the VM is stopped or
  /// parked, and inside freeze + pause when it runs (SPEC §4.3, disk-only fork).
  func withQuiescedDisk<T: Sendable>(_ what: String, _ body: (URL) throws -> T) async throws -> T {
    try await exclusive {
      _ = try record()
      let disk = store.disk(id.rawValue)
      switch state {
      case .stopped, .parked:
        return try body(disk)
      case .running:
        guard let machine, let agent else { throw MoonpoolError(.internal, "a running VM has no machine") }
        try requireQuiet(what)
        let callMs = ms(options.callTimeout)
        try await agent.freeze(timeoutMs: callMs)
        do {
          try await machine.pause()
        } catch {
          try? await agent.thaw(timeoutMs: callMs)
          throw error
        }
        let result = Result { try body(disk) }
        try await machine.resume()
        try await agent.thaw(timeoutMs: callMs)
        return try result.get()
      case .paused:
        throw MoonpoolError(.invalid, "cannot \(what) a paused VM: its filesystem was not synced", hint: "resume it first")
      case .booting, .parking, .waking:
        throw MoonpoolError(.internal, "VM \(id) is \(state.rawValue) outside a lifecycle call")
      }
    }
  }

  /// A named clone of the disk under the VM's directory.
  @discardableResult
  public func checkpoint(_ name: String, memory: Bool = false) async throws -> Timing {
    let watch = Stopwatch()
    try Store.validateName(name, what: "checkpoint")
    guard !memory else {
      throw MoonpoolError(.unsupported, "checkpoints with memory are not supported yet", hint: "take a disk checkpoint, or park the VM")
    }
    let directory = store.checkpointDirectory(id.rawValue, name)
    guard !FileManager.default.fileExists(atPath: directory.path) else {
      throw MoonpoolError(.invalid, "VM \(id) already has a checkpoint named \(name)", hint: "checkpoint names are unique per VM")
    }
    let store = store
    try await withQuiescedDisk("checkpoint") { disk in
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      do {
        try store.cloneDisk(from: disk, to: directory.appendingPathComponent("disk.img"))
      } catch {
        try? FileManager.default.removeItem(at: directory)
        throw error
      }
    }
    return Timing(helper: watch.ms)
  }

  public func checkpoints() throws -> [String] {
    _ = try record()
    let directory = store.vmDirectory(id.rawValue).appendingPathComponent("checkpoints")
    return ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
  }

  /// Puts the disk back to a checkpoint. A running VM is stopped and booted again: its processes are gone.
  @discardableResult
  public func rollback(to name: String) async throws -> LifecycleResult {
    try Store.validateName(name, what: "checkpoint")
    return try await exclusive {
      let watch = Stopwatch()
      _ = try record()
      let saved = store.checkpointDirectory(id.rawValue, name).appendingPathComponent("disk.img")
      guard FileManager.default.fileExists(atPath: saved.path) else {
        let known = (try? checkpoints()) ?? []
        throw MoonpoolError(
          .notFound, "VM \(id) has no checkpoint named \(name)",
          hint: known.isEmpty ? "it has no checkpoints" : "checkpoints: \(known.joined(separator: ", "))")
      }
      let wasRunning = state == .running || state == .paused
      if wasRunning { try requireQuiet("roll back") }
      await discardMachine()
      store.release(id.rawValue)
      // Memory saved before the rollback belongs to a disk that is about to be replaced.
      try? FileManager.default.removeItem(at: store.stateFile(id.rawValue))
      let disk = store.disk(id.rawValue)
      let replacement = disk.appendingPathExtension("rollback")
      try? FileManager.default.removeItem(at: replacement)
      try store.cloneDisk(from: saved, to: replacement)
      guard rename(replacement.path, disk.path) == 0 else {
        throw MoonpoolError(.internal, "cannot replace the disk of VM \(id)")
      }
      setState(.stopped, reason: "rolled back to \(name)")
      var timing = Timing()
      if wasRunning { timing = try await coldBoot() }
      timing.helper = watch.ms
      return LifecycleResult(info: try info, ms: timing)
    }
  }

  // MARK: Egress

  /// Replaces the VM's egress policy. Live: it applies to requests that start from now on, and it is kept
  /// in the ledger. Returns warnings about rules that are valid and will refuse every request.
  @discardableResult
  public func setEgress(_ policy: EgressPolicy) throws -> [String] {
    _ = try record()
    let warnings = try egress.setPolicy(policy)
    try store.update(id.rawValue) { $0.egress = policy == .denyAll ? nil : policy }
    return warnings
  }

  /// The policy, the counters per capability and what was spent of the budget.
  public nonisolated var egressStatus: EgressStatus { egress.status }

  // MARK: Stats

  public func stats() async throws -> VMStats {
    _ = try record()
    let sizes = HostProcess.fileSizes(store.disk(id.rawValue))
    var stats = VMStats(state: state, diskAllocatedBytes: sizes?.allocated ?? 0, diskLogicalBytes: sizes?.logical ?? 0)
    stats.diskPrivateBytes = HostProcess.privateBytes(store.disk(id.rawValue))
    stats.stateBytes = HostProcess.fileSizes(store.stateFile(id.rawValue))?.logical
    stats.egress = egress.status
    if let machine, let pid = await machine.hostPid() {
      stats.hostFootprintBytes = HostProcess.physFootprint(pid: pid)
      stats.hostPid = pid
    }
    stats.balloonTargetBytes = balloonTarget
    if state == .running, let agent {
      stats.guest = try? await agent.call("stats", [:], timeoutMs: 2000).result
    }
    return stats
  }

  // MARK: Memory reclaim (SPEC §6)

  /// A snapshot for the squeeze loop: the VM's host footprint and the guest's working set (`MemTotal −
  /// MemAvailable`), both in bytes. `nil` when the VM is not running or the guest stats call does not come
  /// back in time, so the loop skips the VM this tick rather than acting on stale numbers.
  ///
  /// It does not take the in-flight token, so it never blocks a park; the guest's `stats` call is answered
  /// even while the filesystem is frozen, and a machine that goes away mid-call just yields `nil`.
  func memorySample() async -> (footprint: UInt64, used: UInt64)? {
    guard state == .running, let machine, let agent else { return nil }
    guard let pid = await machine.hostPid(), let footprint = HostProcess.physFootprint(pid: pid) else { return nil }
    guard let reply = try? await agent.call("stats", [:], timeoutMs: 2000) else { return nil }
    // The agent reports `{mem: {totalKb, availableKb}}` (SPEC §3.5); tolerate a flat shape too.
    let mem = reply.result["mem"]
    guard
      let totalKb = mem?["totalKb"]?.intValue ?? reply.result["memTotalKb"]?.intValue,
      let availableKb = mem?["availableKb"]?.intValue ?? reply.result["memAvailableKb"]?.intValue,
      totalKb > 0, availableKb >= 0, totalKb >= availableKb
    else { return nil }
    let used = UInt64(totalKb - availableKb) &* 1024
    return (footprint, used)
  }

  /// Sets the memory balloon's target, clamped to `[floor, max]` so a squeeze can never cross either bound
  /// (SPEC §6). A no-op unless the VM is running. The same primitive the park path and a future live fork use.
  func squeezeBalloon(to target: UInt64) async {
    guard state == .running, let machine, let record = try? record() else { return }
    let clamped = min(record.info.memory.max.bytes, Swift.max(record.info.memory.floor.bytes, target))
    balloonTarget = clamped
    await machine.setBalloonTarget(clamped)
  }

  /// Issues an advisory, best-effort guest memory compaction (SPEC §6) so freed pages coalesce before a
  /// squeeze and the balloon can hand more back. A no-op unless the VM is running.
  ///
  /// Like `memorySample()`, it does not take the in-flight token, so it never blocks a park, and the guest
  /// answers it without a lock on its side. Any failure (an unsupported guest, a VM that went away) is
  /// swallowed: compaction only advises, and the squeeze proceeds whether or not it did anything.
  func compact() async {
    guard state == .running, let agent else { return }
    await agent.compact(timeoutMs: 2000)
  }

  /// The VM as a `SqueezeTarget` for the memory manager, or `nil` when it is not running. The snapshot is
  /// taken on the actor; the effects call back in.
  func squeezeTarget() -> VMSqueezeTarget? {
    guard state == .running, machine != nil, let record = try? record() else { return nil }
    return VMSqueezeTarget(
      vm: self, id: id.rawValue, floor: record.info.memory.floor.bytes, max: record.info.memory.max.bytes,
      currentTarget: balloonTarget ?? record.info.memory.max.bytes)
  }

  // MARK: Live fork (SPEC §4.3)

  /// Forks this running VM into `count` live clones that carry its **running processes**, not just its disk
  /// (experimental, behind the helper's `fork` capability). The disk-only fork (`Moonpool.fork(…, live:
  /// false)`) is the default; this is the live variant.
  ///
  /// The six steps of SPEC §4.3: the agent freezes the workload and the filesystem; inside one pause the
  /// helper saves the machine state `S`, fsyncs it and `clonefile`s the disk once per child; the parent
  /// resumes and re-handshakes with `fork: true` (it is itself a clone of the saved state, so it must be
  /// reseeded); each child is a new VM with the parent's machine identifier, CPU and memory and its own disk
  /// clone, restored from `S`, resumed and handshaken with `fork: true`; each child's balloon is squeezed to
  /// hold its working set; and `S` is deleted once every child has restored or failed.
  ///
  /// Admission: every child needs the parent's configured RAM resident at restore time (SPEC §4.3), so a
  /// fork of `count` children is refused with `no_capacity` unless they all fit — checked before the parent
  /// is touched. A child that fails to restore is cleaned up (its disk clone and reservation released) and
  /// the others still succeed; a save that fails leaves the parent running and reserves nothing. The parent
  /// is never left frozen and no reservation leaks on any error path.
  ///
  /// - Important: the handshake(`fork: true`) reseeds the kernel's randomness and the restore hooks restart
  ///   workload processes, but Moonpool **cannot** fix userspace generators with their own buffers (OpenSSL,
  ///   Node's `randomUUID` cache, V8 `Math.random`, `ThreadRng`, Python `random`), nor duplicated in-memory
  ///   TLS sessions and tokens (SPEC §4.4). The caller must fork at a **quiescent point** — for an agent,
  ///   between turns, with no workload process holding live secret or random state.
  public func liveFork(count: Int) async throws -> [VM] {
    guard (1...16).contains(count) else { throw MoonpoolError(.invalid, "count must be between 1 and 16, got \(count)") }
    return try await exclusive {
      let record = try record()
      guard state == .running, let machine, let agent else {
        _ = try requireRunning()
        throw MoonpoolError(.internal, "unreachable")
      }
      // Open vsock connections do not survive the save and restore (SPEC §4.1), and a fork must happen at a
      // quiescent point (SPEC §4.4): no exec or copy may be in flight.
      try requireQuiet("live fork")
      let kernel = try store.kernel(record.info.kernel)
      let parent = record.info
      let newGeneration = parent.generation + 1
      // Captured before the pause and kept across any parent recovery: children restore with the identifier
      // the state was saved under (SPEC §4.1).
      let identifier = machine.machineIdentifier
      let callMs = ms(options.callTimeout)

      // 0. Admit every child before the parent is touched. All or nothing (SPEC §4.3).
      let childIds = try store.reserveForkChildren(count: count, memory: parent.memory, cpus: parent.cpus)
      func releaseReservations() { for id in childIds { store.release(id) } }

      // 1. Freeze the workload and the filesystem (reusing the park/disk-fork guest-freeze path). From here
      //    only guest PID 1 runs, so the saved state and every disk clone are consistent.
      do {
        try await agent.freeze(timeoutMs: callMs)
      } catch {
        releaseReservations()
        throw error  // the parent was never paused; it is still running and unfrozen enough to thaw itself
      }

      // 2. Pause, save S, fsync, and clone the disk once per child — all inside one pause, so each clone is
      //    paired with S (SPEC §4.1, §4.3 step 2).
      do {
        try await machine.pause()
      } catch {
        try? await agent.thaw(timeoutMs: callMs)
        releaseReservations()
        throw error
      }

      let stateFile = store.forkStateFile(id.rawValue)
      try? FileManager.default.removeItem(at: stateFile)
      var childRecords: [VMRecord] = []
      do {
        try await machine.saveState(to: stateFile)
        chmod(stateFile.path, 0o600)
        Self.fsyncFile(stateFile)
        let disk = store.disk(id.rawValue)
        for childId in childIds {
          var labels = parent.labels
          labels["moonpool.forkOf"] = parent.id
          labels["moonpool.fork"] = "live"
          let name = String("\(parent.name)-f\(childRecords.count)".suffix(63))
          childRecords.append(
            try store.createForkChild(
              id: childId, name: name, cloneOf: disk, parent: parent, generation: newGeneration, labels: labels, kernel: kernel))
        }
      } catch {
        // SPEC §4.5: the save (or a clone) failed. Bring the parent back healthy, drop any partial child and
        // the state file, release every reservation, and report the fork as failed.
        for child in childRecords { try? store.remove(child.info.id) }
        try? FileManager.default.removeItem(at: stateFile)
        try? await machine.resume()
        try? await agent.thaw(timeoutMs: callMs)
        releaseReservations()
        throw error
      }

      // 3. Parent: resume and re-handshake with `fork: true`. It is a clone of the saved state too, so the
      //    handshake reseeds its randomness and runs its restore hooks (SPEC §4.3 step 3, §4.4).
      do {
        try await machine.resume()
        try await agent.handshake(handshake(record, generation: newGeneration, fork: true), timeoutMs: ms(options.handshakeTimeout))
        setState(.running) { $0.info.generation = newGeneration }
      } catch {
        // SPEC §4.5: the parent did not come back on the live path. It is the same state as S, so restore it
        // from S with its own disk. If even that fails the parent is stopped and marked lost; the children
        // can still be restored from S, and S is deleted at the end.
        let reason = "\(error)"
        await discardMachine()
        do {
          try await restoreParentFromState(stateFile, record: record, kernel: kernel, generation: newGeneration)
        } catch {
          store.release(id.rawValue)
          setState(.stopped, reason: "live fork: the parent could not be restored (\(reason))") { $0.info.lost = true }
        }
      }

      // 4 & 5. Restore each child from S, retry once, then hold its working set with the balloon. A child
      //        that fails both attempts is cleaned up on its own; the others are unaffected (SPEC §4.5).
      var children: [VM] = []
      for childRecord in childRecords {
        let child = adoptChild(childRecord)
        do {
          try await child.restoreFromFork(from: stateFile, kernel: kernel, identifier: identifier, generation: newGeneration)
          children.append(child)
        } catch {
          if (try? await child.restoreFromFork(from: stateFile, kernel: kernel, identifier: identifier, generation: newGeneration)) != nil {
            children.append(child)
          } else {
            // Releases this child's disk clone, record and reservation; the others keep theirs.
            try? await child.destroy()
          }
        }
      }

      // 6. Delete S once every child has restored or failed (SPEC §4.3 step 6).
      try? FileManager.default.removeItem(at: stateFile)
      return children
    }
  }

  /// Adopts a freshly created child record as a live `VM`, registering it so the pool can hand it out by id.
  private func adoptChild(_ record: VMRecord) -> VM {
    context.vms.withLock { table in
      if let existing = table[record.info.id] { return existing }
      let vm = VM(record: record, context: context)
      table[record.info.id] = vm
      return vm
    }
  }

  /// The child side of a live fork (SPEC §4.3 step 4–5, §4.4): a fresh machine with the parent's identifier,
  /// restored from the shared state `S`, resumed, then the `fork: true` handshake (reseed randomness, fix
  /// identity, run the restore hooks that restart workload processes), and finally the balloon held at the
  /// floor to keep the restored guest's footprint down (step 5). The child is already admitted by the
  /// orchestrator, so this does not reserve; on failure it discards the machine and returns the child to
  /// `.stopped` (the orchestrator then destroys it, releasing its reservation). [I: the real
  /// save/restore/`clonefile` path needs a VM and cannot run on this Mac.]
  private func restoreFromFork(from stateFile: URL, kernel: KernelBundle, identifier: Data, generation: UInt64) async throws {
    try await exclusive {
      let record = try record()
      guard state == .stopped else { throw MoonpoolError(.internal, "a live-fork child must be stopped, is \(state.rawValue)") }
      setState(.waking)
      do {
        let machine = try await context.machineFactory(machineConfig(record, kernel: kernel, identifier: identifier))
        self.machine = machine
        try store.writePrivate(machine.machineIdentifier, to: store.machineIdentifierFile(id.rawValue))
        try await machine.restoreState(from: stateFile)
        try await machine.resume()
        balloonTarget = record.info.memory.max.bytes
        let agent = makeAgent(record, kernel: kernel, machine: machine)
        _ = try await waitForAgent(agent, timeout: options.handshakeTimeout)
        try await agent.handshake(handshake(record, generation: generation, fork: true), timeoutMs: ms(options.handshakeTimeout))
        self.agent = agent
        setState(.running) { $0.info.generation = generation; $0.info.lost = false }
        // Step 5: hold the working set by keeping the balloon inflated (on 26.6.2 it must stay inflated, as
        // the guest can reclaim memory on OOM; SPEC §4.3). Reuses the reclaim primitive; it clamps to the floor.
        await squeezeBalloon(to: record.info.memory.floor.bytes)
      } catch {
        await discardMachine()
        setState(.stopped, reason: "live fork restore failed")
        throw error
      }
    }
  }

  /// Restores the parent from the fork's state file with its own disk, when the live resume did not come back
  /// (SPEC §4.5). The parent keeps its reservation (it was running); this only rebuilds its machine.
  private func restoreParentFromState(_ stateFile: URL, record: VMRecord, kernel: KernelBundle, generation: UInt64) async throws {
    guard let identifier = try? Data(contentsOf: store.machineIdentifierFile(id.rawValue)) else {
      throw MoonpoolError(.internal, "the parent's saved machine identifier is missing")
    }
    let machine = try await context.machineFactory(machineConfig(record, kernel: kernel, identifier: identifier))
    self.machine = machine
    try await machine.restoreState(from: stateFile)
    try await machine.resume()
    balloonTarget = record.info.memory.max.bytes
    let agent = makeAgent(record, kernel: kernel, machine: machine)
    _ = try await waitForAgent(agent, timeout: options.handshakeTimeout)
    try await agent.handshake(handshake(record, generation: generation, fork: true), timeoutMs: ms(options.handshakeTimeout))
    self.agent = agent
    setState(.running) { $0.info.generation = generation }
  }
}

extension GuestAgent {
  /// Whether `shutdown` makes the guest power off. The stand-in only syncs.
  var powersOff: Bool { self is FramedGuestAgent }
}

extension Dictionary {
  func mapKeys<K: Hashable>(_ transform: (Key) -> K) -> [K: Value] {
    Dictionary<K, Value>(map { (transform($0.key), $0.value) }, uniquingKeysWith: { first, _ in first })
  }
}

/// A process in the guest, with its output as two streams (SPEC §3.1 calls this `Process`).
///
/// The streams buffer without bound when nobody reads them. For backpressure, use `VM.execSession`.
public final class GuestProcess: Sendable {
  public let stdout: AsyncThrowingStream<Data, any Error>
  public let stderr: AsyncThrowingStream<Data, any Error>
  private let session: any ExecSession
  private let pump: Task<ExitStatus, any Error>

  init(session: any ExecSession) {
    self.session = session
    let (stdout, out) = AsyncThrowingStream.makeStream(of: Data.self, throwing: (any Error).self)
    let (stderr, err) = AsyncThrowingStream.makeStream(of: Data.self, throwing: (any Error).self)
    self.stdout = stdout
    self.stderr = stderr
    pump = Task {
      do {
        while true {
          switch try await session.next() {
          case .started: continue
          case .stdout(let data): out.yield(data)
          case .stderr(let data): err.yield(data)
          case .exit(let status):
            out.finish()
            err.finish()
            return status
          }
        }
      } catch {
        out.finish(throwing: error)
        err.finish(throwing: error)
        throw error
      }
    }
  }

  deinit { session.abort() }

  public func write(_ data: Data) async throws { try await session.write(data) }
  public func closeStdin() async throws { try await session.closeStdin() }
  public func signal(_ signal: Int32) async throws { try await session.signal(signal) }
  public func resize(cols: Int, rows: Int) async throws { try await session.resize(cols: cols, rows: rows) }

  /// The exit status, with the byte counts per stream.
  public func wait() async throws -> ExitStatus { try await pump.value }
}
