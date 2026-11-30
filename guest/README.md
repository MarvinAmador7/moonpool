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

Boot it with any arm64 kernel that has virtio-blk, vsock, ext4, overlayfs and cgroup v2 built in, the initramfs as the initial ramdisk, and an ext4 disk as the first virtio block device. The agent needs nothing from the disk except that it is a root filesystem.

## How the guest is laid out

The agent stays in the initramfs. The rootfs is mounted at `/mnt/root` (`ext4`, `discard,noatime`) and the agent never chroots into it. Guest paths in requests are resolved with `openat2(RESOLVE_IN_ROOT)` against that directory, so a symlink in the rootfs cannot point the agent at its own files.

Every exec is one `clone3` into a new mount namespace, a new PID namespace and its own cgroup (`/sys/fs/cgroup/mp/x<n>`). The first process there is a copy of the agent that only makes system calls: it mounts a `/proc` for the namespace, moves the rootfs over `/`, chroots, forks the command and stays as the namespace's init. So:

- the command is never PID 1, and signals reach it normally;
- `exec.signal` goes to the command's process group; SIGKILL and the timeout go to the whole cgroup through `cgroup.kill`;
- when the command exits, the kernel kills anything it left running in the namespace. An exec ends when its `argv` process ends;
- the host closing the connection kills the exec.

Execs run as uid 1000 unless `user` says otherwise (a name from the rootfs's `/etc/passwd`, `uid` or `uid:gid`). Root has to be asked for by name. Root inside an exec is real root in the guest: the namespaces keep execs out of each other's way, they are not a security boundary. The VM is.

`/.moonpool` on the disk holds the workspace snapshots or layers. Execs see an empty read-only directory there.

## Protocol notes

Requests are `{id, method, params}`; answers are `{id, result}` or `{id, error: {code, message}}`. Every result carries `ms`, the time the guest spent on it. A connection carries any number of plain requests in sequence; a streaming request (`exec.start`, `copy.in`, `copy.out`, `ws.export`, `ws.apply`) is the last on its connection.

| Method | Result, and what follows |
|---|---|
| `hello {protocol: {min, max}}` | `{agent, protocol, generation, bootMs, frozen, rootfs}` |
| `ping`, `stats` | `stats`: `{mem: {totalKb, availableKb}, load, disk: {totalBytes, freeBytes, availBytes}, execs, ...}` |
| `fs.freeze`, `fs.thaw` | Freeze stops every exec (cgroup freezer), syncs and freezes the rootfs. Until `fs.thaw` or `handshake`, everything but `hello`, `ping`, `stats`, `handshake`, `fs.thaw` and `shutdown` fails with `unavailable` |
| `handshake {generation, fork, entropy, wallClock, identity: {hostname, machineId}}` | Reseeds the kernel generator (`RNDADDENTROPY`, `RNDRESEEDCRNG`), sets the clock, thaws, sets hostname, `/etc/machine-id` and a new `boot_id`. `entropy` is base64; `wallClock` is milliseconds since the epoch |
| `shutdown` | Answers, kills every exec, syncs, freezes the rootfs (which leaves the ext4 image clean) and powers off |
| `exec.start {argv, env, cwd, user, tty, stdin, timeoutMs, outputCapBytes, ws, branch}` | `{pid}`, then type-2 and type-3 frames, then `{event: "exit", code, signal, timedOut, bytes, truncated, cost, changed}`. On the same connection: type-1 frames (an empty one closes stdin), `exec.signal {signal}`, `exec.resize {cols, rows}` |
| `copy.in {path, mode, size, uid, gid}` + type-4 frames | `{bytes}`. Missing parent directories are made. The file and they take the owner of the directory they land in unless `uid`/`gid` say otherwise. The file appears under its name only when complete |
| `copy.out {path}` | `{size, mode}`, type-4 frames, `{event: "end", bytes}`. Regular files only |
| `ws.*` | Below |

`bytes` in the exit event counts what the process wrote; `truncated` counts what `outputCapBytes` cut from that. `cost.cpuMs` is the cgroup's `cpu.stat`, `peakRssMb` its `memory.peak`, `diskWrittenMb` its `io.stat` (writes still in the page cache when the exec ends are not in it).

## Workspaces

A workspace is a directory with transactions, branches and an undo log. The agent keeps it in one of two ways, chosen by the root disk's filesystem: **snapshots** on btrfs (`ws_snap.rs`), which is where templates are moving, and **overlayfs layers** on ext4 (`ws_overlay.rs`), the older way. The calls and their answers are the same. "On a btrfs disk" below says what differs; the rest of this section describes the layers.

```
ws.open {path}                      -> {ws, base, path, head}
ws.begin {ws, name}                 -> {tx, name, parent}
ws.commit {ws, tx?, flatten?}       -> {tx, flattened, head, changed}
ws.rollback {ws, to?}               -> {dropped: [{id, name, kind, changed}], head, headName, pendingDelete}
ws.diff {ws, tx?, limit?}           -> {changes: [{path, kind, bytes}], total, bytes, truncated}
ws.changedSince {ws, tx, limit?}    -> same shape
ws.log {ws}                         -> {log: [{id, name, parent, at, changed, kind, state}], head}
ws.branch {ws, count | names, name?} -> {branches: [{id, name}], trunk, parent}
ws.export {ws, tx?, since?}         -> {base, entries, deleted, bytes}, type-4 frames, {event: "end", bytes}
ws.apply {ws, branch?, force?} + type-4 frames, an empty one last -> {entries, deleted, bytes}
  (files lose setuid and setgid; sparse members are written in full; a member that is not a file,
   a directory or a symlink, or an entry count that differs from the manifest, is an error)
```

A transaction or branch is named by its id or by the name it was given; a name means the newest live one with that name.

### What each call means

- **open** leaves the directory where it is as the read-only *base* and mounts an overlay over it. The first layer belongs to a root transaction named `open`. The base is never written again. `base` in the answer names the base's content: `git:<sha of HEAD>` when the directory is a git checkout, else `none`. Opening the same path again returns the same workspace. Workspaces survive a reboot and a disk clone: the agent remounts what it finds under `/.moonpool/ws` at boot.
- **begin** pushes an empty layer. The transaction that was the head becomes its parent, and the parent's layer is from then on only read.
- **rollback `to`** undoes transaction `to` (default: the head) and everything begun inside it, nested transactions and branches included. The head becomes `to`'s parent, writable again, exactly as it was when `to` began. The answer lists what was dropped. Rolling back the root returns the workspace to its base. `to` may also be a branch, which drops only that branch.
- **commit** closes the head transaction: its changes now belong to its parent. The agent merges the layer into the parent's (renames within one filesystem, with every exec frozen for the moment it takes) and the head becomes the parent, so a stack does not grow with each committed transaction. A committed transaction stays in the log and can no longer be rolled back on its own; roll back its parent. The root transaction cannot be committed, because it has no parent: its changes already are the workspace's state. If a branch still reads the parent's layer, or `flatten: false` was passed, the layer is kept and the answer says `flattened: false`.
- **diff** lists what one transaction changed (default: the head); **changedSince** lists everything changed since a transaction began, up to the head. A directory is listed when it is new; a directory that only merges with an existing one is not. Deleting a directory is one `deleted` entry for the directory. `limit` (default 2000) caps the list; `total` is always the full count.
- **branch** makes `count` sibling layers over the state at that moment. The head moves to a sibling layer of its own (a transaction named `trunk`), so the state the branches share stays fixed. An exec with `branch` set sees that branch at the workspace path; every other exec sees the head. A branch is not committed: export it and apply the patch to the head, then drop the branches with rollback.
- **export** sends `"MPPATCH1"`, a `u32` big-endian length, a JSON manifest `{base, deleted: [path], entries, bytes}` and a tar of the added and modified files, directories and symlinks (modes, owners and times kept; sockets, FIFOs and device nodes left out). `tx` picks the state to export (default: the head; it may be a branch). By default the patch holds everything since the base, so it applies to a pristine copy of the base in another VM; `since` narrows it to the changes from one transaction on.
- **apply** takes that stream and replays it onto the head (or onto `branch`) as ordinary writes, so it lands in the current transaction and can be rolled back. It refuses a patch whose `base` differs from the workspace's unless `force` is set. Every name is resolved with the workspace as the root: `..` is refused and a symlink in the patch cannot lead outside the workspace.
- **log** is the undo tree: every transaction and branch ever made, with its parent, state (`open`, `committed`, `rolledBack`) and `changed`. `changed` counts the entries in the transaction's layer that are not directories: files written plus names deleted. It is cheap (no lookups in lower layers) and so slightly coarser than `diff`'s `total`.

### On a btrfs disk: snapshots

`stats` says which mechanism a VM uses: `workspaces: {kind: "snapshots" | "layers"}`.

- **The tree stays where it is.** Nothing is mounted over the workspace and nothing is switched. A process keeps its working directory, its open files, its file watches and every inode number through `begin`, `commit` and `rollback`, and sees each change as an ordinary change to the files.
- **A transaction covers a subvolume**, the workspace's *volume* (`volume` in `ws.open`'s answer). Templates make `/work` a subvolume, so the volume of `/work/repo` is `/work`, and a package cache at `/work/.cache` is rolled back with the project and can be hard-linked into it. `diff`, `changedSince` and `export` list only what is inside the workspace directory, in its own paths. A subvolume holds one workspace. Opening a directory that is not in a subvolume of its own makes it one: an empty or missing directory at once, one with content by copying it into a new subvolume (sharing its blocks) and renaming that into place.
- **begin** takes a read-only snapshot (`/.moonpool/ws/<id>/s/t<n>`). **commit** deletes it; `flattened` is always true and `flatten` is ignored.
- **diff** asks btrfs which inodes were written after the snapshot (a tree search bounded by transaction id), finds their paths, and compares those entries with the snapshot. Its cost follows what changed. It first commits the filesystem (`syncfs`), so it flushes what the command wrote. A rename is a `deleted` and an `added`. A file with several names inside the workspace is listed under each. A rewrite that keeps a file's size and time is still listed, because its data extents are new.
- **rollback** computes that difference and undoes it in place: names the snapshot lacks are removed, names it has are recreated sharing the snapshot's blocks (hard links as hard links), and a file that is still the same inode gets its old bytes back without being replaced. Every exec is frozen meanwhile. `undone` in the answer counts the operations.
- **A rollback survives a power cut.** The intent is written (with `fsync`) before the first change, and the operation is repeatable; at the next boot the agent finishes it before it answers anything. A cut before the intent reached the disk leaves the transaction open and the tree untouched.
- **A full disk.** While a snapshot exists, deleting files frees nothing. `begin` and `branch` are refused (`noSpace`) with less than 128 MiB free. Rollback works on a full disk: it removes before it recreates, and the agent keeps a 64 MiB file (`/.moonpool/ballast`) that it deletes when it needs room and makes again afterwards.
- **branch** takes one read-only snapshot and makes each branch a writable snapshot of it, so branches start identical even while processes write. A branch's exec has its snapshot bound over the volume. No `trunk` transaction is made; `trunk` in the answer is the head.
- **changed** in exit events and the log is the count of `diff`'s entries that are not directories. An exit event leaves it out once the transaction has written more than 20,000 inodes or changed more than 20,000 entries (after a reinstall, say): counting would slow every later command. `ws.diff` and `ws.log` still give it.
- Not handled: a subvolume the guest creates inside the workspace is not covered by transactions.

### What a running process sees across begin, commit and rollback (layers)

Nothing is killed and nothing is unmounted from under a process. The agent attaches the new head *beneath* the current one (`move_mount` with `MOVE_MOUNT_BENEATH`) and then detaches the current one lazily; both steps propagate into every exec's mount namespace. For a process that was already running:

- **A path looked up from `/`** (`/work/repo/src/a.ts`) resolves to the new head from that moment. There is no instant at which the path is missing or empty, and mounts do not pile up in the process's namespace.
- **Its working directory, its open files and its mapped files stay on the head it got them from.** After `begin`, that is the parent's layer: what the process writes through a relative path or an open descriptor lands in the parent transaction, is not part of the new transaction's diff, and is not undone by rolling the new transaction back. After `rollback`, it is the dropped state: the process keeps reading and writing files that no longer exist for anyone else, and they are deleted when it lets go.
- So a process that should see a transaction has to be started after `begin`, or has to reopen by absolute path. For the usual sequence (begin, exec, diff, commit or rollback) nothing has to be done.

Two consequences the agent handles:

- **Dropped layers are deleted when nothing holds them.** Rollback and commit move the layers aside (`/.moonpool/ws/<id>/trash`) and delete them once the overlay that used them is gone, which is when the last process with a directory or file in it exits. `pendingDelete` in the answers counts the groups still waiting. The agent checks after every exec ends and on every `ws.log`.
- **An upper directory is never mounted twice.** If a process from before a `begin` still holds the old head, the parent's layer is still that overlay's upper, so a rollback or commit cannot make it the head's upper again. The head then continues in a new empty layer above the parent (a transaction named after the parent with a `+`, e.g. `open+`), and a commit is answered with `flattened: false`. The state is the same; only the log has one more node. The same happens when a branch still reads the parent's layer.

A branch's exec has the branch bound over the workspace path privately, so head switches never reach it. Dropping a branch does not disturb an exec already running in it; its layer is deleted when that exec ends.

What overlayfs leaves undefined: a process that writes through an old working directory into a layer that has since become a lower layer of the new head changes a lower layer under a live mount. The kernel allows this without crashing, and the new head may or may not see such a write. Don't rely on either.

### Overlay options

`redirect_dir=off`, `metacopy=off`, `index=off`, set explicitly on every mount. The kernel we boot (Kata 6.18.56) supports all three and defaults them to **on**. They stay off because `diff`, `export` and `commit` read the upper directory as the complete record of a transaction: with `redirect_dir` a renamed directory is an empty directory with an xattr pointing at the old name, and with `metacopy` a `chmod` leaves a file with no data in the upper. Both would make a naive walk wrong. The cost: `rename(2)` on a directory that exists in a lower layer fails with `EXDEV`. `mv` falls back to copying; a program that calls `rename` on such a directory and has no fallback will fail. This is the same choice Docker's overlay2 makes, for the same reason.

`index=on` is used in one place, a probe mount that is never attached: it is how the agent asks the kernel whether a layer is still some overlay's upper. When it is, the kernel logs `upperdir is in-use` on the console; that line is the probe answering, not a fault.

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
- Limits: there are no per-exec memory or pid limits, and `ws.branch`'s `cpusEach` is not implemented.
- Flattening on commit moves files with `rename`; a commit of a very large transaction is O(entries) and holds every exec frozen for that long.
- Paths that are not UTF-8 are reported lossily in JSON (`diff`, manifests) and would not round-trip through `export`/`apply`.
