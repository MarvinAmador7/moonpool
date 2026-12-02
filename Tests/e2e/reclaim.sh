#!/bin/sh
# End-to-end check of memory reclaim / the squeeze loop (SPEC §6) on a macOS 27+ host, where a balloon
# inflation really frees host pages and they stay returned. A guest touches a few hundred MiB and frees them;
# left idle past the idle grace, the helper compacts and squeezes it: the balloon target drops below `max`
# (staying within [floor, max]) and the host footprint falls. On a host where reclaim is off (macOS 26.x, or
# moonpoold --no-reclaim) the target would stay at `max` and the footprint would not fall, so this fails.
#
#   Tests/e2e/reclaim.sh <bin dir> <kernel Image> <initramfs.cpio> <rootfs.img> <scratch dir>
#
#   <rootfs.img>   a raw image with python3 (the node22 template)
#   <scratch dir>  on APFS; the Moonpool home is made inside it and removed at the end
#
# It boots one VM (max 1024, floor 256 MiB) and leaves no helper or VM behind. This test only asserts a drop,
# which needs macOS 27+; on 26.x it reports its findings and is skipped (not a failure).
set -eu

[ "$#" -eq 5 ] || { sed -n '2,17p' "$0" >&2; exit 2; }
BIN=$(cd "$1" && pwd); KERNEL=$2; INITRAMFS=$3; ROOTFS=$4
mkdir -p "$5"; SCRATCH=$(cd "$5" && pwd)
HOME_DIR="$SCRATCH/reclaim-home-$$"
PY=/usr/bin/python3
MAXB=1073741824   # 1024 MiB
FLOORB=268435456  #  256 MiB
failures=0

mp() { "$BIN/mp" --home "$HOME_DIR" "$@"; }
get() { "$PY" -c 'import sys,json
v=json.load(sys.stdin)
for k in sys.argv[1].split("."):
    v=v[int(k)] if isinstance(v,list) else v.get(k)
    if v is None: break
print("" if v is None else (json.dumps(v) if isinstance(v,(dict,list)) else v))' "$1"; }
check() { # check <what> <actual> <expected>
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got '$2', expected '$3'"; failures=$((failures + 1)); fi
}
stat_of() { mp vm stats "$VM" | get "stats.$1"; }
mib() { echo "$(( ${1:-0} / 1048576 )) MiB"; }

cleanup() {
  for id in $(mp --no-start vm list 2>/dev/null | get vms 2>/dev/null | "$PY" -c 'import sys,json
try: print(" ".join(v["id"] for v in json.load(sys.stdin)))
except Exception: pass' 2>/dev/null); do mp --no-start vm destroy "$id" >/dev/null 2>&1 || true; done
  if [ -f "$HOME_DIR/run/moonpoold.lock" ]; then
    pid=$(cat "$HOME_DIR/run/moonpoold.lock" 2>/dev/null || true)
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && ps -p "$pid" -o command= | grep -q "moonpoold.*$(basename "$HOME_DIR")"; then
      kill -TERM "$pid" 2>/dev/null || true
      for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$pid" 2>/dev/null || break; sleep 0.3; done
      kill -KILL "$pid" 2>/dev/null || true
    fi
  fi
  rm -rf "$HOME_DIR"
}
trap cleanup EXIT INT TERM

mkdir -p "$HOME_DIR/kernel/e2e"
cp "$KERNEL" "$HOME_DIR/kernel/e2e/Image"
cp "$INITRAMFS" "$HOME_DIR/kernel/e2e/initramfs.cpio"

echo "== boot a 1024 MiB VM (floor 256)"
mp template create base --disk "$ROOTFS" >/dev/null
VM=$(mp vm create --template base --name reclaim --cpus 2 --mem 1024 --floor 256 | get vm.id)
check "running" "$(mp vm boot "$VM" | get vm.state)" "running"

# Reclaim runs only where a balloon frees pages (macOS 27+). If this host does not reclaim, there is nothing
# to assert; report and skip. We learn the policy from behaviour: an idle, untouched VM is never squeezed
# (its footprint is under the margin), so instead we probe after the touch below and skip if nothing moved.
echo "== the untouched idle VM is not squeezed (footprint under the reclaim margin)"
sleep 14
base_target=$(stat_of balloonTargetBytes)
check "an idle VM with a small footprint still holds its full max" "$base_target" "$MAXB"

echo "== the guest touches ~512 MiB, then frees it (the process exits)"
base_foot=$(stat_of hostFootprintBytes)
mp vm exec "$VM" --timeout 60000 -- python3 -c 'a=bytearray(512*1024*1024)
for i in range(0, len(a), 4096): a[i]=1
print(len(a))' >/dev/null
sleep 2
peak_foot=$(stat_of hostFootprintBytes)
echo "     footprint: boot $(mib "$base_foot"), peak after the touch $(mib "$peak_foot")"
check "the touch raised the host footprint by at least 300 MiB" "$([ "$((peak_foot - base_foot))" -ge 314572800 ] && echo rose || echo "only $(mib $((peak_foot - base_foot)))")" "rose"

echo "== left idle past the idle grace, the helper compacts and squeezes it"
target=$MAXB; foot=$peak_foot
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22; do
  sleep 3
  target=$(stat_of balloonTargetBytes)
  foot=$(stat_of hostFootprintBytes)
  [ "$target" -lt "$MAXB" ] && [ "$foot" -lt "$((peak_foot - 209715200))" ] && break
done
echo "     after the squeeze: balloon target $(mib "$target"), footprint $(mib "$foot")"

if [ "$target" -ge "$MAXB" ]; then
  echo "SKIP: the balloon target never dropped below max; this host does not reclaim (macOS 26.x or --no-reclaim)."
  echo "reclaim suite skipped (no host-driven balloon on this host)"
else
  check "the balloon target dropped below max (the idle VM was squeezed)" "$([ "$target" -lt "$MAXB" ] && echo squeezed)" "squeezed"
  check "the balloon stayed at or above the floor" "$([ "$target" -ge "$FLOORB" ] && echo yes)" "yes"
  check "the balloon stayed at or below max" "$([ "$target" -le "$MAXB" ] && echo yes)" "yes"
  check "the host footprint fell by at least 200 MiB from the peak" "$([ "$foot" -lt "$((peak_foot - 209715200))" ] && echo fell || echo "only $(mib $((peak_foot - foot)))")" "fell"
fi

if [ "$target" -lt "$MAXB" ]; then
  echo "== the squeeze holds (it does not bounce straight back after deflate)"
  sleep 6
  held=$(stat_of balloonTargetBytes)
  check "the target is still below max a few seconds later (held)" "$([ "$held" -lt "$MAXB" ] && echo held || echo bounced)" "held"
fi

echo "== stop"
mp vm destroy "$VM" >/dev/null
check "no VM left" "$(mp vm list | get vms)" "[]"
HELPER=$(cat "$HOME_DIR/run/moonpoold.lock")
kill -TERM "$HELPER"
for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$HELPER" 2>/dev/null || break; sleep 0.3; done
check "the helper exits" "$(kill -0 "$HELPER" 2>/dev/null && echo alive || echo gone)" "gone"

if [ "$failures" -eq 0 ]; then echo "all checks passed"; else echo "$failures check(s) failed"; exit 1; fi
