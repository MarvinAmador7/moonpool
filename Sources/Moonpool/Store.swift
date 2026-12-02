import Foundation

/// What the ledger keeps for one VM.
struct VMRecord: Codable, Sendable, Equatable {
  var info: VMInfo
  /// The `/etc/machine-id` the agent is given in the handshake. A fork gets a new one.
  var guestMachineId: String
  var idemKey: String?
  /// The VM's egress policy. It names secrets and never holds one. Absent: nothing leaves the guest.
  var egress: EgressPolicy?
}

/// A kernel and initramfs under `<home>/kernel/<version>/`.
struct KernelBundle: Sendable, Equatable {
  enum AgentProtocol: String, Codable, Sendable {
    /// SPEC §3.5, on vsock port 1.
    case moonpool
    /// The line protocol of `spikes/guest-init/init.c`, on vsock port 5000. A stand-in until the agent ships.
    case spikeLine = "spike-line"
  }

  struct Meta: Codable, Sendable, Equatable {
    var cmdline: String?
    var agent: AgentProtocol?
    var port: UInt32?
  }

  var version: String
  var image: URL
  var initramfs: URL
  var cmdline: String
  var agent: AgentProtocol
  var port: UInt32
}

/// The directory tree of SPEC §2 and the ledger in it.
///
/// One helper owns a home at a time (it holds `run/moonpoold.lock`), so the ledger is kept in memory and
/// written through on every change.
final class Store: Sendable {
  struct Ledger: Codable, Sendable {
    struct Idem: Codable, Sendable, Equatable {
      var method: String
      var target: String
      var at: Date
    }
    var version = 1
    var vms: [String: VMRecord] = [:]
    var idem: [String: Idem] = [:]
  }

  private struct State {
    var ledger: Ledger
    /// Memory and vCPUs counted against the budget, by VM id.
    var reserved: [String: (memory: UInt64, cpus: Int)] = [:]
  }

  let home: URL
  let options: MoonpoolOptions
  private let state: Locked<State>
  /// VMs that were running when the previous helper died. Reported once, as `vm.lost`.
  let lostAtStart: [String]

  static var defaultHome: URL {
    URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".moonpool", isDirectory: true)
  }

  init(home: URL, options: MoonpoolOptions) throws {
    self.home = home.standardizedFileURL
    self.options = options
    let manager = FileManager.default
    for directory in ["", "run", "kernel", "templates", "vms"] {
      let url = directory.isEmpty ? self.home : self.home.appendingPathComponent(directory, isDirectory: true)
      do {
        try manager.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      } catch {
        throw MoonpoolError(.invalid, "cannot create \(url.path): \(error.localizedDescription)")
      }
    }
    chmod(self.home.path, 0o700)
    chmod(self.home.appendingPathComponent("run").path, 0o700)
    try Self.requireAPFS(self.home)

    var ledger = Ledger()
    let ledgerURL = self.home.appendingPathComponent("ledger.json")
    if let data = try? Data(contentsOf: ledgerURL) {
      do {
        ledger = try WireJSON.decodeLarge(Ledger.self, from: data)
      } catch {
        throw MoonpoolError(
          .internal, "the ledger at \(ledgerURL.path) is unreadable: \(error)",
          hint: "move it aside to start with an empty store; the disks under vms/ are untouched")
      }
    }
    // A VM that was running belonged to a helper that is gone. Its disk is intact, its memory is not.
    var lost: [String] = []
    for (id, var record) in ledger.vms {
      let disk = self.home.appendingPathComponent("vms/\(id)/disk.img")
      guard manager.fileExists(atPath: disk.path) else {
        ledger.vms[id] = nil
        continue
      }
      // A live fork's temporary state file is never meant to survive the helper that wrote it.
      try? manager.removeItem(at: self.home.appendingPathComponent("vms/\(id)/fork.vzstate"))
      switch record.info.state {
      case .running, .paused, .booting, .waking, .parking:
        record.info.state = .stopped
        record.info.parked = nil
        record.info.lost = true
        lost.append(id)
        // A state file written by a park that did not finish must never be paired with this disk.
        try? manager.removeItem(at: self.home.appendingPathComponent("vms/\(id)/state.vzstate"))
        ledger.vms[id] = record
      case .parked, .stopped:
        break
      }
    }
    lostAtStart = lost.sorted()
    state = Locked(State(ledger: ledger))
    try persist()
  }

  static func requireAPFS(_ url: URL) throws {
    var info = statfs()
    guard statfs(url.path, &info) == 0 else {
      throw MoonpoolError(.invalid, "cannot stat \(url.path): \(String(cString: strerror(errno)))")
    }
    let type = withUnsafeBytes(of: &info.f_fstypename) { raw in
      String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
    }
    guard type == "apfs" else {
      throw MoonpoolError(
        .unsupported, "the Moonpool home \(url.path) is on \(type), not APFS",
        hint: "choose a home on an APFS volume; disks are cloned with clonefile and there is no copying fallback")
    }
  }

  // MARK: Paths

  var socketPath: String { home.appendingPathComponent("run/moonpool.sock").path }
  var lockPath: String { home.appendingPathComponent("run/moonpoold.lock").path }
  func vmDirectory(_ id: String) -> URL { home.appendingPathComponent("vms/\(id)", isDirectory: true) }
  func disk(_ id: String) -> URL { vmDirectory(id).appendingPathComponent("disk.img") }
  func stateFile(_ id: String) -> URL { vmDirectory(id).appendingPathComponent("state.vzstate") }
  /// The temporary saved state a live fork pairs with freshly cloned disks (SPEC §4.3). It never outlives
  /// the fork: the orchestrator deletes it when every child has restored or failed, and a restart deletes
  /// any stray one.
  func forkStateFile(_ id: String) -> URL { vmDirectory(id).appendingPathComponent("fork.vzstate") }
  /// Virtualization.framework's machine identifier. A restore needs the one the state was saved with.
  func machineIdentifierFile(_ id: String) -> URL { vmDirectory(id).appendingPathComponent("machine-id") }
  func consoleLog(_ id: String) -> URL { vmDirectory(id).appendingPathComponent("console.log") }
  func checkpointDirectory(_ id: String, _ name: String) -> URL {
    vmDirectory(id).appendingPathComponent("checkpoints/\(name)", isDirectory: true)
  }
  func templateDirectory(_ name: String) -> URL { home.appendingPathComponent("templates/\(name)", isDirectory: true) }
  func templateDisk(_ name: String) -> URL { templateDirectory(name).appendingPathComponent("disk.img") }

  // MARK: Names

  /// Names become path components and are shown to models: lowercase letters, digits, `.`, `_`, `-`.
  static func validateName(_ name: String, what: String) throws {
    let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789._-")
    let valid =
      !name.isEmpty && name.utf8.count <= 63 && name.allSatisfy { allowed.contains($0) }
      && !".-_".contains(name.first!)
    guard valid, !name.contains("..") else {
      throw MoonpoolError(
        .invalid, "\(what) name \(name.debugDescription.prefix(80)) is not valid",
        hint: "use 1 to 63 of a-z, 0-9, '.', '_' and '-', starting with a letter or digit, without '..'")
    }
  }

  // MARK: Kernels

  func kernelVersions() -> [String] {
    let directory = home.appendingPathComponent("kernel")
    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    return names.filter { FileManager.default.fileExists(atPath: directory.appendingPathComponent("\($0)/Image").path) }
      .sorted { $0.compare($1, options: .numeric) == .orderedAscending }
  }

  func kernel(_ version: String?) throws -> KernelBundle {
    let versions = kernelVersions()
    let chosen: String
    if let version {
      try Self.validateName(version, what: "kernel")
      guard versions.contains(version) else {
        throw MoonpoolError(
          .notFound, "no kernel \(version) under \(home.path)/kernel",
          hint: versions.isEmpty ? "install one as kernel/<version>/Image and initramfs.cpio" : "installed: \(versions.joined(separator: ", "))")
      }
      chosen = version
    } else {
      guard let newest = versions.last else {
        throw MoonpoolError(
          .notFound, "no kernel is installed under \(home.path)/kernel",
          hint: "put an uncompressed arm64 Image and initramfs.cpio in \(home.path)/kernel/<version>/")
      }
      chosen = newest
    }
    let directory = home.appendingPathComponent("kernel/\(chosen)", isDirectory: true)
    let initramfs = directory.appendingPathComponent("initramfs.cpio")
    guard FileManager.default.fileExists(atPath: initramfs.path) else {
      throw MoonpoolError(.notFound, "kernel \(chosen) has no initramfs.cpio", hint: "expected \(initramfs.path)")
    }
    var meta = KernelBundle.Meta()
    if let data = try? Data(contentsOf: directory.appendingPathComponent("meta.json")) {
      do { meta = try WireJSON.decode(KernelBundle.Meta.self, from: data) } catch {
        throw MoonpoolError(.invalid, "kernel \(chosen) has an unreadable meta.json: \(error)")
      }
    }
    let agent = meta.agent ?? .moonpool
    return KernelBundle(
      version: chosen, image: directory.appendingPathComponent("Image"), initramfs: initramfs,
      cmdline: meta.cmdline ?? "console=hvc0 quiet panic=-1", agent: agent,
      port: meta.port ?? (agent == .moonpool ? GuestWire.controlPort : 5000))
  }

  // MARK: Templates

  func templates() -> [TemplateInfo] {
    let directory = home.appendingPathComponent("templates")
    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    return names.sorted().compactMap { name in
      guard !name.hasPrefix("."),
        let data = try? Data(contentsOf: directory.appendingPathComponent("\(name)/meta.json"))
      else { return nil }
      guard var info = try? WireJSON.decode(TemplateInfo.self, from: data) else { return nil }
      info.diskPrivateBytes = HostProcess.privateBytes(templateDisk(name))
      return info
    }
  }

  /// The template built from this content, if there is one.
  func template(key: String) -> TemplateInfo? { templates().first { $0.key == key } }

  /// A content key is the caller's: a hash, or anything else that names what went in.
  static func validateTemplateKey(_ key: String) throws {
    let allowed = key.utf8.allSatisfy { byte in
      (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A) || [0x2E, 0x5F, 0x3A, 0x2D].contains(byte)
    }
    guard !key.isEmpty, key.utf8.count <= 128, allowed else {
      throw MoonpoolError(.invalid, "a template key is 1 to 128 of A-Z a-z 0-9 . _ : -", hint: "pass a hash of what went into the template")
    }
  }

  func template(_ name: String) throws -> TemplateInfo {
    try Self.validateName(name, what: "template")
    guard let found = templates().first(where: { $0.name == name }) else {
      let known = templates().map(\.name)
      throw MoonpoolError(
        .notFound, "no template named \(name)",
        hint: known.isEmpty ? "create one with template.create" : "templates: \(known.joined(separator: ", "))")
    }
    return found
  }

  /// Makes a template from a disk image. `source` is cloned when it is on the home's volume and copied when
  /// it is not; it is never opened as a filesystem.
  func createTemplate(_ name: String, disk source: URL, sourceLabel: String, key: String? = nil) throws -> TemplateInfo {
    try Self.validateName(name, what: "template")
    let manager = FileManager.default
    let final = templateDirectory(name)
    guard !manager.fileExists(atPath: final.path) else {
      throw MoonpoolError(.invalid, "a template named \(name) already exists", hint: "templates are read-only; delete it first or choose another name")
    }
    var info = stat()
    guard lstat(source.path, &info) == 0 else {
      throw MoonpoolError(.notFound, "no disk image at \(source.path)")
    }
    guard info.st_mode & S_IFMT == S_IFREG else {
      throw MoonpoolError(.invalid, "\(source.path) is not a regular file")
    }
    let staging = home.appendingPathComponent("templates/.new-\(UInt64.random(in: 0...UInt64.max))", isDirectory: true)
    try manager.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    do {
      let disk = staging.appendingPathComponent("disk.img")
      if clonefile(source.path, disk.path, UInt32(CLONE_NOFOLLOW)) != 0 {
        let code = errno
        // The image may come from another volume. The home itself never falls back to copying.
        guard code == EXDEV || code == ENOTSUP else {
          throw MoonpoolError(.internal, "cannot clone \(source.path): \(String(cString: strerror(code)))")
        }
        try manager.copyItem(at: source, to: disk)
      }
      chmod(disk.path, 0o400)
      var result = TemplateInfo(name: name, createdAt: Date(), diskBytes: UInt64(info.st_size), source: sourceLabel, key: key)
      try writePrivate(try WireJSON.encode(result), to: staging.appendingPathComponent("meta.json"))
      guard rename(staging.path, final.path) == 0 else {
        throw MoonpoolError(.invalid, "a template named \(name) already exists")
      }
      result.diskPrivateBytes = HostProcess.privateBytes(templateDisk(name))
      return result
    } catch {
      try? manager.removeItem(at: staging)
      throw error
    }
  }

  func deleteTemplate(_ name: String) throws {
    try Self.validateName(name, what: "template")
    // Idempotent: deleting a template that is not there succeeds.
    try? FileManager.default.removeItem(at: templateDirectory(name))
  }

  // MARK: VMs

  func records() -> [VMRecord] {
    state.withLock { $0.ledger.vms.values.sorted { $0.info.createdAt < $1.info.createdAt } }
  }

  func record(_ id: String) -> VMRecord? {
    state.withLock { $0.ledger.vms[id] }
  }

  /// Validates the spec, clones the disk and writes the ledger. With an `idemKey` seen before, returns the
  /// VM that key made.
  func createVM(_ spec: VMSpec, cloneOf sourceDisk: URL, template: String, kernel: KernelBundle) throws -> (VMRecord, created: Bool, cloneMs: Double) {
    try Self.validateName(spec.name, what: "VM")
    let hostCores = ProcessInfo.processInfo.activeProcessorCount
    guard (1...hostCores).contains(spec.cpus) else {
      throw MoonpoolError(.invalid, "cpus must be between 1 and \(hostCores), got \(spec.cpus)")
    }
    let hostMemory = ProcessInfo.processInfo.physicalMemory
    guard spec.memory.max >= .mib(128), spec.memory.max.bytes <= hostMemory, spec.memory.max.bytes % (1 << 20) == 0 else {
      throw MoonpoolError(.invalid, "memory.maxMb must be between 128 and \(hostMemory >> 20), got \(spec.memory.max.mib)")
    }
    guard spec.memory.floor <= spec.memory.max else {
      throw MoonpoolError(.invalid, "memory.floorMb (\(spec.memory.floor.mib)) is above maxMb (\(spec.memory.max.mib))")
    }
    // Refused here, before a disk is cloned for a policy that could not be used.
    _ = try EgressCompiler.compile(spec.egress)
    guard spec.labels.count <= 64, spec.labels.allSatisfy({ $0.key.utf8.count <= 128 && $0.value.utf8.count <= 512 }) else {
      throw MoonpoolError(.invalid, "too many labels or a label is too long", hint: "at most 64 labels, keys up to 128 bytes, values up to 512")
    }
    if let key = spec.idemKey {
      try Self.validateIdemKey(key)
      if let existing = try idemTarget(key: key, method: "vm.create"), let record = record(existing) {
        return (record, false, 0)
      }
    }
    let id = VMID.make().rawValue
    let directory = vmDirectory(id)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    let watch = Stopwatch()
    do {
      try cloneDisk(from: sourceDisk, to: disk(id))
    } catch {
      try? FileManager.default.removeItem(at: directory)
      throw error
    }
    let cloneMs = watch.ms
    let now = Date()
    let info = VMInfo(
      id: id, name: spec.name, state: .stopped, template: template, kernel: kernel.version, cpus: spec.cpus,
      memory: spec.memory, labels: spec.labels, createdAt: now,
      deleteAt: spec.deleteAfter.map { now.addingTimeInterval($0 / .seconds(1)) })
    let record = VMRecord(
      info: info, guestMachineId: Self.newGuestMachineId(), idemKey: spec.idemKey, egress: spec.egress == .denyAll ? nil : spec.egress)
    state.withLock { state in
      state.ledger.vms[id] = record
      if let key = spec.idemKey { state.ledger.idem[key] = .init(method: "vm.create", target: id, at: now) }
    }
    try persist()
    writeMeta(record)
    return (record, true, cloneMs)
  }

  /// Creates the ledger record and disk clone for one live-fork child, under a caller-chosen id (the one it
  /// was admitted with, so a reservation and a record share an id). The disk is cloned from `sourceDisk`
  /// inside the parent's pause, so it is paired with the state the fork saved (SPEC §4.1, §4.3). The child
  /// starts stopped; the restore brings it up. It gets no egress and no idemKey (SPEC §3.2: a fork starts
  /// with no policy).
  func createForkChild(
    id: String, name: String, cloneOf sourceDisk: URL, parent: VMInfo, generation: UInt64,
    labels: [String: String], kernel: KernelBundle
  ) throws -> VMRecord {
    try Self.validateName(name, what: "VM")
    let directory = vmDirectory(id)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    do {
      try cloneDisk(from: sourceDisk, to: disk(id))
    } catch {
      try? FileManager.default.removeItem(at: directory)
      throw error
    }
    let info = VMInfo(
      id: id, name: name, state: .stopped, template: parent.template, kernel: kernel.version, cpus: parent.cpus,
      memory: parent.memory, labels: labels, createdAt: Date(), generation: generation)
    let record = VMRecord(info: info, guestMachineId: Self.newGuestMachineId(), idemKey: nil, egress: nil)
    state.withLock { $0.ledger.vms[id] = record }
    try persist()
    writeMeta(record)
    return record
  }

  static func newGuestMachineId() -> String {
    var generator = SystemRandomNumberGenerator()
    return (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &generator)) }.joined()
  }

  /// `clonefile`, mode 0600. Fails rather than copy (SPEC §6).
  func cloneDisk(from source: URL, to destination: URL) throws {
    guard clonefile(source.path, destination.path, UInt32(CLONE_NOFOLLOW)) == 0 else {
      let code = errno
      throw MoonpoolError(
        code == ENOENT ? .notFound : .internal,
        "cannot clone \(source.lastPathComponent) to \(destination.path): \(String(cString: strerror(code)))",
        hint: code == EXDEV || code == ENOTSUP ? "the store must be on one APFS volume" : nil)
    }
    chmod(destination.path, 0o600)
  }

  @discardableResult
  func update(_ id: String, _ change: (inout VMRecord) -> Void) throws -> VMRecord {
    let updated = try state.withLock { state -> VMRecord in
      guard var record = state.ledger.vms[id] else { throw Self.noVM(id) }
      change(&record)
      state.ledger.vms[id] = record
      return record
    }
    try persist()
    writeMeta(updated)
    return updated
  }

  func remove(_ id: String) throws {
    state.withLock { state in
      state.ledger.vms[id] = nil
      state.reserved[id] = nil
      state.ledger.idem = state.ledger.idem.filter { $0.value.target != id }
    }
    try? FileManager.default.removeItem(at: vmDirectory(id))
    try persist()
  }

  static func noVM(_ id: String) -> MoonpoolError {
    MoonpoolError(.notFound, "no VM with id \(String(id.prefix(80)))", hint: "vm.list shows the VMs that exist")
  }

  // MARK: Idempotency keys

  static func validateIdemKey(_ key: String) throws {
    guard !key.isEmpty, key.utf8.count <= 128 else {
      throw MoonpoolError(.invalid, "idemKey must be 1 to 128 bytes")
    }
  }

  /// The id a key produced, or `nil` if the key is new. A key reused for another method is refused.
  func idemTarget(key: String, method: String) throws -> String? {
    try state.withLock { state in
      guard let entry = state.ledger.idem[key] else { return nil }
      guard entry.method == method else {
        throw MoonpoolError(
          .invalid, "idemKey \(key) was already used for \(entry.method)", hint: "use a new key for each operation")
      }
      return entry.target
    }
  }

  func recordIdem(key: String, method: String, target: String) throws {
    state.withLock { $0.ledger.idem[key] = .init(method: method, target: target, at: Date()) }
    try persist()
  }

  // MARK: Admission (SPEC §6)

  var budgetBytes: UInt64 {
    let host = ProcessInfo.processInfo.physicalMemory
    let free = host > options.reserve.bytes ? host - options.reserve.bytes : 0
    return UInt64(Double(free) * options.overcommit)
  }

  /// Counts a VM against the budget, or refuses with `no_capacity`.
  func reserve(_ id: String, memory: Memory, cpus: Int) throws {
    let budget = budgetBytes
    let cpuCap = 2 * ProcessInfo.processInfo.activeProcessorCount
    try state.withLock { state in
      if state.reserved[id] != nil { return }
      let usedMemory = state.reserved.values.reduce(0) { $0 + $1.memory }
      let usedCPUs = state.reserved.values.reduce(0) { $0 + $1.cpus }
      guard usedMemory + memory.max.bytes <= budget else {
        throw MoonpoolError(
          .noCapacity,
          "this VM needs \(memory.max.mib) MiB and \((budget - min(budget, usedMemory)) >> 20) MiB of the \(budget >> 20) MiB budget is free",
          hint: "park or destroy a running VM, or create this one with a smaller memory.maxMb")
      }
      guard usedCPUs + cpus <= cpuCap else {
        throw MoonpoolError(
          .noCapacity, "this VM needs \(cpus) vCPUs and \(cpuCap - usedCPUs) of \(cpuCap) are free",
          hint: "park or destroy a running VM")
      }
      state.reserved[id] = (memory.max.bytes, cpus)
    }
  }

  /// Admits `count` live-fork children, all or nothing, and returns the ids it reserved. Each child needs
  /// the parent's configured RAM resident at restore (SPEC §4.3), so N children need N × that much free of
  /// the budget. On refusal nothing is reserved and the parent is never touched; the orchestrator calls this
  /// before it pauses the parent. The ids are fresh, so a later `createForkChild` and the reservation agree.
  func reserveForkChildren(count: Int, memory: Memory, cpus: Int) throws -> [String] {
    let budget = budgetBytes
    let cpuCap = 2 * ProcessInfo.processInfo.activeProcessorCount
    return try state.withLock { state in
      let usedMemory = state.reserved.values.reduce(0) { $0 + $1.memory }
      let usedCPUs = state.reserved.values.reduce(0) { $0 + $1.cpus }
      let needMemory = memory.max.bytes &* UInt64(count)
      let needCPUs = cpus * count
      guard usedMemory + needMemory <= budget else {
        throw MoonpoolError(
          .noCapacity,
          "a live fork of \(count) needs \((needMemory) >> 20) MiB and \((budget - min(budget, usedMemory)) >> 20) MiB of the \(budget >> 20) MiB budget is free",
          hint: "a live fork makes every child's memory resident at once; park or destroy a running VM, or fork fewer")
      }
      guard usedCPUs + needCPUs <= cpuCap else {
        throw MoonpoolError(
          .noCapacity, "a live fork of \(count) needs \(needCPUs) vCPUs and \(cpuCap - usedCPUs) of \(cpuCap) are free",
          hint: "park or destroy a running VM, or fork fewer")
      }
      var ids: [String] = []
      for _ in 0..<count {
        var id = VMID.make().rawValue
        while state.ledger.vms[id] != nil || state.reserved[id] != nil { id = VMID.make().rawValue }
        state.reserved[id] = (memory.max.bytes, cpus)
        ids.append(id)
      }
      return ids
    }
  }

  func release(_ id: String) {
    state.withLock { $0.reserved[id] = nil }
  }

  func capacity() -> Capacity {
    let budget = budgetBytes
    let (used, running) = state.withLock { ($0.reserved.values.reduce(0) { $0 + $1.memory }, $0.reserved.count) }
    let free = budget > used ? budget - used : 0
    return Capacity(
      budgetMb: budget >> 20, usedMb: used >> 20, vmsThatFit: Int(free / ByteCount.gib(2).bytes),
      hostMemoryMb: ProcessInfo.processInfo.physicalMemory >> 20, reserveMb: options.reserve.mib, running: running)
  }

  // MARK: Persistence

  private func persist() throws {
    let data = try state.withLock { try WireJSON.encodeLarge($0.ledger) }
    try writePrivate(data, to: home.appendingPathComponent("ledger.json"))
  }

  private func writeMeta(_ record: VMRecord) {
    guard let data = try? WireJSON.encodeLarge(record) else { return }
    try? writePrivate(data, to: vmDirectory(record.info.id).appendingPathComponent("meta.json"))
  }

  /// Writes through a temporary file and a rename, mode 0600.
  func writePrivate(_ data: Data, to url: URL) throws {
    let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).tmp")
    unlink(temporary.path)
    let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else {
      throw MoonpoolError(.internal, "cannot write \(url.path): \(String(cString: strerror(errno)))")
    }
    defer { close(fd) }
    try HostFile.writeAll(fd: fd, data)
    guard rename(temporary.path, url.path) == 0 else {
      throw MoonpoolError(.internal, "cannot replace \(url.path): \(String(cString: strerror(errno)))")
    }
  }
}

extension WireJSON {
  /// For the ledger, which is the helper's own file and may outgrow one frame.
  static func decodeLarge<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try decoder.decode(type, from: data)
  }

  static func encodeLarge(_ value: some Encodable) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted]
    encoder.dateEncodingStrategy = .iso8601
    return try encoder.encode(value)
  }
}

/// The lock that makes one process the owner of a home (`run/moonpoold.lock`). Released when deallocated,
/// and by the kernel if the process dies.
final class HomeLock: Sendable {
  private let fd: Int32

  init(home: URL) throws {
    let run = home.appendingPathComponent("run", isDirectory: true)
    do {
      try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    } catch {
      throw MoonpoolError(.invalid, "cannot create \(run.path): \(error.localizedDescription)")
    }
    let path = run.appendingPathComponent("moonpoold.lock").path
    fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard fd >= 0 else {
      throw MoonpoolError(.invalid, "cannot open \(path): \(String(cString: strerror(errno)))")
    }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
      var buffer = [UInt8](repeating: 0, count: 32)
      let count = pread(fd, &buffer, 31, 0)
      let owner = String(decoding: buffer.prefix(max(0, count)), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
      close(fd)
      throw MoonpoolError(
        .unavailable, "another process owns the Moonpool home \(home.path)\(owner.isEmpty ? "" : " (pid \(owner))")",
        hint: "talk to it over \(run.path)/moonpool.sock, or stop it first")
    }
    ftruncate(fd, 0)
    let pid = Array("\(getpid())\n".utf8)
    _ = pwrite(fd, pid, pid.count, 0)
  }

  deinit {
    flock(fd, LOCK_UN)
    close(fd)
  }
}
