import Foundation
import Testing

@testable import Moonpool

/// A VM stand-in for the squeeze loop: injected footprint and working set, a recording balloon setter and a
/// recording park, so the policy's decisions can be checked without a real hypervisor (SPEC §6).
final class FakeSqueezeTarget: SqueezeTarget, @unchecked Sendable {
  let id: String
  let floor: UInt64
  let max: UInt64
  private let lock = NSLock()
  private var _currentTarget: UInt64
  private var _footprint: UInt64
  private var _used: UInt64
  private var _active: Int
  private var _sampleReturnsNil: Bool
  /// Every effect in order, shared so a test can assert that squeezes come before parks.
  let events: Locked<[String]>

  init(
    id: String, floor: UInt64, max: UInt64, currentTarget: UInt64, footprint: UInt64, used: UInt64,
    active: Int = 0, sampleReturnsNil: Bool = false, events: Locked<[String]> = Locked([])
  ) {
    self.id = id
    self.floor = floor
    self.max = max
    self._currentTarget = currentTarget
    self._footprint = footprint
    self._used = used
    self._active = active
    self._sampleReturnsNil = sampleReturnsNil
    self.events = events
  }

  var currentTarget: UInt64 { lock.withLock { _currentTarget } }
  var activeRequests: Int { lock.withLock { _active } }
  var lastTarget: UInt64? { lock.withLock { _lastTarget } }
  private var _lastTarget: UInt64?
  var parked: Bool { lock.withLock { _parked } }
  private var _parked = false
  /// How many times `compact()` was called, so a test can assert it ran (or did not).
  var compacts: Int { lock.withLock { _compacts } }
  private var _compacts = 0

  func setUsed(_ value: UInt64) { lock.withLock { _used = value } }
  func setActive(_ value: Int) { lock.withLock { _active = value } }

  func sample() async -> (footprint: UInt64, used: UInt64)? {
    lock.withLock { _sampleReturnsNil ? nil : (_footprint, _used) }
  }
  func compact() async {
    lock.withLock { _compacts += 1 }
    events.withLock { $0.append("\(id):compact") }
  }
  func setBalloonTarget(_ bytes: UInt64) async {
    lock.withLock { _currentTarget = bytes; _lastTarget = bytes }
    events.withLock { $0.append("\(id):balloon=\(bytes >> 20)") }
  }
  func park() async {
    lock.withLock { _parked = true }
    events.withLock { $0.append("\(id):park") }
  }
}

@Suite struct ReclaimTests {
  // The decision logic is the unit under test; numbers are in MiB for readability.
  private func mib(_ n: UInt64) -> UInt64 { n << 20 }

  @Test func `squeeze an idle VM whose footprint overshoots its working set`() {
    // Working set 400 MiB, footprint 1500 MiB (overshoot 1100 > margin 256), idle, target still at max.
    let target = ReclaimLogic.decide(
      reclaims: true, idle: true, floor: mib(128), max: mib(2048), used: mib(400), footprint: mib(1500),
      currentTarget: mib(2048), margin: mib(256), headroom: mib(128))
    // Target becomes max(floor, used + headroom) = 400 + 128 = 528 MiB.
    #expect(target == mib(528))
  }

  @Test func `a busy VM is not squeezed even when it overshoots`() {
    let target = ReclaimLogic.decide(
      reclaims: true, idle: false, floor: mib(128), max: mib(2048), used: mib(400), footprint: mib(1500),
      currentTarget: mib(2048), margin: mib(256), headroom: mib(128))
    #expect(target == nil)
  }

  @Test func `no squeeze when the footprint is within the margin`() {
    // Overshoot only 100 MiB, below the 256 MiB margin.
    let target = ReclaimLogic.decide(
      reclaims: true, idle: true, floor: mib(128), max: mib(2048), used: mib(400), footprint: mib(500),
      currentTarget: mib(2048), margin: mib(256), headroom: mib(128))
    #expect(target == nil)
  }

  @Test func `give memory back when MemAvailable falls`() {
    // Already squeezed to 528 MiB; the guest now uses 900 MiB, so it needs more than its target allows.
    // The balloon is lowered (target raised) even though the VM is busy.
    let target = ReclaimLogic.decide(
      reclaims: true, idle: false, floor: mib(128), max: mib(2048), used: mib(900), footprint: mib(950),
      currentTarget: mib(528), margin: mib(256), headroom: mib(128))
    #expect(target == mib(1028))  // 900 + 128
  }

  @Test func `the balloon never crosses floor or max`() {
    // Working set above max: clamp to max.
    #expect(ReclaimLogic.desiredTarget(used: mib(3000), floor: mib(128), max: mib(2048), headroom: mib(128)) == mib(2048))
    // Working set tiny: clamp up to the floor.
    #expect(ReclaimLogic.desiredTarget(used: mib(10), floor: mib(256), max: mib(2048), headroom: mib(128)) == mib(256))
  }

  @Test func `a 26x policy squeezes nothing`() {
    let target = ReclaimLogic.decide(
      reclaims: false, idle: true, floor: mib(128), max: mib(2048), used: mib(400), footprint: mib(1500),
      currentTarget: mib(2048), margin: mib(256), headroom: mib(128))
    #expect(target == nil)
  }

  @Test func `the version policy follows the major version`() {
    #expect(ReclaimPolicy.fromOperatingSystem(.init(majorVersion: 27, minorVersion: 0, patchVersion: 1)).reclaims)
    #expect(!ReclaimPolicy.fromOperatingSystem(.init(majorVersion: 26, minorVersion: 6, patchVersion: 2)).reclaims)
    #expect(ReclaimPolicy.fromOperatingSystem(.init(majorVersion: 28, minorVersion: 0, patchVersion: 0)).reclaims)
  }

  // MARK: The loop, driven with a fake clock and fake targets.

  private func manager(
    reclaims: Bool, clock: Locked<Date>, options: ReclaimOptions = ReclaimOptions(),
    targets: @escaping @Sendable () async -> [any SqueezeTarget]
  ) -> MemoryManager {
    MemoryManager(options: options, reclaims: reclaims, now: { clock.withLock { $0 } }, log: { _ in }, targets: targets)
  }

  @Test func `the loop squeezes only after the idle grace has passed`() async {
    let start = Date(timeIntervalSince1970: 1_000_000)
    let clock = Locked(start)
    let target = FakeSqueezeTarget(
      id: "vm-a", floor: mib(128), max: mib(2048), currentTarget: mib(2048), footprint: mib(1500), used: mib(400))
    let both: @Sendable () async -> [any SqueezeTarget] = { [target] }
    let mgr = manager(reclaims: true, clock: clock, targets: both)

    // First tick: the VM is seen for the first time, so its idle clock starts now; nothing is squeezed.
    await mgr.tick(now: clock.withLock { $0 })
    #expect(target.lastTarget == nil)

    // Still inside the 10 s grace.
    clock.withLock { $0 = start.addingTimeInterval(5) }
    await mgr.tick(now: clock.withLock { $0 })
    #expect(target.lastTarget == nil)

    // Past the grace: the idle VM is squeezed to 400 + 128 = 528 MiB.
    clock.withLock { $0 = start.addingTimeInterval(15) }
    await mgr.tick(now: clock.withLock { $0 })
    #expect(target.lastTarget == mib(528))
  }

  @Test func `the loop skips a VM whose guest stats timed out`() async {
    let start = Date(timeIntervalSince1970: 2_000_000)
    let clock = Locked(start)
    let target = FakeSqueezeTarget(
      id: "vm-b", floor: mib(128), max: mib(2048), currentTarget: mib(2048), footprint: mib(1500),
      used: mib(400), sampleReturnsNil: true)
    let mgr = manager(reclaims: true, clock: clock, targets: { [target] })
    clock.withLock { $0 = start.addingTimeInterval(60) }
    await mgr.tick(now: clock.withLock { $0 })
    #expect(target.lastTarget == nil)
  }

  @Test func `pressure squeezes every VM, then parks the least recently used`() async {
    let start = Date(timeIntervalSince1970: 3_000_000)
    let clock = Locked(start)
    let events = Locked<[String]>([])
    // Two VMs; make "old" busy earlier so "new" is the more recently used.
    let old = FakeSqueezeTarget(
      id: "old", floor: mib(128), max: mib(2048), currentTarget: mib(2048), footprint: mib(1500),
      used: mib(400), active: 1, events: events)
    let new = FakeSqueezeTarget(
      id: "new", floor: mib(128), max: mib(2048), currentTarget: mib(2048), footprint: mib(1500),
      used: mib(400), active: 1, events: events)
    let mgr = manager(reclaims: true, clock: clock, targets: { [old, new] })

    // Record "old" busy first, then "new", so "old" is least recently used.
    await mgr.tick(now: start)
    clock.withLock { $0 = start.addingTimeInterval(5) }
    // Only "new" is busy now; "old" went idle at the earlier time.
    old.setActive(0)
    await mgr.tick(now: clock.withLock { $0 })

    await mgr.pressure(critical: false, now: clock.withLock { $0 })
    let log = events.withLock { $0 }
    // Both VMs were squeezed, and every squeeze came before the single park.
    let firstPark = log.firstIndex(where: { $0.hasSuffix(":park") })
    #expect(firstPark != nil)
    if let firstPark {
      #expect(!log[..<firstPark].contains { $0.hasSuffix(":park") })
      #expect(log[..<firstPark].contains { $0.hasPrefix("old:balloon") })
      #expect(log[..<firstPark].contains { $0.hasPrefix("new:balloon") })
    }
    // The least-recently-used VM ("old") is the one parked.
    #expect(old.parked && !new.parked)
    // Both VMs squeeze down under pressure, so both compact first — each before its own balloon set.
    #expect(old.compacts == 1 && new.compacts == 1)
    for vm in ["old", "new"] {
      let compactIdx = log.firstIndex(of: "\(vm):compact")
      let balloonIdx = log.firstIndex(where: { $0.hasPrefix("\(vm):balloon") })
      #expect(compactIdx != nil && balloonIdx != nil)
      if let compactIdx, let balloonIdx { #expect(compactIdx < balloonIdx) }
    }
  }

  @Test func `a squeeze down compacts before it sets the balloon`() async {
    let start = Date(timeIntervalSince1970: 5_000_000)
    let clock = Locked(start)
    let events = Locked<[String]>([])
    let target = FakeSqueezeTarget(
      id: "vm", floor: mib(128), max: mib(2048), currentTarget: mib(2048), footprint: mib(1500),
      used: mib(400), events: events)
    let mgr = manager(reclaims: true, clock: clock, targets: { [target] })
    await mgr.tick(now: start)  // first sight starts the idle clock
    clock.withLock { $0 = start.addingTimeInterval(15) }
    await mgr.tick(now: clock.withLock { $0 })  // past the grace: squeeze down
    #expect(target.lastTarget == mib(528))
    #expect(target.compacts == 1)
    // The compaction must come before the balloon target is set (SPEC §6: compact, then balloon).
    let log = events.withLock { $0 }
    let compactIdx = log.firstIndex(of: "vm:compact")
    let balloonIdx = log.firstIndex(where: { $0.hasPrefix("vm:balloon") })
    #expect(compactIdx != nil && balloonIdx != nil)
    if let compactIdx, let balloonIdx { #expect(compactIdx < balloonIdx) }
  }

  @Test func `raising the target gives memory back without compacting`() async {
    // Already squeezed to 528 MiB; the guest now needs 900, so the target rises to 1028 — no compaction.
    let clock = Locked(Date(timeIntervalSince1970: 6_000_000))
    let target = FakeSqueezeTarget(
      id: "vm", floor: mib(128), max: mib(2048), currentTarget: mib(528), footprint: mib(950),
      used: mib(900), active: 1)
    let mgr = manager(reclaims: true, clock: clock, targets: { [target] })
    await mgr.tick(now: clock.withLock { $0 })
    #expect(target.lastTarget == mib(1028))  // raised
    #expect(target.compacts == 0)            // but never compacted
  }

  @Test func `no decision means no compact and no balloon`() async {
    // Overshoot within the margin, so nothing is squeezed and nothing is compacted.
    let start = Date(timeIntervalSince1970: 7_000_000)
    let clock = Locked(start)
    let target = FakeSqueezeTarget(
      id: "vm", floor: mib(128), max: mib(2048), currentTarget: mib(2048), footprint: mib(500),
      used: mib(400))
    let mgr = manager(reclaims: true, clock: clock, targets: { [target] })
    await mgr.tick(now: start)
    clock.withLock { $0 = start.addingTimeInterval(15) }
    await mgr.tick(now: clock.withLock { $0 })
    #expect(target.lastTarget == nil)
    #expect(target.compacts == 0)
  }

  @Test func `pressure on a 26x policy parks without squeezing`() async {
    let clock = Locked(Date(timeIntervalSince1970: 4_000_000))
    let events = Locked<[String]>([])
    let target = FakeSqueezeTarget(
      id: "only", floor: mib(128), max: mib(2048), currentTarget: mib(2048), footprint: mib(1500),
      used: mib(400), events: events)
    let mgr = manager(reclaims: false, clock: clock, targets: { [target] })
    await mgr.pressure(critical: true, now: clock.withLock { $0 })
    #expect(target.lastTarget == nil)  // nothing squeezed
    #expect(target.parked)             // but parked
  }
}
