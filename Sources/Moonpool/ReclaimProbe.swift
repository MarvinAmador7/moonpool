import Foundation

extension ReclaimPolicy {
  /// The version-derived default, refined by a best-effort probe VM when one can boot (SPEC §6).
  ///
  /// Never throws and never fails helper startup: a checkout without a kernel or template, or a process
  /// without the virtualization entitlement, keeps the version default and logs that the probe was skipped.
  /// The probe only ever *confirms* or *overturns* the default on a clear measurement; an inconclusive run
  /// keeps the version default. Tag [I]: the probe path has not been VM-verified here.
  public static func resolve(pool: Moonpool, log: @Sendable (String) -> Void) async -> ReclaimPolicy {
    let base = fromOperatingSystem()
    do {
      guard let probed = try await ReclaimProbe(pool: pool).run(base: base) else {
        log("reclaim probe skipped (no probe VM could boot); using \(base.source)")
        return base
      }
      log("reclaim probe: host pages \(probed.reclaims ? "were" : "were not") returned by a balloon inflation; using \(probed.source)")
      return probed
    } catch {
      log("reclaim probe skipped (\(error)); using \(base.source)")
      return base
    }
  }
}

/// Boots one throwaway VM, touches memory inside it, inflates the balloon to the floor and checks whether the
/// host footprint actually dropped. Everything is wrapped so any failure returns `nil` (probe skipped) rather
/// than throwing: the helper must start either way.
///
/// This is kept clearly separate from the version default so a host without a bootable template simply falls
/// back. It is tagged [I]: booting and measuring here has not been confirmed on a real VM in this change.
struct ReclaimProbe {
  let pool: Moonpool
  /// How much the footprint must drop to call reclaim real, and how little to call it dead. Between the two
  /// the measurement is inconclusive and the version default stands.
  static let touchBytes: UInt64 = 512 << 20
  static let clearDrop: UInt64 = 256 << 20
  static let noDrop: UInt64 = 32 << 20

  func run(base: ReclaimPolicy) async throws -> ReclaimPolicy? {
    guard let template = await pool.templates().first else { return nil }
    let spec = VMSpec(
      name: "mp-reclaim-probe", source: .template(template.name), cpus: 1,
      memory: Memory(max: .gib(1), floor: .mib(128)), labels: ["moonpool.probe": "reclaim"],
      deleteAfter: .seconds(120))
    let vm: VM
    do {
      vm = try await pool.create(spec)
    } catch {
      return nil
    }
    defer { Task { try? await vm.destroy() } }
    do {
      try await vm.boot()
    } catch {
      // No entitlement, no real kernel, or the guest did not come up: not a host we can probe.
      return nil
    }

    // Fill tmpfs (RAM) so there is something resident to reclaim. If the guest has no usable tmpfs or the
    // tool is missing, the exec fails and we skip rather than guess.
    let count = Self.touchBytes / (1 << 20)
    let fill = try? await vm.run(
      ["/bin/sh", "-c", "dd if=/dev/zero of=/dev/shm/mp-reclaim-probe bs=1048576 count=\(count) 2>/dev/null && sync"],
      .init(timeout: .seconds(30)))
    guard let fill, fill.status.code == 0 else { return nil }

    guard let before = await vm.memorySample() else { return nil }
    await vm.squeezeBalloon(to: Memory().floor.bytes)
    // Give the guest and the host a moment to return pages.
    try? await Task.sleep(for: .seconds(2))
    guard let after = await vm.memorySample() else { return nil }

    let drop = before.footprint > after.footprint ? before.footprint - after.footprint : 0
    if drop >= Self.clearDrop {
      return ReclaimPolicy(reclaims: true, source: "probe: a balloon inflation freed \(drop >> 20) MiB")
    }
    if drop <= Self.noDrop {
      return ReclaimPolicy(reclaims: false, source: "probe: a balloon inflation freed only \(drop >> 20) MiB")
    }
    // Inconclusive: keep whatever the version said.
    return base
  }
}
