# Guest kernel

Linux 6.18.56 for arm64, built as one uncompressed `Image` with no modules. It replaces the Kata
kernel of the same version, which has no btrfs.

```sh
scripts/build-kernel.sh <out-dir>     # writes Image, config, build.log
```

The build needs Docker and nothing else, takes about 5 minutes at 4 CPUs from nothing (166 s of that compiling), and
keeps its tree in the Docker volume `mp-kernel-build` (2.0 GB; `docker volume rm mp-kernel-build`).
Install the result as `kernel/<version>/Image` next to an `initramfs.cpio` from
`scripts/build-guest.sh`.

| File | What |
|---|---|
| `config-apple-arm64.base` | Apple containerization's `kernel/config-arm64` (Apache-2.0), unchanged |
| `moonpool.fragment` | Our changes to it: what the guest needs, what is switched off, and why |
| `config-6.18.56-moonpool` | The resolved config of the last build, for review and for the release (SPEC §8, GPL) |
| `bootconfig` | Kernel parameters built into the Image |
| `initramfs.list` | The built-in initramfs: `/dev/console` and `/dev/null` |

To change the config, edit `moonpool.fragment`, build, and copy `<out-dir>/config` over
`config-6.18.56-moonpool`; the build says when the two differ. It refuses a config that lacks
something on the script's `NEED` list or has something on its `REFUSE` list. Pinned: the source
tarball's SHA-256, the build image's digest, and the timestamp in the version string. The Image is
not byte-for-byte reproducible beyond that (not checked).

## What is in it

- Filesystems: btrfs, ext4, overlayfs, tmpfs, FUSE. btrfs needs nothing selected beyond itself
  for snapshots, reflink and the tree-search ioctls.
- inotify and fanotify (with permission events).
- cgroup v2 with the freezer, memory, io, pids, cpu and cpuset controllers; all namespaces.
- Virtualization.framework's devices: virtio over PCI (block, console, balloon, rng, vsock, net), a
  generic ECAM host bridge, GICv3, PSCI, the PL031 clock. virtio-mmio is built in too.
- Loopback IPv4 and IPv6, unix sockets, vsock. seccomp, io_uring, BPF, user namespaces.
- `/proc/config.gz`.

## What is not, on purpose

- No `loop` and no `ram` block devices, no device-mapper, md, SCSI or NVMe: the only block driver
  is virtio-blk (escape suite hardening, SPEC §11 spike 4).
- No XFS, no virtiofs (shared folders are dropped in v1), no network filesystems, FAT, ISO, squashfs
  or EROFS.
- No netfilter, bridge, veth, tun, VLAN, tunnels, traffic control or IPsec. A guest that runs
  containers of its own, or the transparent egress mode of SPEC §5.2 (nftables redirect), needs some
  of these back.
- No ACPI, EFI, KVM, USB, sound, DRM, framebuffer, VT, input, I2C, GPIO, thermal, watchdog, cpufreq,
  cpuidle, suspend or hibernation, memory hotplug, NUMA, kexec. The guest boots from a device tree,
  and park and wake are done by the host.
- No debugfs, dynamic debug, audit or self-tests.

## Boot time

Measured with `initcall_debug` on the command line (16 GB Mac, loaded; rough) [T]:

- **btrfs's RAID6 benchmark** (`CONFIG_RAID6_PQ_BENCHMARK`) is off. btrfs selects `RAID6_PQ`, and
  its boot-time benchmark runs each algorithm for 16 ticks. That is most of the 0.7 s the spike's
  kernel took.
- **The five virtio-pci probes take 5-9 ms each on Virtualization.framework, on any kernel**: 37 ms
  of the 50 ms this kernel needs to reach `/init` when they run one after the other, and 41 ms of
  the Kata kernel's 72 ms. `bootconfig` sets `driver_async_probe=virtio-pci`, which runs them in
  parallel: `/init` starts 17-25 ms after the kernel does.
- **RCU grace periods after boot.** The kernel expedites them until `/init` starts and then stops.
  The agent's first mount of the root disk then waits for several, 4-12 ms each: 20-90 ms on ext4
  and about 20 ms on btrfs, on the Kata kernel as well. `bootconfig` sets
  `rcupdate.rcu_expedited=1`, which keeps them expedited: the mount takes 5-15 ms on ext4 and 2 ms
  on btrfs. The cost is an
  IPI to every vCPU per synchronous grace period. Its effect on running workloads has not been
  measured; `rcupdate.rcu_expedited=0` on the command line, or writing 0 to
  `/sys/kernel/rcu_expedited` after boot, turns it off.
- Everything else left in the kernel adds up to under 8 ms before the first PCI probe.

Guest boot time as the agent reports it (`bootMs`: kernel start to listening on vsock), the ext4
`node22-workload` template, 2 vCPUs, 2 GiB, 10 boots each, alternating, same initramfs [T, rough]:

| Kernel | min | median | max |
|---|---|---|---|
| Kata 6.18.56 | 87 | 93 | 218 |
| this one | 25 | 34 | 147 |

On the btrfs template this kernel took 23-32 ms at 2 vCPUs. Not measured on the benchmark host.

Parameters in `bootconfig` come before the command line the helper passes, so the command line
overrides them.

### Why the built-in initramfs has /dev/null

With parallel probes the virtio console may register after the kernel has tried to open
`/dev/console` for init ("Warning: unable to open an initial console"), and init then starts with
descriptors 0 to 2 closed. Rust's runtime opens `/dev/null` on closed standard descriptors before
`main` and aborts when it cannot, which as PID 1 is a kernel panic: without the node, 5 of 9 boots
of a test VM panicked and restarted. With it, 0 of 36 did (1, 2, 4 and 8 vCPUs). The agent opens
the console itself once it has mounted devtmpfs, by which time every probe has finished (the
kernel waits for them before it starts init).
