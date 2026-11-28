# Guest disk templates

`build-template.sh` builds the root disks Moonpool clones for each VM (SPEC.md §2, `templates/<name>/`):
a raw sparse ext4 image, 8 GiB logical, and a `meta.json` next to it.

```sh
scripts/build-template.sh <out-dir>                    # both templates
scripts/build-template.sh <out-dir> node22             # only the base
scripts/build-template.sh <out-dir> node22-workload    # only the workload (still provisions the base)
```

It needs Docker with linux/arm64 containers (OrbStack on a Mac) and nothing else: no sudo, nothing
installed on the host. Each step is one container, limited to 3 GB and 4 CPUs (`MP_MEMORY`, `MP_CPUS`).
The script removes its containers and its two intermediate images (`moonpool-template-build:*`) when it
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

## Reproducibility

Every input is pinned at the top of the script: the base image digest, the apt snapshot, the Node and Bun
versions and checksums, the workload commit. `meta.json` records them, the resulting package and tool
versions, and `input_hash`, a SHA-256 over the pins and the recipes. The same `input_hash` means the same
contents; it does not mean the same bytes, because file timestamps and block placement differ between
builds (`disk.sha256` identifies one build). The filesystem UUID is derived from `input_hash`.

To change a template, change the pins or the recipe in the script. To add one, add a recipe that runs
on top of the `node22` image and call `make_image`.
