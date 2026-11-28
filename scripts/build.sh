#!/bin/sh
# Release build of moonpoold and mp, signed, into an output directory.
#
#   scripts/build.sh <output dir> [<swiftpm scratch dir>]
#
# The second argument keeps build products out of the checkout (default: .build).
set -eu

if [ "$#" -lt 1 ]; then
  echo "usage: $0 <output dir> [<swiftpm scratch dir>]" >&2
  exit 2
fi

root=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$1"
out=$(cd "$1" && pwd)
scratch=${2:-"$root/.build"}

swift build --package-path "$root" --scratch-path "$scratch" -c release --product moonpoold
swift build --package-path "$root" --scratch-path "$scratch" -c release --product mp
bin=$(swift build --package-path "$root" --scratch-path "$scratch" -c release --show-bin-path)

# Copy, then sign the copy: a signature is tied to the file it was made for.
cp -f "$bin/moonpoold" "$bin/mp" "$out/"
"$root/scripts/sign.sh" "$out/moonpoold"
echo "built $out/moonpoold and $out/mp"
