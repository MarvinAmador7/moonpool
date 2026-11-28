import Foundation
import MoonpoolTestSupport
import Testing
import Virtualization

@testable import Moonpool

@Suite struct StoreTests {
  @Test func `a home that is not on APFS is refused`() {
    #expect(throws: MoonpoolError.self) { try Store.requireAPFS(URL(fileURLWithPath: "/dev")) }
    do { try Store.requireAPFS(URL(fileURLWithPath: "/dev")) } catch let error as MoonpoolError {
      #expect(error.code == .unsupported)
    } catch { Issue.record("\(error)") }
  }

  @Test func `the home is private and laid out as the spec says`() async throws {
    let sandbox = try await Sandbox()
    let vm = try await sandbox.makeVM("alpha")
    func mode(_ path: String) -> mode_t {
      var info = stat()
      stat(sandbox.home.appendingPathComponent(path).path, &info)
      return info.st_mode & 0o777
    }
    #expect(mode("") == 0o700 && mode("run") == 0o700 && mode("vms/\(vm.id)") == 0o700)
    #expect(mode("ledger.json") == 0o600 && mode("vms/\(vm.id)/disk.img") == 0o600)
    #expect(mode("templates/base/disk.img") == 0o400)
    for path in ["kernel/6.18.56/Image", "templates/base/meta.json", "vms/\(vm.id)/meta.json"] {
      #expect(FileManager.default.fileExists(atPath: sandbox.home.appendingPathComponent(path).path), "\(path)")
    }
  }

  @Test(arguments: ["", "..", "a/b", "../x", "A", "a b", ".hidden", "-x", String(repeating: "a", count: 64), "a..b", "a\u{0}b", "é"])
  func `names that could leave their directory are refused`(name: String) async throws {
    let sandbox = try await Sandbox()
    await expectError(.invalid) { _ = try await sandbox.makeVM(name) }
    await expectError(.invalid) { try await sandbox.pool.createTemplate(name, from: .disk(sandbox.home.appendingPathComponent("seed.img"))) }
    await expectError(.invalid) { _ = try await sandbox.makeVM("ok").checkpoint(name) }
  }

  @Test func `a VM's disk is a clone of its template`() async throws {
    let sandbox = try await Sandbox()
    let vm = try await sandbox.makeVM("alpha")
    let info = try await vm.info
    #expect(info.state == .stopped && info.template == "base" && info.kernel == "6.18.56" && info.memory.max == .mib(512))
    let stats = try await vm.stats()
    #expect(stats.diskLogicalBytes == 8 << 20 && stats.hostFootprintBytes == nil)
    let disk = try Data(contentsOf: sandbox.home.appendingPathComponent("vms/\(vm.id)/disk.img"))
    #expect(disk.prefix(18) == Data("moonpool test disk".utf8))
  }

  @Test func `templates are listed, unique and deletable`() async throws {
    let sandbox = try await Sandbox()
    #expect(await sandbox.pool.templates().map(\.name) == ["base"])
    await expectError(.invalid) { try await sandbox.pool.createTemplate("base", from: .disk(sandbox.home.appendingPathComponent("seed.img"))) }
    await expectError(.notFound) { try await sandbox.pool.createTemplate("other", from: .disk(URL(fileURLWithPath: "/nonexistent.img"))) }
    await expectError(.unsupported) { try await sandbox.pool.createTemplate("oci", from: .ociRef("alpine")) }
    await expectError(.notFound) { _ = try await sandbox.pool.create(VMSpec(name: "x", source: .template("missing"))) }
    let link = sandbox.home.appendingPathComponent("link.img")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: sandbox.home.appendingPathComponent("seed.img"))
    await expectError(.invalid) { try await sandbox.pool.createTemplate("via-link", from: .disk(link)) }
    let vm = try await sandbox.makeVM("alpha")
    let made = try await sandbox.pool.createTemplate("from-vm", from: .vm(vm.id))
    #expect(made.source == "vm:\(vm.id)" && made.diskBytes == 8 << 20)
    try await sandbox.pool.deleteTemplate("from-vm")
    try await sandbox.pool.deleteTemplate("from-vm")
    #expect(await sandbox.pool.templates().map(\.name) == ["base"])
  }

  @Test func `the same idemKey returns the same VM, across a restart too`() async throws {
    let sandbox = try await Sandbox()
    let first = try await sandbox.pool.createTimed(VMSpec(name: "alpha", source: .template("base"), cpus: 1, idemKey: "k1"))
    let second = try await sandbox.pool.createTimed(VMSpec(name: "alpha", source: .template("base"), cpus: 1, idemKey: "k1"))
    #expect(first.created && !second.created && first.vm.id == second.vm.id)
    #expect(await sandbox.pool.list().count == 1)
    let reopened = try Moonpool(home: sandbox.home, options: .init(), machineFactory: sandbox.hypervisor.factory, transport: nil)
    let third = try await reopened.createTimed(VMSpec(name: "alpha", source: .template("base"), cpus: 1, idemKey: "k1"))
    #expect(!third.created && third.vm.id == first.vm.id)
    let other = try await reopened.createTimed(VMSpec(name: "alpha", source: .template("base"), cpus: 1, idemKey: "k2"))
    #expect(other.created && other.vm.id != first.vm.id)
  }

  @Test func `specs outside the limits are refused`() async throws {
    let sandbox = try await Sandbox()
    let pool = sandbox.pool
    await expectError(.invalid) { _ = try await pool.create(VMSpec(name: "x", source: .template("base"), cpus: 0)) }
    await expectError(.invalid) { _ = try await pool.create(VMSpec(name: "x", source: .template("base"), cpus: 4096)) }
    await expectError(.invalid) { _ = try await pool.create(VMSpec(name: "x", source: .template("base"), memory: Memory(max: .mib(16)))) }
    await expectError(.invalid) {
      _ = try await pool.create(VMSpec(name: "x", source: .template("base"), memory: Memory(max: .mib(256), floor: .mib(512))))
    }
    await expectError(.invalid) {
      _ = try await pool.create(VMSpec(name: "x", source: .template("base"), egress: EgressPolicy(rules: [EgressRule(name: "x", upstream: "http://example.com", paths: ["/"])])))
    }
    await expectError(.invalid) { _ = try await pool.create(VMSpec(name: "x", source: .template("base"), idemKey: String(repeating: "k", count: 200))) }
    await expectError(.notFound) { _ = try await pool.create(VMSpec(name: "x", source: .template("base"), kernel: "9.9")) }
    #expect(await pool.list().isEmpty)
  }

  @Test func `labels filter the list, and gc removes VMs past their deleteAt`() async throws {
    let sandbox = try await Sandbox()
    let pool = sandbox.pool
    let kept = try await pool.create(VMSpec(name: "kept", source: .template("base"), cpus: 1, labels: ["run": "a"]))
    let doomed = try await pool.create(VMSpec(name: "doomed", source: .template("base"), cpus: 1, labels: ["run": "b"], deleteAfter: .seconds(60)))
    #expect(await pool.list(labels: ["run": "b"]).map(\.id) == [doomed.id.rawValue])
    #expect(await pool.gc().isEmpty)
    #expect(await pool.gc(now: Date().addingTimeInterval(120)) == [doomed.id])
    #expect(await pool.list().map(\.id) == [kept.id.rawValue])
    #expect(!FileManager.default.fileExists(atPath: sandbox.home.appendingPathComponent("vms/\(doomed.id)").path))
    let extended = try await kept.extendTTL(30)
    #expect(extended.deleteAt != nil)
    #expect(try await kept.extendTTL(nil).deleteAt == nil)
    #expect(throws: MoonpoolError.self) { try pool.vm(doomed.id) }
  }

  @Test func `the newest kernel is the default and a bundle can name its agent`() async throws {
    let sandbox = try await Sandbox()
    let store = try Store(home: sandbox.home, options: .init())
    for version in ["6.18.9", "6.2.0"] {
      let directory = sandbox.home.appendingPathComponent("kernel/\(version)")
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try Data().write(to: directory.appendingPathComponent("Image"))
      try Data().write(to: directory.appendingPathComponent("initramfs.cpio"))
    }
    try Data(#"{"agent":"spike-line","cmdline":"console=hvc0"}"#.utf8).write(to: sandbox.home.appendingPathComponent("kernel/6.2.0/meta.json"))
    #expect(store.kernelVersions() == ["6.2.0", "6.18.9", "6.18.56"])
    let newest = try store.kernel(nil)
    #expect(newest.version == "6.18.56" && newest.agent == .moonpool && newest.port == 1)
    let spike = try store.kernel("6.2.0")
    #expect(spike.agent == .spikeLine && spike.port == 5000 && spike.cmdline == "console=hvc0")
    #expect(throws: MoonpoolError.self) { try store.kernel("../6.2.0") }
  }

  @Test @MainActor func `the device list is exact and the audit refuses anything more`() throws {
    let directory = Sandbox.scratch().appendingPathComponent("mp-devices-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let disk = directory.appendingPathComponent("disk.img")
    try Sandbox.sparseFile(disk, size: 1 << 20)
    let config = MachineConfig(
      kernel: directory.appendingPathComponent("Image"), initramfs: directory.appendingPathComponent("initramfs.cpio"),
      cmdline: "console=hvc0", cpus: 1, memoryBytes: 512 << 20, disk: disk, consoleLog: directory.appendingPathComponent("console.log"),
      consoleLogCap: 1 << 20, machineIdentifier: nil, onStop: { _ in })
    FileManager.default.createFile(atPath: config.consoleLog.path, contents: nil)
    let console = try FileHandle(forWritingTo: config.consoleLog)
    let (configuration, identifier) = try DeviceList.configuration(config, console: console)
    #expect(!identifier.isEmpty)
    #expect(configuration.storageDevices.count == 1 && configuration.socketDevices.count == 1)
    #expect(configuration.entropyDevices.count == 1 && configuration.memoryBalloonDevices.count == 1)
    #expect(configuration.serialPorts.count == 1)
    #expect(configuration.networkDevices.isEmpty && configuration.directorySharingDevices.isEmpty)
    try DeviceList.audit(configuration)

    let network = VZVirtioNetworkDeviceConfiguration()
    network.attachment = VZNATNetworkDeviceAttachment()
    configuration.networkDevices = [network]
    #expect(throws: MoonpoolError.self) { try DeviceList.audit(configuration) }
    configuration.networkDevices = []

    let share = VZVirtioFileSystemDeviceConfiguration(tag: "share")
    share.share = VZSingleDirectoryShare(directory: VZSharedDirectory(url: directory, readOnly: true))
    configuration.directorySharingDevices = [share]
    #expect(throws: MoonpoolError.self) { try DeviceList.audit(configuration) }
    configuration.directorySharingDevices = []

    configuration.storageDevices.append(configuration.storageDevices[0])
    #expect(throws: MoonpoolError.self) { try DeviceList.audit(configuration) }
    configuration.storageDevices.removeLast()

    configuration.entropyDevices = []
    #expect(throws: MoonpoolError.self) { try DeviceList.audit(configuration) }
  }
}
