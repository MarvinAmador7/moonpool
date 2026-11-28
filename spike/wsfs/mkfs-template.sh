#!/bin/sh
# Rebuilds a Moonpool ext4 template as an XFS or btrfs root disk for the wsfs spike.
#
#   spike/wsfs/mkfs-template.sh <source disk.img (ext4)> <out disk.img> xfs|btrfs
#
# Layout change, the same for both: the transactional unit is /work. It holds the project
# (/work/repo) and bun's package cache (/work/.cache/bun, moved from /home/agent/.bun/install/cache
# with its hard links into node_modules kept). On btrfs /work is a subvolume.
# Also installed into the image: btrfs-progs and strace (from the Debian snapshot the image uses).
#
# Needs Docker (linux/arm64) and one privileged container for the loop mounts; no sudo on the host.
# The source image is opened read-only.
set -eu
[ $# -eq 3 ] || { sed -n '2,5p' "$0"; exit 2; }
src=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
mkdir -p "$(dirname "$2")"; outdir=$(cd "$(dirname "$2")" && pwd); outname=$(basename "$2")
fs=$3
name="mp-mkfs-$$"
trap 'docker rm -f "$name" >/dev/null 2>&1 || true' EXIT INT TERM
docker run --name "$name" --privileged --platform linux/arm64 --cpus "${MP_CPUS:-4}" --memory "${MP_MEMORY:-3g}" \
  -v "$src:/in/disk.img:ro" -v "$outdir:/out" -e FS="$fs" -e OUT="$outname" debian:bookworm-slim sh -euc '
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq >/dev/null
  apt-get install -y -qq --no-install-recommends xfsprogs btrfs-progs e2fsprogs >/dev/null
  mkdir /debs && cd /debs && apt-get download -qq btrfs-progs liblzo2-2 strace >/dev/null && cd /
  mkdir /src /dst
  mount -o loop,ro,noload /in/disk.img /src
  rm -f "/out/$OUT"; truncate -s 8G "/out/$OUT"
  case "$FS" in
    xfs)   mkfs.xfs -q -m reflink=1 -L mproot "/out/$OUT"; mount -o loop "/out/$OUT" /dst; mkdir /dst/work ;;
    btrfs) mkfs.btrfs -q -m single -d single -L mproot "/out/$OUT"; mount -o loop "/out/$OUT" /dst; btrfs subvolume create /dst/work >/dev/null ;;
    *) echo "unknown filesystem $FS" >&2; exit 2 ;;
  esac
  chown --reference=/src/work /dst/work; chmod --reference=/src/work /dst/work
  # Everything but /work and the bun cache, then those two in one cp so their hard links survive.
  (cd /src && find . -mindepth 1 -maxdepth 1 ! -name work ! -name lost+found -exec cp -a {} /dst/ \; )
  rm -rf /dst/home/agent/.bun/install/cache
  mkdir /dst/work/.stage
  cp -a /src/work/repo /src/home/agent/.bun/install/cache /dst/work/.stage/
  mv /dst/work/.stage/repo /dst/work/repo
  mkdir /dst/work/.cache; mv /dst/work/.stage/cache /dst/work/.cache/bun; rmdir /dst/work/.stage
  chown 1000:1000 /dst/work/.cache
  (cd /src/work && find . -mindepth 1 -maxdepth 1 ! -name repo -exec cp -a {} /dst/work/ \; )
  mkdir /dst/tmp/debs && cp /debs/*.deb /dst/tmp/debs/ && chroot /dst sh -c "dpkg -i /tmp/debs/*.deb >/dev/null 2>&1; rm -rf /tmp/debs; btrfs --version; strace -V | head -1"
  echo "files: src=$(find /src -xdev | wc -l) dst=$(find /dst -xdev | wc -l); linked sample nlink=$(stat -c %h /dst/work/repo/node_modules/typescript/package.json)"
  df -h /dst | tail -1
  umount /dst; umount /src
  case "$FS" in xfs) xfs_repair -n "/out/$OUT" >/dev/null 2>&1 && echo "xfs_repair -n: clean" ;; btrfs) btrfs check "/out/$OUT" >/dev/null 2>&1 && echo "btrfs check: clean" ;; esac
'
ls -ls "$outdir/$outname"
