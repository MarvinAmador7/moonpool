import Foundation
@_exported import MoonpoolWire

/// The error every call in this library throws: a code from SPEC §3.2, what was refused and what to do.
public typealias MoonpoolError = WireError

/// A VM's identifier, as the ledger and the socket protocol name it.
public struct VMID: Sendable, Hashable, RawRepresentable, CustomStringConvertible, Codable {
  public var rawValue: String
  public init(rawValue: String) { self.rawValue = rawValue }
  public init(_ value: String) { rawValue = value }
  public var description: String { rawValue }

  public init(from decoder: any Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }
  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(rawValue)
  }

  static func make() -> VMID {
    let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567")
    var generator = SystemRandomNumberGenerator()
    return VMID("vm-" + String((0..<12).map { _ in alphabet[Int.random(in: 0..<32, using: &generator)] }))
  }
}

public struct VMSpec: Sendable {
  public enum Source: Sendable, Equatable {
    case template(String)
    case fork(of: VMID, live: Bool)
  }

  public var name: String
  public var source: Source
  public var cpus: Int = 2
  public var memory: Memory = .init(max: .gib(2), floor: .mib(256))
  public var egress: EgressPolicy = .denyAll
  public var labels: [String: String] = [:]
  public var deleteAfter: Duration?
  /// A version under `<home>/kernel`. `nil` picks the newest.
  public var kernel: String?
  /// The same key returns the same VM instead of making another (SPEC §3.2).
  public var idemKey: String?

  public init(
    name: String, source: Source, cpus: Int = 2, memory: Memory = .init(), egress: EgressPolicy = .denyAll,
    labels: [String: String] = [:], deleteAfter: Duration? = nil, kernel: String? = nil, idemKey: String? = nil
  ) {
    self.name = name
    self.source = source
    self.cpus = cpus
    self.memory = memory
    self.egress = egress
    self.labels = labels
    self.deleteAfter = deleteAfter
    self.kernel = kernel
    self.idemKey = idemKey
  }
}

public enum TemplateSource: Sendable, Equatable {
  /// A raw disk image the caller built. It is cloned (or copied, from another volume), never parsed.
  case disk(URL)
  /// The disk of a VM, frozen and cloned.
  case vm(VMID)
  case ociLayout(URL)
  case ociRef(String)
}

public struct ExecOptions: Sendable {
  public var env: [String: String] = [:]
  public var cwd: String?
  public var user: String?
  public var tty: TTY?
  public var stdin = false
  public var timeout: Duration?
  /// Bytes of each output stream the agent delivers before it drops the rest and only counts.
  public var outputCap: Int?
  public var workspace: String?
  public var branch: TxRef?
  public var killGroup = true
  /// Cap the exec's cgroup memory, in MiB. `nil`: no limit. Exceeding it kills the exec (OOM).
  public var memoryMb: UInt64?
  /// Cap how many processes the exec's cgroup may hold. `nil`: no limit. A fork past it fails.
  public var maxPids: Int?

  public init(
    env: [String: String] = [:], cwd: String? = nil, user: String? = nil, tty: TTY? = nil, stdin: Bool = false,
    timeout: Duration? = nil, outputCap: Int? = nil, workspace: String? = nil, branch: TxRef? = nil,
    memoryMb: UInt64? = nil, maxPids: Int? = nil
  ) {
    self.env = env
    self.cwd = cwd
    self.user = user
    self.tty = tty
    self.stdin = stdin
    self.timeout = timeout
    self.outputCap = outputCap
    self.workspace = workspace
    self.branch = branch
    self.memoryMb = memoryMb
    self.maxPids = maxPids
  }

  func request(argv: [String]) -> ExecRequest {
    ExecRequest(
      argv: argv, env: env.isEmpty ? nil : env, cwd: cwd, user: user, tty: tty, stdin: stdin,
      timeoutMs: timeout.map { Int($0 / .milliseconds(1)) }, outputCapBytes: outputCap, ws: workspace, branch: branch,
      memoryMb: memoryMb, maxPids: maxPids)
  }
}

/// How a wake brought the VM back: from saved memory, or by a cold boot of the same disk.
public typealias WakeKind = ParkKind

/// What a lifecycle call did and how long each part took.
public struct LifecycleResult: Sendable, Codable, Equatable {
  public var info: VMInfo
  /// For `park`: what was kept. For `wake`: how the VM came back.
  public var kind: ParkKind?
  /// Why a park or wake fell back to the disk, when it did.
  public var fallbackReason: String?
  public var ms: Timing

  public init(info: VMInfo, kind: ParkKind? = nil, fallbackReason: String? = nil, ms: Timing) {
    self.info = info
    self.kind = kind
    self.fallbackReason = fallbackReason
    self.ms = ms
  }
}

/// A buffered exec: both streams in memory, cut at a cap.
public struct ExecResult: Sendable {
  public var status: ExitStatus
  public var stdout: Data
  public var stderr: Data
  /// The helper's and the guest's durations.
  public var ms: Timing
}

/// A change in a VM's state, for whoever watches (`vm.state` and `vm.lost` on the socket).
public struct VMEvent: Sendable, Codable, Equatable {
  public var event: String
  public var vm: String
  public var state: VMState
  public var parked: ParkKind?
  public var reason: String?
}

/// Knobs for one `Moonpool`. The defaults are the spec's.
public struct MoonpoolOptions: Sendable {
  /// Host memory kept out of the budget (SPEC §6).
  public var reserve: ByteCount = .gib(4)
  public var overcommit: Double = 1.0
  /// How long a cold boot may take until the agent answers.
  public var bootTimeout: Duration = .seconds(30)
  /// How long the agent has to answer the post-restore handshake (SPEC §4.5).
  public var handshakeTimeout: Duration = .seconds(5)
  /// How long to wait for the hypervisor to stop a machine before abandoning the call. A guest that
  /// resets in a loop can leave `VZVirtualMachine.stop()` pending forever; without this the teardown
  /// would hold a VM's lifecycle lock open and wedge every later boot, park and destroy on it.
  public var stopTimeout: Duration = .seconds(5)
  /// How long any other agent call may take before it fails with `timeout`.
  public var callTimeout: Duration = .seconds(30)
  /// Balloon down to the floor before saving (SPEC §4.2, step 2). Off until it is measured on this OS.
  public var balloonBeforePark = false
  /// The memory reclaim / squeeze policy (SPEC §6): the periodic squeeze loop and the pressure handler.
  public var reclaim = ReclaimOptions()
  /// The most a guest may write to its console log per boot; the rest is dropped.
  public var consoleLogCap: Int = 8 << 20
  /// The most `copyOut` accepts when the caller sets no limit.
  public var copyOutCap: UInt64 = 16 << 30
  /// The largest patch file `verify` sends to a guest.
  public var patchCap: UInt64 = 4 << 30
  /// How long past its deadline a verification waits for the guest before it drops the connection.
  /// The guest enforces timeouts; this catches one that does not.
  public var verifyGrace: Duration = .seconds(5)
  /// The most `<home>/outputs` may hold. The oldest output is deleted first.
  public var outputStoreCap: UInt64 = 2 << 30
  /// Limits and timeouts of the egress broker.
  public var egress = EgressOptions()

  public init() {}
}
