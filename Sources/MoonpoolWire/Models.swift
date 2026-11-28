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

  public init(name: String, createdAt: Date, diskBytes: UInt64, source: String) {
    self.name = name
    self.createdAt = createdAt
    self.diskBytes = diskBytes
    self.source = source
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
  /// Blocks the disk image occupies on the host volume (shared clone blocks are counted in every clone).
  public var diskAllocatedBytes: UInt64
  public var diskLogicalBytes: UInt64
  /// Size of the saved machine state, while parked with memory.
  public var stateBytes: UInt64?
  /// What the agent reported, as it sent it. Guest data: treat as untrusted.
  public var guest: JSONValue?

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
  public var branch: String?

  public init(
    argv: [String], env: [String: String]? = nil, cwd: String? = nil, user: String? = nil, tty: TTY? = nil,
    stdin: Bool? = nil, timeoutMs: Int? = nil, outputCapBytes: Int? = nil, ws: String? = nil, branch: String? = nil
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

  private enum CodingKeys: String, CodingKey { case code, signal, timedOut, bytes, truncated, cost, changed, ms, exec }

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
    public var idemKey: String?
    public init(name: String, from: Source, idemKey: String? = nil) {
      self.name = name
      self.from = from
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
