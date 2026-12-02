# Moonpool guest

Two crates:

- `proto`: the wire protocol of SPEC §3.2 and §3.5. Frames (`u32` big-endian length, `u8` type, payload; length counts the type byte; 1 MiB at most) and the serde types for every message. The helper and the agent share it.
- `agent`: `moonpool-agent`, a static aarch64 musl binary that is `/init` and PID 1 of an initramfs holding nothing else. It mounts `/dev/vda` as the rootfs and serves the helper on vsock port 1.

## Build and test

```sh
scripts/build-guest.sh <out-dir>      # writes moonpool-agent and initramfs.cpio
cd guest && cargo test -p moonpool-proto   # frame and message tests, on the host
```

The build needs cargo with the `aarch64-unknown-linux-musl` target. It links with the `rust-lld` that ships in the toolchain (`guest/.cargo/config.toml`), so no C cross toolchain is needed.

Boot it with an arm64 kernel that has virtio-blk, vsock, btrfs and cgroup v2 built in (`scripts/build-kernel.sh`), the initramfs as the initial ramdisk, and a btrfs disk as the first virtio block device (ext4 also mounts, without workspaces). The agent needs nothing from the disk except that it is a root filesystem.

## How the guest is laid out

The agent stays in the initramfs. The rootfs is mounted at `/mnt/root` (btrfs with `discard=async,noatime`) and the agent never chroots into it. Guest paths in requests are resolved with `openat2(RESOLVE_IN_ROOT)` against that directory, so a symlink in the rootfs cannot point the agent at its own files.

Every exec is one `clone3` into a new mount namespace, a new PID namespace and its own cgroup (`/sys/fs/cgroup/mp/x<n>`). The first process there is a copy of the agent that only makes system calls: it mounts a `/proc` for the namespace, moves the rootfs over `/`, chroots, forks the command and stays as the namespace's init. So:

- the command is never PID 1, and signals reach it normally;
- `exec.signal` goes to the command's process group; SIGKILL and the timeout go to the whole cgroup through `cgroup.kill`;
- when the command exits, the kernel kills anything it left running in the namespace. An exec ends when its `argv` process ends;
- the host closing the connection kills the exec.

Execs run as uid 1000 unless `user` says otherwise (a name from the rootfs's `/etc/passwd`, `uid` or `uid:gid`). Root has to be asked for by name. Root inside an exec is real root in the guest: the namespaces keep execs out of each other's way, they are not a security boundary. The VM is.

`/.moonpool` on the disk holds the workspace snapshots and logs. Execs see an empty read-only directory there.

## Protocol notes

Requests are `{id, method, params}`; answers are `{id, result}` or `{id, error: {code, message}}`. Every result carries `ms`, the time the guest spent on it. A connection carries any number of plain requests in sequence; a streaming request (`exec.start`, `copy.in`, `copy.out`, `ws.export`, `ws.apply`) is the last on its connection.

| Method | Result, and what follows |
|---|---|
| `hello {protocol: {min, max}}` | `{agent, protocol, generation, bootMs, frozen, rootfs}` |
| `ping`, `stats` | `stats`: `{mem: {totalKb, availableKb}, load, disk: {totalBytes, freeBytes, availBytes, inodesFree}, execs, ...}`. `inodesFree` is `null` on btrfs, which has no fixed inode count |
| `mem.compact` | `{compacted}` (and `error` when it could not): advisory, best-effort kernel memory compaction (writes `"1"` to `/proc/sys/vm/compact_memory`), issued by the helper before squeezing an idle VM down (SPEC §6). Takes no lock and never drops caches; a failure is reported, not an error |
| `fs.freeze`, `fs.thaw` | Freeze stops every exec (cgroup freezer), syncs and freezes the rootfs. Until `fs.thaw` or `handshake`, everything but `hello`, `ping`, `stats`, `handshake`, `fs.thaw` and `shutdown` fails with `unavailable` |
| `handshake {generation, fork, entropy, wallClock, identity: {hostname, machineId}}` | Reseeds the kernel generator (`RNDADDENTROPY`, `RNDRESEEDCRNG`), sets the clock, thaws, sets hostname, `/etc/machine-id` and a new `boot_id`. `entropy` is base64; `wallClock` is milliseconds since the epoch |
| `shutdown` | Answers, kills every exec, syncs, freezes the rootfs (which leaves the image clean) and powers off |
| `exec.start {argv, env, cwd, user, tty, stdin, timeoutMs, outputCapBytes, ws, branch, memoryMb, maxPids}` | `{pid}`, then type-2 and type-3 frames, then `{event: "exit", code, signal, timedOut, bytes, truncated, cost, changed}`. On the same connection: type-1 frames (an empty one closes stdin), `exec.signal {signal}`, `exec.resize {cols, rows}`. `memoryMb` caps the exec's cgroup `memory.max` and `maxPids` its `pids.max`; absent means no limit, as before |
| `copy.in {path, mode, size, uid, gid}` + type-4 frames | `{bytes}`. Missing parent directories are made. The file and they take the owner of the directory they land in unless `uid`/`gid` say otherwise. The file appears under its name only when complete |
| `copy.out {path}` | `{size, mode}`, type-4 frames, `{event: "end", bytes}`. Regular files only |
| `ws.*` | Below |

`bytes` in the exit event counts what the process wrote; `truncated` counts what `outputCapBytes` cut from that. `cost.cpuMs` is the cgroup's `cpu.stat`, `peakRssMb` its `memory.peak`, `diskWrittenMb` its `io.stat` (writes still in the page cache when the exec ends are not in it).

## Workspaces

A workspace is a directory with transactions, branches and an undo log. The agent keeps it with btrfs snapshots (`ws_snap.rs`), so the root disk must be btrfs; on another filesystem the VM runs and every `ws.*` call is refused. `stats` reports `workspaces: {kind: "snapshots"}` or `{kind: "none"}`. (Until 2026-11-30 an ext4 disk got overlayfs layers instead; SPEC.md §10 and §11.1 have why that was dropped.)

```
ws.open {path}                      -> {ws, base, path, volume, head}
ws.begin {ws, name}                 -> {tx, name, parent}
ws.commit {ws, tx?}                 -> {tx, flattened, head, changed}
ws.rollback {ws, to?}               -> {dropped: [{id, name, kind, changed}], head, headName, undone, pendingDelete}
ws.diff {ws, tx?, limit?}           -> {changes: [{path, kind, bytes, pathBytes?}], total, bytes, truncated}
ws.changedSince {ws, tx, limit?}    -> same shape
ws.log {ws}                         -> {log: [{id, name, parent, at, changed, kind, state}], head}
ws.branch {ws, count | names, name?, cpusEach?} -> {branches: [{id, name}], trunk, parent}
ws.export {ws, tx?, since?}         -> {base, entries, deleted, bytes}, type-4 frames, {event: "end", bytes}
ws.apply {ws, branch?, force?, protected?} + type-4 frames, an empty one last -> {entries, deleted, bytes, protected}
  (files lose setuid and setgid; sparse members are written in full; a member that is not a file,
   a directory or a symlink, or an entry count that differs from the manifest, is an error)
```

A transaction or branch is named by its id or by the name it was given; a name means the newest live one with that name.

### What each call means

- **The tree stays where it is.** Nothing is mounted over the workspace and nothing is switched. A process keeps its working directory, its open files, its file watches and every inode number through `begin`, `commit` and `rollback`, and sees each change as an ordinary change to the files.
- **A transaction covers a subvolume**, the workspace's *volume* (`volume` in `ws.open`'s answer). Templates make `/work` a subvolume, so the volume of `/work/repo` is `/work`, and a package cache at `/work/.cache` is rolled back with the project and can be hard-linked into it. `diff`, `changedSince` and `export` list only what is inside the workspace directory, in its own paths. A subvolume holds one workspace.
- **open** makes the directory a workspace with a root transaction named `open`. A directory that is not in a subvolume of its own becomes one: an empty or missing directory at once, one with content by copying it into a new subvolume (sharing its blocks) and renaming that into place. `base` in the answer names the starting content: `git:<sha of HEAD>` when the directory is a git checkout, else `none`. Opening the same path again returns the same workspace. Workspaces survive a reboot and a disk clone.
- **begin** takes a read-only snapshot (`/.moonpool/ws/<id>/s/t<n>`). The transaction that was the head becomes its parent.
- **rollback `to`** undoes transaction `to` (default: the head) and everything begun inside it, nested transactions and branches included. The head becomes `to`'s parent, exactly as it was when `to` began. Rolling back the root returns the workspace to its state at `open`. `to` may also be a branch, which drops only that branch. The agent computes the difference from the snapshot and undoes it in place: names the snapshot lacks are removed, names it has are recreated sharing the snapshot's blocks (hard links as hard links), and a file that is still the same inode gets its old bytes back without being replaced. Every exec is frozen meanwhile. `undone` counts the operations; `pendingDelete` is always 0.
- **commit** closes the head transaction: its changes now belong to its parent, and its snapshot is deleted. A committed transaction stays in the log and can no longer be rolled back on its own; roll back its parent. The root transaction cannot be committed. `flattened` is always true.
- **diff** lists what one transaction changed (default: the head); **changedSince** lists everything changed since a transaction began, up to the head. The agent asks btrfs which inodes were written after the snapshot (a tree search bounded by transaction id), finds their paths, and compares those entries with the snapshot, so the cost follows what changed. It first commits the filesystem (`syncfs`), which flushes what the command wrote. A rename is a `deleted` and an `added`. A file with several names inside the workspace is listed under each. A rewrite that keeps a file's size and time is still listed, because its data extents are new. A new directory is listed with everything in it; deleting a directory is one `deleted` entry. `limit` (default 2000) caps the list; `total` is always the full count. A path that is not valid UTF-8 keeps a (lossy) `path` for display and adds `pathBytes`, base64 of its raw bytes, so the exact name can still be recovered.
- **branch** takes one read-only snapshot and makes each branch a writable snapshot of it, so branches start identical even while processes write. An exec with `branch` set has that snapshot bound over the volume; every other exec sees the head. `trunk` in the answer is the head. `cpusEach` caps the CPU each branch's execs may use (a number of vCPUs, fractional allowed): it is recorded on every branch the call makes, and each exec bound to a branch gets it as cgroup `cpu.max` bandwidth (`quota = cpusEach × period` over a 100 ms period, written before the first process is cloned in). It is floored at the kernel's 1 ms minimum quota and not capped to the VM's vCPU count; absent means no cap. A branch is not committed: export it and apply the patch to the head, then drop the branches with rollback.
- **export** sends `"MPPATCH1"`, a `u32` big-endian length, a JSON manifest `{base, deleted: [path], entries, bytes}` and a tar of the added and modified files, directories and symlinks (modes, owners and times kept; sockets, FIFOs and device nodes left out). A deleted path that is not valid UTF-8 is also carried in `deletedBytes` (`[{index, pathBytes}]`, base64 of its raw bytes) so it round-trips; tar member names carry their raw bytes already. `tx` picks the state to export (default: the head; it may be a branch). By default the patch holds everything since the base, so it applies to a pristine copy of the base in another VM; `since` narrows it to the changes from one transaction on.
- **apply** takes that stream and replays it onto the head (or onto `branch`) as ordinary writes, so it lands in the current transaction and can be rolled back. It refuses a patch whose `base` differs from the workspace's unless `force` is set. Every name is resolved with the workspace as the root: `..` is refused and a symlink in the patch cannot lead outside the workspace. `protected` is a list of workspace-relative path prefixes the patch may not touch: an entry or deletion under any of them (a prefix protects that path and everything below it) is skipped and counted in the answer's `protected`, never written. A clean-room verify sets it so the attempt cannot replace the tools, runner or config the checks use (`verify` defaults it to `node_modules`); the template's copies stay.
- **log** is the undo tree: every transaction and branch ever made, with its parent, state (`open`, `committed`, `rolledBack`) and `changed`.
- **changed** in exit events and the log is the count of `diff`'s entries that are not directories. An exit event leaves it out once the transaction has written more than 20,000 inodes or changed more than 20,000 entries (after a reinstall, say): counting would slow every later command. `ws.diff` and `ws.log` still give it.

### Power cuts and full disks

- **A rollback survives a power cut.** The intent is written (with `fsync`) before the first change, and the operation is repeatable; at the next boot the agent finishes it before it answers anything. A cut before the intent reached the disk leaves the transaction open and the tree untouched. Snapshots the log does not name are deleted at boot.
- **A full disk.** While a snapshot exists, deleting files frees nothing. `begin` and `branch` are refused (`noSpace`) with less than 128 MiB free. Rollback works on a full disk: it removes before it recreates, and the agent keeps a 64 MiB file (`/.moonpool/ballast`) that it deletes when it needs room and makes again afterwards.

### Limits

- A subvolume the guest creates inside the workspace is not covered by transactions.
- A renamed directory is undone by removing the new name and recreating the old one, not by moving it back.
- Rollback and diff cost what the transaction touched: milliseconds for an edit, seconds after a reinstall of 300,000 files. Every exec is frozen during a rollback.

## Egress forwarder

The guest has no network device. The agent brings `lo` up and listens on `127.0.0.1:3128`; every TCP
connection there is relayed, byte for byte, to the helper's broker on host vsock port 3 (`agent/src/egress.rs`).
Execs share the agent's network namespace, so any exec, as any user, reaches it. A tool is pointed at it
with a base URL: `ANTHROPIC_BASE_URL=http://127.0.0.1:3128/anthropic`, where the first path segment names a
capability of the VM's egress policy (SPEC §5.1, mode 1).

The forwarder parses nothing and decides nothing. The policy, the credentials and the limits are in the
helper; a guest that replaces the forwarder or dials vsock port 3 itself reaches the same broker and the
same rules. At most 128 relays run at once. The listening socket survives a park and a wake; a connection
that was open does not (its vsock end is reset), and the client opens a new one.

## Not built yet

- §4.4 steps 4 and 5: restore hooks (`/etc/moonpool/restore.d`) and notifying processes of a new generation.
- `vm.output` paging: the agent streams output and counts it; keeping the full streams is the helper's job.
- Flattening on commit moves files with `rename`; a commit of a very large transaction is O(entries) and holds every exec frozen for that long.
