# Spike: a VMM of our own on Hypervisor.framework (2026-11-28)

What would replacing Virtualization.framework (VZ) with our own VMM on Hypervisor.framework (HVF) buy?
Three experiments: a bare HVF memory micro-benchmark, Moonpool's real kernel, agent and workload disk
on libkrun's HVF backend, and a park / lazy wake of guest RAM patched into libkrun.

Tags: **[T mini]** measured on the benchmark host (M4 Pro, 24 GB, macOS 26.6.2, quiet), **[T]** measured
on the 16 GB M1 Pro under heavy load (macOS 27.0.1; rough), **[S]** read in source or docs (file given),
**[I]** inferred. Numbers are median (min–max).

## Result, 4 vCPUs / 4 GiB, react-admin typecheck, `init_on_free=1` [T mini]

Same kernel, initramfs, disk template and command line on both sides. VZ column: `results/vz-mini.json`
(5 cycles). HVF column: `results/hvf-mini.json`, `results/hvf-mini-park.json` (5 cycles, sparse park).

| | VZ (moonpoold) | libkrun on HVF + patch |
|---|---|---|
| Start to agent hello | 492 ms (489–510) | 372 ms (363–850); **79–87 ms without `init_on_free=1`** |
| Exec of `true`, round trip | 1.0 ms in the helper (0.85–1.0) | 0.78 ms from a Python client (0.76–0.79) |
| Typecheck cold / warm | 2,368 / 2,022 ms (2,000–2,053) | 2,301 / 1,941 ms (1,923–2,007) |
| `dd` 1 GiB direct, 1 MiB blocks | 101 ms | 99 ms |
| `dd` 256 MiB direct, 4 KiB blocks | 2,028 ms (32k IOPS) | 1,617 ms (41k IOPS) |
| `dd` write 512 MiB + fsync | 430 ms | 451 ms |
| `find node_modules` (135,484) cold / warm | 171 / 58 ms | 147 / 54 ms |
| Idle host footprint | 4,324 MB | 4,338 MB; **227 MB without `init_on_free=1`** |
| Park | 848 ms (841–870) | 648 ms (555–672): scan + write 406, fsync 242 |
| State on disk | 92 MB | 515 MB (401–579), 291 MB of pages, not compressed |
| Wake | 411 ms (409–417) | **39 ms (38–41)**: `hv_vm_unmap` 16, `mmap` 23, `hv_vm_map` 0.01 |
| Wake to first `true` answered | 424 ms (423–431) | **47 ms (46–51)** |
| First typecheck after wake vs warm | 2,062 vs 2,041 ms: +4 ms (0–56) | 2,471 vs 1,977 ms: **+522 ms (262–647)** |
| Wake + first typecheck | 2,473 ms | 2,510 ms |
| Footprint right after wake | 4,414 MB | **23 MB** (29 MB resident) |
| Footprint after that typecheck | 5,001 MB | **552 MB** (631 MB resident) |

Variants of the HVF park [T mini] (3 cycles each):

| | park | wake | first `true` | first typecheck penalty |
|---|---|---|---|---|
| Write all 4 GiB (no zero skipping) | 3,104 ms (1,755–6,848) | 43 ms | 92 ms | +1,447 ms (only 27% of the file was still in the page cache) |
| Sparse, written with `F_NOCACHE` (0% in cache: the cold case) | 525 ms | 38 ms | 102 ms | +722 ms (710–724) |
| Sparse, wake with `MAP_SHARED` | 574 ms | 40 ms | 7 ms | +403 ms; footprint stays 23 MB (pages are the file's) |
| Sparse, holes mapped anonymous (`anonholes`) | 638 ms | 113 ms (495 extents) | 6 ms | +404 ms (225–682): no gain |
| Second park of a VM that runs on a file mapping | 1,046 ms (844–1,079) | 10–18 ms | 4 ms | about +250 ms |

What this says:

- **Lazy wake works and is 10× faster to the first exec** (47 vs 424 ms), and a woken VM costs 23 MB
  until it does something, against all 4.4 GB under VZ.
- **The time is not saved, it is moved.** The first typecheck pays +0.26 to +0.65 s in faults, so wake +
  first typecheck is the same 2.5 s on both. A short exec after a wake wins; a heavy one breaks even.
  Phase 0 predicts about 60–110 ms for the ~630 MB the typecheck touches (0.9–1.8 µs per 16 KiB page),
  so 4 vCPUs faulting at once cost several times the single-vCPU figure. Why is not established [I].
- **Running speed is the same.** Typecheck, disk and exec are within noise of VZ; the 4 KiB direct
  read is 25% faster. HVF's lack of ioeventfd does not show on this workload.
- **`init_on_free=1` is expensive under a lazy VMM**: the kernel zeroes all RAM at boot, which costs
  290 ms of faults and makes all 4 GiB resident. VZ shows the same footprint (4,324 MB idle).
- **libkrun's balloon cannot give memory back with `init_on_free=1`**: footprint stayed 4,497 MB in
  both reporting modes. Without it, `replace` mode took 1,005 MB down to 676–828 MB after
  `drop_caches`. Linux turns free page reporting off when pages are initialised on free and the device
  does not offer `VIRTIO_BALLOON_F_PAGE_POISON`, and libkrun does not offer it
  (`src/devices/src/virtio/balloon/mod.rs` lists only STATS_VQ, FREE_PAGE_HINT, REPORTING [S]; the
  kernel side is from memory of `drivers/virtio/virtio_balloon.c`, not re-read [I]).

### The race: a park needs quiet devices [T mini]

libkrun's pause stops the vCPUs only. Its device threads keep running, and what they write into guest
RAM after the copy is lost. Parking right after an exec hung the guest within 1–5 cycles, three runs
out of three, each with `vmw_vsock_virtio_transport virtio2: tx:id 0 is not a head!` on the console
(`results/hvf-mini-race-console.log`, `stress` in `results/hvf-mini-park.json`). With 50 ms or 300 ms
of quiet before the park, 40 of 40 cycles passed with a checksum check. Every number above was taken
with 300 ms of quiet, outside the timed span. A real implementation must stop or drain every device
worker before it copies RAM.

Two more things found on the way:

- Parking into the file that is mapped under the guest truncates pages the guest has not touched. The
  patch refuses it.
- `phys_footprint` doubles while the VMM reads guest RAM (4,496 → 8,611 MB during a park; phase 0
  shows the same after `write` of all RAM). Probably pages counted once per pmap [I]. It goes away at
  the wake, but a park of a big VM could trip memory pressure.

## Phase 0: bare HVF [T mini]

`phase0/hvfbench.c`, one vCPU, a 9-instruction guest touching one byte per 16 KiB page. 5 runs per
cell. Full table: `results/phase0-mini.md`; raw: `results/phase0-mini.jsonl`. Host pages are 16 KiB.

| Question | Answer |
|---|---|
| `hv_vm_map` of RAM | 2–22 µs at 1, 4 and 8 GiB, any backing: it maps nothing eagerly |
| `mmap` of the backing | anonymous 2–10 µs; `MAP_SHARED` file 20 µs; `MAP_PRIVATE` file 3.8 ms per cached GiB (11.4 ms at 4 GiB); `clonefile` 1.9 ms |
| First touch, anonymous | 1.07 µs per page: 70 ms per GiB |
| First touch, file in page cache, read | 0.87–0.98 µs per page: 60 ms per GiB. At 4 GiB touched in full: 2.1 µs, plus 1.1 µs on a second pass |
| First touch, `MAP_PRIVATE` file, write (copy) | 1.75 µs per page: 115 ms per GiB |
| First touch, `MAP_SHARED` file, write | 0.9 µs per page |
| A clone nobody has read | 0% in cache, 22–28 µs per page (disk). The page cache is per file: clones of a warm file start cold |
| Footprint | Only touched pages. File pages read: resident, but not in `phys_footprint` (2 MB after reading 4 GiB). Written `MAP_PRIVATE` pages: in the footprint |
| Persist, `msync` of `MAP_SHARED` | 64 MB: 48–125 ms; 512 MB: 205–367 ms; 2 GiB: 2.1 s |
| Persist, write all RAM | 1 GiB: 436 ms; 4 GiB: 1,684 ms (1,500–8,114), and all of it becomes resident |
| Dirty tracking with `hv_vm_protect` | protect 4 GiB: 2 µs; each write fault through the VMM: 2.2 µs per page (2.1–3.0); re-arm after 512 MB: 0.6–0.9 ms; writing 512 MB of tracked pages: 200–250 ms |
| `madvise(MADV_FREE / FREE_REUSABLE / DONTNEED)` | Returns nothing: footprint stays 514 MB and the data is still there |
| `hv_vm_unmap` + `mmap(MAP_FIXED)` + `hv_vm_map` | Returns everything: 514 → 2 MB in 2.5 ms, also for a part of the mapping. This is the balloon primitive, and libkrun's `Replace` mode already uses it |
| Host touches pages first | No help: the guest still pays 0.9–1.0 µs per page for the stage-2 fault |
| One file, 4 processes | Same file `MAP_PRIVATE`: each reads 512 MB at 1.25 µs per page, footprint 2 MB each. Cold clones: 30 µs per page |

HVF refuses [T, macOS 27; `phase0/hvfprobe.c`]: `hv_vm_create` without the entitlement (`HV_DENIED`),
a second VM in one process (`HV_BUSY`), an IPA or size that is not a multiple of 16 KiB
(`HV_BAD_ARGUMENT`), mapping over a mapped range (`HV_ERROR`). It accepts protecting one 16 KiB page
and unmapping the middle of a mapping. Default IPA size 36 bits, maximum 40.

On macOS 27 the first write to an anonymous page took two passes to settle; on 26.6.2 one [T].

## Phase 1: what it took

- libkrun `0fe2a58` (2.0-dev) builds with `cargo build -p libkrun --features blk`: no Homebrew, no lld,
  no Linux sysroot. Those are only for libkrun's own guest init, which we do not use [T, T mini].
- The API is no longer `krun_set_kernel`: it is `Payload::load_external(kernel, KernelFormat::Raw,
  initrd, cmdline)` and a `VmmBuilder` (`docs/vm-lifecycle.md`, `include/libkrun.h` [S]). `mpkrun` uses
  the Rust API directly.
- The Kata 6.18.56 Image booted unchanged: it has virtio-mmio, and console, blk, vsock and rng came up
  as `virtio0..3` [T].
- vsock: `VsockDevice::add_unix_port(1, path, listen = true)` makes libkrun listen on a unix socket
  and connect to guest port 1 as CID 2, which the agent accepts [T]. The path must fit `sun_path`
  (104 bytes); libkrun makes relative paths absolute.
- Ad-hoc signing with `com.apple.security.hypervisor` is enough [T, T mini].

## What libkrun lacks for us

- **Snapshot / restore: nothing** [S: no save or restore code under `src/`]. The patch here keeps
  vCPU, GIC and device state in the process. A real one needs vCPU registers, the in-kernel GIC
  (`hv_gic_state_*` exist in `src/hvf/src/bindings.rs` but are unused [S]), the vtimer, and every
  device's queue state, plus the quiescing above.
- **vsock across a restore**: the muxer's connections are host file descriptors
  (`src/devices/src/virtio/vsock/`), so open connections would reset as on VZ [I]. Across the
  in-process park they survive [T mini].
- **Balloon**: free page reporting only, no host-set target, and off with `init_on_free=1` (above).
- **One VM per process** is HVF's rule, so each VM is a process of ours [T].
- **Pause** exists (`VmmHandle::pause/resume`) and holds the guest clock [S, T]. Shutdown from the host
  needs `shutdown_support` (PL061); the agent's own `shutdown` powers off through PSCI [T].
- No lock file for `mpkrun`'s dependencies upstream; `mpkrun/Cargo.lock` pins what was measured.

## Work to reach what VZ gives today (estimate, not measured)

1. Device quiescing and state save / load for console, blk, vsock, rng, balloon: 2–3 weeks.
2. vCPU + GIC + timer state across processes, with a compatibility check: 1–2 weeks.
3. State file format: sparse, compressed (VZ's 92 MB against our 515 MB), checksummed, with dirty
   tracking for a second park: 1–2 weeks.
4. Balloon that works with `init_on_free=1` (offer PAGE_POISON) and takes a target: 3–5 days.
5. Swift side: a helper process per VM, the `Machine` protocol on top of it, signing: 1–2 weeks.
6. Escape and fuzz suite against the device model we now own: 2 weeks, then ongoing.

About 8–12 weeks for one person, and a permanent duty to track libkrun or own the fork.

## Attack surface

Under VZ the device models run in Apple's XPC service, outside our process. With libkrun they run in
ours, in Rust, parsing guest-controlled virtqueues: for our device set that is console (2.0k lines),
blk (1.6k), vsock (13.5k, most of it TSI, which we do not enable), rng (0.3k), balloon (1.9k), the
virtio-mmio transport and queue code, the PL011/PL031/PL061 models and the FDT builder [S: line counts
of `src/devices/src/virtio/*`]. The GIC is Apple's in-kernel one on macOS 15+ (`hvfgicv3.rs` [S]). A
bug there is code execution as the user, with the hypervisor entitlement, so the process needs its
own sandbox profile. A state file becomes input to our parser as well.

## Reproduce

```sh
# toolchain: cargo (stable, aarch64-apple-darwin) and clang on PATH; no sudo
spike/vmm/build.sh <work>                      # clones libkrun 0fe2a58, applies the patch, builds, signs
python3 spike/vmm/phase0/run.py <work>/bin/hvfbench <work>/p0 out.jsonl --reps 5
python3 spike/vmm/phase0/summarize.py out.jsonl
python3 spike/vmm/bench.py --bin <work>/bin/mpkrun --kernel Image --initrd initramfs.cpio \
    --disk node22-workload/disk.img --work <short dir on APFS> --out hvf.json --reps 5
MP=<bin>/mp MOONPOOL_HOME=<home> PYTHONPATH=bench python3 spike/vmm/vzbase.py vz.json 5
```

`bench.py --only` picks sections: `boot,workload,idle,park,parkfull,parkcold,parkshared,parkanon,parkanoncold,stress`.
By hand: `mpkrun --kernel … --initrd … --disk clone.img --sock a.sock --ctl c.sock`, then
`mpclient.py a.sock exec -- /bin/true`, and `park FILE sparse` / `wake FILE` as one line to `c.sock`.

## Files

- `phase0/`: `hvfbench.c`, `hvfprobe.c`, `run.py`, `summarize.py`, entitlements.
- `libkrun-park-wake.patch`: against containers/libkrun `0fe2a5834879030d210037670c903d7383248207`.
- `mpkrun/`: the host program. `mpclient.py`: the agent protocol client. `bench.py`, `vzbase.py`.
- `results/`: `phase0-mini.*`, `hvf-mini.*` (boot, workload, idle memory, and the run that hit the
  race), `hvf-mini-park.*` (park variants, stress), `hvf-mini-parkanon.*`, `vz-mini.*`,
  `hvf-mini-stress-samefile.log` (an earlier stress loop that parked into the mapped file; not used),
  and two `*-local-*` smoke files from the loaded Mac [T].

Not done: state across processes, compression, incremental park, 8 GiB guests in phases 1–2, more
than one VM at a time, and an explanation of the multi-vCPU fault cost.
