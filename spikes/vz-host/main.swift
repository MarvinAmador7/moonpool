// VZ spike host tool. Research only: boots a Linux guest, talks to the spike init over vsock, saves and restores state.
import Foundation
import Virtualization

func ms() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }
func log(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }
func f(_ d: Double) -> String { String(format: "%.1f", d) }

var args: [String: String] = [:]
var flags = Set<String>()
let argv = Array(CommandLine.arguments.dropFirst())
let cmd = argv.first ?? "help"
var i = 1
while i < argv.count {
  let a = argv[i]
  if a.hasPrefix("--") {
    if i + 1 < argv.count, !argv[i + 1].hasPrefix("--") { args[String(a.dropFirst(2))] = argv[i + 1]; i += 2 } else { flags.insert(String(a.dropFirst(2))); i += 1 }
  } else { i += 1 }
}
func arg(_ k: String, _ d: String? = nil) -> String { if let v = args[k] ?? d { return v }; log("missing --\(k)"); exit(2) }

func makeConfig(disk: String?, machineID: Data?, consoleLog: String) throws -> (VZVirtualMachineConfiguration, Data) {
  let cfg = VZVirtualMachineConfiguration()
  let boot = VZLinuxBootLoader(kernelURL: URL(fileURLWithPath: arg("kernel")))
  boot.initialRamdiskURL = URL(fileURLWithPath: arg("initrd"))
  boot.commandLine = arg("cmdline", "console=hvc0 quiet panic=-1")
  cfg.bootLoader = boot
  cfg.cpuCount = Int(arg("cpus", "2"))!
  cfg.memorySize = UInt64(arg("mem", "1024"))! * 1024 * 1024
  let plat = VZGenericPlatformConfiguration()
  if let machineID, let id = VZGenericMachineIdentifier(dataRepresentation: machineID) { plat.machineIdentifier = id }
  cfg.platform = plat
  FileManager.default.createFile(atPath: consoleLog, contents: nil)
  let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
  serial.attachment = VZFileHandleSerialPortAttachment(fileHandleForReading: nil, fileHandleForWriting: FileHandle(forWritingAtPath: consoleLog)!)
  cfg.serialPorts = [serial]
  cfg.socketDevices = [VZVirtioSocketDeviceConfiguration()]
  if !flags.contains("no-entropy") { cfg.entropyDevices = [VZVirtioEntropyDeviceConfiguration()] }
  if !flags.contains("no-balloon") { cfg.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()] }
  if flags.contains("nat") { let n = VZVirtioNetworkDeviceConfiguration(); n.attachment = VZNATNetworkDeviceAttachment(); cfg.networkDevices = [n] }
  if let share = args["share"] {
    let fs = VZVirtioFileSystemDeviceConfiguration(tag: "share")
    fs.share = VZSingleDirectoryShare(directory: VZSharedDirectory(url: URL(fileURLWithPath: share), readOnly: false))
    cfg.directorySharingDevices = [fs]
  }
  if let disk {
    let caching: VZDiskImageCachingMode = args["caching"] == "uncached" ? .uncached : args["caching"] == "automatic" ? .automatic : .cached
    let sync: VZDiskImageSynchronizationMode = args["sync"] == "none" ? .none : args["sync"] == "full" ? .full : .fsync
    let att = try VZDiskImageStorageDeviceAttachment(url: URL(fileURLWithPath: disk), readOnly: false, cachingMode: caching, synchronizationMode: sync)
    cfg.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: att)]
  }
  try cfg.validate()
  do { try cfg.validateSaveRestoreSupport(); log("validateSaveRestoreSupport: ok") } catch { log("validateSaveRestoreSupport: FAILED \(error)") }
  return (cfg, plat.machineIdentifier.dataRepresentation)
}

final class Conn: @unchecked Sendable {
  let c: VZVirtioSocketConnection
  var fd: Int32 { c.fileDescriptor }
  init(_ c: VZVirtioSocketConnection) { self.c = c }
}

@MainActor func connect(_ vm: VZVirtualMachine) async throws -> Conn {
  let dev = vm.socketDevices[0] as! VZVirtioSocketDevice
  return Conn(try await dev.connect(toPort: 5000))
}

func writeAll(_ fd: Int32, _ d: Data) {
  d.withUnsafeBytes { p in var off = 0; while off < p.count { let w = write(fd, p.baseAddress! + off, p.count - off); if w <= 0 { break }; off += w } }
}
func readAll(_ fd: Int32, keep: Bool = true) -> (Data, Int) {
  var out = Data(); var total = 0
  let buf = UnsafeMutableRawPointer.allocate(byteCount: 1 << 20, alignment: 16); defer { buf.deallocate() }
  while true { let r = read(fd, buf, 1 << 20); if r <= 0 { break }; total += r; if keep { out.append(buf.assumingMemoryBound(to: UInt8.self), count: r) } }
  return (out, total)
}

/// One request: connect, send a line, read to EOF.
@MainActor func req(_ vm: VZVirtualMachine, _ line: String) async throws -> String {
  let c = try await connect(vm)
  return await Task.detached { writeAll(c.fd, (line + "\n").data(using: .utf8)!); let (d, _) = readAll(c.fd); c.c.close(); return String(decoding: d, as: UTF8.self).trimmingCharacters(in: .newlines) }.value
}

@MainActor func waitReady(_ vm: VZVirtualMachine, timeout: Double = 30_000) async -> Bool {
  let t0 = ms()
  while ms() - t0 < timeout {
    if let r = try? await req(vm, "P"), r == "pong" { return true }
    try? await Task.sleep(nanoseconds: 2_000_000)
  }
  return false
}

func sh(_ s: String) -> String {
  let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh"); p.arguments = ["-c", s]
  let o = Pipe(); p.standardOutput = o; p.standardError = o; try? p.run()
  let d = o.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
  return String(decoding: d, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
}
func vmPids() -> Set<String> { Set(sh("pgrep -f com.apple.Virtualization.VirtualMachine").split(separator: "\n").map(String.init)) }
func footprint(_ pid: String) -> String { sh("footprint \(pid) 2>/dev/null | grep -E 'phys_footprint:|phys_footprint_peak' | tr -s ' ' | tr '\\n' ' '") }

extension VZVirtualMachine { var config_mem: UInt64 { UInt64(arg("mem", "1024"))! * 1024 * 1024 } }
final class Delegate: NSObject, VZVirtualMachineDelegate {
  let name: String
  init(_ n: String) { name = n }
  func guestDidStop(_ vm: VZVirtualMachine) { log("[\(name)] guestDidStop") }
  func virtualMachine(_ vm: VZVirtualMachine, didStopWithError error: Error) { log("[\(name)] didStopWithError \(error)") }
}
var delegates: [Delegate] = []

@MainActor func runBoot() async throws {
  let before = vmPids()
  let t0 = ms()
  let (cfg, id) = try makeConfig(disk: args["disk"], machineID: nil, consoleLog: arg("console", "/dev/null"))
  let vm = VZVirtualMachine(configuration: cfg)
  let d = Delegate("boot"); delegates.append(d); vm.delegate = d
  let t1 = ms()
  try await vm.start()
  let t2 = ms()
  guard await waitReady(vm) else { log("guest never answered"); exit(1) }
  let t3 = ms()
  print("boot: config=\(f(t1 - t0))ms start()=\(f(t2 - t1))ms start->first-vsock-pong=\(f(t3 - t2))ms total=\(f(t3 - t0))ms")
  let pid = vmPids().subtracting(before).first ?? "?"
  print("vm xpc pid=\(pid) idle: \(footprint(pid))")
  print("exec: " + (try await req(vm, "X uname -a; cat /proc/sys/kernel/random/boot_id; grep -E 'MemTotal|MemFree' /proc/meminfo | tr -s ' ' | tr '\\n' ' '; cat /sys/devices/system/clocksource/clocksource0/current_clocksource")))
  if let r = args["run"] { print("run: " + (try await req(vm, "X " + r))) }
  // exec round trip
  var rt: [Double] = []
  for _ in 0..<200 { let a = ms(); _ = try await req(vm, "P"); rt.append(ms() - a) }
  rt.sort(); print("vsock connect+ping round trip: p50=\(String(format: "%.2f", rt[100]))ms p95=\(String(format: "%.2f", rt[190]))ms")
  var xt: [Double] = []
  for _ in 0..<50 { let a = ms(); _ = try await req(vm, "X true"); xt.append(ms() - a) }
  xt.sort(); print("vsock exec(sh -c true) round trip: p50=\(String(format: "%.2f", xt[25]))ms p95=\(String(format: "%.2f", xt[47]))ms")
  if flags.contains("throughput") {
    let n = 1 << 30
    var c = try await connect(vm); var a = ms()
    let got = await Task.detached { writeAll(c.fd, "S \(n)\n".data(using: .utf8)!); return readAll(c.fd, keep: false).1 }.value
    print("guest->host: \(got >> 20) MiB in \(f(ms() - a))ms = \(f(Double(got >> 20) / ((ms() - a) / 1000))) MiB/s"); c.c.close()
    c = try await connect(vm); a = ms()
    let ack = await Task.detached { () -> String in
      writeAll(c.fd, "R\n".data(using: .utf8)!); let chunk = Data(count: 1 << 20); for _ in 0..<1024 { writeAll(c.fd, chunk) }
      shutdown(c.fd, SHUT_WR); return String(decoding: readAll(c.fd).0, as: UTF8.self).trimmingCharacters(in: .newlines) }.value
    print("host->guest: acked \(ack) bytes in \(f(ms() - a))ms = \(f(1024 / ((ms() - a) / 1000))) MiB/s"); c.c.close()
  }
  if let disk = args["disk"] {
    print("disk: " + (try await req(vm, "X (mount -t ext4 /dev/vda /mnt 2>/dev/null || (mke2fs -q /dev/vda && mount /dev/vda /mnt)) && dd if=/dev/urandom of=/mnt/blob bs=1M count=\(arg("blob", "64")) 2>&1 | tail -1 && sync && md5sum /mnt/blob && df -h /mnt | tail -1")))
    _ = disk
  }
  if let share = args["share"] { _ = share; print("virtiofs: " + (try await req(vm, "X mkdir -p /share && mount -t virtiofs share /share && echo hello > /share/from-guest && ls /share | head -3"))) }
  if flags.contains("balloon") {
    let mb = Int(arg("touch", "600"))!
    print("touch \(mb) MiB: " + (try await req(vm, "X dd if=/dev/zero of=/tmp/x bs=1M count=\(mb) 2>&1 | tail -1; grep -E 'MemFree|Shmem:' /proc/meminfo | tr -s ' ' | tr '\\n' ' '")))
    print("after touch: \(footprint(pid))")
    print("free: " + (try await req(vm, "X rm /tmp/x; echo 3 > /proc/sys/vm/drop_caches; grep -E 'MemFree' /proc/meminfo | tr -s ' '")))
    try await Task.sleep(nanoseconds: 5_000_000_000)
    print("5s after guest freed: \(footprint(pid))")
    let balloon = vm.memoryBalloonDevices[0] as! VZVirtioTraditionalMemoryBalloonDevice
    let target = UInt64(arg("balloon-target", "256")) ?? 256
    balloon.targetVirtualMachineMemorySize = target * 1024 * 1024
    for s in [2, 5, 10] { try await Task.sleep(nanoseconds: UInt64(s) * 1_000_000_000); print("balloon target \(target) MiB, +\(s)s: \(footprint(pid)) | guest: " + (try await req(vm, "X grep -E 'MemTotal|MemFree' /proc/meminfo | tr -s ' ' | tr '\\n' ' '"))) }
    balloon.targetVirtualMachineMemorySize = cfg.memorySize
    try await Task.sleep(nanoseconds: 2_000_000_000)
    print("balloon deflated: \(footprint(pid)) | guest: " + (try await req(vm, "X grep -E 'MemTotal|MemFree' /proc/meminfo | tr -s ' ' | tr '\\n' ' '")))
  }
  if let hold = args["hold"] { try await Task.sleep(nanoseconds: UInt64(Double(hold)! * 1e9)); print("after hold \(hold)s: \(footprint(pid))") }
  print("pre-save G: " + (try await req(vm, "G")))
  if let state = args["state"] {
    try? FileManager.default.removeItem(atPath: state)
    if flags.contains("drop-caches") { print("drop caches: " + (try await req(vm, "X sync; echo 3 > /proc/sys/vm/drop_caches; grep MemFree /proc/meminfo | tr -s ' '"))) }
    if let t = args["balloon-before-save"] { let b = vm.memoryBalloonDevices[0] as! VZVirtioTraditionalMemoryBalloonDevice; b.targetVirtualMachineMemorySize = UInt64(t)! * 1024 * 1024; try await Task.sleep(nanoseconds: 3_000_000_000); if !flags.contains("keep-inflated") { b.targetVirtualMachineMemorySize = cfg.memorySize; try await Task.sleep(nanoseconds: 1_000_000_000) }; print("ballooned to \(t) before save: \(footprint(pid))") }
    if args["disk"] != nil { print("pre-save sync: " + (try await req(vm, "X sync; echo synced"))) }
    var a = ms(); try await vm.pause(); let tp = ms() - a
    a = ms(); try await vm.saveMachineStateTo(url: URL(fileURLWithPath: state)); let tsave = ms() - a
    print("pause=\(f(tp))ms save=\(f(tsave))ms state: \(sh("stat -f 'size=%z blocks=%b' '\(state)'")) du=\(sh("du -h '\(state)' | cut -f1"))")
    try id.write(to: URL(fileURLWithPath: state + ".machineid"))
    if flags.contains("resume-after-save") { try await vm.resume(); print("resumed after save, G: " + (try await req(vm, "G"))) }
  }
  let a = ms(); try await vm.stop(); print("stop=\(f(ms() - a))ms")
}

@MainActor func runRestore() async throws {
  let state = arg("state"); let n = Int(arg("n", "1"))!
  let id = flags.contains("new-id") ? nil : try Data(contentsOf: URL(fileURLWithPath: state + ".machineid"))
  let before = vmPids()
  var vms: [VZVirtualMachine] = []
  let t0 = ms()
  // Each fork gets its own clone of the disk (APFS clonefile) and, with --copy-state, of the state file.
  var cloneMs: [Double] = []
  for k in 0..<n {
    var disk: String? = nil
    if let base = args["disk"] {
      disk = "\(base).fork\(k)"; unlink(disk!)
      let a = ms(); let r = clonefile(base, disk!, 0); cloneMs.append(ms() - a)
      if r != 0 { log("clonefile failed errno=\(errno)"); exit(1) }
    }
    let (cfg, _) = try makeConfig(disk: disk, machineID: id, consoleLog: arg("console", "/dev/null") + ".\(k)")
    let vm = VZVirtualMachine(configuration: cfg)
    let d = Delegate("fork\(k)"); delegates.append(d); vm.delegate = d
    vms.append(vm)
  }
  if !cloneMs.isEmpty { print("clonefile per disk: \(cloneMs.map { String(format: "%.2f", $0) }.joined(separator: ", ")) ms") }
  let t1 = ms()
  var restoreMs = [Double](repeating: 0, count: n), readyMs = [Double](repeating: 0, count: n)
  await withTaskGroup(of: (Int, Double, Double, String?).self) { g in
    for (k, vm) in vms.enumerated() {
      g.addTask { @MainActor in
        let a = ms()
        do {
          try await vm.restoreMachineStateFrom(url: URL(fileURLWithPath: state))
          let r = ms() - a
          try await vm.resume()
          let ok = await waitReady(vm, timeout: 10_000)
          return (k, r, ms() - a, ok ? nil : "not ready after resume")
        } catch { return (k, 0, 0, "\(error)") }
      }
    }
    for await (k, r, rd, err) in g { restoreMs[k] = r; readyMs[k] = rd; if let err { print("fork\(k): ERROR \(err)") } }
  }
  let t2 = ms()
  print("restore x\(n): setup=\(f(t1 - t0))ms wall(all ready)=\(f(t2 - t1))ms restore()=[\(restoreMs.map(f).joined(separator: ", "))] restore->pong=[\(readyMs.map(f).joined(separator: ", "))]")
  let pids = vmPids().subtracting(before)
  for p in pids.sorted() { print("fork pid \(p): \(footprint(p))") }
  for (k, vm) in vms.enumerated() where vm.state == .running {
    print("fork\(k) G#1: " + (try await req(vm, "G")) + " host_now=\(String(format: "%.3f", Date().timeIntervalSince1970))")
    print("fork\(k) boot_id/uuid: " + (try await req(vm, "X cat /proc/sys/kernel/random/boot_id /proc/sys/kernel/random/uuid | tr '\\n' ' '")))
  }
  if let work = args["work"] {
    let a = ms(); var per = [Double](repeating: 0, count: n)
    await withTaskGroup(of: (Int, Double, String).self) { g in
      for (k, vm) in vms.enumerated() where vm.state == .running { g.addTask { @MainActor in let b = ms(); let r = (try? await req(vm, "X " + work)) ?? "ERR"; return (k, ms() - b, r) } }
      for await (k, d, r) in g { per[k] = d; if k == 0 || flags.contains("verbose") { print("fork\(k) work: \(r.replacingOccurrences(of: "\n", with: " | "))") } }
    }
    print("work x\(n): wall=\(f(ms() - a))ms per=[\(per.map(f).joined(separator: ", "))] total-since-start=\(f(ms() - t0))ms")
    for p in pids.sorted() { print("after work fork pid \(p): \(footprint(p))") }
  }
  if flags.contains("reseed") {
    for (k, vm) in vms.enumerated() where vm.state == .running {
      var bytes = [UInt8](repeating: 0, count: 64); _ = SecRandomCopyBytes(kSecRandomDefault, 64, &bytes)
      let hex = bytes.map { String(format: "%02x", $0) }.joined()
      let a = ms()
      let r1 = try await req(vm, "E \(hex)"); let r2 = try await req(vm, "T \(Date().timeIntervalSince1970)")
      print("fork\(k) reseed+settime (\(f(ms() - a))ms): \(r1) \(r2) -> G#2: " + (try await req(vm, "G")))
    }
  }
  if args["disk"] != nil {
    for (k, vm) in vms.enumerated() where vm.state == .running {
      print("fork\(k) disk: " + (try await req(vm, "X md5sum /mnt/blob && echo fork\(k) > /mnt/who && dd if=/dev/urandom of=/mnt/new bs=1M count=8 2>/dev/null && sync && cat /mnt/who")))
    }
  }
  if let t = args["balloon-after"] {
    let a = ms()
    for vm in vms where vm.state == .running { (vm.memoryBalloonDevices[0] as! VZVirtioTraditionalMemoryBalloonDevice).targetVirtualMachineMemorySize = UInt64(t)! * 1024 * 1024 }
    for _ in 0..<40 { try await Task.sleep(nanoseconds: 250_000_000); let fp = pids.sorted().map { footprint($0) }.joined(separator: " | "); print("balloon->\(t)MiB +\(f(ms() - a))ms: \(fp)"); if !fp.contains("phys_footprint: 1") && !fp.contains("phys_footprint: 2") && !fp.contains("phys_footprint: 3") && !fp.contains("phys_footprint: 4") { break } }
    for vm in vms where vm.state == .running { (vm.memoryBalloonDevices[0] as! VZVirtioTraditionalMemoryBalloonDevice).targetVirtualMachineMemorySize = vm.config_mem }
    try await Task.sleep(nanoseconds: 1_000_000_000)
    for (k, vm) in vms.enumerated() where vm.state == .running { print("fork\(k) after deflate: " + (try await req(vm, "X grep -E 'MemFree' /proc/meminfo | tr -s ' '")) + " | " + pids.sorted().map { footprint($0) }.joined(separator: " | ")) }
  }
  if let hold = args["hold"] { try await Task.sleep(nanoseconds: UInt64(Double(hold)! * 1e9)); for p in pids.sorted() { print("after hold fork pid \(p): \(footprint(p))") } }
  for vm in vms where vm.state == .running || vm.state == .paused { try? await vm.stop() }
  if let base = args["disk"] { print("disk usage: " + sh("du -k '\(base)' '\(base)'.fork* | tr '\\n' ' '")) }
}

func pct(_ x: [Double], _ p: Double) -> Double { let s = x.sorted(); return s.isEmpty ? 0 : s[min(s.count - 1, Int(Double(s.count) * p))] }
func summary(_ name: String, _ x: [Double]) -> String { "\(name): p50=\(f(pct(x, 0.5)))ms p95=\(f(pct(x, 0.95)))ms min=\(f(x.min() ?? 0)) max=\(f(x.max() ?? 0)) n=\(x.count)" }

/// N disk-only forks: clone the base disk, cold-boot each, mount, run the work.
@MainActor func runBootN() async throws {
  let n = Int(arg("n", "4"))!; let base = arg("disk"); let before = vmPids(); let t0 = ms()
  var vms: [VZVirtualMachine] = []
  for k in 0..<n {
    let disk = "\(base).fork\(k)"; unlink(disk); if clonefile(base, disk, 0) != 0 { log("clonefile failed"); exit(1) }
    let (cfg, _) = try makeConfig(disk: disk, machineID: nil, consoleLog: arg("console", "/dev/null") + ".\(k)")
    vms.append(VZVirtualMachine(configuration: cfg))
  }
  let work = arg("work", "true"); var ready = [Double](repeating: 0, count: n), done = [Double](repeating: 0, count: n)
  await withTaskGroup(of: (Int, Double, Double, String).self) { g in
    for (k, vm) in vms.enumerated() { g.addTask { @MainActor in
      do { try await vm.start(); _ = await waitReady(vm); _ = try await req(vm, "X mount -t ext4 /dev/vda /mnt"); let r = ms() - t0
        let out = try await req(vm, "X " + work); return (k, r, ms() - t0, out) } catch { return (k, 0, 0, "ERROR \(error)") } } }
    for await (k, r, d, out) in g { ready[k] = r; done[k] = d; if k == 0 || out.hasPrefix("ERROR") { print("fork\(k) work: \(out.replacingOccurrences(of: "\n", with: " | "))") } }
  }
  print("bootn x\(n): ready(clone+boot+mount)=[\(ready.map(f).joined(separator: ", "))] done=[\(done.map(f).joined(separator: ", "))] wall=\(f(ms() - t0))ms")
  for p in vmPids().subtracting(before).sorted() { print("fork pid \(p): \(footprint(p))") }
  for vm in vms { try? await vm.stop() }
  print("disk usage KB: " + sh("du -k '\(base)' '\(base)'.fork* | cut -f1 | tr '\\n' ' '"))
}

/// Park/wake cycles on one VM: pause+save+stop, then restore into a new VM object, resume, handshake.
@MainActor func runCycle() async throws {
  let state = arg("state"); let cycles = Int(arg("cycles", "20"))!
  var (cfg, id) = try makeConfig(disk: args["disk"], machineID: nil, consoleLog: arg("console", "/dev/null"))
  var vm = VZVirtualMachine(configuration: cfg); try await vm.start(); _ = await waitReady(vm)
  if let t = args["touch"] { print("touch: " + (try await req(vm, "X dd if=/dev/urandom of=/tmp/x bs=1M count=\(t) 2>&1 | tail -1"))) }
  if flags.contains("hold-conn") { let c = try await connect(vm); await Task.detached { writeAll(c.fd, "H\n".data(using: .utf8)!) }.value; heldConn = c; try await Task.sleep(nanoseconds: 200_000_000) }
  var park: [Double] = [], wake: [Double] = [], sizes: [String] = []
  for c in 0..<cycles {
    var a = ms(); try await vm.pause(); try? FileManager.default.removeItem(atPath: state)
    try await vm.saveMachineStateTo(url: URL(fileURLWithPath: state)); try await vm.stop(); park.append(ms() - a)
    if c == 0 || c == cycles - 1 { sizes.append(sh("stat -f %z '\(state)'")) }
    if let gap = args["gap"] { try await Task.sleep(nanoseconds: UInt64(Double(gap)! * 1e9)) }
    a = ms(); (cfg, _) = try makeConfig(disk: args["disk"], machineID: id, consoleLog: arg("console", "/dev/null")); vm = VZVirtualMachine(configuration: cfg)
    try await vm.restoreMachineStateFrom(url: URL(fileURLWithPath: state)); try await vm.resume()
    guard await waitReady(vm, timeout: 10_000) else { print("cycle \(c): not ready"); exit(1) }
    _ = try await req(vm, "T \(Date().timeIntervalSince1970)"); wake.append(ms() - a)
    if c == 0, flags.contains("hold-conn") { try await Task.sleep(nanoseconds: 500_000_000); print("held vsock conn after restore, guest side: " + (try await req(vm, "X cat /tmp/h.log 2>/dev/null || echo still-blocked-in-read"))) }
  }
  print(summary("park(pause+save+stop)", park)); print(summary("wake(restore+resume+handshake)", wake)); print("state bytes first/last: \(sizes)")
  print("integrity: " + (try await req(vm, "X md5sum /tmp/x 2>/dev/null | cut -c1-12; uptime")))
  try await vm.stop()
}
var heldConn: Conn? = nil

/// Host-level checkpoints (sync, pause, clonefile, resume) and rollback (stop, clone back, boot, mount).
@MainActor func runTxn() async throws {
  let base = arg("disk"); let work = base + ".work"; unlink(work); _ = clonefile(base, work, 0); let steps = Int(arg("steps", "20"))!
  var (cfg, _) = try makeConfig(disk: work, machineID: nil, consoleLog: arg("console", "/dev/null"))
  var vm = VZVirtualMachine(configuration: cfg); try await vm.start(); _ = await waitReady(vm); _ = try await req(vm, "X mount -t ext4 /dev/vda /mnt")
  var ck: [Double] = [], syncMs: [Double] = []
  for k in 0..<steps {
    _ = try await req(vm, "X dd if=/dev/urandom of=/mnt/step\(k) bs=1M count=8 2>/dev/null")
    let a = ms(); _ = try await req(vm, "X sync"); syncMs.append(ms() - a)
    try await vm.pause(); unlink("\(base).ck\(k)"); _ = clonefile(work, "\(base).ck\(k)", 0); try await vm.resume(); ck.append(ms() - a)
  }
  print(summary("checkpoint(sync+pause+clonefile+resume)", ck)); print(summary("  of which guest sync", syncMs))
  var rb: [Double] = []
  for k in stride(from: steps - 2, through: max(0, steps - 11), by: -1) {
    let a = ms(); try await vm.stop(); unlink(work); _ = clonefile("\(base).ck\(k)", work, 0)
    (cfg, _) = try makeConfig(disk: work, machineID: nil, consoleLog: arg("console", "/dev/null")); vm = VZVirtualMachine(configuration: cfg)
    try await vm.start(); _ = await waitReady(vm); let out = try await req(vm, "X mount -t ext4 /dev/vda /mnt && ls /mnt | grep -c step"); rb.append(ms() - a)
    if out != "\(k + 1)" { print("rollback to ck\(k): expected \(k + 1) step files, saw \(out)") }
  }
  print(summary("rollback(stop+clone+boot+mount)", rb))
  try await vm.stop(); print("disk KB: " + sh("du -k '\(base)'* | cut -f1 | tr '\\n' ' '")); _ = sh("rm -f '\(base)'.ck* '\(work)'")
}

/// In-guest transactions with overlayfs: a checkpoint is a new upper layer, the diff is the upper directory.
@MainActor func runOvl() async throws {
  let base = arg("disk"); let work = base + ".work"; unlink(work); _ = clonefile(base, work, 0); let steps = Int(arg("steps", "20"))!
  let (cfg, _) = try makeConfig(disk: work, machineID: nil, consoleLog: arg("console", "/dev/null"))
  let vm = VZVirtualMachine(configuration: cfg); try await vm.start(); _ = await waitReady(vm)
  print("setup: " + (try await req(vm, "X mount -t ext4 /dev/vda /mnt && mkdir -p /ws /mnt/tx && ls /mnt/repo | wc -l")))
  func timed(_ c: String) async throws -> (String, Double) { let a = ms(); let r = try await req(vm, "X " + c); return (r, ms() - a) }
  var ck: [Double] = [], diff: [Double] = [], rb: [Double] = [], wk: [Double] = []; var lower = "/mnt/repo"; var last = ""
  for k in 0..<steps {
    let (r, t) = try await timed("umount /ws 2>/dev/null; mkdir -p /mnt/tx/u\(k) /mnt/tx/w\(k) && mount -t overlay overlay -o lowerdir=\(lower),upperdir=/mnt/tx/u\(k),workdir=/mnt/tx/w\(k) /ws && echo ok")
    if r != "ok" { print("checkpoint \(k) failed: \(r)"); break }
    ck.append(t)
    let (_, tw) = try await timed("cd /ws && for i in 1 2 3 4 5 6 7 8 9 10; do echo edit\(k) >> f$((\(k)*10+i)); done; rm -f f$((1000+\(k))); echo new > new\(k); mkdir -p d\(k) && echo x > d\(k)/y"); wk.append(tw)
    let (d, td) = try await timed("cd /mnt/tx/u\(k) && find . -mindepth 1 | wc -l"); diff.append(td); last = d
    if k % 4 == 3 { // roll this one back
      let (r2, t2) = try await timed("umount /ws && rm -rf /mnt/tx/u\(k) /mnt/tx/w\(k) && mkdir -p /mnt/tx/u\(k) /mnt/tx/w\(k) && mount -t overlay overlay -o lowerdir=\(lower),upperdir=/mnt/tx/u\(k),workdir=/mnt/tx/w\(k) /ws && ls /ws | grep -c new"); rb.append(t2)
      if k == 3 { print("after rollback of step 3: new* files visible = \(r2) (expect 3)") }
    }
    lower = "/mnt/tx/u\(k):" + lower
  }
  print(summary("ovl checkpoint(new upper+remount)", ck)); print(summary("ovl work(12 file ops)", wk)); print(summary("ovl diff(list upper)", diff)); print(summary("ovl rollback(drop upper+remount)", rb))
  print("last diff entries=\(last); depth reached=\(ck.count); final view: " + (try await req(vm, "X ls /ws | wc -l; cat /ws/f1 | head -2 | tr '\\n' ' '; find /mnt/tx/u2 -mindepth 1 | head -20 | tr '\\n' ' '; ls -la /mnt/tx/u2 | grep '^c' | head -2")))
  try await vm.stop(); _ = sh("rm -f '\(work)'")
}

Task { @MainActor in
  do {
    switch cmd {
    case "bootn": try await runBootN()
    case "cycle": try await runCycle()
    case "txn": try await runTxn()
    case "ovl": try await runOvl()
    case "boot": try await runBoot()
    case "restore": try await runRestore()
    default: log("usage: vzspike boot|restore --kernel K --initrd I [--disk D] [--state S] ...")
    }
  } catch { log("ERROR: \(error)"); exit(1) }
  exit(0)
}
dispatchMain()
