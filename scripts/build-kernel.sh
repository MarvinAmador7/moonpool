#!/bin/sh
# Builds the Moonpool guest kernel: Linux 6.18.56 arm64, an uncompressed Image with no modules.
#
#   scripts/build-kernel.sh <out-dir>
#
# Writes <out-dir>/Image, <out-dir>/config (the resolved .config) and <out-dir>/build.log.
#
# Needs only Docker with linux/arm64 containers (OrbStack on a Mac): no sudo, nothing installed.
# One container, limited to $MP_CPUS / $MP_MEMORY (default 4 / 4g), removed on exit. The source is
# downloaded (checked against the pinned SHA-256) and built in a Docker volume, because macOS's
# filesystem is case-insensitive; only the three files above are copied out. The volume
# ($MP_KERNEL_VOLUME, default mp-kernel-build) is kept so a config change rebuilds in a minute or
# two: remove it with `docker volume rm mp-kernel-build` when done.
#
# The config is guest/kernel/config-apple-arm64.base plus guest/kernel/moonpool.fragment, resolved
# with `make olddefconfig`; guest/kernel/bootconfig is embedded as built-in kernel parameters and
# guest/kernel/initramfs.list as the built-in initramfs. The build stops if the result lacks
# something the guest needs or has something it must not have, and says so when it differs from
# the checked-in resolved config (guest/kernel/config-<version>-moonpool).
# MP_KERNEL_CONFIG_ONLY=1 stops after writing <out-dir>/config. See guest/kernel/README.md.
set -eu

VER='6.18.56'
SRC_SHA256='4633bbda2ab95eaf2a7af4041236451d6759c72e6946265531af4b3aacefbf89'   # linux-$VER.tar.xz from cdn.kernel.org
SRC_URL="https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-$VER.tar.xz"
BUILD_IMAGE='debian@sha256:7ff6ba31527b9e336162fa061746c366c4b2032f4d2cff2078bea43f78efe3f8' # bookworm-slim, 12.15 (gcc 12.2)
BUILD_TIMESTAMP='2026-11-28 00:00:00 UTC'   # goes into the version string instead of the build time

# Must be built in (=y) after olddefconfig.
NEED='BTRFS_FS BTRFS_FS_POSIX_ACL EXT4_FS OVERLAY_FS TMPFS DEVTMPFS FUSE_FS
      INOTIFY_USER FANOTIFY FANOTIFY_ACCESS_PERMISSIONS
      PCI PCI_HOST_GENERIC ARM_GIC_V3 ARM_PSCI_FW VIRTIO_PCI VIRTIO_MMIO VIRTIO_BLK VIRTIO_CONSOLE HVC_DRIVER
      VIRTIO_BALLOON HW_RANDOM_VIRTIO VSOCKETS VIRTIO_VSOCKETS VIRTIO_NET RTC_DRV_PL031
      CGROUPS CGROUP_FREEZER MEMCG BLK_CGROUP CGROUP_SCHED CGROUP_PIDS CPUSETS
      NAMESPACES PID_NS USER_NS NET_NS UTS_NS IPC_NS UNIX98_PTYS BLK_DEV_INITRD
      UNIX INET IPV6 SECCOMP_FILTER IO_URING EPOLL FUTEX SHMEM MEMFD_CREATE IKCONFIG_PROC SMP BOOT_CONFIG_EMBED BOOT_CONFIG_FORCE'
# Must be off.
REFUSE='MODULES BLK_DEV_LOOP BLK_DEV_RAM BLK_DEV_DM MD XFS_FS VIRTIO_FS NETFILTER ACPI EFI KVM
        RAID6_PQ_BENCHMARK INIT_ON_FREE_DEFAULT_ON INIT_ON_ALLOC_DEFAULT_ON BTRFS_FS_RUN_SANITY_TESTS
        USB_SUPPORT SOUND DRM WLAN DEBUG_FS'

[ $# -eq 1 ] || { sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
here=$(cd "$(dirname "$0")/.." && pwd)
cfg="$here/guest/kernel"
mkdir -p "$1"; out=$(cd "$1" && pwd)
name="mp-kernel-$$"
trap 'docker rm -f "$name" >/dev/null 2>&1 || true' EXIT
trap 'exit 130' INT TERM

docker run --name "$name" --platform linux/arm64 --cpus "${MP_CPUS:-4}" --memory "${MP_MEMORY:-4g}" \
  -v "${MP_KERNEL_VOLUME:-mp-kernel-build}:/build" -v "$cfg:/cfg:ro" -v "$out:/out" \
  -e VER="$VER" -e SRC_URL="$SRC_URL" -e SRC_SHA256="$SRC_SHA256" -e NEED="$NEED" -e REFUSE="$REFUSE" \
  -e JOBS="${MP_CPUS:-4}" -e CONFIG_ONLY="${MP_KERNEL_CONFIG_ONLY:-0}" \
  -e KBUILD_BUILD_TIMESTAMP="$BUILD_TIMESTAMP" -e KBUILD_BUILD_USER=moonpool -e KBUILD_BUILD_HOST=build \
  "$BUILD_IMAGE" sh -euc '
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq >/dev/null
  apt-get install -y -qq --no-install-recommends build-essential bc bison flex libssl-dev libelf-dev xz-utils curl ca-certificates python3 kmod cpio >/dev/null
  cd /build
  if [ ! -f "linux-$VER/.moonpool-source-ok" ]; then
    rm -rf "linux-$VER"
    [ -f "linux-$VER.tar.xz" ] || curl -fsSL --retry 5 -o "linux-$VER.tar.xz" "$SRC_URL"
    echo "$SRC_SHA256  linux-$VER.tar.xz" | sha256sum -c - >/dev/null || { echo "linux-$VER.tar.xz does not match the pinned SHA-256" >&2; rm -f "linux-$VER.tar.xz"; exit 1; }
    tar -xJf "linux-$VER.tar.xz"
    echo "$SRC_SHA256" > "linux-$VER/.moonpool-source-ok"
  fi
  cd "linux-$VER"
  for f in bootconfig initramfs.list; do cmp -s "/cfg/$f" "moonpool.$f" || cp "/cfg/$f" "moonpool.$f"; done
  cp /cfg/config-apple-arm64.base .config.new
  # A fragment line "X=n" means "not set"; the last occurrence of a symbol wins in olddefconfig.
  sed -e "s/^\(CONFIG_[A-Za-z0-9_]*\)=n\$/# \1 is not set/" /cfg/moonpool.fragment >> .config.new
  cp .config.new .config
  make ARCH=arm64 olddefconfig >/dev/null 2>/out/olddefconfig.log || { cat /out/olddefconfig.log >&2; exit 1; }
  rm -f /out/olddefconfig.log
  bad=0
  for s in $NEED;   do grep -q "^CONFIG_$s=y" .config || { echo "CONFIG_$s is not built in after olddefconfig" >&2; bad=1; }; done
  for s in $REFUSE; do grep -q "^CONFIG_$s=" .config  && { echo "CONFIG_$s is set after olddefconfig, it must be off" >&2; bad=1; }; done
  if grep -q "=m\$" .config; then echo "the config has modules (=m)" >&2; bad=1; fi
  cat .config > /out/config
  [ "$bad" = 0 ] || exit 1
  if [ -f "/cfg/config-$VER-moonpool" ]; then
    cmp -s .config "/cfg/config-$VER-moonpool" || echo "note: the resolved config differs from guest/kernel/config-$VER-moonpool; if that is intended, copy <out-dir>/config over it" >&2
  fi
  [ "$CONFIG_ONLY" = 1 ] && exit 0
  start=$(date +%s)
  make ARCH=arm64 -j"$JOBS" Image > /out/build.log 2>&1 || { tail -40 /out/build.log >&2; exit 1; }
  cat arch/arm64/boot/Image > /out/Image   # cat, not cp: cp tries to punch holes, which the bind mount refuses
  echo "linux-$VER: $(stat -c %s /out/Image) bytes, sha256 $(sha256sum arch/arm64/boot/Image | cut -d" " -f1), built in $(( $(date +%s) - start )) s"
'
