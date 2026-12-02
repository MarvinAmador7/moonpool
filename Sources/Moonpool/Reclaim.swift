import Foundation

/// Tunables for the memory reclaim / squeeze policy (SPEC §6). All host-side; the guest is never changed.
///
/// The defaults are conservative. `margin` keeps the loop from chasing the fixed per-VM hypervisor overhead
/// (an idle 2 GiB guest already costs ~100 MB [T, T mini]); `headroom` leaves the guest room to allocate
/// between ticks so a squeeze does not immediately force it to fault pages back in.
public struct ReclaimOptions: Sendable {
  /// Run the squeeze loop and the pressure handler at all. Off: VMs hold their full `max` until parked.
  public var enabled = true
  /// How often the squeeze loop runs. The guest reports `MemAvailable` on a similar cadence.
  public var interval: Duration = .seconds(5)
  /// How long a VM must have no request in flight before the loop treats it as idle and may squeeze it.
  public var idleGrace: Duration = .seconds(10)
  /// How far a VM's host footprint must exceed its guest working set before an idle VM is squeezed.
  public var margin: ByteCount = .mib(256)
  /// Slack left above the guest's working set when squeezing: the balloon target is `used + headroom`.
  public var headroom: ByteCount = .mib(128)

  public init() {}
}

/// Which memory policy the helper runs, chosen from the macOS version (SPEC §6, §0.5).
///
/// On macOS 27.x a balloon inflation really frees host pages and they stay returned after a deflate [T], so
/// the loop squeezes idle VMs and holds the balloon. On 26.x the balloon returns nothing for a booted guest
/// [T mini], so `reclaims` is false: the loop squeezes nothing and the helper relies on park.
public struct ReclaimPolicy: Sendable, Equatable {
  /// True when squeezing frees host pages (macOS 27 and later).
  public var reclaims: Bool
  /// Human-readable note on where the decision came from, for the startup log.
  public var source: String

  public init(reclaims: Bool, source: String) {
    self.reclaims = reclaims
    self.source = source
  }

  /// The version-derived default, before any probe.
  public static func fromOperatingSystem(_ version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> ReclaimPolicy {
    let reclaims = version.majorVersion >= 27
    return ReclaimPolicy(reclaims: reclaims, source: "macOS \(version.majorVersion).x version default")
  }
}

/// The pure decision logic of the squeeze loop, kept free of any VM or hypervisor so it can be unit-tested
/// with plain numbers (SPEC §6, tag [I] for the runtime behaviour this drives).
enum ReclaimLogic {
  /// The balloon target that leaves the guest its working set plus `headroom`, clamped to `[floor, max]`.
  static func desiredTarget(used: UInt64, floor: UInt64, max: UInt64, headroom: UInt64) -> UInt64 {
    let (sum, overflow) = used.addingReportingOverflow(headroom)
    let want = overflow ? UInt64.max : sum
    return min(max, Swift.max(floor, want))
  }

  /// The new balloon target for one VM this tick, or `nil` to leave the balloon where it is.
  ///
  /// - On a policy that does not reclaim (macOS 26.x) nothing is squeezed.
  /// - The guest is given memory back the instant it needs more than its current target allows (its
  ///   `MemAvailable` fell, so `used` rose): the target is raised. This happens whether or not the VM is idle.
  /// - An idle VM whose host footprint overshoots its working set by more than `margin` is squeezed down to
  ///   `max(floor, used + headroom)` and then held.
  static func decide(
    reclaims: Bool, idle: Bool, floor: UInt64, max: UInt64, used: UInt64, footprint: UInt64,
    currentTarget: UInt64, margin: UInt64, headroom: UInt64
  ) -> UInt64? {
    guard reclaims else { return nil }
    let desired = desiredTarget(used: used, floor: floor, max: max, headroom: headroom)
    // Give memory back as soon as the guest needs it, even while busy.
    if desired > currentTarget { return desired }
    // Squeeze an idle VM that is holding more host memory than it is using.
    let overshoot = footprint > used ? footprint - used : 0
    if idle, overshoot > margin, desired < currentTarget { return desired }
    return nil
  }
}

/// One VM as the squeeze loop sees it: a snapshot of its memory limits and current balloon target, plus the
/// effects it can drive. The real adapter is `VMSqueezeTarget`; tests supply a fake with injected numbers and
/// a recording balloon setter.
protocol SqueezeTarget: Sendable {
  var id: String { get }
  var floor: UInt64 { get }
  var max: UInt64 { get }
  /// The balloon target as of this snapshot (the VM's `max` when nothing squeezed it yet).
  var currentTarget: UInt64 { get }
  /// Requests in flight right now. Zero is a precondition for "idle".
  var activeRequests: Int { get }
  /// The VM's host footprint and guest working set, or `nil` when the guest stats call timed out or the VM
  /// is no longer running: the loop skips it this tick.
  func sample() async -> (footprint: UInt64, used: UInt64)?
  /// Advisory, best-effort guest memory compaction, issued only right before a squeeze *down* so freed
  /// pages coalesce and the balloon can hand more back (SPEC §6). Never fails.
  func compact() async
  func setBalloonTarget(_ bytes: UInt64) async
  func park() async
}

/// The background memory manager (SPEC §6): a periodic squeeze loop and a host memory-pressure handler.
///
/// It is owned and driven by the helper. The engine (`tick`, `pressure`) runs over an injected list of
/// `SqueezeTarget`s and an injected clock, so its decisions are unit-testable without a real VM; only the
/// runtime effect of a squeeze (does the host actually free pages) needs a VM to confirm, tag [I].
public actor MemoryManager {
  private let reclaims: Bool
  private let options: ReclaimOptions
  private let targetsProvider: @Sendable () async -> [any SqueezeTarget]
  private let now: @Sendable () -> Date
  private let log: @Sendable (String) -> Void
  /// When each VM was last seen busy, for the idle clock and for least-recently-used parking.
  private var lastBusyAt: [String: Date] = [:]
  private var loop: Task<Void, Never>?
  private var pressureSource: (any DispatchSourceMemoryPressure)?
  private var stopped = false

  /// Wires the manager to a live pool.
  public init(pool: Moonpool, options: ReclaimOptions, reclaims: Bool, log: @escaping @Sendable (String) -> Void) {
    self.init(options: options, reclaims: reclaims, now: { Date() }, log: log, targets: { await pool.squeezeTargets() })
  }

  init(
    options: ReclaimOptions, reclaims: Bool, now: @escaping @Sendable () -> Date,
    log: @escaping @Sendable (String) -> Void, targets: @escaping @Sendable () async -> [any SqueezeTarget]
  ) {
    self.options = options
    self.reclaims = reclaims
    self.now = now
    self.log = log
    self.targetsProvider = targets
  }

  /// Starts the periodic loop and installs the memory-pressure source. Does nothing once stopped.
  public func start() {
    guard !stopped, loop == nil else { return }
    log("memory manager: \(reclaims ? "squeezing idle VMs and holding the balloon" : "park-only (the balloon frees nothing on this macOS)")")
    loop = Task { [weak self] in
      while !Task.isCancelled {
        guard let self else { return }
        await self.tick(now: Date())
        try? await Task.sleep(for: self.intervalForSleep)
      }
    }
    let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
    source.setEventHandler { [weak self] in
      let critical = source.data.contains(.critical)
      Task { await self?.pressure(critical: critical, now: Date()) }
    }
    source.resume()
    pressureSource = source
  }

  private nonisolated var intervalForSleep: Duration { options.interval }

  /// Cancels the loop and the pressure source.
  public func stop() {
    stopped = true
    loop?.cancel()
    loop = nil
    pressureSource?.cancel()
    pressureSource = nil
  }

  /// One pass of the squeeze loop. Internal and clock-injected so tests can drive it directly.
  func tick(now: Date) async {
    let targets = await targetsProvider()
    let present = Set(targets.map(\.id))
    lastBusyAt = lastBusyAt.filter { present.contains($0.key) }
    for target in targets {
      // Track activity for the idle clock and for LRU parking, even on a park-only (26.x) policy.
      if target.activeRequests > 0 || lastBusyAt[target.id] == nil {
        lastBusyAt[target.id] = now
      }
      guard reclaims else { continue }
      guard let sample = await target.sample() else { continue }
      let busyAt = lastBusyAt[target.id] ?? now
      let idle = target.activeRequests == 0 && now.timeIntervalSince(busyAt) >= (options.idleGrace / .seconds(1))
      if let newTarget = ReclaimLogic.decide(
        reclaims: true, idle: idle, floor: target.floor, max: target.max, used: sample.used,
        footprint: sample.footprint, currentTarget: target.currentTarget,
        margin: options.margin.bytes, headroom: options.headroom.bytes
      ) {
        // SPEC §6 order on a squeeze down: compact, then balloon, then hold. Compacting first lets freed
        // pages coalesce so the balloon reclaims more. We do not compact when raising the target (giving
        // memory back): there is nothing to reclaim and it would be wasted work on a guest that needs RAM.
        if newTarget < target.currentTarget { await target.compact() }
        await target.setBalloonTarget(newTarget)
      }
    }
  }

  /// Handles host memory pressure (SPEC §6): squeeze every VM, then park the least-recently-used ones.
  func pressure(critical: Bool, now: Date) async {
    let targets = await targetsProvider()
    guard !targets.isEmpty else { return }
    log("host memory pressure (\(critical ? "critical" : "warning")): squeezing \(targets.count) VM(s), then parking")
    // 1. Squeeze all. On a park-only policy this frees nothing, so skip straight to parking.
    if reclaims {
      for target in targets {
        guard let sample = await target.sample() else { continue }
        let desired = ReclaimLogic.desiredTarget(
          used: sample.used, floor: target.floor, max: target.max, headroom: options.headroom.bytes)
        // Compact before squeezing down (SPEC §6 order), not when the target would only rise.
        if desired < target.currentTarget { await target.compact() }
        await target.setBalloonTarget(desired)
      }
    }
    // 2. Park the least recently used. Critical pressure parks more of them.
    let ordered = targets.sorted { (lastBusyAt[$0.id] ?? .distantPast, $0.id) < (lastBusyAt[$1.id] ?? .distantPast, $1.id) }
    let count = critical ? Swift.max(1, targets.count / 2) : min(1, targets.count)
    for target in ordered.prefix(count) { await target.park() }
  }
}

/// Adapts a live `VM` to the squeeze loop. The snapshot (floor, max, current target) is taken when the loop
/// builds its target list; the effects call back into the actor.
struct VMSqueezeTarget: SqueezeTarget {
  let vm: VM
  let id: String
  let floor: UInt64
  let max: UInt64
  let currentTarget: UInt64

  var activeRequests: Int { vm.activeRequests }
  func sample() async -> (footprint: UInt64, used: UInt64)? { await vm.memorySample() }
  func compact() async { await vm.compact() }
  func setBalloonTarget(_ bytes: UInt64) async { await vm.squeezeBalloon(to: bytes) }
  func park() async { _ = try? await vm.park() }
}
