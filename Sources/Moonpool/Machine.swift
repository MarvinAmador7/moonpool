import Foundation
@preconcurrency import Virtualization

/// Everything needed to build one machine. Paths are configuration, never constants.
package struct MachineConfig: Sendable {
  package var kernel: URL
  package var initramfs: URL
  package var cmdline: String
  package var cpus: Int
  package var memoryBytes: UInt64
  package var disk: URL
  package var consoleLog: URL
  package var consoleLogCap: Int
  /// `nil` for a new machine. A restore needs the identifier the state was saved with (SPEC §4.1).
  package var machineIdentifier: Data?
  /// Called when the guest stops by itself or the machine fails. The argument is the error, if any.
  package var onStop: @Sendable (String?) -> Void
  /// Called with a descriptor the callee owns each time the guest connects to the host's egress port
  /// (vsock port 3). `nil` leaves the port closed.
  package var onEgressConnection: (@Sendable (Int32) -> Void)?
}

/// What the lifecycle code needs from a hypervisor. `VZMachine` is the real one; tests supply a fake so the
/// state machine and its fallbacks can run without the virtualization entitlement.
package protocol MachineBackend: Sendable {
  var machineIdentifier: Data { get }
  func start() async throws
  func pause() async throws
  func resume() async throws
  func saveState(to url: URL) async throws
  func restoreState(from url: URL) async throws
  /// Stops the machine at once, like pulling the plug. Idempotent.
  func stop() async throws
  /// Connects to a guest port and returns a descriptor the caller owns.
  func connect(port: UInt32) async throws -> Int32
  func setBalloonTarget(_ bytes: UInt64) async
  /// The pid of the process that runs this machine, for `phys_footprint`.
  func hostPid() async -> pid_t?
}

package typealias MachineFactory = @Sendable (MachineConfig) async throws -> any MachineBackend

/// The device list of a Moonpool VM, and the check that nothing else is attached (SPEC §5.3, rules 1 and 3).
enum DeviceList {
  /// Builds the configuration that was measured in the spike: one virtio-blk disk (`.cached`, `.fsync`),
  /// vsock, entropy, a balloon and one serial console. Never a network device, never a directory share.
  @MainActor
  static func configuration(_ config: MachineConfig, console: FileHandle) throws -> (VZVirtualMachineConfiguration, Data) {
    let configuration = VZVirtualMachineConfiguration()
    let boot = VZLinuxBootLoader(kernelURL: config.kernel)
    boot.initialRamdiskURL = config.initramfs
    boot.commandLine = config.cmdline
    configuration.bootLoader = boot
    configuration.cpuCount = config.cpus
    configuration.memorySize = config.memoryBytes

    let platform = VZGenericPlatformConfiguration()
    if let data = config.machineIdentifier {
      guard let identifier = VZGenericMachineIdentifier(dataRepresentation: data) else {
        throw MoonpoolError(.internal, "the stored machine identifier is not valid")
      }
      platform.machineIdentifier = identifier
    }
    configuration.platform = platform

    let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
    serial.attachment = VZFileHandleSerialPortAttachment(fileHandleForReading: nil, fileHandleForWriting: console)
    configuration.serialPorts = [serial]
    configuration.socketDevices = [VZVirtioSocketDeviceConfiguration()]
    configuration.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
    configuration.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()]

    let attachment: VZDiskImageStorageDeviceAttachment
    do {
      attachment = try VZDiskImageStorageDeviceAttachment(
        url: config.disk, readOnly: false, cachingMode: .cached, synchronizationMode: .fsync)
    } catch {
      throw MoonpoolError(.internal, "cannot attach \(config.disk.path): \(error.localizedDescription)")
    }
    configuration.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: attachment)]

    try audit(configuration)
    return (configuration, platform.machineIdentifier.dataRepresentation)
  }

  /// Throws unless the configuration holds exactly the devices above.
  @MainActor
  static func audit(_ configuration: VZVirtualMachineConfiguration) throws {
    func refuse(_ what: String) -> MoonpoolError {
      MoonpoolError(.internal, "refusing to start a VM: \(what)")
    }
    guard configuration.networkDevices.isEmpty else { throw refuse("it has a network device") }
    guard configuration.directorySharingDevices.isEmpty else { throw refuse("it has a directory share") }
    guard configuration.storageDevices.count == 1, configuration.storageDevices[0] is VZVirtioBlockDeviceConfiguration else {
      throw refuse("it needs exactly one virtio block device")
    }
    guard configuration.socketDevices.count == 1, configuration.socketDevices[0] is VZVirtioSocketDeviceConfiguration else {
      throw refuse("it needs exactly one vsock device")
    }
    guard configuration.entropyDevices.count == 1 else { throw refuse("it needs exactly one entropy device") }
    guard configuration.memoryBalloonDevices.count == 1,
      configuration.memoryBalloonDevices[0] is VZVirtioTraditionalMemoryBalloonDeviceConfiguration
    else { throw refuse("it needs exactly one memory balloon") }
    guard configuration.serialPorts.count == 1,
      let attachment = configuration.serialPorts[0].attachment as? VZFileHandleSerialPortAttachment,
      attachment.fileHandleForReading == nil
    else { throw refuse("it needs exactly one serial console that only writes to a file handle") }
    guard configuration.audioDevices.isEmpty, configuration.graphicsDevices.isEmpty, configuration.keyboards.isEmpty,
      configuration.pointingDevices.isEmpty, configuration.consoleDevices.isEmpty
    else { throw refuse("it has a device outside the list (audio, graphics, keyboard, pointer or console)") }
    if #available(macOS 15.0, *) {
      guard configuration.usbControllers.isEmpty else { throw refuse("it has a USB controller") }
    }
  }
}

/// Drains the guest's serial console into a log file and stops writing at a cap, so a guest cannot fill
/// the host disk through its console.
final class ConsoleLog: @unchecked Sendable {
  let guestHandle: FileHandle
  private let reader: FileHandle
  private let log: Int32
  private let written: Locked<Int>

  init(path: String, cap: Int) throws {
    let fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else {
      throw MoonpoolError(.internal, "cannot open the console log \(path): \(String(cString: strerror(errno)))")
    }
    var info = stat()
    if fstat(fd, &info) == 0, info.st_size > cap { ftruncate(fd, 0) }
    log = fd
    let pipe = Pipe()
    guestHandle = pipe.fileHandleForWriting
    reader = pipe.fileHandleForReading
    let written = Locked(0)
    self.written = written
    reader.readabilityHandler = { handle in
      let data = handle.availableData
      guard !data.isEmpty else {
        handle.readabilityHandler = nil
        return
      }
      let room = written.withLock { used -> Int in
        let room = max(0, min(data.count, cap - used))
        used += room
        return room
      }
      if room > 0 { try? HostFile.writeAll(fd: fd, data.prefix(room)) }
    }
  }

  deinit {
    reader.readabilityHandler = nil
    close(log)
  }
}

/// One Virtualization.framework machine. Every call into the framework is made on the main actor.
@MainActor
final class VZMachine: NSObject, MachineBackend, VZVirtualMachineDelegate, VZVirtioSocketListenerDelegate {
  private let machine: VZVirtualMachine
  private let egressListener = VZVirtioSocketListener()
  private let onEgressConnection: (@Sendable (Int32) -> Void)?
  /// Connections the framework has just handed over, until their original descriptors are closed.
  private var accepted: [VZVirtioSocketConnection] = []
  nonisolated let machineIdentifier: Data
  private let onStop: @Sendable (String?) -> Void
  private let console: ConsoleLog
  private let diskPath: String
  private var stoppedOnPurpose = false
  private nonisolated let cachedPid = Locked<pid_t?>(nil)

  nonisolated static let factory: MachineFactory = { config in
    try await MainActor.run { try VZMachine(config) }
  }

  init(_ config: MachineConfig) throws {
    console = try ConsoleLog(path: config.consoleLog.path, cap: config.consoleLogCap)
    let (configuration, identifier) = try DeviceList.configuration(config, console: console.guestHandle)
    do {
      try configuration.validate()
    } catch {
      throw Self.translate(error, doing: "validate the VM configuration")
    }
    machine = VZVirtualMachine(configuration: configuration)
    machineIdentifier = identifier
    onStop = config.onStop
    diskPath = config.disk.path
    onEgressConnection = config.onEgressConnection
    super.init()
    machine.delegate = self
    // The listener belongs to this machine object, so a wake (a new object) installs it again. It is
    // the one port the host listens on; the guest dials it, the host never dials the guest for egress.
    if onEgressConnection != nil, let device = machine.socketDevices.first as? VZVirtioSocketDevice {
      egressListener.delegate = self
      device.setSocketListener(egressListener, forPort: GuestWire.egressPort)
    }
  }

  /// Virtualization.framework errors, with the one people hit first explained.
  static func translate(_ error: any Error, doing what: String) -> MoonpoolError {
    if let error = error as? MoonpoolError { return error }
    let text = (error as NSError).localizedFailureReason ?? error.localizedDescription
    if text.contains("com.apple.security.virtualization") {
      return MoonpoolError(
        .unavailable, "cannot \(what): this process does not have the com.apple.security.virtualization entitlement",
        hint: "sign the binary: scripts/sign.sh <path to the binary>")
    }
    return MoonpoolError(.internal, "cannot \(what): \(error.localizedDescription) \(text)")
  }

  func start() async throws {
    do { try await machine.start() } catch { throw Self.translate(error, doing: "start the VM") }
  }

  func pause() async throws {
    do { try await machine.pause() } catch { throw Self.translate(error, doing: "pause the VM") }
  }

  func resume() async throws {
    do { try await machine.resume() } catch { throw Self.translate(error, doing: "resume the VM") }
  }

  func saveState(to url: URL) async throws {
    do { try await machine.saveMachineStateTo(url: url) } catch { throw Self.translate(error, doing: "save the VM state") }
  }

  func restoreState(from url: URL) async throws {
    do { try await machine.restoreMachineStateFrom(url: url) } catch {
      throw Self.translate(error, doing: "restore the VM state")
    }
  }

  func stop() async throws {
    stoppedOnPurpose = true
    guard machine.state != .stopped else { return }
    do { try await machine.stop() } catch {
      // A machine that stopped by itself between the check and the call is stopped all the same.
      guard machine.state != .stopped else { return }
      throw Self.translate(error, doing: "stop the VM")
    }
  }

  func connect(port: UInt32) async throws -> Int32 {
    guard let device = machine.socketDevices.first as? VZVirtioSocketDevice else {
      throw MoonpoolError(.internal, "the VM has no vsock device")
    }
    let connection: VZVirtioSocketConnection
    do {
      connection = try await device.connect(toPort: port)
    } catch {
      throw MoonpoolError(.unavailable, "the guest is not listening on vsock port \(port): \(error.localizedDescription)")
    }
    // The connection object closes its descriptor when released. Keep a duplicate that we own.
    let fd = dup(connection.fileDescriptor)
    connection.close()
    guard fd >= 0 else { throw MoonpoolError(.internal, "cannot duplicate the vsock descriptor") }
    UnixSocket.setCloseOnExec(fd)
    return fd
  }

  func setBalloonTarget(_ bytes: UInt64) async {
    guard let balloon = machine.memoryBalloonDevices.first as? VZVirtioTraditionalMemoryBalloonDevice else { return }
    balloon.targetVirtualMachineMemorySize = bytes
  }

  nonisolated func hostPid() async -> pid_t? {
    if let pid = cachedPid.withLock({ $0 }) { return pid }
    let pid = HostProcess.virtualMachineProcess(holding: diskPath)
    cachedPid.withLock { $0 = pid }
    return pid
  }

  // MARK: VZVirtioSocketListenerDelegate

  nonisolated func listener(
    _ listener: VZVirtioSocketListener, shouldAcceptNewConnection connection: VZVirtioSocketConnection, from socketDevice: VZVirtioSocketDevice
  ) -> Bool {
    // The framework calls its delegates on the machine's queue, which is the main queue.
    nonisolated(unsafe) let connection = connection
    return MainActor.assumeIsolated {
      guard let onEgressConnection else { return false }
      // The connection object closes its descriptor when released. Keep a duplicate that we own, and
      // close the original once the framework has finished accepting, so ours is the only one left and
      // closing it is what the guest sees.
      let fd = dup(connection.fileDescriptor)
      guard fd >= 0 else { return false }
      UnixSocket.setCloseOnExec(fd)
      accepted.append(connection)
      DispatchQueue.main.async { [weak self] in self?.closeAccepted() }
      onEgressConnection(fd)
      return true
    }
  }

  private func closeAccepted() {
    for connection in accepted { connection.close() }
    accepted.removeAll()
  }

  // MARK: VZVirtualMachineDelegate

  nonisolated func guestDidStop(_ virtualMachine: VZVirtualMachine) {
    MainActor.assumeIsolated {
      if !stoppedOnPurpose { onStop(nil) }
    }
  }

  nonisolated func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: any Error) {
    let text = error.localizedDescription
    MainActor.assumeIsolated {
      if !stoppedOnPurpose { onStop(text) }
    }
  }
}
