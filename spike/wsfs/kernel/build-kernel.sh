#!/bin/sh
# Builds an arm64 Linux kernel (uncompressed Image) for Moonpool guests, with btrfs, xfs, ext4,
# overlayfs, fanotify and device-mapper built in.
#
#   spike/wsfs/kernel/build-kernel.sh <out-dir> [<kernel version>]      (default 6.18.56)
#
# Needs only Docker with linux/arm64 containers (OrbStack on a Mac). One container, limited to
# $MP_CPUS / $MP_MEMORY (default 4 / 4g); it is removed on exit. The source is downloaded and built
# in a Docker volume (macOS's filesystem is case-insensitive), and only Image, config and build.log
# are copied out. The volume ($MP_KERNEL_VOLUME, default mp-kernel-build) is kept so a config change
# rebuilds in minutes; remove it with `docker volume rm mp-kernel-build` when done.
# Base config: apple/containerization kernel/config-arm64 (config-apple-arm64.base, Apache-2.0),
# plus moonpool.fragment, resolved with `make olddefconfig`.
set -eu
[ $# -ge 1 ] || { sed -n '2,6p' "$0"; exit 2; }
here=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$1"; out=$(cd "$1" && pwd)
ver=${2:-6.18.56}
name="mp-kernel-$$"
trap 'docker rm -f "$name" >/dev/null 2>&1 || true' EXIT INT TERM
docker run --name "$name" --platform linux/arm64 --cpus "${MP_CPUS:-4}" --memory "${MP_MEMORY:-4g}" \
  -v "${MP_KERNEL_VOLUME:-mp-kernel-build}:/build" -v "$here:/cfg:ro" -v "$out:/out" -e VER="$ver" -e JOBS="${MP_CPUS:-4}" debian:bookworm-slim sh -euc '
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq >/dev/null
  apt-get install -y -qq --no-install-recommends build-essential bc bison flex libssl-dev libelf-dev xz-utils curl ca-certificates python3 kmod cpio >/dev/null
  cd /build
  [ -f "linux-$VER/Makefile" ] || curl -fsSL "https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-$VER.tar.xz" | tar -xJ
  cd "linux-$VER"
  cp /cfg/config-apple-arm64.base .config
  # A fragment line "X=n" means "not set"; the last occurrence of a symbol wins in olddefconfig.
  sed -e "s/^\(CONFIG_[A-Z0-9_]*\)=n\$/# \1 is not set/" /cfg/moonpool.fragment >> .config
  make ARCH=arm64 olddefconfig >/dev/null
  for s in BTRFS_FS XFS_FS EXT4_FS OVERLAY_FS FANOTIFY VIRTIO_PCI VIRTIO_BLK VIRTIO_VSOCKETS VIRTIO_BALLOON VIRTIO_CONSOLE BLK_DEV_DM DM_THIN_PROVISIONING DM_SNAPSHOT; do
    grep -q "^CONFIG_$s=y" .config || { echo "missing CONFIG_$s after olddefconfig" >&2; exit 1; }
  done
  cat .config > /out/config
  start=$(date +%s)
  make ARCH=arm64 -j"$JOBS" Image > /out/build.log 2>&1 || { tail -40 /out/build.log >&2; exit 1; }
  cat arch/arm64/boot/Image > /out/Image   # cat, not cp: cp tries to punch holes, which the bind mount refuses
  sha256sum arch/arm64/boot/Image
  echo "built linux-$VER in $(( $(date +%s) - start )) s: $(stat -c %s /out/Image) bytes"
'
