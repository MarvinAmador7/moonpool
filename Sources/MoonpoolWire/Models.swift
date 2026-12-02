import Foundation

// The values that cross the helper's socket. The library uses the same types, so there is one definition.

/// A size in bytes.
public struct ByteCount: Sendable, Hashable, Comparable {
  public var bytes: UInt64
  public init(bytes: UInt64) { self.bytes = bytes }
  public static func mib(_ count: UInt64) -> ByteCount { ByteCount(bytes: count << 20) }
  public static func gib(_ count: UInt64) -> ByteCount { ByteCount(bytes: count << 30) }
  public var mib: UInt64 { bytes >> 20 }
  public static func < (a: ByteCount, b: ByteCount) -> Bool { a.bytes < b.bytes }
}

/// A VM's memory: `max` is the configured RAM, fixed at boot; `floor` is how far the balloon may squeeze it.
public struct Memory: Sendable, Hashable, Codable {
  public var max: ByteCount
  public var floor: ByteCount

  public init(max: ByteCount = .gib(2), floor: ByteCount = .mib(256)) {
    self.max = max
    self.floor = floor
  }

  private enum CodingKeys: String, CodingKey { case maxMb, floorMb }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let maxMb = try container.decodeIfPresent(UInt64.self, forKey: .maxMb) ?? 2048
    let floorMb = try container.decodeIfPresent(UInt64.self, forKey: .floorMb) ?? Swift.min(256, maxMb)
    guard maxMb <= 1 << 20, floorMb <= 1 << 20 else {
      throw DecodingError.dataCorruptedError(forKey: .maxMb, in: container, debugDescription: "memory is out of range")
    }
    max = .mib(maxMb)
    floor = .mib(floorMb)
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(max.mib, forKey: .maxMb)
    try container.encode(floor.mib, forKey: .floorMb)
  }
}

public enum VMState: String, Codable, Sendable {
  /// The disk exists and the VM has never booted, or was shut down.
  case stopped
  case booting
  case running
  case paused
  case parking
  /// Stopped with its state on disk. `VMInfo.parked` says which kind.
  case parked
  case waking
}

/// What a park kept: memory and disk, or only the disk (processes are gone).
public enum ParkKind: String, Codable, Sendable {
  case memory
  case disk
}

public struct VMInfo: Codable, Sendable, Equatable {
  public var id: String
  public var name: String
  public var state: VMState
  /// Set while `state` is `parked`.
  public var parked: ParkKind?
  public var template: String
  public var kernel: String
  public var cpus: Int
  public var memory: Memory
  public var labels: [String: String]
  public var createdAt: Date
  public var deleteAt: Date?
  /// Bumped on every wake and fork; sent to the agent in the post-restore handshake.
  public var generation: UInt64
  /// The helper died while this VM was running. Its disk is intact; boot it again.
  public var lost: Bool

  public init(
    id: String, name: String, state: VMState, parked: ParkKind? = nil, template: String, kernel: String,
    cpus: Int, memory: Memory, labels: [String: String] = [:], createdAt: Date, deleteAt: Date? = nil,
    generation: UInt64 = 0, lost: Bool = false
  ) {
    self.id = id
    self.name = name
    self.state = state
    self.parked = parked
    self.template = template
    self.kernel = kernel
    self.cpus = cpus
    self.memory = memory
    self.labels = labels
    self.createdAt = createdAt
    self.deleteAt = deleteAt
    self.generation = generation
    self.lost = lost
  }
}

public struct TemplateInfo: Codable, Sendable, Equatable {
  public var name: String
  public var createdAt: Date
  /// Logical size of the disk image.
  public var diskBytes: UInt64
  /// Where it came from: `disk:<path>` or `vm:<id>`.
  public var source: String
  /// The caller's name for what went into the template (a hash of the lockfile and toolchain versions, say).
  /// `template.create` with a key that a template already has returns that template instead of making one.
  public var key: String?
  /// Bytes of the disk image that no clone shares, from APFS. Filled when templates are listed; not stored.
  public var diskPrivateBytes: UInt64?

  public init(name: String, createdAt: Date, diskBytes: UInt64, source: String, key: String? = nil) {
    self.name = name
    self.createdAt = createdAt
    self.diskBytes = diskBytes
    self.source = source
    self.key = key
  }
}

/// SPEC §6: `budget = host RAM − reserve`; a running VM counts at its maximum.
public struct Capacity: Codable, Sendable, Equatable {
  public var budgetMb: UInt64
  public var usedMb: UInt64
  /// How many more VMs of the default size (2 GiB) can run.
  public var vmsThatFit: Int
  public var hostMemoryMb: UInt64
  public var reserveMb: UInt64
  public var running: Int

  public init(budgetMb: UInt64, usedMb: UInt64, vmsThatFit: Int, hostMemoryMb: UInt64, reserveMb: UInt64, running: Int) {
    self.budgetMb = budgetMb
    self.usedMb = usedMb
    self.vmsThatFit = vmsThatFit
    self.hostMemoryMb = hostMemoryMb
    self.reserveMb = reserveMb
    self.running = running
  }
}

public struct VMStats: Codable, Sendable, Equatable {
  public var state: VMState
  /// `phys_footprint` of the VM's `com.apple.Virtualization.VirtualMachine` process. `nil` when it is not running.
  public var hostFootprintBytes: UInt64?
  /// That process's id, while the VM runs. Killing it is a power cut for the guest.
  public var hostPid: Int32?
  /// Blocks the disk image occupies on the host volume (shared clone blocks are counted in every clone).
  public var diskAllocatedBytes: UInt64
  public var diskLogicalBytes: UInt64
  /// Bytes of the disk image that the template and other clones don't share, from APFS: what this VM adds
  /// to the volume. `nil` when the volume doesn't report it.
  public var diskPrivateBytes: UInt64?
  /// Size of the saved machine state, while parked with memory.
  public var stateBytes: UInt64?
  /// The memory balloon's current target, in bytes, while the VM runs: its `max` until the reclaim policy
  /// squeezes it, then `max(floor, workingSet + headroom)` (SPEC §6). `nil` when the VM is not running.
  public var balloonTargetBytes: UInt64?
  /// What the agent reported, as it sent it. Guest data: treat as untrusted.
  public var guest: JSONValue?
  /// The egress policy, the counters per capability and the budget's use.
  public var egress: EgressStatus?

  public init(
    state: VMState, hostFootprintBytes: UInt64? = nil, diskAllocatedBytes: UInt64, diskLogicalBytes: UInt64,
    stateBytes: UInt64? = nil, guest: JSONValue? = nil
  ) {
    self.state = state
    self.hostFootprintBytes = hostFootprintBytes
    self.diskAllocatedBytes = diskAllocatedBytes
    self.diskLogicalBytes = diskLogicalBytes
    self.stateBytes = stateBytes
    self.guest = guest
  }
}

public struct TTY: Codable, Sendable, Equatable {
  public var cols: Int
  public var rows: Int
  public init(cols: Int, rows: Int) {
    self.cols = cols
    self.rows = rows
  }
}

/// A transaction or branch of a workspace, by its id or by the name it was given. On the wire an id is a
/// number and a name is a string, which is how the agent tells them apart (guest/proto, `TxRef`).
public enum TxRef: Sendable, Hashable, Codable, CustomStringConvertible, ExpressibleByStringLiteral, ExpressibleByIntegerLiteral {
  case id(UInt64)
  case name(String)

  /// A reference as a person types it: all digits is an id, anything else is a name.
  /// (Labelled, because `TxRef(parsing: "4")` with a literal would be the string literal, a name.)
  public init(parsing text: String) {
    if !text.isEmpty, text.utf8.allSatisfy({ (0x30...0x39).contains($0) }), let id = UInt64(text) {
      self = .id(id)
    } else {
      self = .name(text)
    }
  }

  public init(stringLiteral value: String) { self = .name(value) }
  public init(integerLiteral value: UInt64) { self = .id(value) }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    if let id = try? container.decode(UInt64.self) { self = .id(id) } else { self = .name(try container.decode(String.self)) }
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .id(let id): try container.encode(id)
    case .name(let name): try container.encode(name)
    }
  }

  public var json: JSONValue {
    switch self {
    case .id(let id): .int(Int64(clamping: id))
    case .name(let name): .string(name)
    }
  }

  public var description: String {
    switch self {
    case .id(let id): String(id)
    case .name(let name): name
    }
  }
}

/// `exec.start`, as the helper sends it to the agent. The socket's `exec.start` adds `vm` and `idemKey`.
public struct ExecRequest: Codable, Sendable, Equatable {
  public var argv: [String]
  public var env: [String: String]?
  public var cwd: String?
  public var user: String?
  public var tty: TTY?
  public var stdin: Bool?
  public var timeoutMs: Int?
  public var outputCapBytes: Int?
  /// A workspace id from `ws.open`, to run inside it.
  public var ws: String?
  public var branch: TxRef?
  /// Cap the exec's cgroup memory, in MiB. Absent: no limit. Exceeding it kills the exec (OOM).
  public var memoryMb: UInt64?
  /// Cap how many processes the exec's cgroup may hold. Absent: no limit. A fork past it fails.
  public var maxPids: Int?

  public init(
    argv: [String], env: [String: String]? = nil, cwd: String? = nil, user: String? = nil, tty: TTY? = nil,
    stdin: Bool? = nil, timeoutMs: Int? = nil, outputCapBytes: Int? = nil, ws: String? = nil, branch: TxRef? = nil,
    memoryMb: UInt64? = nil, maxPids: Int? = nil
  ) {
    self.argv = argv
    self.env = env
    self.cwd = cwd
    self.user = user
    self.tty = tty
    self.stdin = stdin
    self.timeoutMs = timeoutMs
    self.outputCapBytes = outputCapBytes
    self.ws = ws
    self.branch = branch
    self.memoryMb = memoryMb
    self.maxPids = maxPids
  }
}

public struct StreamBytes: Codable, Sendable, Equatable {
  public var stdout: UInt64
  public var stderr: UInt64
  public init(stdout: UInt64 = 0, stderr: UInt64 = 0) {
    self.stdout = stdout
    self.stderr = stderr
  }
}

public struct ExecCost: Codable, Sendable, Equatable {
  public var wallMs: Double?
  public var cpuMs: Double?
  public var peakRssMb: Double?
  public var diskWrittenMb: Double?
  public init(wallMs: Double? = nil, cpuMs: Double? = nil, peakRssMb: Double? = nil, diskWrittenMb: Double? = nil) {
    self.wallMs = wallMs
    self.cpuMs = cpuMs
    self.peakRssMb = peakRssMb
    self.diskWrittenMb = diskWrittenMb
  }
}

/// How an exec ended: the agent's `{event: "exit", ...}` after the helper checked it.
public struct ExitStatus: Codable, Sendable, Equatable {
  /// The exit code, or `nil` when a signal ended the process.
  public var code: Int32?
  public var signal: String?
  public var timedOut: Bool
  /// Bytes the process wrote to each stream, as the agent counted them.
  public var bytes: StreamBytes
  /// Bytes the agent dropped because of `outputCapBytes`: written minus delivered.
  public var truncated: StreamBytes?
  public var cost: ExecCost?
  /// Files changed, inside a transaction.
  public var changed: Int?
  /// Set by the helper on the socket's exit event.
  public var ms: Timing?
  /// Set by the helper on the socket's exit event.
  public var exec: String?
  /// Set by the helper when the exec asked for its output to be kept: page through it with `vm.output`.
  public var outputRef: String?

  public init(
    code: Int32? = nil, signal: String? = nil, timedOut: Bool = false, bytes: StreamBytes = .init(),
    truncated: StreamBytes? = nil, cost: ExecCost? = nil, changed: Int? = nil, ms: Timing? = nil, exec: String? = nil
  ) {
    self.code = code
    self.signal = signal
    self.timedOut = timedOut
    self.bytes = bytes
    self.truncated = truncated
    self.cost = cost
    self.changed = changed
    self.ms = ms
    self.exec = exec
  }

  private enum CodingKeys: String, CodingKey { case code, signal, timedOut, bytes, truncated, cost, changed, ms, exec, outputRef }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    code = try container.decodeIfPresent(Int32.self, forKey: .code)
    // A signal may arrive as a name ("SIGKILL") or a number (9).
    if let name = try? container.decodeIfPresent(String.self, forKey: .signal) {
      signal = String(name.prefix(32))
    } else if let number = try? container.decodeIfPresent(Int32.self, forKey: .signal) {
      signal = String(number)
    } else {
      signal = nil
    }
    timedOut = try container.decodeIfPresent(Bool.self, forKey: .timedOut) ?? false
    bytes = try container.decode(StreamBytes.self, forKey: .bytes)
    truncated = try container.decodeIfPresent(StreamBytes.self, forKey: .truncated)
    cost = try container.decodeIfPresent(ExecCost.self, forKey: .cost)
    changed = try container.decodeIfPresent(Int.self, forKey: .changed)
    // The agent's exit event has `ms` as a number (its own time on the request); the helper's has a Timing.
    ms = (try? container.decodeIfPresent(Timing.self, forKey: .ms)) ?? nil
    exec = try container.decodeIfPresent(String.self, forKey: .exec)
    outputRef = try container.decodeIfPresent(String.self, forKey: .outputRef)
  }
}

// MARK: Guest protocol (SPEC §3.5)

public enum GuestWire {
  /// The agent listens here.
  public static let controlPort: UInt32 = 1
  /// The guest's egress forwarder dials the host here.
  public static let egressPort: UInt32 = 3
  public static let protocolRange = ProtocolRange(min: 1, max: 1)

  public struct HelloParams: Codable, Sendable {
    public var `protocol`: ProtocolRange
    public init(protocol range: ProtocolRange = GuestWire.protocolRange) { self.protocol = range }
  }

  public struct HelloResult: Codable, Sendable, Equatable {
    public var agent: String
    public var `protocol`: Int
    public var generation: UInt64
    /// Milliseconds from kernel start to the agent listening, as the agent measured it.
    public var bootMs: Double?
    /// False when the agent could not mount `/dev/vda`; `rootfsError` says why.
    public var rootfs: Bool?
    public var rootfsError: String?
    public var frozen: Bool?

    public init(agent: String, protocol version: Int, generation: UInt64 = 0, bootMs: Double? = nil) {
      self.agent = agent
      self.protocol = version
      self.generation = generation
      self.bootMs = bootMs
    }

    public init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      agent = String(try container.decode(String.self, forKey: .agent).prefix(128))
      self.protocol = try container.decode(Int.self, forKey: .protocol)
      generation = try container.decodeIfPresent(UInt64.self, forKey: .generation) ?? 0
      bootMs = try container.decodeIfPresent(Double.self, forKey: .bootMs)
      rootfs = try container.decodeIfPresent(Bool.self, forKey: .rootfs)
      rootfsError = (try container.decodeIfPresent(String.self, forKey: .rootfsError)).map { String($0.prefix(512)) }
      frozen = try container.decodeIfPresent(Bool.self, forKey: .frozen)
    }
  }

  public struct Identity: Codable, Sendable, Equatable {
    public var hostname: String
    public var machineId: String
    public init(hostname: String, machineId: String) {
      self.hostname = hostname
      self.machineId = machineId
    }
  }

  /// SPEC §4.4. `entropy` is 64 bytes, base64. `wallClock` is the host's time in milliseconds since the Unix epoch.
  public struct Handshake: Codable, Sendable, Equatable {
    public var generation: UInt64
    public var fork: Bool
    public var entropy: String
    public var wallClock: Double
    public var identity: Identity
    public init(generation: UInt64, fork: Bool, entropy: String, wallClock: Double, identity: Identity) {
      self.generation = generation
      self.fork = fork
      self.entropy = entropy
      self.wallClock = wallClock
      self.identity = identity
    }
  }

  public struct CopyIn: Codable, Sendable, Equatable {
    public var path: String
    public var mode: UInt16
    public var size: UInt64
    public init(path: String, mode: UInt16, size: UInt64) {
      self.path = path
      self.mode = mode
      self.size = size
    }
  }

  public struct CopyOut: Codable, Sendable, Equatable {
    public var path: String
    public init(path: String) { self.path = path }
  }
}

// MARK: Socket protocol (SPEC §3.2)

public enum SocketWire {
  public static let protocolRange = ProtocolRange(min: 1, max: 1)

  public struct HelloParams: Codable, Sendable {
    public var sdk: String
    public var `protocol`: ProtocolRange
    /// Ask for events (`vm.state`, `vm.lost`) on this connection.
    public var events: Bool?
    public init(sdk: String, protocol range: ProtocolRange = SocketWire.protocolRange, events: Bool? = nil) {
      self.sdk = sdk
      self.protocol = range
      self.events = events
    }
  }

  public struct HelloResult: Codable, Sendable, Equatable {
    public var helper: String
    public var `protocol`: Int
    public var capabilities: [String]
    public init(helper: String, protocol version: Int, capabilities: [String]) {
      self.helper = helper
      self.protocol = version
      self.capabilities = capabilities
    }
  }

  public struct VMCreate: Codable, Sendable {
    public var name: String
    public var template: String
    public var cpus: Int?
    public var memory: Memory?
    public var labels: [String: String]?
    public var deleteAfterSeconds: Double?
    /// A version under `<home>/kernel`. The newest is used when absent.
    public var kernel: String?
    public var idemKey: String?
    /// The egress policy to start with. Absent: nothing leaves the guest.
    public var egress: EgressPolicy?
    public init(
      name: String, template: String, cpus: Int? = nil, memory: Memory? = nil, labels: [String: String]? = nil,
      deleteAfterSeconds: Double? = nil, kernel: String? = nil, idemKey: String? = nil
    ) {
      self.name = name
      self.template = template
      self.cpus = cpus
      self.memory = memory
      self.labels = labels
      self.deleteAfterSeconds = deleteAfterSeconds
      self.kernel = kernel
      self.idemKey = idemKey
    }
  }

  /// The parameters of every method that acts on one VM and needs nothing else.
  public struct VMRef: Codable, Sendable {
    public var vm: String
    public var idemKey: String?
    public init(vm: String, idemKey: String? = nil) {
      self.vm = vm
      self.idemKey = idemKey
    }
  }

  public struct TemplateCreate: Codable, Sendable {
    public struct Source: Codable, Sendable {
      /// A raw disk image on the host, which the caller built.
      public var disk: String?
      /// A VM whose disk becomes the template.
      public var vm: String?
      public var ociLayout: String?
      public var ociRef: String?
      public init(disk: String? = nil, vm: String? = nil) {
        self.disk = disk
        self.vm = vm
      }
    }
    public var name: String
    public var from: Source
    /// Content key. When a template already has it, that template is returned and nothing is built.
    public var key: String?
    public var idemKey: String?
    public init(name: String, from: Source, key: String? = nil, idemKey: String? = nil) {
      self.name = name
      self.from = from
      self.key = key
      self.idemKey = idemKey
    }
  }

  public struct Named: Codable, Sendable {
    public var name: String
    public var idemKey: String?
    public init(name: String, idemKey: String? = nil) {
      self.name = name
      self.idemKey = idemKey
    }
  }
}

// MARK: Clean-room verification (SPEC §3.4)

/// `verify.run`: apply a patch to a new VM cloned from a pristine template and run checks there.
public struct VerifyRequest: Codable, Sendable, Equatable {
  public var template: String
  /// A host file holding the bytes `ws.export` produced. The helper reads it and never parses it.
  /// Absent: the checks run on the template as it is, which gives a baseline.
  public var patch: String?
  /// The workspace directory in the template. Default `/work/repo`.
  public var path: String?
  /// The base the caller believes the patch was made against (`ws.open`'s `base`). The new guest's own
  /// answer is compared with it; a difference fails the verification.
  public var base: String?
  /// One argv per check, run in order as the guest's default user (uid 1000).
  public var checks: [[String]]
  public var env: [String: String]?
  /// Default: the workspace directory.
  public var cwd: String?
  public var cpus: Int?
  public var memoryMb: UInt64?
  /// For the patch and all the checks together. Default 600,000.
  public var timeoutMs: Int?
  /// The most that is kept of each stream of each check. Default 8 MiB.
  public var outputCapBytes: Int?
  /// Run every check even after one fails. Default: stop at the first failure.
  public var runAll: Bool?
  public var kernel: String?
  public var idemKey: String?
  /// Workspace-relative path prefixes the patch may not touch, so the clean room keeps the template's
  /// tools, runner and config instead of the attempt's (SPEC §3.4). A prefix protects that entry and
  /// everything under it. `nil` uses the default `["node_modules"]`; `[]` turns the protection off.
  public var protectedPaths: [String]?

  public init(
    template: String, patch: String? = nil, path: String? = nil, base: String? = nil, checks: [[String]],
    env: [String: String]? = nil, cwd: String? = nil, cpus: Int? = nil, memoryMb: UInt64? = nil, timeoutMs: Int? = nil,
    outputCapBytes: Int? = nil, runAll: Bool? = nil, kernel: String? = nil, idemKey: String? = nil,
    protectedPaths: [String]? = nil
  ) {
    self.template = template
    self.patch = patch
    self.path = path
    self.base = base
    self.checks = checks
    self.env = env
    self.cwd = cwd
    self.cpus = cpus
    self.memoryMb = memoryMb
    self.timeoutMs = timeoutMs
    self.outputCapBytes = outputCapBytes
    self.runAll = runAll
    self.kernel = kernel
    self.idemKey = idemKey
    self.protectedPaths = protectedPaths
  }
}

/// One check of a verification, as the verification VM's agent reported it.
public struct VerifyCheck: Codable, Sendable, Equatable {
  public var argv: [String]
  public var code: Int32?
  public var signal: String?
  public var timedOut: Bool
  /// Wall time, as the helper measured it.
  public var ms: Double
  public var cost: ExecCost?
  /// Both streams in full, up to the cap: page through them with `vm.output`.
  public var outputRef: String
  /// The end of each stream, as text.
  public var stdoutTail: String
  public var stderrTail: String
  /// Bytes the process wrote, and how many of them the cap cut.
  public var bytes: StreamBytes
  public var truncated: StreamBytes?

  public init(
    argv: [String], code: Int32?, signal: String?, timedOut: Bool, ms: Double, cost: ExecCost?, outputRef: String,
    stdoutTail: String, stderrTail: String, bytes: StreamBytes, truncated: StreamBytes?
  ) {
    self.argv = argv
    self.code = code
    self.signal = signal
    self.timedOut = timedOut
    self.ms = ms
    self.cost = cost
    self.outputRef = outputRef
    self.stdoutTail = stdoutTail
    self.stderrTail = stderrTail
    self.bytes = bytes
    self.truncated = truncated
  }

  /// Exit code 0, no signal, no timeout.
  public var succeeded: Bool { code == 0 && signal == nil && !timedOut }
}

public struct VerifyResult: Codable, Sendable, Equatable {
  /// True only when the patch applied, every requested check ran and each one exited 0.
  public var passed: Bool
  /// The checks that ran, in order. Shorter than the request when one failed (without `runAll`) or
  /// when `error` is set.
  public var checks: [VerifyCheck]
  /// Why the verification could not be completed, when it could not: the patch was refused, the base
  /// differs, the VM was lost, a check never answered. `passed` is false whenever this is set.
  public var error: WireError?
  /// How long the verification VM existed, from the start of its boot to the end of its destruction.
  public var vmSeconds: Double
  /// `phases` has `clone`, `boot`, `apply`, `checks` and `destroy`.
  public var ms: Timing
  /// The workspace's base as the new guest reported it.
  public var base: String?
  /// What the new guest's `ws.apply` counted: `{entries, deleted, bytes}`.
  public var applied: [String: Int64]?
  /// Bytes of patch sent to the guest.
  public var patchBytes: UInt64?

  public init(
    passed: Bool, checks: [VerifyCheck], error: WireError? = nil, vmSeconds: Double, ms: Timing, base: String? = nil,
    applied: [String: Int64]? = nil, patchBytes: UInt64? = nil
  ) {
    self.passed = passed
    self.checks = checks
    self.error = error
    self.vmSeconds = vmSeconds
    self.ms = ms
    self.base = base
    self.applied = applied
    self.patchBytes = patchBytes
  }
}

/// A piece of kept output (`vm.output`).
public struct OutputPage: Codable, Sendable, Equatable {
  public var ref: String
  /// `stdout` or `stderr`.
  public var stream: String
  public var offset: UInt64
  /// Bytes in this page.
  public var bytes: Int
  /// Bytes kept of this stream in all.
  public var size: UInt64
  public var eof: Bool
  /// The page as text (invalid UTF-8 replaced), unless `base64` was asked for.
  public var text: String?
  public var base64: String?

  public init(ref: String, stream: String, offset: UInt64, bytes: Int, size: UInt64, eof: Bool, text: String? = nil, base64: String? = nil) {
    self.ref = ref
    self.stream = stream
    self.offset = offset
    self.bytes = bytes
    self.size = size
    self.eof = eof
    self.text = text
    self.base64 = base64
  }
}
