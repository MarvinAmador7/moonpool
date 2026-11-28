import Foundation

/// Facts about host processes, through libproc. No private API and no subprocess.
enum HostProcess {
  /// `phys_footprint` of a process: what Activity Monitor calls its memory.
  static func physFootprint(pid: pid_t) -> UInt64? {
    var info = rusage_info_v4()
    let result = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
    }
    return result == 0 ? info.ri_phys_footprint : nil
  }

  /// The `com.apple.Virtualization.VirtualMachine` process that has `path` open.
  ///
  /// Virtualization.framework does not say which XPC process runs a VM. Each VM has its own disk image, and
  /// the process serving the VM holds it open, so the image identifies the process.
  static func virtualMachineProcess(holding path: String) -> pid_t? {
    var target = stat()
    guard stat(path, &target) == 0 else { return nil }
    var pids = [pid_t](repeating: 0, count: 16384)
    let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
    guard count > 0 else { return nil }
    var pathBuffer = [CChar](repeating: 0, count: 4096)
    for pid in pids.prefix(count) where pid > 0 {
      guard proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count)) > 0 else { continue }
      let executable = pathBuffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
      guard executable.hasSuffix("/com.apple.Virtualization.VirtualMachine") else { continue }
      if holds(pid: pid, device: target.st_dev, inode: target.st_ino) { return pid }
    }
    return nil
  }

  private static func holds(pid: pid_t, device: dev_t, inode: ino_t) -> Bool {
    let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
    guard size > 0 else { return false }
    var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / MemoryLayout<proc_fdinfo>.size + 16)
    let got = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &descriptors, Int32(descriptors.count * MemoryLayout<proc_fdinfo>.size))
    guard got > 0 else { return false }
    for descriptor in descriptors.prefix(Int(got) / MemoryLayout<proc_fdinfo>.size)
    where descriptor.proc_fdtype == PROX_FDTYPE_VNODE {
      var info = vnode_fdinfowithpath()
      let filled = proc_pidfdinfo(
        pid, descriptor.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, Int32(MemoryLayout<vnode_fdinfowithpath>.size))
      guard filled > 0 else { continue }
      let status = info.pvip.vip_vi.vi_stat
      if status.vst_dev == UInt32(bitPattern: device) && status.vst_ino == inode { return true }
    }
    return false
  }

  /// Logical and allocated size of a file.
  static func fileSizes(_ url: URL) -> (logical: UInt64, allocated: UInt64)? {
    var info = stat()
    guard stat(url.path, &info) == 0 else { return nil }
    return (UInt64(info.st_size), UInt64(info.st_blocks) * 512)
  }

  /// Bytes of a file that no other file shares (APFS clones share blocks until one side writes).
  /// `st_blocks` counts shared blocks in every clone; this is what deleting the file would free.
  static func privateBytes(_ url: URL) -> UInt64? {
    var list = attrlist()
    list.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
    list.forkattr = attrgroup_t(ATTR_CMNEXT_PRIVATESIZE)
    // The reply is a 4-byte length followed by an off_t, unaligned.
    var buffer = [UInt8](repeating: 0, count: 16)
    guard getattrlist(url.path, &list, &buffer, buffer.count, UInt32(FSOPT_ATTR_CMN_EXTENDED)) == 0 else { return nil }
    let size = buffer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: Int64.self) }
    return size >= 0 ? UInt64(size) : nil
  }
}
