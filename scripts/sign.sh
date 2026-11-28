#!/bin/sh
# Ad-hoc signs a binary with the virtualization entitlement (SPEC §8).
# The linker's own arm64 signature carries no entitlements, so this runs after every link.
#
#   scripts/sign.sh <binary> [<binary>...]
set -eu

if [ "$#" -lt 1 ]; then
  echo "usage: $0 <binary> [<binary>...]" >&2
  exit 2
fi

root=$(cd "$(dirname "$0")/.." && pwd)
entitlements="$root/Sources/moonpoold/moonpoold.entitlements"

for binary in "$@"; do
  codesign --force --sign - --entitlements "$entitlements" "$binary"
  # Fail here, not at the first VM, if the entitlement did not stick.
  if ! codesign -d --entitlements - --xml "$binary" 2>/dev/null | grep -q com.apple.security.virtualization; then
    echo "sign.sh: $binary does not carry com.apple.security.virtualization after signing" >&2
    exit 1
  fi
  echo "signed $binary"
done
