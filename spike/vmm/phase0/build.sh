#!/bin/sh
# usage: build.sh <out-dir>   builds and ad-hoc signs hvfbench with the hypervisor entitlement
set -eu
here=$(cd "$(dirname "$0")" && pwd)
out=${1:?out dir}
mkdir -p "$out"
clang -O2 -Wall -o "$out/hvfbench" "$here/hvfbench.c" -framework Hypervisor
codesign --force --sign - --entitlements "$here/hypervisor.entitlements" "$out/hvfbench"
