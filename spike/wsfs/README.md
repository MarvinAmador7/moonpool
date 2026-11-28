# wsfs spike: a workspace that keeps one mount

Question: can the transactional workspace (`begin`, `diff`, `rollback`, `commit`, `branch`) be a flat,
long-lived tree whose undo is ordinary file operations in place, so file watchers and hard links keep
working, and what should supply the pre-images and the change detection?

Raw output of every run is in `results/mini/` (benchmark host, quiet) and `results/local-16gb-mac/`
(loaded, rough). A summary is at the end of this file.

## What is here

| Path | What |
|---|---|
| `proto/wsa.py` | Candidate A: btrfs subvolume, read-only snapshots, generation-search diff, in-place revert by reflink |
| `proto/wsb.py` | Candidate B: one permanent overlay (the agent's, never switched), reflink snapshots of its upper, revert through the merged view |
| `proto/wsc.py` | Candidate C: flat XFS, fanotify journal daemon, pre-image tree |
| `proto/wslib.py` | Shared: reflink, tree copy, in-place tree compare-and-fix, durable state file |
| `bench/wsbench.py` | The benchmark driver (host side, drives `mp`); modes and parts are in its docstring |
| `bench/mini-run.sh` | One run on the benchmark host under its lock |
| `kernel/build-kernel.sh`, `kernel/moonpool.fragment`, `kernel/config-apple-arm64.base` | Builds Linux 6.18.56 arm64 with btrfs, xfs, ext4, overlayfs, fanotify and device-mapper built in |
| `kernel/config-6.18.56-moonpool-fs` | The resolved config of the kernel that was measured |
| `mkfs-template.sh` | Turns the ext4 `node22-workload` template into an XFS or btrfs root disk |
| `agent-rootfs.patch` | The 8-line change to the guest agent that lets the root disk be xfs or btrfs (applied to a scratch copy, not to `guest/`) |
| `tools/sparse-send.py` | Sends a sparse disk image over ssh without its zero blocks |

The prototypes are Python run as root in the guest through `mp vm exec --user root`. Their `ms` is
measured inside the process, without the interpreter's start, because a real implementation would be
in the agent. Loops over hundreds of thousands of entries are several times slower in Python than
they would be in Rust; the report says where that matters.

## What had to be done to run other filesystems

- The agent mounts `/dev/vda` as `ext4` only, and `mp` attaches one disk. A scratch copy of `guest/`
  with `agent-rootfs.patch` tries ext4, then xfs, then btrfs; its initramfs is installed as a separate
  kernel version, so nothing in `guest/` or in the registered `6.18.56` kernel changed.
- The Kata 6.18.56 kernel has xfs and fanotify but no btrfs, so candidate A runs on the kernel built
  here; B and C run on the Kata kernel with the patched initramfs.
- Kernel versions are named `0-fs-kata` and `0-fs-own`, not `fs-…`: the store picks the highest
  version as the default, and a name starting with a letter sorts above `6.18.56` and would have
  become every VM's default kernel.
- Mounts made inside an exec are private to it. A needs no mount at all (snapshots are ioctls). B uses
  the agent's own `ws.open` overlay and never calls `ws.begin`; the script mounts the root disk a
  second time, privately, only to read the upper directory. C needs no mount; its daemon is a
  long-lived root exec that other execs reach on an abstract unix socket. Branch execs bind their
  branch over `/work` inside one root exec and drop to uid 1000.
- Template layout for A, B and C: the transactional unit is `/work`, holding the project
  (`/work/repo`) and bun's cache (`/work/.cache/bun`, `BUN_INSTALL_CACHE_DIR`), hard links kept. On
  btrfs `/work` is a subvolume.

## Reproduce

Set `S` to a scratch directory, with `MOONPOOL_HOME=$S/home` holding `kernel/6.18.56/{Image,initramfs.cpio}`
and the `node22-workload` template (see `scripts/README.md`).

```sh
# 1. kernel (about 15 minutes in Docker, 4 CPUs / 4 GB); keeps a Docker volume mp-kernel-build
spike/wsfs/kernel/build-kernel.sh $S/kernel/out

# 2. agent that accepts xfs and btrfs roots (scratch copy)
rsync -a --exclude target guest $S/src/ && cp scripts/build-guest.sh $S/src/scripts/
(cd $S/src && patch -p1 < $OLDPWD/spike/wsfs/agent-rootfs.patch && CARGO_TARGET_DIR=$S/target sh scripts/build-guest.sh $S/guest-out)

# 3. kernel versions (names must sort below 6.18.56, see above)
mkdir -p $S/home/kernel/0-fs-kata $S/home/kernel/0-fs-own
cp $S/home/kernel/6.18.56/Image $S/guest-out/initramfs.cpio $S/home/kernel/0-fs-kata/
cp $S/kernel/out/Image          $S/guest-out/initramfs.cpio $S/home/kernel/0-fs-own/

# 4. templates (about 3 minutes each; one privileged container for the loop mounts)
spike/wsfs/mkfs-template.sh <node22-workload>/disk.img $S/tpl/fs-xfs/disk.img xfs
spike/wsfs/mkfs-template.sh <node22-workload>/disk.img $S/tpl/fs-btrfs/disk.img btrfs
mp template create fs-xfs --disk $S/tpl/fs-xfs/disk.img
mp template create fs-btrfs --disk $S/tpl/fs-btrfs/disk.img

# 5. runs (MP and MOONPOOL_HOME in the environment)
python3 spike/wsfs/bench/wsbench.py ext4 S          # baseline
python3 spike/wsfs/bench/wsbench.py ovl S T W H     # today's overlay
python3 spike/wsfs/bench/wsbench.py A S T W H R F   # likewise B and C; xfs, btrfs, ovlc, ovlx, fuse: S and H
```

On the benchmark host each run goes through `bench/mini-run.sh MODE PART...`, which takes
`~/moonpool-spike/.bench-lock`, refuses while PerfLoop runs, and leaves no VM. The mini has no Docker:
images were built on the 16 GB Mac and sent with `tools/sparse-send.py`.

Clean up: `mp template delete fs-xfs fs-btrfs`, remove `kernel/0-fs-*`, `docker volume rm mp-kernel-build`.

## Summary of what was measured (Mac mini, 4 vCPUs, 4 GiB, 2026-11-28) [T mini]

Warm medians in ms. "today" is the agent's overlay layers. A ran on the kernel built here (ext4 on
that kernel: typecheck 2,009, build 4,299, reinstall 1,162), everything else on Kata 6.18.56.

| | ext4 | today | A btrfs | B overlay+snapshots | C fanotify | fuse-overlayfs |
|---|---|---|---|---|---|---|
| Watcher, open fd and cwd follow begin and rollback | n/a | no | yes | yes | yes | not measured |
| Hard link cache -> workspace | yes | EXDEV | yes (cache in `/work`) | yes (cache in `/work`) | yes (anywhere on the disk) | not measured |
| Reinstall | 1,214 | 11,080 | 3,087 | 2,573 (15,653 the first time) | 1,643 | 125,364 |
| Typecheck / tests / build | 1,935 / 23,603 / 4,171 | 1,928 / 23,713 / 4,240 | 2,027 / 23,642 / 4,323 | 2,029 / 23,757 / 4,355 | 2,053 / 23,670 / 4,387 | 2,249 / - / 5,496 |
| begin / diff / rollback, 13 files (p50) | | 1.8 / 0.14 / 8.0 | 3.6 / 6.2 / 4.8 | 0.8 / 0.29 / 2.3 | 1.2 / 0.09 / 1.2 | |
| the same after a build (3,183 entries) | | 3.6 / 4.5 / 30 | 3.5 / 28 / 38 | 1.2 / 10 / 26 | 1.7 / 7.1 / 17 | |
| the same after a reinstall | | 6.7 / 1,199 / 472 | 4.6 / 3,315 / 2,799 | 8,911 / 4,734 / 8,171 | 1.6 / 1,358 / 1,438 | |
| 8 branches: create / all typechecks done | | 6.2 / 5,529 | 102 / 5,339 | 0.7 / 5,493 | 8,400 each; the 7th hit ENOSPC | |

Today's overlay with the cache moved inside the workspace: the hard link succeeds, and a reinstall
takes 49,748 ms on ext4 and 17,046 ms on XFS, because every link copies the cache file up first.

Bugs the failure tests found in these prototypes, all fixed here: a state file renamed without an
fsync of its directory lost the "rolling back" record in a power cut on XFS; a snapshot left by a
refused `begin` kept a full btrfs disk full; rollback could not write its own journal on a full disk.
Still open on btrfs: after a refused `begin` on a full disk, rollback reverts the files but cannot
write its state file, because space held by a deleted snapshot comes back seconds later.
