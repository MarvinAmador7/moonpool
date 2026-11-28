#!/bin/sh
# Builds the guest agent and the initramfs that boots it.
#
#   scripts/build-guest.sh <out-dir>
#
# Writes <out-dir>/moonpool-agent (static aarch64 musl) and
# <out-dir>/initramfs.cpio (uncompressed newc; holds /init and nothing else
# but empty mount points). Needs cargo with the aarch64-unknown-linux-musl
# target (`rustup target add aarch64-unknown-linux-musl`); the linker is the
# rust-lld that ships with it (guest/.cargo/config.toml). Build output goes
# to $CARGO_TARGET_DIR if set, else guest/target.
set -eu

[ $# -eq 1 ] || { echo "usage: $0 <out-dir>" >&2; exit 2; }
mkdir -p "$1"
out=$(cd "$1" && pwd)
here=$(cd "$(dirname "$0")/.." && pwd)
target=aarch64-unknown-linux-musl

# rust-lld is not on PATH by default; it lives in the toolchain's sysroot.
sysroot=$(rustc --print sysroot)
host=$(rustc -vV | sed -n 's/^host: //p')
PATH="$sysroot/lib/rustlib/$host/bin:$PATH"
export PATH

cd "$here/guest"
cargo build --release --locked --target "$target" -p moonpool-agent
bin="${CARGO_TARGET_DIR:-$here/guest/target}/$target/release/moonpool-agent"
cp "$bin" "$out/moonpool-agent"

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/dev" "$stage/proc" "$stage/sys" "$stage/run" "$stage/mnt"
cp "$bin" "$stage/init"
chmod 755 "$stage/init"
# -R 0:0: the files belong to root in the archive whoever builds it.
(cd "$stage" && printf '%s\n' dev proc sys run mnt init | cpio -o -H newc -R 0:0 2>/dev/null) > "$out/initramfs.cpio"

ls -l "$out/moonpool-agent" "$out/initramfs.cpio"
