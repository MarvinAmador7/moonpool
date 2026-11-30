# Guest disk templates

(The guest kernel is built by `scripts/build-kernel.sh`: see `guest/kernel/README.md`.)

`build-template.sh` builds the root disks Moonpool clones for each VM (SPEC.md §2, `templates/<name>/`):
a raw sparse image, 8 GiB logical, and a `meta.json` next to it. The filesystem is btrfs (see "btrfs templates"
below), which workspaces need; `MP_FS=ext4` builds ext4 images instead.

```sh
scripts/build-template.sh <out-dir>                    # both templates
scripts/build-template.sh <out-dir> node22             # only the base
scripts/build-template.sh <out-dir> node22-workload    # only the workload (still provisions the base)
scripts/build-template.sh <out-dir> node22-agents      # node22 plus Claude Code and Codex, for bench/spike5.py
MP_FS=ext4 scripts/build-template.sh <out-dir>         # node22-ext4 and node22-workload-ext4
```

It needs Docker with linux/arm64 containers (OrbStack on a Mac) and nothing else: no sudo, nothing
installed on the host. Each step is one container, limited to 3 GB and 4 CPUs (`MP_MEMORY`, `MP_CPUS`).
The script removes its containers and its intermediate images (`moonpool-template-build:*`) when it
exits; `MP_KEEP_IMAGES=1` keeps the images. Both templates take about 15 minutes and 5 GB of scratch
space inside Docker.

## What you get

```
<out-dir>/node22/disk.img, meta.json
<out-dir>/node22-workload/disk.img, meta.json, patches/pass.patch, patches/fail.patch
```

**`node22`**: Debian 12 (bookworm-slim, arm64) with Node 22, npm, Bun, git, python3, curl,
ca-certificates, and xz-utils, unzip, patch, procps and less. A user `agent` (uid 1000, home
`/home/agent`) and an empty `/work` that `agent` owns. There is no init system, no sshd, no sudo and no
compiler: PID 1 is Moonpool's agent, which lives in the initramfs. Node's headers and docs are left out.

**`node22-agents`**: `node22` plus Claude Code and Codex, installed globally with npm at the versions pinned
in the script (also recorded in `meta.json` under `agents`). Both are checked to start with no network. It
is not part of `all`; `bench/spike5.py` uses it.

**`node22-workload`**: `node22` plus `/work/repo`, a checkout of
[react-admin](https://github.com/marmelab/react-admin) (MIT) at a pinned commit, installed with
`bun install` and owned by `agent`. It is the benchmark project for the spikes in SPEC.md §11: about
300,000 files in `node_modules`, a jest suite and a `tsc` typecheck that run with no network. Bun's cache
(`/home/agent/.bun/install/cache`) stays in the image, hard-linked to `node_modules`, so a full
`bun install` also works offline. `meta.json` has the exact commands, how long each took during the
build, the file counts, and what the two patches are expected to do:

- `patches/pass.patch` touches three source files; typecheck and tests still pass.
- `patches/fail.patch` touches two; typecheck passes and one test fails.

Apply either with `git apply` from `/work/repo`. The commands need the environment in
`meta.json` (`workload.env`).

## How it is built

1. A container of the pinned `debian:bookworm-slim` digest installs the packages from the
   snapshot.debian.org timestamp that image was built from, then Node and Bun from their release
   archives, checked against pinned SHA-256 sums. `docker commit` keeps the result as an intermediate image.
2. For the workload, a second container (as `agent`) fetches the pinned commit and installs. A third,
   with `--network none`, checks that the install is complete, runs the typecheck, the tests and a build,
   applies both patches and checks their outcomes, then deletes `node_modules` and installs again from the
   cache. That container is thrown away, so nothing the checks write reaches the template.
3. A container of the template's own image, with no network, copies its root filesystem to a staging
   directory and runs `mke2fs -t ext4 -d` on it as root, so owners, modes, symlinks and hard links are
   what they were in the container. `e2fsck -fn` must pass. The image is streamed to the host and written
   sparse there.

The ext4 options: 4 KiB blocks, a journal, `metadata_csum`, `64bit`, `extent`, `flex_bg`; no
`orphan_file` or `metadata_csum_seed` (mke2fs 1.47.0 defaults in bookworm), so any kernel from 4.x to
6.18 mounts it. `-i 4096` gives 2 million inodes. `assume_storage_prezeroed=1` marks inode tables and
journal as already zeroed, so the kernel has nothing to initialise on first mount and a fresh clone
stays untouched until the guest writes. Nothing in the image stops `mount -o discard` or `fstrim`.

## btrfs templates

The default build makes btrfs images (`MP_FS=ext4` makes the same two roots as ext4, named `node22-ext4`
and `node22-workload-ext4`; `MP_TEMPLATE_SUFFIX` replaces the suffix). The btrfs ones
need a guest kernel with btrfs: `scripts/build-kernel.sh` (`guest/kernel/README.md`); the Kata kernel has
none.

The layout is the one the workspace code expects (`spike/wsfs/README.md`, candidate A):

- `/` is the top-level subvolume. `/.moonpool` (0700, root) is on it and holds the agent's state.
- `/work` is a subvolume (id 256) owned by `agent`. It holds the project (`/work/repo`) and bun's cache
  (`/work/.cache/bun`), so the cache's hard links into `node_modules` stay inside one subvolume: a hard
  link cannot cross from one subvolume into another.
- Commands must run with `BUN_INSTALL_CACHE_DIR=/work/.cache/bun`. `meta.json` has it in `env`, and in
  `workload.env` with the rest of the workload's environment. The build itself installs with it set, so
  nothing is moved afterwards.

The image is made without a mount and without a privileged container: the root is staged as for ext4,
streamed into a container of Debian testing (forky, pinned by digest; btrfs-progs 7.3 from a pinned apt
snapshot) and written by `mkfs.btrfs --rootdir <root> --subvol work --shrink`, then grown to 8 GiB with
`btrfs filesystem resize --offline max`. Bookworm's btrfs-progs (6.2) cannot do this: subvolumes and hard
links in `--rootdir` came in 6.12, and the offline resize is not in trixie's 6.14 either. The two steps
are needed because `--rootdir` sizes the filesystem from its own estimate of the tree and grows the image
past the size it was given without saying so: 13.9 GB for the workload, whose 489,000 hard-linked files
it counts once per name.

The build then runs `btrfs check`, and checks that `/work` is subvolume 256 and owned by 1000:1000, that
the filesystem is exactly as large as the image, that the staged tree arrived with the same number of
files, directories, symlinks and hard-linked files, and that the filesystem's used bytes fit the tree's
apparent size (hard links written as copies would not).

The mkfs options, `-m single -d single -s 4096 -n 16384 -K`:

- `-m single`: one copy of metadata. mkfs's default on one device is DUP, which protects against a bad
  sector under one copy. The image is a file on APFS, where that is not the failure to expect, and DUP
  doubles every metadata write (each snapshot and commit) and the metadata's share of each clone's
  private bytes on the host.
- `-s 4096 -n 16384`: 4 KiB sectors for a 4 KiB-page guest kernel; 16 KiB nodes, the default.
- `-K`: no discard pass at mkfs; the image file was created empty a moment before. Nothing in the image
  stops `mount -o discard` or `fstrim` later.
- No compression: the workloads are CPU-bound, the host stores the image sparse either way, and
  compressed extents cannot be overwritten in place.
- Checksums and features are the defaults of btrfs-progs 7.3: crc32c, free-space-tree,
  block-group-tree (kernel 6.1 or later), no-holes, extref, skinny-metadata. `meta.json` lists the
  features that ended up in the superblock.

`MP_MKFS_BTRFS_OPTS` replaces the whole option string. It is recorded in `meta.json` (`fs.mkfs_options`)
and is part of `input_hash`. A layout with mixed block groups, where data and metadata share chunks and a
full disk cannot be full for one and not the other:

```sh
MP_FS=btrfs MP_TEMPLATE_SUFFIX=-btrfs-mixed MP_MKFS_BTRFS_OPTS='--mixed -m single -d single -s 4096 -n 4096 -K' \
  scripts/build-template.sh <out-dir> node22
```

`--mixed` needs the node size to equal the sector size.

## Reproducibility

Every input is pinned at the top of the script: the base image digest, the apt snapshot, the Node and Bun
versions and checksums, the workload commit, and for btrfs the image and apt snapshot mkfs runs from and
the mkfs options. `meta.json` records them, the resulting package and tool
versions, and `input_hash`, a SHA-256 over the pins and the recipes. The same `input_hash` means the same
contents; it does not mean the same bytes, because file timestamps and block placement differ between
builds (`disk.sha256` identifies one build). The filesystem UUID is derived from `input_hash`.
`MP_HASH_ONLY=1` prints the names and input hashes a run would build, and builds nothing.

To change a template, change the pins or the recipe in the script. To add one, add a recipe that runs
on top of the `node22` image and call `make_image`.
