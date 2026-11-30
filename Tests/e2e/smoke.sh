#!/bin/sh
# End-to-end check of moonpoold with real VMs, driven through the socket with mp.
#
#   Tests/e2e/smoke.sh <bin dir> <kernel Image> <initramfs.cpio> <rootfs.img> <scratch dir>
#
#   <bin dir>         holds a signed moonpoold and mp (scripts/build.sh <bin dir>)
#   <initramfs.cpio>  carries moonpool-agent (scripts/build-guest.sh)
#   <rootfs.img>      a raw btrfs image with a shell, to use as the template (scripts/build-template.sh)
#   <scratch dir>     on APFS; the Moonpool home is made inside it and removed at the end
#
# It boots 512 MiB VMs, two at a time at most (a verification makes one of its own), stops them all and
# leaves no helper behind.
# Timings are printed, not asserted: read them on a quiet host only.
set -eu

[ "$#" -eq 5 ] || { sed -n '2,12p' "$0" >&2; exit 2; }
BIN=$(cd "$1" && pwd); KERNEL=$2; INITRAMFS=$3; ROOTFS=$4
mkdir -p "$5"; SCRATCH=$(cd "$5" && pwd)
HOME_DIR="$SCRATCH/e2e-home-$$"
PY=/usr/bin/python3
failures=0

mp() { "$BIN/mp" --home "$HOME_DIR" "$@"; }
# get <json path> reads JSON on stdin and prints one value, e.g. get vm.id
get() { "$PY" -c 'import sys,json
v=json.load(sys.stdin)
for k in sys.argv[1].split("."):
    v=v[int(k)] if isinstance(v,list) else v.get(k)
    if v is None: break
print("" if v is None else (json.dumps(v) if isinstance(v,(dict,list)) else v))' "$1"; }
check() { # check <what> <actual> <expected>
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got '$2', expected '$3'"; failures=$((failures + 1)); fi
}
cleanup() {
  for id in $(mp --no-start vm list 2>/dev/null | get vms 2>/dev/null | "$PY" -c 'import sys,json
try: print(" ".join(v["id"] for v in json.load(sys.stdin)))
except Exception: pass' 2>/dev/null); do mp --no-start vm destroy "$id" >/dev/null 2>&1 || true; done
  if [ -f "$HOME_DIR/run/moonpoold.lock" ]; then
    pid=$(cat "$HOME_DIR/run/moonpoold.lock" 2>/dev/null || true)
    # The helper prints its home without /private, so match on the directory's own name.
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

echo "== helper"
check "hello names the helper" "$(mp hello | get helper | cut -d/ -f1)" "moonpoold"
check "socket mode" "$(stat -f %Lp "$HOME_DIR/run/moonpool.sock")" "600"
check "run directory mode" "$(stat -f %Lp "$HOME_DIR/run")" "700"
mp template create base --disk "$ROOTFS" >/dev/null
check "template listed" "$(mp template list | get templates.0.name)" "base"

echo "== create and boot"
created=$(mp vm create --template base --name e2e --cpus 2 --mem 512 --idem e2e-key)
VM=$(echo "$created" | get vm.id)
check "created" "$(echo "$created" | get created)" "True"
check "same idemKey, same VM" "$(mp vm create --template base --name e2e --cpus 2 --mem 512 --idem e2e-key | get vm.id)" "$VM"
booted=$(mp vm boot "$VM")
check "running" "$(echo "$booted" | get vm.state)" "running"
echo "     boot: helper $(echo "$booted" | get ms.helper) ms, guest $(echo "$booted" | get ms.guest) ms, phases $(echo "$booted" | get ms.phases)"

echo "== devices (SPEC 5.3 rule 3: exactly console, block, vsock, entropy, balloon; no network)"
devices=$(mp vm exec "$VM" -- sh -c 'for d in /sys/bus/virtio/devices/*; do cat $d/device; done | sort | tr "\n" " "')
check "virtio device ids" "$devices" "0x0002 0x0003 0x0004 0x0005 0x0013 "
check "network interfaces" "$(mp vm exec "$VM" -- sh -c 'ls /sys/class/net | tr "\n" " "')" "lo "

echo "== exec"
check "stdout" "$(mp vm exec "$VM" -- echo hello)" "hello"
set +e; mp vm exec "$VM" -- sh -c 'echo err >&2; exit 7' 2>"$SCRATCH/e2e-err.$$"; code=$?; set -e
check "exit code" "$code" "7"
check "stderr" "$(cat "$SCRATCH/e2e-err.$$")" "err"; rm -f "$SCRATCH/e2e-err.$$"
check "stdin" "$(echo typed | mp vm exec "$VM" --stdin -- cat)" "typed"
check "env and cwd" "$(mp vm exec "$VM" --env A=b --cwd /tmp -- sh -c 'echo $A $PWD')" "b /tmp"
check "20 MB of output arrives whole" "$(mp vm exec "$VM" -- sh -c 'head -c 20000000 /dev/zero' | wc -c | tr -d ' ')" "20000000"
set +e; mp vm exec "$VM" --timeout 300 -- sleep 30; code=$?; set -e
check "timeout" "$code" "124"
set +e; mp vm exec "$VM" -- /no/such/program 2>/dev/null; code=$?; set -e
check "a program that does not exist is an error" "$code" "1"
clock=$(mp vm exec "$VM" -- date +%s); now=$(date +%s)
check "guest clock within 5 s of the host's" "$([ $((now - clock)) -lt 5 ] && [ $((clock - now)) -lt 5 ] && echo yes)" "yes"
check "hostname from the handshake" "$(mp vm exec "$VM" -- hostname)" "e2e"

echo "== copy"
head -c 3000000 /dev/urandom > "$SCRATCH/e2e-in.$$"
check "copy in" "$(mp vm copy-in "$VM" "$SCRATCH/e2e-in.$$" /work/blob | get bytes)" "3000000"
check "copy out" "$(mp vm copy-out "$VM" /work/blob "$SCRATCH/e2e-out.$$" | get bytes)" "3000000"
check "bytes round trip" "$(cmp -s "$SCRATCH/e2e-in.$$" "$SCRATCH/e2e-out.$$" && echo same)" "same"
check "host file mode" "$(stat -f %Lp "$SCRATCH/e2e-out.$$")" "600"
set +e; mp vm copy-out "$VM" /work/blob "$SCRATCH/e2e-out.$$" 2>/dev/null; code=$?; set -e
check "an existing host file is not overwritten" "$code" "1"
ln -s "$SCRATCH/e2e-target.$$" "$SCRATCH/e2e-link.$$"
set +e; mp vm copy-out "$VM" /work/blob "$SCRATCH/e2e-link.$$" 2>/dev/null; code=$?; set -e
check "a symlink on the host is not followed" "$code$([ -e "$SCRATCH/e2e-target.$$" ] && echo " but the target was written")" "1"
rm -f "$SCRATCH/e2e-in.$$" "$SCRATCH/e2e-out.$$" "$SCRATCH/e2e-link.$$"

echo "== workspace"
mp vm exec "$VM" -- sh -c 'mkdir -p /work/repo && echo one > /work/repo/a && echo two > /work/repo/b' >/dev/null
# The project as it is before any attempt: the template that verification starts from.
mp template create work --vm "$VM" >/dev/null
opened=$(mp ws open "$VM" /work/repo)
WS=$(echo "$opened" | get result.ws); BASE=$(echo "$opened" | get result.base)
TX=$(mp ws begin "$VM" "$WS" try-edit | get result.tx)
mp vm exec "$VM" --ws "$WS" -- sh -c 'cd /work/repo && echo changed > a && rm b && echo new > c'
check "diff lists three changes" "$(mp ws diff "$VM" "$WS" | get result.total)" "3"
check "changed-since, by name" "$(mp ws changed-since "$VM" "$WS" try-edit | get result.total)" "3"
check "changed-since, by id" "$(mp ws changed-since "$VM" "$WS" "$TX" | get result.total)" "3"
PATCH="$SCRATCH/e2e-patch.$$"
check "export writes the patch" "$(mp ws export "$VM" "$WS" try-edit "$PATCH" >/dev/null && head -c 8 "$PATCH")" "MPPATCH1"
mp ws rollback "$VM" "$WS" try-edit >/dev/null
check "rollback restores the files" "$(mp vm exec "$VM" -- sh -c 'cat /work/repo/a /work/repo/b | tr "\n" " "')" "one two "
# A reference that is all digits is an id; the agent reads a JSON number as one.
TX=$(mp ws begin "$VM" "$WS" by-id | get result.tx)
check "rollback by id" "$(mp ws rollback "$VM" "$WS" "$TX" | get result.dropped.0.name)" "by-id"
BRANCH=$(mp ws branch "$VM" "$WS" 2 | get result.branches.0.id)
mp vm exec "$VM" --ws "$WS" --branch "$BRANCH" -- sh -c 'echo branch > /work/repo/only-here'
check "exec in a branch by id" "$(mp vm exec "$VM" --ws "$WS" --branch "$BRANCH" -- cat /work/repo/only-here)" "branch"
check "the head does not see the branch" "$(mp vm exec "$VM" -- sh -c 'test -e /work/repo/only-here && echo there || echo absent')" "absent"

echo "== clean-room verify (SPEC 3.4): a new VM from the template, the patch applied there, the VM destroyed"
# The verdict goes through a file: it holds output with backslashes, which sh's echo would rewrite.
VERDICT="$SCRATCH/e2e-verdict.$$"
say() { get "$1" < "$VERDICT"; }
mp verify --template work --patch "$PATCH" --base "$BASE" --cpus 2 --mem 512 --env WHO=judge \
  -- sh -c 'test "$(cat a)" = changed && test ! -e b && test "$(cat c)" = new && id -u && echo $WHO' \
  -- sh -c 'pwd; ls /sys/class/net | tr "\n" " "' > "$VERDICT"
check "the patch passes" "$(say passed)" "True"
check "checks run as uid 1000, with the environment given" "$(say checks.0.stdoutTail)" "$(printf '1000\njudge')"
check "in the workspace, with no network" "$(say checks.1.stdoutTail)" "$(printf '/work/repo\nlo ')"
check "the new guest reports the base" "$(say base)" "$BASE"
echo "     verify: helper $(say ms.helper) ms, phases $(say ms.phases), vmSeconds $(say vmSeconds)"
check "the template alone does not pass the same check" "$(mp verify --template work --mem 512 -- sh -c 'test "$(cat a)" = changed' | get passed)" "False"
set +e; mp verify --template work --patch "$PATCH" --mem 512 -- sh -c 'echo to-stderr >&2; exit 3' -- true > "$VERDICT"; code=$?; set -e
check "a failing check fails the verification and stops it" "$code $(say passed) $(say checks.0.code) $(say checks | "$PY" -c 'import sys,json; print(len(json.load(sys.stdin)))')" "1 False 3 1"
check "its output is kept on the host" "$(mp output "$(say checks.0.outputRef)" --stream stderr)" "to-stderr"
check "in files only the owner reads" "$(stat -f %Lp "$HOME_DIR/outputs") $(stat -f %Lp "$HOME_DIR/outputs/$(say checks.0.outputRef).stderr")" "700 600"
set +e; mp verify --template work --patch "$PATCH" --base git:0123456789abcdef0123456789abcdef01234567 --mem 512 -- true > "$VERDICT"; set -e
check "another base fails it before any check" "$(say passed) $(say error.code) $(say checks)" "False invalid []"
echo "this is not a patch" > "$PATCH.junk"
set +e; mp verify --template work --patch "$PATCH.junk" --mem 512 -- true > "$VERDICT"; set -e
check "bytes that are not a patch are refused by the guest" "$(say error.message | grep -c MPPATCH1)" "1"
check "the verification VMs are gone" "$(mp vm list | get vms | "$PY" -c 'import sys,json; print(len(json.load(sys.stdin)))')" "1"
check "and so is their memory" "$(mp capacity | get usedMb)" "512"
rm -f "$PATCH" "$PATCH.junk" "$VERDICT"
kept=$(mp vm exec "$VM" --keep-output --json -- echo kept 2>&1 >/dev/null | get outputRef)
check "an exec can keep its output too" "$(mp output "$kept")" "kept"

echo "== park and wake"
mp vm exec "$VM" -- sh -c 'echo marker > /work/mark' >/dev/null
boot_id=$(mp vm exec "$VM" -- cat /proc/sys/kernel/random/boot_id)
( mp vm exec "$VM" -- sleep 3 & ) ; sleep 0.5
set +e; mp vm park "$VM" >/dev/null 2>&1; code=$?; set -e
check "park refused while an exec is in flight" "$code" "1"
sleep 3
for round in 1 2 3; do
  parked=$(mp vm park "$VM")
  check "parked with memory ($round)" "$(echo "$parked" | get parked)" "memory"
  [ "$round" = 1 ] && check "exec on a parked VM is refused" "$(mp vm exec "$VM" -- true 2>&1 | grep -c unavailable)" "1"
  woke=$(mp vm wake "$VM")
  check "woke from memory ($round)" "$(echo "$woke" | get woke)" "memory"
  echo "     park $(echo "$parked" | get ms.helper) ms $(echo "$parked" | get ms.phases)"
  echo "     wake $(echo "$woke" | get ms.helper) ms $(echo "$woke" | get ms.phases)"
done
check "generation counts the wakes" "$(mp vm list | get vms.0.generation)" "3"
check "files survive" "$(mp vm exec "$VM" -- cat /work/mark)" "marker"
check "boot_id is new after a restore" "$([ "$(mp vm exec "$VM" -- cat /proc/sys/kernel/random/boot_id)" != "$boot_id" ] && echo new)" "new"
clock=$(mp vm exec "$VM" -- date +%s); now=$(date +%s)
check "clock set after the wake" "$([ $((now - clock)) -lt 5 ] && [ $((clock - now)) -lt 5 ] && echo yes)" "yes"
check "state file removed after the wake" "$([ -e "$HOME_DIR/vms/$VM/state.vzstate" ] && echo present || echo gone)" "gone"
check "footprint reported" "$([ "$(mp vm stats "$VM" | get stats.hostFootprintBytes)" -gt 1000000 ] && echo yes)" "yes"

echo "== pause, checkpoint, rollback, fork"
check "paused" "$(mp vm pause "$VM" | get vm.state)" "paused"
check "resumed" "$(mp vm resume "$VM" | get vm.state)" "running"
mp vm checkpoint "$VM" before >/dev/null
mp vm exec "$VM" -- sh -c 'echo after > /work/mark; sync' >/dev/null
mp vm rollback "$VM" before >/dev/null
check "rollback puts the disk back" "$(mp vm exec "$VM" -- cat /work/mark)" "marker"
FORK=$(mp vm fork "$VM" --count 1 | get vms.0.id)
mp vm boot "$FORK" >/dev/null
check "the fork has the parent's files" "$(mp vm exec "$FORK" -- cat /work/mark)" "marker"
check "and its own machine-id" "$([ "$(mp vm exec "$FORK" -- cat /etc/machine-id)" != "$(mp vm exec "$VM" -- cat /etc/machine-id)" ] && echo own)" "own"
check "capacity counts both" "$(mp capacity | get usedMb)" "1024"
mp vm destroy "$FORK" >/dev/null

echo "== a helper that dies"
helper=$(cat "$HOME_DIR/run/moonpoold.lock")
kill -KILL "$helper"; sleep 1
check "exec on a lost VM" "$(mp vm exec "$VM" -- true 2>&1 | grep -c vm_lost)" "1"
check "the lost VM boots again with its disk" "$(mp vm boot "$VM" >/dev/null && mp vm exec "$VM" -- cat /work/mark)" "marker"

echo "== create + boot to first answer, five times"
for round in 1 2 3 4 5; do
  start=$("$PY" -c 'import time; print(time.time())')
  id=$(mp vm create --template base --name "bench$round" --cpus 2 --mem 512 | get vm.id)
  booted=$(mp vm boot "$id")
  mp vm exec "$id" -- true
  end=$("$PY" -c 'import time; print(time.time())')
  echo "     $("$PY" -c "print(round(($end-$start)*1000))") ms wall with three mp processes; vm.boot alone: helper $(echo "$booted" | get ms.helper) ms, guest $(echo "$booted" | get ms.guest) ms"
  mp vm destroy "$id" >/dev/null
done
echo "     exec round trips (helper ms): $(for _ in 1 2 3 4 5; do mp vm exec "$VM" --json -- true 2>&1 | get ms.helper; done | tr '\n' ' ')"
echo "     agent pings (helper ms): $(for _ in 1 2 3 4 5; do mp vm ping "$VM" | get ms.helper; done | tr '\n' ' ')"

echo "== stop"
mp vm destroy "$VM" >/dev/null
check "no VM left in the ledger" "$(mp vm list | get vms)" "[]"
helper=$(cat "$HOME_DIR/run/moonpoold.lock")
kill -TERM "$helper"
for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$helper" 2>/dev/null || break; sleep 0.3; done
check "the helper exits on SIGTERM" "$(kill -0 "$helper" 2>/dev/null && echo alive || echo gone)" "gone"
check "and removes its socket" "$([ -e "$HOME_DIR/run/moonpool.sock" ] && echo present || echo gone)" "gone"

if [ "$failures" -eq 0 ]; then echo "all checks passed"; else echo "$failures check(s) failed"; exit 1; fi
