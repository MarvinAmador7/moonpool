import Foundation
import Moonpool
import MoonpoolWire

/// Writes a small file, retrying a transient failure. Swift Testing runs these suites in parallel, and on
/// macOS a concurrent Foundation write can intermittently fail with `EBADF` (NSFileWriteUnknown); a fresh
/// atomic write on retry clears it. Test-only: the shipped code writes through its own guarded paths.
func writeFileRetrying(_ data: Data, to url: URL, tries: Int = 8) throws {
  var last: Error?
  for attempt in 0..<tries {
    do {
      try data.write(to: url, options: .atomic)
      return
    } catch {
      last = error
      if attempt < tries - 1 { usleep(2000) }
    }
  }
  throw last ?? CocoaError(.fileWriteUnknown)
}

/// A hypervisor that runs nothing. It records what was asked of it and fails where a test tells it to,
/// so the lifecycle state machine and its fallbacks (SPEC §4.2) can be tested without the entitlement.
public final class FakeHypervisor: Sendable {
  public struct Behavior: Sendable {
    public var failStart = false
    public var failSave = false
    public var failRestore = false
    /// Fail the next `failRestoreFirst` restore calls, then succeed. Lets a test fail one live-fork child's
    /// restore (both of its attempts) while the others come up.
    public var failRestoreFirst = 0
    /// stop() never returns, like a hypervisor whose guest resets in a loop.
    public var hangStop = false
  }

  public let behavior = Locked(Behavior())
  public let log = Locked<[String]>([])
  private let stopHandlers = Locked<[@Sendable (String?) -> Void]>([])
  private let egressHandlers = Locked<[(@Sendable (Int32) -> Void)?]>([])

  public init() {}

  package var factory: MachineFactory {
    { [self] config in
      log.withLock { $0.append(config.machineIdentifier == nil ? "create" : "create-with-identifier") }
      stopHandlers.withLock { $0.append(config.onStop) }
      egressHandlers.withLock { $0.append(config.onEgressConnection) }
      return FakeMachine(hypervisor: self, config: config)
    }
  }

  /// The newest machine's guest powers off by itself.
  public func guestStops(_ reason: String? = nil) {
    stopHandlers.withLock { $0.last }?(reason)
  }

  /// The newest machine's guest connects to the host's egress port (vsock port 3). Returns the guest's
  /// end, which the caller owns, or `nil` when the machine listens on no such port.
  public func guestDialsEgress() throws -> Int32? {
    guard let handler = egressHandlers.withLock({ $0.last ?? nil }) else { return nil }
    let (guest, host) = try UnixSocket.pair()
    handler(host)
    return guest
  }

  public var calls: [String] { log.withLock { $0 } }
}

final class FakeMachine: MachineBackend {
  let hypervisor: FakeHypervisor
  let machineIdentifier: Data
  let statePath = Locked<String?>(nil)

  init(hypervisor: FakeHypervisor, config: MachineConfig) {
    self.hypervisor = hypervisor
    machineIdentifier = config.machineIdentifier ?? Data((0..<16).map { _ in UInt8.random(in: 0...255) })
  }

  private func note(_ call: String) { hypervisor.log.withLock { $0.append(call) } }

  func start() async throws {
    note("start")
    if hypervisor.behavior.withLock({ $0.failStart }) { throw WireError(.internal, "fake: start failed") }
  }
  func pause() async throws { note("pause") }
  func resume() async throws { note("resume") }
  func saveState(to url: URL) async throws {
    note("save")
    if hypervisor.behavior.withLock({ $0.failSave }) { throw WireError(.internal, "fake: the screen is locked") }
    try writeFileRetrying(Data("fake-state".utf8), to: url)
  }
  func restoreState(from url: URL) async throws {
    note("restore")
    let fail = hypervisor.behavior.withLock { behavior -> Bool in
      if behavior.failRestore { return true }
      if behavior.failRestoreFirst > 0 {
        behavior.failRestoreFirst -= 1
        return true
      }
      return false
    }
    if fail { throw WireError(.internal, "fake: state rejected") }
    guard FileManager.default.fileExists(atPath: url.path) else { throw WireError(.internal, "fake: no state file") }
  }
  func stop() async throws {
    note("stop")
    if hypervisor.behavior.withLock({ $0.hangStop }) {
      // Model a stop() that never completes; a correct caller must stop waiting on its own.
      try? await Task.sleep(for: .seconds(3600))
    }
  }
  func connect(port: UInt32) async throws -> Int32 { throw WireError(.unavailable, "fake: no vsock") }
  func setBalloonTarget(_ bytes: UInt64) async { note("balloon") }
  func hostPid() async -> pid_t? { nil }
}

/// A Moonpool home in a temporary directory, with one kernel bundle, one template, a fake hypervisor and a
/// fake agent. Removed when released.
public final class Sandbox: Sendable {
  public let home: URL
  public let agent: FakeAgent
  public let hypervisor = FakeHypervisor()
  public let pool: Moonpool

  public init(options: MoonpoolOptions = MoonpoolOptions(), template: String = "base") async throws {
    home = Self.scratch().appendingPathComponent("mp-home-\(UUID().uuidString.prefix(8))")
    let kernel = home.appendingPathComponent("kernel/6.18.56")
    try FileManager.default.createDirectory(at: kernel, withIntermediateDirectories: true)
    try writeFileRetrying(Data("not a kernel".utf8), to: kernel.appendingPathComponent("Image"))
    try writeFileRetrying(Data("not an initramfs".utf8), to: kernel.appendingPathComponent("initramfs.cpio"))
    let agent = try FakeAgent()
    self.agent = agent
    pool = try Moonpool(home: home, options: options, machineFactory: hypervisor.factory, transport: { _ in agent.transport })
    let hypervisor = hypervisor
    agent.onShutdown.withLock { $0 = { hypervisor.guestStops() } }
    let disk = home.appendingPathComponent("seed.img")
    try Self.sparseFile(disk, size: 8 << 20)
    try await pool.createTemplate(template, from: .disk(disk))
  }

  deinit { try? FileManager.default.removeItem(at: home) }

  /// Where tests keep their files. `MOONPOOL_TEST_SCRATCH` overrides the system temporary directory.
  public static func scratch() -> URL {
    if let path = ProcessInfo.processInfo.environment["MOONPOOL_TEST_SCRATCH"] {
      try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
      return URL(fileURLWithPath: path)
    }
    return FileManager.default.temporaryDirectory
  }

  /// A sparse file of `size`, written with raw POSIX calls and retried on a transient failure. (The earlier
  /// FileManager + FileHandle form intermittently failed a concurrent write with EBADF under Swift Testing's
  /// parallel suites.)
  public static func sparseFile(_ url: URL, size: Int) throws {
    var last = Int32(0)
    for attempt in 0..<8 {
      let fd = open(url.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o644)
      if fd >= 0 {
        let marker = Array("moonpool test disk".utf8)
        _ = marker.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        let sized = ftruncate(fd, off_t(size)) == 0
        last = errno
        close(fd)
        if sized { return }
      } else {
        last = errno
      }
      if attempt < 7 { usleep(2000) }
    }
    throw NSError(domain: NSPOSIXErrorDomain, code: Int(last == 0 ? EIO : last))
  }

  public func makeVM(_ name: String = "vm", memoryMb: UInt64 = 512, idemKey: String? = nil) async throws -> VM {
    try await pool.create(VMSpec(name: name, source: .template("base"), cpus: 1, memory: Memory(max: .mib(memoryMb)), idemKey: idemKey))
  }
}
