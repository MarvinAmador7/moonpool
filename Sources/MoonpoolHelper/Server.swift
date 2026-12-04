import Foundation
import Moonpool
import MoonpoolWire

public struct HelperConfig: Sendable {
  /// Reported in `hello`.
  public var version = MoonpoolVersion.current
  /// Exit after this long with no VM running and no request in flight. `nil` never exits.
  public var idleExit: Duration? = .seconds(120)
  /// How often VMs past their `deleteAt` are swept (SPEC §6).
  public var sweepInterval: Duration = .seconds(60)

  public init() {}
}

/// The helper's socket server (SPEC §3.2): a Unix socket at `<home>/run/moonpool.sock`, mode 0600 in a
/// 0700 directory. The pool it serves already holds the home's lock.
public final class HelperServer: Sendable {
  public static let capabilities = ["saveRestore", "balloon", "diskFork", "fork", "checkpoint", "workspace", "copyOutToFile", "verify", "outputRef", "egressBaseUrl", "secrets"]

  let pool: Moonpool
  let config: HelperConfig
  private struct State {
    var listener: Int32 = -1
    var stopped = false
    var active = 0
    var lastActivity = Stopwatch()
    /// Set once the first client connection is accepted. Before it, the idle timer waits a generous grace
    /// so a slow first connect on a loaded host is never raced into an exit.
    var everConnected = false
    var execs: [String: any ExecSession] = [:]
    var nextExec: UInt64 = 1
    var connections: [ObjectIdentifier: FrameChannel] = [:]
    var stopWaiters: [CheckedContinuation<String, Never>] = []
    var stopReason: String?
    var background: [Task<Void, Never>] = []
    /// The memory reclaim manager (SPEC §6), once its startup probe has resolved the policy.
    var memory: MemoryManager?
  }
  private let state = Locked(State())
  let idem = IdemCache()

  public init(pool: Moonpool, config: HelperConfig = .init()) {
    self.pool = pool
    self.config = config
  }

  public var socketPath: String { pool.socketPath }

  /// Binds the socket and starts serving. Returns at once.
  public func start() throws {
    let fd = try UnixSocket.listen(path: pool.socketPath)
    state.withLock { $0.listener = fd }
    let thread = Thread { [weak self] in
      while true {
        let client = accept(fd, nil, nil)
        if client < 0 {
          // Keep accepting through transient errors; return only when the listener is closed.
          if errno == EINTR || errno == ECONNABORTED || errno == EAGAIN { continue }
          return
        }
        guard let self else {
          close(client)
          return
        }
        UnixSocket.setCloseOnExec(client)
        let channel = FrameChannel(fd: client, label: "client")
        Task { await Connection(server: self, channel: channel).run() }
      }
    }
    thread.name = "moonpoold.accept"
    thread.start()

    let sweeper = Task { [weak self] in
      while !Task.isCancelled {
        guard let self else { return }
        _ = await self.pool.gc()
        try? await Task.sleep(for: self.config.sweepInterval)
      }
    }
    var tasks = [sweeper]
    if let idle = config.idleExit {
      tasks.append(
        Task { [weak self] in
          while !Task.isCancelled {
            try? await Task.sleep(for: min(idle / 4, .seconds(1)))
            guard let self else { return }
            let quiet = self.state.withLock { st -> Bool in
              // Before the first client ever connects, wait at least 30 s regardless of a short idleExit, so
              // `mp` starting the helper and connecting right after is never raced into an exit on a loaded
              // host. After the first connection the configured idleExit applies. In production idleExit is
              // 120 s, so this changes nothing there; it only matters for the tiny values tests use.
              let threshold = st.everConnected ? idle : max(idle, .seconds(30))
              return st.active == 0 && st.lastActivity.ms >= Double(threshold / .milliseconds(1))
            }
            if quiet && self.pool.runningCount == 0 {
              // Run stop() on a fresh task so this idle task is not the one that stop() then awaits (which
              // would deadlock, as the idle task is in `background`). This task returns right away.
              Task { await self.stop(reason: "idle") }
              return
            }
          }
        })
    }
    state.withLock { $0.background = tasks }

    // The memory manager (SPEC §6): resolve the version-and-probe policy off the main path, then run the
    // squeeze loop and the host memory-pressure handler. A probe that cannot boot a VM must never hold up
    // serving, so this happens in a detached task and failure only logs.
    if pool.options.reclaim.enabled {
      Task { [weak self] in
        guard let self else { return }
        let log: @Sendable (String) -> Void = { Self.log($0) }
        let policy = await ReclaimPolicy.resolve(pool: self.pool, log: log)
        let manager = MemoryManager(pool: self.pool, options: self.pool.options.reclaim, reclaims: policy.reclaims, log: log)
        let install = self.state.withLock { state -> Bool in
          guard !state.stopped else { return false }
          state.memory = manager
          return true
        }
        if install {
          await manager.start()
        }
      }
    }
  }

  private static func log(_ message: String) {
    FileHandle.standardError.write(Data("moonpoold: \(message)\n".utf8))
  }

  /// Stops serving: closes the socket and every connection, and stops every running VM. Disks stay.
  public func stop(reason: String) async {
    let (listener, connections, execs, tasks, memory, already) = state.withLock { state -> (Int32, [FrameChannel], [any ExecSession], [Task<Void, Never>], MemoryManager?, Bool) in
      let already = state.stopped
      state.stopped = true
      defer {
        state.listener = -1
        state.background = []
        state.memory = nil
      }
      return (state.listener, Array(state.connections.values), Array(state.execs.values), state.background, state.memory, already)
    }
    guard !already else { return }
    for task in tasks { task.cancel() }
    if let memory { await memory.stop() }
    if listener >= 0 {
      shutdown(listener, SHUT_RDWR)
      close(listener)
    }
    unlink(pool.socketPath)
    for exec in execs { exec.abort() }
    for connection in connections { connection.close() }
    await pool.haltAll(reason: "the helper is stopping (\(reason))")
    // Wait for the background tasks (sweeper, idle timer) to finish, so none can touch the home after stop()
    // returns — a test removes the home right after. The idle task triggers stop() on a fresh task and then
    // returns, so awaiting it here does not deadlock.
    for task in tasks { _ = await task.value }
    let waiters = state.withLock { state -> [CheckedContinuation<String, Never>] in
      state.stopReason = reason
      defer { state.stopWaiters = [] }
      return state.stopWaiters
    }
    for waiter in waiters { waiter.resume(returning: reason) }
  }

  /// Returns the reason once the server has stopped.
  public func waitUntilStopped() async -> String {
    await withCheckedContinuation { continuation in
      let reason = state.withLock { state -> String? in
        if let reason = state.stopReason { return reason }
        state.stopWaiters.append(continuation)
        return nil
      }
      if let reason { continuation.resume(returning: reason) }
    }
  }

  // MARK: Bookkeeping for connections

  func began(_ channel: FrameChannel) -> Bool {
    state.withLock { state in
      guard !state.stopped else { return false }
      state.everConnected = true
      state.connections[ObjectIdentifier(channel)] = channel
      return true
    }
  }

  func ended(_ channel: FrameChannel) {
    state.withLock { $0.connections[ObjectIdentifier(channel)] = nil }
  }

  /// Counts a request as in flight, so the idle timer leaves the helper alone until it ends.
  func track<T>(_ body: () async throws -> T) async rethrows -> T {
    state.withLock { $0.active += 1 }
    defer {
      state.withLock { state in
        state.active -= 1
        state.lastActivity = Stopwatch()
      }
    }
    return try await body()
  }

  func register(_ session: any ExecSession) -> String {
    state.withLock { state in
      let id = "x-\(state.nextExec)"
      state.nextExec += 1
      state.execs[id] = session
      return id
    }
  }

  func unregister(_ id: String) { state.withLock { $0.execs[id] = nil } }

  func exec(_ id: String) throws -> any ExecSession {
    guard let session = state.withLock({ $0.execs[id] }) else {
      throw WireError(.notFound, "no running exec with id \(id.prefix(40))", hint: "it may have ended; its exit event says how")
    }
    return session
  }
}

/// Remembers the reply to each `idemKey` while the helper lives, so a retried call is not done twice.
/// `vm.create` and `template.create` are also remembered in the ledger, across restarts.
actor IdemCache {
  private struct Entry {
    var method: String
    var task: Task<JSONValue, any Error>
  }
  private var entries: [String: Entry] = [:]
  private var order: [String] = []
  private let limit = 4096

  func run(key: String?, method: String, _ body: @escaping @Sendable () async throws -> JSONValue) async throws -> JSONValue {
    guard let key else { return try await body() }
    guard !key.isEmpty, key.utf8.count <= 128 else { throw WireError(.invalid, "idemKey must be 1 to 128 bytes") }
    if let entry = entries[key] {
      guard entry.method == method else {
        throw WireError(.invalid, "idemKey \(key) was already used for \(entry.method)", hint: "use a new key for each operation")
      }
      return try await entry.task.value
    }
    let task = Task { try await body() }
    entries[key] = Entry(method: method, task: task)
    order.append(key)
    if order.count > limit { entries[order.removeFirst()] = nil }
    do {
      return try await task.value
    } catch {
      // A failed call may be retried with the same key.
      entries[key] = nil
      order.removeAll { $0 == key }
      throw error
    }
  }
}
