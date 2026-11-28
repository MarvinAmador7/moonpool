#!/bin/sh
# usage: build.sh <work-dir>
# Clones libkrun at the pinned commit into <work-dir>/libkrun, applies libkrun-park-wake.patch,
# builds mpkrun next to it and ad-hoc signs it with the hypervisor entitlement. Also builds hvfbench.
# Needs cargo (stable, aarch64-apple-darwin) and clang on PATH. No sudo, no Homebrew, no lld:
# libkrun's own guest init (the part that wants lld and a Linux target) is not built, because
# we boot our own initramfs.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
work=${1:?work dir}
commit=0fe2a5834879030d210037670c903d7383248207
mkdir -p "$work"
if [ ! -d "$work/libkrun/.git" ]; then
    git clone -q https://github.com/containers/libkrun.git "$work/libkrun"
fi
(cd "$work/libkrun" && git checkout -q -f "$commit" && git apply "$here/libkrun-park-wake.patch")
rm -rf "$work/mpkrun/src"
mkdir -p "$work/mpkrun"
cp -R "$here/mpkrun/Cargo.toml" "$here/mpkrun/src" "$work/mpkrun/"
(cd "$work/mpkrun" && cargo build --release --features parkwake)
mkdir -p "$work/bin"
cp "$work/mpkrun/target/release/mpkrun" "$work/bin/mpkrun"
codesign --force --sign - --entitlements "$here/phase0/hypervisor.entitlements" "$work/bin/mpkrun"
"$here/phase0/build.sh" "$work/bin"
echo "built: $work/bin/mpkrun $work/bin/hvfbench"
