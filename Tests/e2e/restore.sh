#!/bin/sh
# End-to-end check of the restore machinery with real VMs (SPEC §4.3 live fork, §4.4 steps 4-5):
#
#   - restore hooks run after every restore, not on a cold boot (/etc/moonpool/restore.d/*);
#   - the generation notice is written (/run/moonpool/generation) and counts the restores;
#   - a process that registered a pidfile in /run/moonpool/generation.d/ gets SIGUSR2 on a restore;
#   - a live fork carries running processes and the files they hold into each child, reseeds randomness
#     (boot_id and /dev/urandom differ per child), gives each child its own machine-id, and each child is an
#     independent VM (reachable by its own id; destroying one leaves the others).
#
#   Tests/e2e/restore.sh <bin dir> <kernel Image> <initramfs.cpio> <rootfs.img> <scratch dir>
#
#   <rootfs.img>   a raw image with a shell and python3 (the node22 template)
#   <scratch dir>  on APFS; the Moonpool home is made inside it and removed at the end
#
# A long-lived process must live in the agent's root PID namespace to be carried by a fork and to be
# reachable by SIGUSR2 (a process inside an exec.start namespace is not, SPEC §4.4). The only way to start one
# is a restore hook, so the hook starts a watcher daemon that holds a nonce in memory, writes it to a file and
# re-writes it to a log on SIGUSR2. It boots one 512 MiB VM and forks two 512 MiB children; nothing is left.
set -eu

[ "$#" -eq 5 ] || { sed -n '2,20p' "$0" >&2; exit 2; }
BIN=$(cd "$1" && pwd); KERNEL=$2; INITRAMFS=$3; ROOTFS=$4
mkdir -p "$5"; SCRATCH=$(cd "$5" && pwd)
HOME_DIR="$SCRATCH/restore-home-$$"
WORK="$SCRATCH/restore-work-$$"
PY=/usr/bin/python3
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
# Guest exec as root with a timeout; $1 the VM, $2 the shell command.
gxv() { mp vm exec "$1" --user root --timeout "${GX_TIMEOUT:-60000}" -- sh -c "$2"; }
gx() { gxv "$VM" "$1"; }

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
  rm -rf "$HOME_DIR" "$WORK"
}
trap cleanup EXIT INT TERM

mkdir -p "$HOME_DIR/kernel/e2e" "$WORK"
cp "$KERNEL" "$HOME_DIR/kernel/e2e/Image"
cp "$INITRAMFS" "$HOME_DIR/kernel/e2e/initramfs.cpio"

# The watcher daemon: started by the restore hook, it detaches into its own session (so it outlives the
# hook), holds a random nonce in memory, writes it to /work/nonce, registers its pid for SIGUSR2, and on each
# SIGUSR2 appends the in-memory nonce to /run/sigusr2.log. A fork that carries it live will carry that nonce.
cat > "$WORK/watcher.py" <<'WATCHER'
import os, signal, time
signal.signal(signal.SIGHUP, signal.SIG_IGN)
os.setsid()
nonce = os.urandom(12).hex()
pid = os.getpid()
try:
    with open("/work/nonce", "w") as f:
        f.write(nonce)
except OSError:
    pass
def on_usr2(signum, frame):
    try:
        with open("/run/sigusr2.log", "a") as f:
            f.write("usr2 %s\n" % nonce)
    except OSError:
        pass
signal.signal(signal.SIGUSR2, on_usr2)
try:
    os.makedirs("/run/moonpool/generation.d", exist_ok=True)
except OSError:
    pass
with open("/run/moonpool/generation.d/watcher", "w") as f:
    f.write(str(pid))
while True:
    time.sleep(1)
WATCHER

# The restore hook: records that it ran (with the generation), and starts the watcher once — if one is
# already alive (it survived the park/wake or the fork), it does nothing, so there is exactly one daemon.
cat > "$WORK/10-watch" <<'HOOK'
#!/bin/sh
echo "ran gen=$MOONPOOL_GENERATION" >> /run/hook-ran.log
mkdir -p /run/moonpool/generation.d
pf=/run/moonpool/generation.d/watcher
if [ -f "$pf" ] && kill -0 "$(cat "$pf" 2>/dev/null)" 2>/dev/null; then exit 0; fi
python3 /etc/moonpool/watcher.py >/dev/null 2>&1 &
exit 0
HOOK

echo "== boot a VM and install the restore hook + watcher"
mp template create base --disk "$ROOTFS" >/dev/null
VM=$(mp vm create --template base --name restore --cpus 2 --mem 512 | get vm.id)
check "running" "$(mp vm boot "$VM" | get vm.state)" "running"
gx 'mkdir -p /etc/moonpool/restore.d'
mp vm copy-in "$VM" "$WORK/watcher.py" /etc/moonpool/watcher.py >/dev/null
mp vm copy-in "$VM" "$WORK/10-watch" /etc/moonpool/restore.d/10-watch --mode 0755 >/dev/null

echo "== on a cold boot nothing restarts: no hook runs, the generation file is the baseline"
check "generation file is 0 on first boot" "$(gx 'cat /run/moonpool/generation')" "0"
check "the hook did not run on a cold boot" "$(gx 'test -e /run/hook-ran.log && echo ran || echo absent')" "absent"
check "generation in the ledger is 0" "$(mp vm list | get vms.0.generation)" "0"

echo "== park then wake (generation 1): the hook runs and starts the watcher"
check "parked with memory" "$(mp vm park "$VM" | get parked)" "memory"
check "woke from memory" "$(mp vm wake "$VM" | get woke)" "memory"
check "the hook ran after the restore" "$(gx 'grep -c "ran gen=1" /run/hook-ran.log')" "1"
check "the generation file holds the new generation" "$(gx 'cat /run/moonpool/generation')" "1"
# Wait for the detached watcher to register its pidfile, so the next restore is sure to find it.
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
  [ -n "$(gx 'test -f /run/moonpool/generation.d/watcher && cat /run/moonpool/generation.d/watcher || true')" ] && break
  sleep 0.5
done
# The pid is the daemon's in the agent's root PID namespace; an exec runs in its own namespace and cannot
# address it (SPEC §4.4), so liveness is proven below by SIGUSR2 reaching it, not by `kill` from an exec.
DPID=$(gx 'cat /run/moonpool/generation.d/watcher 2>/dev/null')
check "the watcher registered a pidfile in generation.d" "$([ -n "$DPID" ] && echo yes)" "yes"
NONCE=$(gx 'cat /work/nonce')
check "the watcher wrote its in-memory nonce to a file" "$([ -n "$NONCE" ] && echo yes)" "yes"
SIG_BEFORE=$(gx 'test -f /run/sigusr2.log && wc -l < /run/sigusr2.log | tr -d " " || echo 0')

echo "== park then wake again (generation 2): the registered process gets SIGUSR2"
check "parked with memory" "$(mp vm park "$VM" | get parked)" "memory"
check "woke from memory" "$(mp vm wake "$VM" | get woke)" "memory"
check "the hook ran again after this restore" "$(gx 'grep -c "ran gen=2" /run/hook-ran.log')" "1"
check "the generation file now holds 2" "$(gx 'cat /run/moonpool/generation')" "2"
check "the ledger counts two restores" "$(mp vm list | get vms.0.generation)" "2"
SIG_AFTER=$(gx 'wc -l < /run/sigusr2.log | tr -d " "')
# A signal reaching the daemon proves it also survived the park/wake: a dead process handles nothing.
check "the restore delivered SIGUSR2 to the registered process (which thus survived the park/wake)" "$([ "$SIG_AFTER" -gt "$SIG_BEFORE" ] && echo signaled || echo "no ($SIG_BEFORE -> $SIG_AFTER)")" "signaled"
check "the signal handler ran with the carried in-memory nonce" "$(gx "grep -c 'usr2 $NONCE' /run/sigusr2.log | tr -d ' '")" "$(gx 'wc -l < /run/sigusr2.log | tr -d " "')"

echo "== live fork (SPEC §4.3): two children carry the running watcher and its file, reseeded and distinct"
BID_BEFORE=$(gx 'cat /proc/sys/kernel/random/boot_id')
SIG_FORK=$(gx 'wc -l < /run/sigusr2.log | tr -d " "')
forks=$(mp vm fork "$VM" --count 2 --live)
check "two children" "$(echo "$forks" | get vms | "$PY" -c 'import sys,json; print(len(json.load(sys.stdin)))')" "2"
C1=$(echo "$forks" | get vms.0.id); C2=$(echo "$forks" | get vms.1.id)
check "child 1 is running (restored live, no cold boot)" "$(echo "$forks" | get vms.0.state)" "running"
check "child 2 is running" "$(echo "$forks" | get vms.1.state)" "running"
check "children are generation 3" "$(echo "$forks" | get vms.0.generation)" "3"

MID_P=$(gx 'cat /etc/machine-id')
BID_P=$(gx 'cat /proc/sys/kernel/random/boot_id')
UR_P=$(gx 'od -An -tx1 -N16 /dev/urandom | tr -d " "')
i=0
for C in "$C1" "$C2"; do
  i=$((i + 1))
  check "child $i is reachable by its own id" "$(gxv "$C" 'echo ok')" "ok"
  check "child $i carries the file the process wrote (same nonce)" "$(gxv "$C" 'cat /work/nonce')" "$NONCE"
  # The fork restore signalled the carried watcher, which wrote its (carried, in-memory) nonce again. A
  # running daemon that answers a signal and emits its in-memory nonce could only have been carried live (a
  # disk-only clone would cold-boot with no daemon); this is the live-process-carry proof.
  csig=$(gxv "$C" 'wc -l < /run/sigusr2.log | tr -d " "')
  check "child $i: the carried watcher got SIGUSR2 on the fork restore" "$([ "$csig" -gt "$SIG_FORK" ] && echo signaled || echo "no ($SIG_FORK -> $csig)")" "signaled"
  check "child $i: that signal wrote the carried in-memory nonce (live memory, not just the disk)" "$(gxv "$C" "tail -1 /run/sigusr2.log")" "usr2 $NONCE"
  mid=$(gxv "$C" 'cat /etc/machine-id')
  bid=$(gxv "$C" 'cat /proc/sys/kernel/random/boot_id')
  ur=$(gxv "$C" 'od -An -tx1 -N16 /dev/urandom | tr -d " "')
  eval "MID_$i=\$mid; BID_$i=\$bid; UR_$i=\$ur"
  check "child $i has its own machine-id (differs from the parent)" "$([ "$mid" != "$MID_P" ] && [ -n "$mid" ] && echo own)" "own"
  check "child $i boot_id was reseeded (differs from the parent)" "$([ "$bid" != "$BID_P" ] && [ -n "$bid" ] && echo new)" "new"
  check "child $i /dev/urandom differs from the parent" "$([ "$ur" != "$UR_P" ] && [ -n "$ur" ] && echo differ)" "differ"
done
check "the two children differ from each other in machine-id" "$([ "$MID_1" != "$MID_2" ] && echo distinct)" "distinct"
check "the two children differ from each other in boot_id (each reseeded independently)" "$([ "$BID_1" != "$BID_2" ] && echo distinct)" "distinct"
check "the two children differ from each other in /dev/urandom" "$([ "$UR_1" != "$UR_2" ] && echo distinct)" "distinct"

echo "== each child is an independent VM: destroying one leaves the other"
mp vm destroy "$C1" >/dev/null
check "the destroyed child is gone from the ledger" "$(mp vm list | get vms | "$PY" -c 'import sys,json; print(" ".join(v["id"] for v in json.load(sys.stdin)))' | grep -c "$C1" || true)" "0"
check "the other child is still reachable" "$(gxv "$C2" 'echo ok')" "ok"
check "and still carries the nonce" "$(gxv "$C2" 'cat /work/nonce')" "$NONCE"
check "the parent is still reachable" "$(gx 'echo ok')" "ok"

echo "== stop"
mp vm destroy "$C2" >/dev/null
mp vm destroy "$VM" >/dev/null
check "no VM left" "$(mp vm list | get vms)" "[]"
HELPER=$(cat "$HOME_DIR/run/moonpoold.lock")
kill -TERM "$HELPER"
for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$HELPER" 2>/dev/null || break; sleep 0.3; done
check "the helper exits" "$(kill -0 "$HELPER" 2>/dev/null && echo alive || echo gone)" "gone"

if [ "$failures" -eq 0 ]; then echo "all checks passed"; else echo "$failures check(s) failed"; exit 1; fi
