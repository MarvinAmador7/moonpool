import Foundation

/// The in-process library: a store of templates and VMs under one home directory.
///
/// The process that uses it needs the `com.apple.security.virtualization` entitlement to boot a VM.
/// Everything else (templates, clones, the ledger) works without it.
public actor Moonpool {
  let context: PoolContext
  public nonisolated let home: URL
  /// Templates being built, by content key, so callers that ask for the same key while one is built wait for it.
  private var templateBuilds: [String: Task<TemplateInfo, any Error>] = [:]

  /// - Parameter home: the store's directory, `~/.moonpool` by default. It must be on APFS.
  ///
  /// One process owns a home at a time: this takes `run/moonpoold.lock` and fails with `unavailable` when
  /// another process (a helper, usually) holds it.
  public init(home: URL? = nil, options: MoonpoolOptions = .init()) throws {
    try self.init(home: home, options: options, machineFactory: VZMachine.factory, transport: nil, lock: true)
  }

  /// For tests: a hypervisor and an agent transport of the caller's choosing, and the lock optional so a
  /// test can open a home a second time, as a restarted helper would.
  package init(
    home: URL?, options: MoonpoolOptions, machineFactory: @escaping MachineFactory,
    transport: (@Sendable (VMInfo) -> GuestTransport)?, lock: Bool = false
  ) throws {
    let home = (home ?? Store.defaultHome).standardizedFileURL
    // The lock comes first: opening the store rewrites the ledger, which only the owner may do.
    let held = lock ? try HomeLock(home: home) : nil
    let store = try Store(home: home, options: options)
    context = PoolContext(store: store, options: options, machineFactory: machineFactory, transportOverride: transport, lock: held)
    self.home = store.home
    var table: [String: VM] = [:]
    for record in store.records() { table[record.info.id] = VM(record: record, context: context) }
    context.vms.withLock { $0 = table }
  }

  public nonisolated var socketPath: String { context.store.socketPath }
  public nonisolated var lockPath: String { context.store.lockPath }
  /// The options this pool was opened with.
  public nonisolated var options: MoonpoolOptions { context.options }

  /// VMs that were running when the previous owner of this home died (`vm.lost`).
  public nonisolated var lostAtStart: [VMID] { context.store.lostAtStart.map { VMID($0) } }

  /// Exec output kept on the host, by `outputRef`.
  public nonisolated var outputs: OutputStore { context.outputs }

  /// State changes of every VM, from now on.
  public nonisolated func events() -> AsyncStream<VMEvent> { context.hub.subscribe() }

  /// Requests the egress broker refused (`egress.denied`), from now on.
  public nonisolated func egressEvents() -> AsyncStream<EgressEvent> { context.egress.hub.subscribe() }

  /// The secrets the broker injects. Values go in; only names come out.
  public nonisolated var secrets: SecretStore { context.egress.secrets }

  // MARK: Templates

  @discardableResult
  public func createTemplate(_ name: String, from source: TemplateSource, key: String? = nil, idemKey: String? = nil) async throws -> TemplateInfo {
    try await ensureTemplate(name, from: source, key: key, idemKey: idemKey).template
  }

  /// With a `key`: the template already built from the same content is returned (`created` false, and its
  /// name may differ from `name`), so identical setups are built once. The actor serializes callers, so two
  /// agents asking for the same key get one template.
  public func ensureTemplate(
    _ name: String, from source: TemplateSource, key: String? = nil, idemKey: String? = nil
  ) async throws -> (template: TemplateInfo, created: Bool) {
    guard let key else { return (try await createNewTemplate(name, from: source, key: nil, idemKey: idemKey), true) }
    try Store.validateTemplateKey(key)
    if let existing = context.store.template(key: key) { return (existing, false) }
    if let building = templateBuilds[key] { return (try await building.value, false) }
    let build = Task { try await self.createNewTemplate(name, from: source, key: key, idemKey: idemKey) }
    templateBuilds[key] = build
    defer { templateBuilds[key] = nil }
    return (try await build.value, true)
  }

  private func createNewTemplate(_ name: String, from source: TemplateSource, key: String?, idemKey: String?) async throws -> TemplateInfo {
    let store = context.store
    if let idemKey {
      try Store.validateIdemKey(idemKey)
      if try store.idemTarget(key: idemKey, method: "template.create") == name, let existing = try? store.template(name) {
        return existing
      }
    }
    let created = try await makeTemplate(name, from: source, key: key)
    if let idemKey { try store.recordIdem(key: idemKey, method: "template.create", target: name) }
    return created
  }

  private func makeTemplate(_ name: String, from source: TemplateSource, key: String?) async throws -> TemplateInfo {
    let store = context.store
    switch source {
    case .disk(let url):
      return try store.createTemplate(name, disk: url, sourceLabel: "disk:\(url.path)", key: key)
    case .vm(let id):
      try Store.validateName(name, what: "template")
      return try await vm(id).withQuiescedDisk("make a template from") { disk in
        try store.createTemplate(name, disk: disk, sourceLabel: "vm:\(id)", key: key)
      }
    case .ociLayout, .ociRef:
      throw MoonpoolError(
        .unsupported, "templates from OCI images are not supported yet",
        hint: "build a raw ext4 disk image and pass it as {disk: path}")
    }
  }

  public func templates() -> [TemplateInfo] { context.store.templates() }

  /// Idempotent. VMs cloned from the template keep their disks.
  public func deleteTemplate(_ name: String) throws { try context.store.deleteTemplate(name) }

  // MARK: VMs

  /// Clones the template's disk. Doesn't boot.
  public func create(_ spec: VMSpec) async throws -> VM {
    try await createTimed(spec).vm
  }

  /// `create`, with whether the VM is new (false when the `idemKey` was seen before) and the clone's duration.
  public func createTimed(_ spec: VMSpec) async throws -> (vm: VM, created: Bool, cloneMs: Double) {
    let store = context.store
    guard case .template(let template) = spec.source else {
      throw MoonpoolError(.invalid, "create takes a template", hint: "fork a VM with vm.fork")
    }
    _ = try store.template(template)
    let kernel = try store.kernel(spec.kernel)
    let (record, created, cloneMs) = try store.createVM(spec, cloneOf: store.templateDisk(template), template: template, kernel: kernel)
    return (adopt(record), created, cloneMs)
  }

  private func adopt(_ record: VMRecord) -> VM {
    context.vms.withLock { table in
      if let existing = table[record.info.id] { return existing }
      let vm = VM(record: record, context: context)
      table[record.info.id] = vm
      return vm
    }
  }

  public nonisolated func vm(_ id: VMID) throws -> VM {
    guard context.store.record(id.rawValue) != nil, let vm = context.vms.withLock({ $0[id.rawValue] }) else {
      throw Store.noVM(id.rawValue)
    }
    return vm
  }

  /// Every VM whose labels include all of `labels`.
  public func list(labels: [String: String] = [:]) async -> [VMInfo] {
    var result: [VMInfo] = []
    for record in context.store.records() {
      guard labels.allSatisfy({ record.info.labels[$0.key] == $0.value }),
        let vm = try? vm(VMID(record.info.id)), let info = try? await vm.info
      else { continue }
      result.append(info)
    }
    return result
  }

  /// Forks a VM `count` times (SPEC §4.3). A disk-only fork (`live: false`, the default) freezes and pauses
  /// the source, clones its disk `count` times and resumes; the forks are new, stopped VMs, booted cold. A
  /// live fork (`live: true`, experimental) carries the source's running processes over to each clone; see
  /// `VM.liveFork(count:)` for its protocol, admission and the quiescent-point requirement.
  public func fork(_ id: VMID, count: Int, live: Bool = false) async throws -> [VM] {
    guard (1...16).contains(count) else { throw MoonpoolError(.invalid, "count must be between 1 and 16, got \(count)") }
    let source = try vm(id)
    if live { return try await source.liveFork(count: count) }
    let parent = try await source.info
    let store = context.store
    let kernel = try store.kernel(parent.kernel)
    let records = try await source.withQuiescedDisk("fork") { disk in
      try (0..<count).map { index in
        let name = String("\(parent.name)-f\(index)".suffix(63))
        var labels = parent.labels
        labels["moonpool.forkOf"] = parent.id
        let spec = VMSpec(name: name, source: .fork(of: id, live: false), cpus: parent.cpus, memory: parent.memory, labels: labels)
        return try store.createVM(spec, cloneOf: disk, template: parent.template, kernel: kernel).0
      }
    }
    return records.map(adopt)
  }

  public func capacity() -> Capacity { context.store.capacity() }

  /// Destroys every VM whose `deleteAt` has passed. Returns their ids.
  @discardableResult
  public func gc(now: Date = Date()) async -> [VMID] {
    var removed: [VMID] = []
    for record in context.store.records() {
      guard let deleteAt = record.info.deleteAt, deleteAt <= now, let vm = try? vm(VMID(record.info.id)) else { continue }
      try? await vm.destroy()
      removed.append(vm.id)
    }
    return removed
  }

  /// VMs that hold a machine right now.
  public nonisolated var runningCount: Int { context.store.capacity().running }

  /// The running VMs the memory manager may squeeze (SPEC §6), each as a snapshot of its limits and current
  /// balloon target. Stopped and parked VMs are left out.
  func squeezeTargets() async -> [any SqueezeTarget] {
    let vms = context.vms.withLock { Array($0.values) }
    var targets: [any SqueezeTarget] = []
    for vm in vms {
      if let target = await vm.squeezeTarget() { targets.append(target) }
    }
    return targets
  }

  /// Stops every running VM, for the owner's exit. Disks stay; nothing is saved.
  public func haltAll(reason: String) async {
    let all = context.vms.withLock { Array($0.values) }
    for vm in all { await vm.halt(reason: reason) }
  }
}
