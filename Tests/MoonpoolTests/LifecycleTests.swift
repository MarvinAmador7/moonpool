import Foundation
import MoonpoolTestSupport
import Testing

@testable import Moonpool

@Suite struct LifecycleTests {
  @Test func `boot, exec, park with memory, wake with the handshake`() async throws {
    let sandbox = try await Sandbox()
    let vm = try await sandbox.makeVM("alpha")
    let booted = try await vm.boot()
    #expect(booted.info.state == .running && booted.ms.guest == 12.5)
    #expect(booted.ms.phases?.keys.sorted() == ["agent", "config", "handshake", "start"])
    // A cold boot sets the clock and the identity too, with the generation unchanged.
    #expect(sandbox.agent.state.withLock { $0.handshakes.map(\.generation) } == [0])
    #expect(sandbox.pool.runningCount == 1)

    let result = try await vm.run(["echo", "hi"])
    #expect(String(decoding: result.stdout, as: UTF8.self) == "hi\n" && result.status.code == 0)
    #expect(result.ms.helper > 0 && result.ms.guest != nil)

    let parked = try await vm.park()
    #expect(parked.kind == .memory && parked.info.state == .parked && parked.info.parked == .memory)
    #expect(sandbox.pool.runningCount == 0)
    let stateFile = sandbox.home.appendingPathComponent("vms/\(vm.id)/state.vzstate")
    #expect(FileManager.default.fileExists(atPath: stateFile.path))
    #expect(sandbox.agent.state.withLock { $0.frozen })
    // Parking twice is the same answer; an exec on a parked VM says what to do.
    #expect(try await vm.park().kind == .memory)
    await expectError(.unavailable) { _ = try await vm.run(["echo", "hi"]) }
    await expectError(.invalid) { try await vm.boot() }

    let woke = try await vm.wake()
    #expect(woke.kind == .memory && woke.info.state == .running && woke.info.generation == 1)
    #expect(!FileManager.default.fileExists(atPath: stateFile.path))
    let handshake = try #require(sandbox.agent.state.withLock { $0.handshakes.last })
    #expect(handshake.generation == 1 && !handshake.fork && handshake.identity.hostname == "alpha")
    #expect(handshake.identity.machineId.count == 32 && abs(handshake.wallClock / 1000 - Date().timeIntervalSince1970) < 5)
    #expect(Data(base64Encoded: handshake.entropy)?.count == 64)
    #expect(!sandbox.agent.state.withLock { $0.frozen })
    // The restore used the identifier of the machine that saved the state.
    #expect(sandbox.hypervisor.calls == ["create", "start", "pause", "save", "stop", "create-with-identifier", "restore", "resume"])
    #expect(try await vm.run(["echo", "back"]).status.code == 0)
  }

  @Test func `a save that fails parks to disk, and the wake is a cold boot`() async throws {
    let sandbox = try await Sandbox()
    let vm = try await sandbox.makeVM("alpha")
    try await vm.boot()
    sandbox.hypervisor.behavior.withLock { $0.failSave = true }
    let parked = try await vm.park()
    #expect(parked.kind == .disk && parked.info.parked == .disk)
    #expect(parked.fallbackReason?.contains("screen is locked") == true)
    // The guest was resumed, thawed and shut down cleanly before the stop.
    #expect(sandbox.hypervisor.calls.suffix(4) == ["pause", "save", "resume", "stop"])
    #expect(sandbox.agent.state.withLock { $0.shutdowns } == 1 && !sandbox.agent.state.withLock { $0.frozen })
    #expect(!FileManager.default.fileExists(atPath: sandbox.home.appendingPathComponent("vms/\(vm.id)/state.vzstate").path))

    let woke = try await vm.wake()
    #expect(woke.kind == .disk && woke.info.state == .running && woke.info.generation == 0)
    #expect(sandbox.agent.state.withLock { $0.handshakes.map(\.generation) } == [0, 0])
  }

  @Test func `a restore that fails falls back to a cold boot and says so`() async throws {
    let sandbox = try await Sandbox()
    let vm = try await sandbox.makeVM("alpha")
    try await vm.boot()
    try await vm.park()
    sandbox.hypervisor.behavior.withLock { $0.failRestore = true }
    let woke = try await vm.wake()
    #expect(woke.kind == .disk && woke.info.state == .running)
    #expect(woke.fallbackReason?.contains("state rejected") == true)
    #expect(!FileManager.default.fileExists(atPath: sandbox.home.appendingPathComponent("vms/\(vm.id)/state.vzstate").path))
    #expect(sandbox.hypervisor.calls.suffix(5) == ["create-with-identifier", "restore", "stop", "create", "start"])
  }

  @Test func `an agent that misses the handshake falls back to a cold boot`() async throws {
    var options = MoonpoolOptions()
    options.handshakeTimeout = .milliseconds(300)
    let sandbox = try await Sandbox(options: options)
    let vm = try await sandbox.makeVM("alpha")
    try await vm.boot()
    try await vm.park()
    sandbox.agent.setFault(.silent)
    // The agent stays silent through the handshake window, then answers the cold boot.
    Task {
      try? await Task.sleep(for: .milliseconds(450))
      sandbox.agent.setFault(.none)
      sandbox.agent.state.withLock { $0.frozen = false }
    }
    let woke = try await vm.wake()
    #expect(woke.kind == .disk && woke.fallbackReason != nil)
  }

  @Test func `a park is refused while a request is in flight`() async throws {
    let sandbox = try await Sandbox()
    let vm = try await sandbox.makeVM("alpha")
    try await vm.boot()
    let session = try await vm.execSession(ExecRequest(argv: ["cat"], stdin: true))
    await expectError(.unavailable) { try await vm.park() }
    #expect(try await vm.info.state == .running)
    try await session.closeStdin()
    _ = try await drain(session)
    // The request is over the instant its exit is delivered.
    #expect(try await vm.park().info.state == .parked)
  }

  @Test func `a boot that fails leaves the VM stopped and frees its capacity`() async throws {
    let sandbox = try await Sandbox()
    let vm = try await sandbox.makeVM("alpha")
    sandbox.hypervisor.behavior.withLock { $0.failStart = true }
    await expectError(.internal) { try await vm.boot() }
    #expect(try await vm.info.state == .stopped && sandbox.pool.runningCount == 0)
    sandbox.hypervisor.behavior.withLock { $0.failStart = false }
    #expect(try await vm.boot().info.state == .running)
  }

  @Test func `an agent that never answers is a boot timeout that names the console log`() async throws {
    var options = MoonpoolOptions()
    options.bootTimeout = .milliseconds(200)
    let sandbox = try await Sandbox(options: options)
    sandbox.agent.setFault(.silent)
    let vm = try await sandbox.makeVM("alpha")
    do {
      try await vm.boot()
      Issue.record("the boot should have timed out")
    } catch let error as MoonpoolError {
      #expect(error.code == .timeout && error.hint?.contains("console.log") == true)
    }
    #expect(try await vm.info.state == .stopped)
  }

  @Test func `a boot beyond the memory budget is refused with no_capacity`() async throws {
    var options = MoonpoolOptions()
    // Leave a 1 GiB budget whatever this host has.
    options.reserve = ByteCount(bytes: ProcessInfo.processInfo.physicalMemory - (1 << 30))
    let sandbox = try await Sandbox(options: options)
    let first = try await sandbox.makeVM("one", memoryMb: 768)
    let second = try await sandbox.makeVM("two", memoryMb: 512)
    try await first.boot()
    let capacity = await sandbox.pool.capacity()
    #expect(capacity.budgetMb == 1024 && capacity.usedMb == 768 && capacity.vmsThatFit == 0 && capacity.running == 1)
    await expectError(.noCapacity) { try await second.boot() }
    try await first.park()
    #expect(await sandbox.pool.capacity().usedMb == 0)
    #expect(try await second.boot().info.state == .running)
    await expectError(.noCapacity) { try await first.wake() }
    #expect(try await first.info.state == .parked)
  }

  @Test func `pause and resume, and what a paused VM refuses`() async throws {
    let sandbox = try await Sandbox()
    let vm = try await sandbox.makeVM("alpha")
    await expectError(.unavailable) { try await vm.pause() }
    try await vm.boot()
    #expect(try await vm.pause().info.state == .paused)
    #expect(try await vm.pause().info.state == .paused)
    await expectError(.unavailable) { _ = try await vm.run(["echo"]) }
    await expectError(.unavailable) { try await vm.park() }
    #expect(try await vm.resume().info.state == .running)
    #expect(try await vm.run(["echo"]).status.code == 0)
  }

  @Test func `a guest that powers off is seen, and an event says so`() async throws {
    let sandbox = try await Sandbox()
    let vm = try await sandbox.makeVM("alpha")
    let events = sandbox.pool.events()
    try await vm.boot()
    sandbox.hypervisor.guestStops("kernel panic")
    var seen: [VMEvent] = []
    for await event in events {
      seen.append(event)
      if event.state == .stopped { break }
    }
    #expect(seen.map(\.state) == [.booting, .running, .stopped])
    #expect(seen.last?.reason == "kernel panic")
    #expect(try await vm.info.state == .stopped && sandbox.pool.runningCount == 0)
    await expectError(.unavailable) { _ = try await vm.run(["echo"]) }
    #expect(try await vm.boot().info.state == .running)
  }

  @Test func `destroy is idempotent and removes everything`() async throws {
    let sandbox = try await Sandbox()
    let vm = try await sandbox.makeVM("alpha")
    try await vm.boot()
    try await vm.destroy()
    try await vm.destroy()
    #expect(!FileManager.default.fileExists(atPath: sandbox.home.appendingPathComponent("vms/\(vm.id)").path))
    #expect(await sandbox.pool.list().isEmpty && sandbox.pool.runningCount == 0)
    await expectError(.notFound) { try await vm.boot() }
    #expect(throws: MoonpoolError.self) { try sandbox.pool.vm(vm.id) }
    #expect(sandbox.hypervisor.calls.last == "stop")
  }

  @Test func `a VM that was running when its owner died is reported lost, once`() async throws {
    let sandbox = try await Sandbox()
    let running = try await sandbox.makeVM("running")
    let parked = try await sandbox.makeVM("parked")
    try await running.boot()
    try await parked.boot()
    try await parked.park()
    // A second owner opens the same home, as a restarted helper would.
    let reopened = try Moonpool(home: sandbox.home, options: .init(), machineFactory: sandbox.hypervisor.factory, transport: { _ in sandbox.agent.transport })
    #expect(reopened.lostAtStart == [running.id])
    let lost = try reopened.vm(running.id)
    let lostInfo = try await lost.info
    #expect(lostInfo.lost && lostInfo.state == .stopped)
    await expectError(.vmLost) { _ = try await lost.run(["echo"]) }
    #expect(try await reopened.vm(parked.id).info.parked == .memory)
    #expect(try await lost.boot().info.lost == false)
  }

  @Test func `checkpoint, rollback and fork clone the disk inside freeze and pause`() async throws {
    let sandbox = try await Sandbox()
    let vm = try await sandbox.makeVM("alpha")
    try await vm.boot()
    try await vm.checkpoint("before-refactor")
    #expect(sandbox.hypervisor.calls.suffix(2) == ["pause", "resume"])
    #expect(sandbox.agent.state.withLock { $0.calls.suffix(2) } == ["fs.freeze", "fs.thaw"])
    #expect(try await vm.checkpoints() == ["before-refactor"])
    await expectError(.invalid) { try await vm.checkpoint("before-refactor") }
    await expectError(.unsupported) { try await vm.checkpoint("with-memory", memory: true) }
    await expectError(.notFound) { try await vm.rollback(to: "nope") }

    let disk = sandbox.home.appendingPathComponent("vms/\(vm.id)/disk.img")
    let handle = try FileHandle(forWritingTo: disk)
    try handle.write(contentsOf: Data("SCRIBBLED".utf8))
    try handle.close()
    let rolled = try await vm.rollback(to: "before-refactor")
    #expect(rolled.info.state == .running)
    #expect(try Data(contentsOf: disk).prefix(18) == Data("moonpool test disk".utf8))

    let forks = try await sandbox.pool.fork(vm.id, count: 3)
    #expect(forks.count == 3)
    for fork in forks {
      let info = try await fork.info
      #expect(info.state == .stopped && info.labels["moonpool.forkOf"] == vm.id.rawValue && info.name.hasPrefix("alpha-f"))
    }
    #expect(try await forks[0].boot().info.state == .running)
    await expectError(.invalid) { _ = try await sandbox.pool.fork(vm.id, count: 0) }
  }

  @Test func `a live fork carries processes into children, each reserved with its own disk`() async throws {
    let sandbox = try await Sandbox()
    let vm = try await sandbox.makeVM("alpha")
    try await vm.boot()
    #expect(sandbox.pool.runningCount == 1)

    let children = try await sandbox.pool.fork(vm.id, count: 2, live: true)
    #expect(children.count == 2)

    // The parent comes back running; it is a clone of the saved state, so its generation bumped (SPEC §4.3).
    let parent = try await vm.info
    #expect(parent.state == .running && parent.generation == 1)

    for (index, child) in children.enumerated() {
      let info = try await child.info
      #expect(info.state == .running && info.generation == 1)
      #expect(info.name == "alpha-f\(index)")
      #expect(info.labels["moonpool.forkOf"] == vm.id.rawValue && info.labels["moonpool.fork"] == "live")
      #expect(info.memory == parent.memory && info.cpus == parent.cpus && info.template == parent.template)
      // Each child has its own disk clone and starts with no egress (SPEC §3.2).
      #expect(FileManager.default.fileExists(atPath: sandbox.home.appendingPathComponent("vms/\(child.id)/disk.img").path))
    }
    // The parent and both children are reserved and running.
    #expect(sandbox.pool.runningCount == 3)
    #expect(await sandbox.pool.list().count == 3)
    // The children are reachable by their own ids afterwards.
    for child in children { #expect(try sandbox.pool.vm(child.id).id == child.id) }

    // Parent and both children handshook with fork: true (reseed + restore hooks), each a fresh identity.
    let forkHandshakes = sandbox.agent.state.withLock { $0.handshakes.filter(\.fork) }
    #expect(forkHandshakes.count == 3 && Set(forkHandshakes.map(\.identity.machineId)).count == 3)
    #expect(forkHandshakes.allSatisfy { $0.generation == 1 })
    // Step 5 squeezed each child's balloon to hold its working set.
    #expect(sandbox.hypervisor.calls.contains("balloon"))
    // The temporary state file is gone once every child restored (SPEC §4.3, step 6).
    #expect(!FileManager.default.fileExists(atPath: sandbox.home.appendingPathComponent("vms/\(vm.id)/fork.vzstate").path))
  }

  @Test func `a live fork whose save fails leaves the parent running and reserves nothing`() async throws {
    let sandbox = try await Sandbox()
    let vm = try await sandbox.makeVM("alpha")
    try await vm.boot()
    sandbox.hypervisor.behavior.withLock { $0.failSave = true }

    await expectError(.internal) { _ = try await sandbox.pool.fork(vm.id, count: 2, live: true) }

    // The parent was resumed and thawed; no child VM was created or reserved (SPEC §4.5).
    #expect(try await vm.info.state == .running)
    #expect(sandbox.pool.runningCount == 1)
    #expect(await sandbox.pool.list().count == 1)
    #expect(!sandbox.agent.state.withLock { $0.frozen })
    #expect(sandbox.hypervisor.calls.suffix(3) == ["pause", "save", "resume"])
    #expect(!FileManager.default.fileExists(atPath: sandbox.home.appendingPathComponent("vms/\(vm.id)/fork.vzstate").path))
  }

  @Test func `a live fork child that cannot restore is cleaned up alone and the state file is deleted`() async throws {
    let sandbox = try await Sandbox()
    let vm = try await sandbox.makeVM("alpha")
    try await vm.boot()
    // Fail the first child's two restore attempts; the second child's restore then succeeds (SPEC §4.5).
    sandbox.hypervisor.behavior.withLock { $0.failRestoreFirst = 2 }

    let children = try await sandbox.pool.fork(vm.id, count: 2, live: true)
    #expect(children.count == 1)
    let survivor = try #require(children.first)
    #expect(try await survivor.info.state == .running)

    // Only the parent and the survivor remain; the failed child's record, disk and reservation are gone.
    #expect(await Set(sandbox.pool.list().map(\.id)) == [vm.id.rawValue, survivor.id.rawValue])
    #expect(sandbox.pool.runningCount == 2)
    #expect(try await vm.info.state == .running)
    // The temporary state file is deleted once every child has restored or failed.
    #expect(!FileManager.default.fileExists(atPath: sandbox.home.appendingPathComponent("vms/\(vm.id)/fork.vzstate").path))
  }

  @Test func `copy out writes a new private file and never follows or overwrites`() async throws {
    let sandbox = try await Sandbox()
    let vm = try await sandbox.makeVM("alpha")
    try await vm.boot()
    let payload = Data((0..<100_000).map { UInt8(truncatingIfNeeded: $0) })
    try await vm.copyIn(payload, to: "/work/out.bundle", mode: 0o4755)
    // The setuid bit the guest file has is not carried to the host: the host only receives bytes.
    #expect(sandbox.agent.state.withLock { $0.files["/work/out.bundle"]?.mode } == 0o4755)

    let destination = sandbox.home.appendingPathComponent("out.bundle")
    let copied = try await vm.copyOut("/work/out.bundle", to: destination)
    #expect(copied.bytes == 100_000)
    #expect(try Data(contentsOf: destination) == payload)
    var info = stat()
    #expect(stat(destination.path, &info) == 0 && info.st_mode & 0o7777 == 0o600)

    // An existing file is not overwritten.
    await expectError(.invalid) { try await vm.copyOut("/work/out.bundle", to: destination) }
    #expect(try Data(contentsOf: destination) == payload)

    // A symlink at the destination is not followed, even a dangling one.
    let target = sandbox.home.appendingPathComponent("target")
    let link = sandbox.home.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
    await expectError(.invalid) { try await vm.copyOut("/work/out.bundle", to: link) }
    #expect(!FileManager.default.fileExists(atPath: target.path))

    // A copy that fails leaves no partial file behind.
    let partial = sandbox.home.appendingPathComponent("partial")
    sandbox.agent.setFault(.overstateBytes)
    await expectError(.internal) { try await vm.copyOut("/work/out.bundle", to: partial) }
    #expect(!FileManager.default.fileExists(atPath: partial.path))
    sandbox.agent.setFault(.none)
    await expectError(.invalid) { try await vm.copyOut("/work/out.bundle", to: partial, maxBytes: 10) }
    #expect(!FileManager.default.fileExists(atPath: partial.path))
    await expectError(.notFound) { try await vm.copyOut("/missing", to: partial) }
    #expect(!FileManager.default.fileExists(atPath: partial.path))
  }

  @Test func `a guest process exposes its streams and its exit`() async throws {
    let sandbox = try await Sandbox()
    let vm = try await sandbox.makeVM("alpha")
    try await vm.boot()
    let process = try await vm.exec(["cat"], ExecOptions(stdin: true))
    try await process.write(Data("typed".utf8))
    try await process.closeStdin()
    var out = Data()
    for try await chunk in process.stdout { out.append(chunk) }
    #expect(out == Data("typed".utf8))
    #expect(try await process.wait().bytes.stdout == 5)
  }

  @Test func `a hypervisor stop that never returns is abandoned, not awaited forever`() async throws {
    var options = MoonpoolOptions()
    options.stopTimeout = .milliseconds(200)
    let sandbox = try await Sandbox(options: options)
    let vm = try await sandbox.makeVM("wedge")
    try await vm.boot()
    // The guest now resets in a loop: the hypervisor's stop() will never return.
    sandbox.hypervisor.behavior.withLock { $0.hangStop = true }
    // destroy() tears the machine down while holding the VM's exclusive lock. Before stopTimeout that
    // await never finished, so this and every later park/destroy on the VM hung. It must return now.
    let clock = ContinuousClock()
    let start = clock.now
    try await vm.destroy()
    #expect(start.duration(to: clock.now) < .seconds(5))
    #expect(sandbox.pool.runningCount == 0)
    // The VM is gone; a later call fails cleanly instead of wedging behind the lock.
    await expectError(.notFound) { try await vm.boot() }
  }
}
