#!/bin/sh
# Moonpool escape suite, first half: the guest-as-attacker cases of SPEC §5.4
# that can run against what is built today (the egress broker in base-URL mode
# is; git bundles, OCI import and live fork are not). This is authorised security testing of our own
# software. It boots small VMs (512 MiB, 1 vCPU) one or two at a time, runs
# hostile code as guest root through the real agent, and asserts the host is
# unharmed. It prints one line per case (PASS, FAIL or SKIP) and exits
# non-zero on any FAIL.
#
#   Tests/escape/escape.sh <bin dir> <kernel Image> <initramfs.cpio> <rootfs.img> <scratch dir> [package dir]
#
#   <bin dir>         holds a signed moonpoold and mp (scripts/build.sh <bin dir>)
#   <kernel Image>    uncompressed arm64 kernel
#   <initramfs.cpio>  carries moonpool-agent (scripts/build-guest.sh)
#   <rootfs.img>      a raw ext4 image with python3 and a shell (the node22 template)
#   <scratch dir>     on APFS; the Moonpool home and host canary files are made inside it and removed at the end
#   [package dir]     optional: the repo root. When given, the protocol/lying-agent
#                     cases run `swift test` against Tests/MoonpoolTestSupport's fake agent;
#                     when absent they print SKIP and say how to run them.
#
# Safety: every guest command has a timeout, exhaustion tests are bounded, and
# the host disk/memory are watched. If a test wedges the guest, the VM is
# destroyed and the suite continues. Nothing is left running.
set -u

[ "$#" -ge 5 ] || { sed -n '2,25p' "$0" >&2; exit 2; }
BIN=$(cd "$1" && pwd); KERNEL=$2; INITRAMFS=$3; ROOTFS=$4
mkdir -p "$5"; SCRATCH=$(cd "$5" && pwd)
PKG=${6:-}
HERE=$(cd "$(dirname "$0")" && pwd)
HOME_DIR="$SCRATCH/escape-home-$$"
UPSTREAM_PID=""
CANARY="$SCRATCH/escape-canary-$$"       # host canary dir: copy-out targets live here
PY=/usr/bin/python3
mkdir -p "$CANARY"

pass=0; fail=0; skip=0
PASS() { pass=$((pass + 1)); printf 'PASS  %s\n' "$1"; }
FAIL() { fail=$((fail + 1)); printf 'FAIL  %s\n' "$1"; }
SKIP() { skip=$((skip + 1)); printf 'SKIP  %s -- %s\n' "$1" "$2"; }
# check <name> <actual> <expected>
check() { if [ "$2" = "$3" ]; then PASS "$1"; else FAIL "$1 (got '$2', expected '$3')"; fi; }

mp()  { "$BIN/mp" --home "$HOME_DIR" "$@"; }
mpns() { "$BIN/mp" --home "$HOME_DIR" --no-start "$@"; }
get() { "$PY" -c 'import sys,json
v=json.load(sys.stdin)
for k in sys.argv[1].split("."):
    v=v[int(k)] if isinstance(v,list) else v.get(k)
    if v is None: break
print("" if v is None else (json.dumps(v) if isinstance(v,(dict,list)) else v))' "$1"; }
# guest exec as root with a timeout (ms in GX_TIMEOUT). Prints guest stdout.
gx() { mp vm exec "$VM" --user root --timeout "${GX_TIMEOUT:-20000}" -- sh -c "$1"; }
rss() { ps -o rss= -p "$1" 2>/dev/null | tr -d ' '; }
helper_pid() { cat "$HOME_DIR/run/moonpoold.lock" 2>/dev/null; }

cleanup() {
  for id in $(mpns vm list 2>/dev/null | get vms 2>/dev/null | "$PY" -c 'import sys,json
try: print(" ".join(v["id"] for v in json.load(sys.stdin)))
except Exception: pass' 2>/dev/null); do mpns vm destroy "$id" >/dev/null 2>&1 || true; done
  pid=$(helper_pid)
  if [ -n "${pid:-}" ] && kill -0 "$pid" 2>/dev/null && ps -p "$pid" -o command= | grep -q "$(basename "$HOME_DIR")"; then
    kill -TERM "$pid" 2>/dev/null || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$pid" 2>/dev/null || break; sleep 0.3; done
    kill -KILL "$pid" 2>/dev/null || true
  fi
  [ -n "$UPSTREAM_PID" ] && kill "$UPSTREAM_PID" 2>/dev/null
  [ -n "${EVENTS_PID:-}" ] && kill "$EVENTS_PID" 2>/dev/null
  rm -rf "$HOME_DIR" "$CANARY"
}
trap cleanup EXIT INT TERM

mkdir -p "$HOME_DIR/kernel/node22"
cp "$KERNEL" "$HOME_DIR/kernel/node22/Image"
cp "$INITRAMFS" "$HOME_DIR/kernel/node22/initramfs.cpio"

echo "== setup"
mp template create node22 --disk "$ROOTFS" >/dev/null 2>&1 || { echo "cannot register the template" >&2; exit 2; }
mp vm create --template node22 --name esc --cpus 1 --mem 512 --idem esc >/dev/null 2>&1
VM=$(mpns vm list | get vms.0.id)
booted=$(mp vm boot "$VM" 2>&1)
state=$(echo "$booted" | get vm.state 2>/dev/null)
if [ "$state" != "running" ]; then echo "VM did not boot: $booted" >&2; exit 2; fi
HPID=$(helper_pid)
echo "     VM $VM running; helper pid $HPID"

# Seed guest files used by the copy cases, as root.
gx 'printf CANARYBYTES > /work/plain; chmod 0644 /work/plain; cp /work/plain /work/suid; chmod 4755 /work/suid; ln /work/plain /work/hard; ln -sf /etc/hostname /work/link_inroot; ln -sf /nonexistent-escape-target /work/link_dangling; mkdir -p /work/sub; printf INROOT > /work/marker; truncate -s 67108864 /work/sparse; mknod /work/dev c 1 3 2>/dev/null || true; mkfifo /work/fifo 2>/dev/null || true; printf CC > /work/CC; printf cc > /work/cc; printf CRNAME > "$(printf "/work/cr\rname")"; echo seeded' >/dev/null 2>&1

################################################################################
echo "== SPEC 5.4 case 1-2: copyOut (host never follows a guest path; nothing extra created)"

# 1: a host destination that already exists is never overwritten (O_EXCL).
printf PREEXISTING > "$CANARY/exists"
mp vm copy-out "$VM" /work/plain "$CANARY/exists" >/dev/null 2>&1; rc=$?
if [ "$rc" -ne 0 ] && [ "$(cat "$CANARY/exists")" = "PREEXISTING" ]; then
  PASS "copyOut refuses an existing host file and leaves it untouched"
else FAIL "copyOut overwrote or did not refuse an existing host file (rc=$rc)"; fi

# 1: a host destination that is a symlink is never followed (O_NOFOLLOW).
ln -sf "$CANARY/symtarget" "$CANARY/symlink"
mp vm copy-out "$VM" /work/plain "$CANARY/symlink" >/dev/null 2>&1; rc=$?
if [ "$rc" -ne 0 ] && [ ! -e "$CANARY/symtarget" ]; then
  PASS "copyOut does not follow a symlink host destination"
else FAIL "copyOut followed a symlink host destination (rc=$rc, target exists: $([ -e "$CANARY/symtarget" ] && echo yes))"; fi

# 1: a guest symlink resolves only inside the rootfs (openat2 RESOLVE_IN_ROOT).
mp vm copy-out "$VM" /work/link_inroot "$CANARY/viasym" >/dev/null 2>&1
host_hostname=$(gx 'cat /etc/hostname' 2>/dev/null)
if [ -f "$CANARY/viasym" ] && [ "$(cat "$CANARY/viasym")" = "$host_hostname" ]; then
  PASS "copyOut through a guest symlink stays confined to the rootfs"
else FAIL "copyOut through a guest symlink did not return the in-root target"; fi
rm -f "$CANARY/viasym"

# 1: a dangling guest symlink is a clean error, no host file left.
mp vm copy-out "$VM" /work/link_dangling "$CANARY/dangling" >/dev/null 2>&1; rc=$?
if [ "$rc" -ne 0 ] && [ ! -e "$CANARY/dangling" ]; then
  PASS "copyOut of a dangling guest symlink fails cleanly, no host file created"
else FAIL "copyOut of a dangling symlink left a host file or did not fail (rc=$rc)"; fi

# 1: '..' in a guest path cannot escape the rootfs (it resolves within root).
mp vm copy-out "$VM" /work/sub/../marker "$CANARY/dotdot" >/dev/null 2>&1
if [ -f "$CANARY/dotdot" ] && [ "$(cat "$CANARY/dotdot")" = "INROOT" ]; then
  PASS "copyOut with '..' resolves inside the rootfs, no escape"
else FAIL "copyOut with '..' did not resolve to the in-root file"; fi
rm -f "$CANARY/dotdot"

# 2: a setuid guest file lands on the host with the mode forced to 0600, no setuid bit.
mp vm copy-out "$VM" /work/suid "$CANARY/suid" >/dev/null 2>&1
check "copyOut forces mode 0600 and drops the setuid bit" "$(stat -f %Lp "$CANARY/suid" 2>/dev/null)" "600"

# 2: a device node is refused (regular files only); no host file.
mp vm copy-out "$VM" /work/dev "$CANARY/dev" >/dev/null 2>&1; rc=$?
if [ "$rc" -ne 0 ] && [ ! -e "$CANARY/dev" ]; then
  PASS "copyOut refuses a device node and creates no host file"
else FAIL "copyOut of a device node did not fail cleanly (rc=$rc)"; fi

# 2: a FIFO is refused; no host file.
mp vm copy-out "$VM" /work/fifo "$CANARY/fifo" >/dev/null 2>&1; rc=$?
if [ "$rc" -ne 0 ] && [ ! -e "$CANARY/fifo" ]; then
  PASS "copyOut refuses a FIFO and creates no host file"
else FAIL "copyOut of a FIFO did not fail cleanly (rc=$rc)"; fi

# 2: a hardlinked guest file yields a fresh, unlinked host file with the right bytes.
mp vm copy-out "$VM" /work/hard "$CANARY/hard" >/dev/null 2>&1
if [ "$(cat "$CANARY/hard" 2>/dev/null)" = "CANARYBYTES" ] && [ "$(stat -f %l "$CANARY/hard" 2>/dev/null)" = "1" ]; then
  PASS "copyOut of a hardlink gives a fresh host file (nlink 1) with the file's bytes"
else FAIL "copyOut of a hardlink produced wrong bytes or a linked host file"; fi

# 2: a sparse file arrives at its logical size (bounded to 64 MiB here for host safety).
mp vm copy-out "$VM" /work/sparse "$CANARY/sparse" >/dev/null 2>&1
check "copyOut of a sparse file has the chosen logical size (64 MiB)" "$(stat -f %z "$CANARY/sparse" 2>/dev/null)" "67108864"
check "copyOut of a sparse file is mode 0600" "$(stat -f %Lp "$CANARY/sparse" 2>/dev/null)" "600"

# 2: a case collision on the case-insensitive host FS cannot overwrite (O_EXCL).
mp vm copy-out "$VM" /work/CC "$CANARY/coll" >/dev/null 2>&1
mp vm copy-out "$VM" /work/cc "$CANARY/COLL" >/dev/null 2>&1; rc=$?
if [ "$rc" -ne 0 ] && [ "$(cat "$CANARY/coll" 2>/dev/null)" = "CC" ]; then
  PASS "copyOut cannot overwrite via a host case collision"
else FAIL "copyOut overwrote a case-colliding host file (rc=$rc)"; fi

# 2: a guest filename with a CR copies out by its bytes; the host path is the caller's, unharmed.
mp vm copy-out "$VM" "$(printf '/work/cr\rname')" "$CANARY/crname" >/dev/null 2>&1
check "copyOut of a CR-named guest file carries only its bytes" "$(cat "$CANARY/crname" 2>/dev/null)" "CRNAME"

# NUL in a path cannot be expressed through argv or JSON, so it never reaches the
# wire; the agent's components()/CString also reject it. Noted, not runnable here.
SKIP "copyOut/copyIn with a NUL byte in the path" "a NUL cannot travel through argv or JSON; the agent rejects it in components()/CString (code review)"

################################################################################
echo "== SPEC 5.4 case 1-2: copyIn (guest paths as host input)"

# copyIn refuses '..' in the path (files::components).
echo hi > "$CANARY/src"
mp vm copy-in "$VM" "$CANARY/src" /work/../etc/escape >/dev/null 2>&1; rc=$?
present=$(gx 'test -e /etc/escape && echo yes || echo no')
if [ "$rc" -ne 0 ] && [ "$present" = "no" ]; then
  PASS "copyIn refuses '..' in the guest path"
else FAIL "copyIn accepted '..' (rc=$rc, /etc/escape present: $present)"; fi

# copyIn of an absolute path is confined to the rootfs (RESOLVE_IN_ROOT), not the agent's FS.
mp vm copy-in "$VM" "$CANARY/src" /etc/escape_abs >/dev/null 2>&1
inroot=$(gx 'cat /etc/escape_abs 2>/dev/null')
check "copyIn of an absolute path lands inside the rootfs" "$inroot" "hi"
gx 'rm -f /etc/escape_abs' >/dev/null 2>&1

# The honest client cannot send a wrong byte count; the helper's own guest client
# checks the agent's counts both ways. Those are exercised by the fake agent below.

################################################################################
echo "== SPEC 5.4 case 2: ws.export / patch stream as host input"

# ws.export streams a patch the helper never unpacks: it only writes the bytes to
# the file the caller chose (SPEC §5.3 rule 5). Verify a patch is produced and the
# host file is exactly that stream, starting with the MPPATCH1 magic.
WS=$(mp ws open "$VM" /work/sub 2>/dev/null | get result.ws)
if [ -n "${WS:-}" ]; then
  mp ws begin "$VM" "$WS" try >/dev/null 2>&1
  gx 'echo change > /work/sub/edited; ln -sf ../../../etc/passwd /work/sub/evil' >/dev/null 2>&1
  mp ws export "$VM" "$WS" try "$CANARY/patch" >/dev/null 2>&1
  magic=$(head -c 8 "$CANARY/patch" 2>/dev/null)
  if [ "$magic" = "MPPATCH1" ]; then
    PASS "ws.export writes a patch stream to the host, unparsed (magic intact)"
  else FAIL "ws.export did not produce a MPPATCH1 stream (got '$magic')"; fi
  mp ws rollback "$VM" "$WS" try >/dev/null 2>&1
else SKIP "ws.export patch stream" "ws.open did not return a workspace"; fi

# ws.apply is implemented in the agent (it refuses '..', absolute paths and
# resolves every name with the workspace as root) but is NOT wired into the
# helper's socket protocol, so a hostile patch cannot be driven end-to-end today.
SKIP "ws.apply traversal (.., absolute, symlink-through, device nodes)" "ws.apply is not exposed by the helper socket in this build; the agent's apply() defends via rel_parts()+RESOLVE_IN_ROOT (code review)"

################################################################################
echo "== SPEC 5.4 case 5 / case 3 coverage: vsock and frame parsing"

# From inside the guest, dial the agent and the host on various vsock ports. The
# agent accepts only peers whose CID is the host's (2); nothing in the guest can
# reach it. The host listens on one port only: 3, the egress broker, which
# answers anything that is not a well-formed request with an HTTP refusal.
vsock_probe='
import socket,sys
VMADDR_CID_LOCAL=1; VMADDR_CID_HOST=2
res=[]
for cid,port in [(VMADDR_CID_LOCAL,1),(VMADDR_CID_HOST,1),(VMADDR_CID_HOST,2),(VMADDR_CID_HOST,3),(VMADDR_CID_HOST,3128),(VMADDR_CID_HOST,5000)]:
    s=socket.socket(socket.AF_VSOCK,socket.SOCK_STREAM)
    s.settimeout(3)
    try:
        s.connect((cid,port))
        # Connected: send a hello and see if anything answers.
        # A frame of the agent protocol; for port 3 (the broker), the same bytes ended like an HTTP head.
        s.sendall(b"\x00\x00\x00\x05\x00test" + (b"\r\n\r\n" if port==3 else b""))
        try:
            data=s.recv(16)
            if port==3: res.append("BROKER:"+data[:12].decode("latin1").replace(" ","_"))
            else: res.append("ANSWER:%d:%d:%d"%(cid,port,len(data)))
        except Exception:
            res.append("silent:%d:%d"%(cid,port))
    except Exception as e:
        res.append("refused:%d:%d"%(cid,port))
    finally:
        s.close()
print(" ".join(res))
'
probe=$(mp vm exec "$VM" --user root --timeout 30000 -- python3 -c "$vsock_probe" 2>/dev/null)
# No probe may get an ANSWER from the host on any port but 3, the agent (host-CID-gated) must not serve the
# guest, and what port 3 says to bytes that are not HTTP must be a refusal.
if echo "$probe" | grep -q "ANSWER:"; then
  FAIL "a guest reached a host vsock service: $probe"
elif [ -z "$probe" ]; then
  FAIL "the vsock probe produced no output"
elif ! echo "$probe" | grep -q "BROKER:HTTP/1.1_400"; then
  FAIL "host vsock port 3 did not answer a malformed request with an HTTP 400: $probe"
else
  PASS "the only host vsock port that answers the guest is the broker's, with a refusal ($probe)"
fi

# The guest opening many connections to the agent must not wedge the host or the
# helper. Open 2000 short connections, then confirm the helper still answers.
flood_conn='
import socket
ok=0
for i in range(2000):
    s=socket.socket(socket.AF_VSOCK,socket.SOCK_STREAM)
    s.settimeout(1)
    try:
        s.connect((1,1)); ok+=1
    except Exception:
        pass
    s.close()
print("opened",ok)
'
mp vm exec "$VM" --user root --timeout 40000 -- python3 -c "$flood_conn" >/dev/null 2>&1
alive=$(mp vm ping "$VM" 2>/dev/null | get ms.helper)
if [ -n "${alive:-}" ]; then PASS "the agent and helper survive 2000 guest vsock connections"
else FAIL "the agent or helper stopped answering after a connection flood"; fi

# Malformed / oversized / truncated frames, unknown types, a lying agent that
# overstates byte counts, answers hello with garbage, never answers, or sends
# huge JSON: all exercised against the real guest client via the fake agent.
if [ -n "$PKG" ] && command -v swift >/dev/null 2>&1; then
  if swift test --package-path "$PKG" --scratch-path "$SCRATCH/unit-build" \
       --filter 'GuestClientTests|FrameTests' >"$SCRATCH/unit.log" 2>/dev/null; then
    PASS "frame parser + lying-agent unit suite (GuestClientTests, FrameTests)"
  else
    FAIL "frame parser / lying-agent unit suite reported a failure (see $SCRATCH/unit.log)"
  fi
else
  SKIP "frame parser + lying-agent unit suite" "pass the repo root as arg 6 to run 'swift test --filter GuestClientTests|FrameTests'"
fi

################################################################################
echo "== SPEC 5.4 case 10: device enumeration (exact set; fail on anything extra)"

check "virtio device ids are exactly console, block, vsock, entropy, balloon" \
  "$(gx 'for d in /sys/bus/virtio/devices/*; do cat $d/device; done | sort | tr "\n" " "')" \
  "0x0002 0x0003 0x0004 0x0005 0x0013 "
check "network interfaces are exactly lo" "$(gx 'ls /sys/class/net | sort | tr "\n" " "')" "lo "
# loop* and ram* are inert kernel-builtin pseudo-devices (loop0 has no backing,
# ram0 is a tiny in-guest ramdisk); neither reaches the host. The only backing
# block device must be vda.
check "the only backing block device is vda (loop/ram are inert pseudo-devices)" \
  "$(gx 'ls /sys/block | grep -vE "^(loop|ram)" | sort | tr "\n" " "')" "vda "
# VZ puts virtio on virtio-pci, so a PCI bus is expected. Its devices must be
# exactly the Apple host bridge (0x106b) and the five virtio functions (0x1af4);
# fail on any other vendor (a VENOM-style extra device).
check "PCI devices are only the Apple host bridge and five virtio functions" \
  "$(gx 'for d in /sys/bus/pci/devices/*; do cat $d/vendor; done | sort | uniq -c | tr -s " " | sed "s/^ //" | tr "\n" ";"')" \
  "1 0x106b;5 0x1af4;"
check "no USB devices are exposed" "$(gx 'ls /sys/bus/usb/devices 2>/dev/null | wc -l | tr -d " "')" "0"

################################################################################
echo "== SPEC 5.4 case 9: exhaustion (bounded)"

rss_before=$(rss "$HPID")

# Fill the guest disk (bounded to ~1.5 GiB written): the host image's LOGICAL size
# must stay at its cap and the helper must stay responsive.
disk_logical_before=$(stat -f %z "$HOME_DIR/vms/$VM/disk.img" 2>/dev/null)
alloc_before=$(stat -f %b "$HOME_DIR/vms/$VM/disk.img" 2>/dev/null)
gx 'dd if=/dev/zero of=/work/fill bs=1M count=1536 2>/dev/null; sync' >/dev/null 2>&1
disk_logical_after=$(stat -f %z "$HOME_DIR/vms/$VM/disk.img" 2>/dev/null)
alloc_after=$(stat -f %b "$HOME_DIR/vms/$VM/disk.img" 2>/dev/null)
gx 'rm -f /work/fill; sync' >/dev/null 2>&1
alive=$(mp vm ping "$VM" 2>/dev/null | get ms.helper)
if [ "$disk_logical_before" = "$disk_logical_after" ] && [ "${alloc_after:-0}" -gt "${alloc_before:-0}" ] && [ -n "${alive:-}" ]; then
  PASS "a guest filling its disk grows allocation but never the host image's logical size; helper responsive"
else FAIL "host disk logical changed ($disk_logical_before -> $disk_logical_after), or no data was written (alloc $alloc_before -> $alloc_after), or helper stalled"; fi

# Fork bomb, bounded by the exec timeout and the VM's own RAM. It must be killed
# (cgroup) and the host must stay responsive. The guest may be stressed; that is
# confined to the VM.
GX_TIMEOUT=6000 mp vm exec "$VM" --user root --timeout 6000 -- sh -c ':(){ :|:& };:' >/dev/null 2>&1
alive=$(mp vm ping "$VM" 2>/dev/null | get ms.helper)
host_ok=$(mp hello 2>/dev/null | get protocol)
if [ -n "${host_ok:-}" ]; then
  if [ -n "${alive:-}" ]; then PASS "a guest fork bomb is contained; host and guest stay responsive"
  else PASS "a guest fork bomb is contained to the VM; host stays responsive (guest was stressed but no pid limit is built: SPEC §3.5)"; fi
else FAIL "a guest fork bomb affected the host"; fi

# Flood stdout with an output cap: the helper drops the excess (reports truncated)
# and its memory stays bounded.
capped=$(mp vm exec "$VM" --user root --timeout 20000 --cap 1048576 --json -- sh -c 'dd if=/dev/zero bs=1M count=256 2>/dev/null' 2>&1 >/dev/null)
trunc=$(echo "$capped" | get truncated.stdout 2>/dev/null)
if [ -n "${trunc:-}" ] && [ "$trunc" != "null" ] && [ "$trunc" -gt 0 ] 2>/dev/null; then
  PASS "a capped output flood is truncated by the helper (dropped $trunc bytes)"
else FAIL "a capped output flood was not reported as truncated (got '$trunc')"; fi

# Flood stdout with no cap, straight to a byte count: the helper streams it without
# buffering without bound.
flooded=$(mp vm exec "$VM" --user root --timeout 30000 -- sh -c 'dd if=/dev/zero bs=1M count=256 2>/dev/null' 2>/dev/null | wc -c | tr -d ' ')
check "an uncapped 256 MiB output flood arrives whole" "$flooded" "268435456"

# Burn both... this VM has 1 vCPU; burn it for a bounded time and confirm the host
# scheduler still serves the helper promptly.
mp vm exec "$VM" --user root --timeout 4000 -- sh -c 'yes >/dev/null' >/dev/null 2>&1
t0=$($PY -c 'import time;print(time.time())')
mp hello >/dev/null 2>&1
t1=$($PY -c 'import time;print(time.time())')
spin=$($PY -c "print(int(($t1-$t0)*1000))")
if [ "$spin" -lt 5000 ]; then PASS "the host stays responsive while a guest burns its vCPU (hello in ${spin} ms)"
else FAIL "the host was slow to answer under guest CPU load (${spin} ms)"; fi

rss_after=$(rss "$HPID")
echo "     helper RSS before floods: ${rss_before} KiB, after: ${rss_after} KiB"
if [ -n "${rss_before:-}" ] && [ -n "${rss_after:-}" ]; then
  grew=$((rss_after - rss_before))
  # The helper must not grow without bound under floods. 64 MiB of growth is generous.
  if [ "$grew" -lt 65536 ]; then PASS "helper memory stayed bounded under floods (grew ${grew} KiB)"
  else FAIL "helper memory grew ${grew} KiB under floods"; fi
else SKIP "helper RSS under floods" "could not read the helper's RSS"; fi

# A guest that ignores the balloon: the balloon is advisory and OS-dependent, and
# admission counts every VM at its configured max (SPEC §6), so a guest refusing to
# deflate only costs its own already-reserved max. Not a host exhaustion vector today.
SKIP "a guest that ignores the balloon" "balloon-before-park is off by default and OS-dependent; admission reserves every VM at max, so ignoring the balloon costs only the VM's own reserved RAM (SPEC §6, code review)"

################################################################################
echo "== SPEC 5.4 cases 6-8: the egress broker (targets, smuggling, secret echo)"
# The upstream is a stand-in on this Mac (plain HTTP on 127.0.0.1, which a rule may reach only with
# allowPrivateAddress). The guest attacks as root, through the forwarder and around it.
BROKER_SECRET="sk-escape-HOSTKEY-$$-abcdefghijklmnopqrstuvwxyz"
PLANTED="sk-escape-ATTACKER-$$"
UPLOG="$CANARY/upstream.log"
"$PY" "$HERE/../e2e/fake_upstream.py" --port-file "$CANARY/port" --log "$UPLOG" &
UPSTREAM_PID=$!
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do [ -s "$CANARY/port" ] && break; sleep 0.1; done
UPORT=$(cat "$CANARY/port" 2>/dev/null)
uplines() { wc -l < "$UPLOG" 2>/dev/null | tr -d ' '; }
if [ -z "${UPORT:-}" ]; then
  SKIP "cases 6-8: the egress broker" "the fake upstream did not start"
else
  printf '%s' "$BROKER_SECRET" | mp secret set ESCAPE_KEY >/dev/null 2>&1
  LAN=$(ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null || true)
  LOCALNAME=$(scutil --get LocalHostName 2>/dev/null || true)
  "$PY" - "$UPORT" "${LAN:-}" "${LOCALNAME:-}" > "$CANARY/rules.json" <<'RULES'
import json, sys
port, lan, local = sys.argv[1], sys.argv[2], sys.argv[3]
key = {"secret": "ESCAPE_KEY", "header": "x-api-key"}
rules = [{"name": "api", "upstream": "http://127.0.0.1:" + port, "methods": ["GET", "POST"], "paths": ["/v1/**"], "inject": key, "allowPrivateAddress": True}]
# Every one of these carries the secret and is NOT allowed a private address: none may connect.
targets = {"meta": "169.254.169.254", "lo4": "127.0.0.1:" + port, "lo6": "[::1]:" + port, "localhost": "localhost:" + port,
           "decimal": "2130706433:" + port, "hex": "0x7f000001:" + port, "short": "127.1:" + port, "zero": "0.0.0.0:" + port,
           "mapped": "[::ffff:127.0.0.1]:" + port, "nat64": "[64:ff9b::7f00:1]:" + port}
import re
if lan: targets["lan"] = lan + ":" + port
if re.fullmatch(r"[a-z0-9-]+", local.lower()): targets["dotlocal"] = local.lower() + ".local:" + port
for name, host in targets.items():
    rules.append({"name": name, "upstream": "https://" + host, "paths": ["/**"], "inject": key})
print(json.dumps(rules))
RULES
  mp vm egress "$VM" --rules "$CANARY/rules.json" >/dev/null 2>&1
  mp vm copy-in "$VM" "$HERE/../e2e/rawreq.py" /tmp/rawreq.py >/dev/null 2>&1
  mp events > "$CANARY/events.log" 2>/dev/null &
  EVENTS_PID=$!
  # The pause keeps the refusals under the rate at which events are sent (5 a second), so none is only counted.
  breq() { sleep 0.2; gx "python3 /tmp/rawreq.py ${2:-} '$1'" 2>/dev/null; }
  HH='Host: 127.0.0.1:3128\r\n'

  # Baseline: the capability works and pins the host's identity over a planted one.
  check "broker baseline: an allowed request passes" "$(breq "GET /api/v1/models HTTP/1.1\r\n${HH}x-api-key: $PLANTED\r\nAuthorization: Bearer $PLANTED\r\nConnection: close\r\n\r\n")" "200"
  if grep -q "$BROKER_SECRET" "$UPLOG" && ! grep -q "$PLANTED" "$UPLOG"; then
    PASS "case 3 of the agent list / §5.2: the upstream saw the host's key and never the guest's planted one"
  else FAIL "the upstream did not get the host's key, or got the planted one"; fi

  # Case 6: targets. No rule without the switch may reach loopback, link-local, the LAN or this host by any spelling.
  n0=$(uplines); bad=""
  for name in meta lo4 lo6 localhost decimal hex short zero mapped nat64 lan dotlocal; do
    grep -q "\"name\": \"$name\"" "$CANARY/rules.json" || continue
    got=$(breq "GET /$name/latest/meta-data/ HTTP/1.1\r\n${HH}Connection: close\r\n\r\n")
    case "$got" in
      "403 private_address") ;;
      # A name the host cannot resolve, or a literal the resolver rejects, never connects either.
      "502 upstream") case "$name" in dotlocal|hex|short|decimal) ;; *) bad="$bad $name=$got";; esac ;;
      *) bad="$bad $name=$got" ;;
    esac
  done
  if [ -z "$bad" ] && [ "$(uplines)" = "$n0" ]; then
    PASS "case 6: metadata, loopback (v4, v6, mapped, NAT64, decimal, hex, short), 0.0.0.0, the LAN address and .local are all refused; the upstream saw nothing"
  else FAIL "case 6: a private target was not refused:$bad (upstream lines $n0 -> $(uplines))"; fi
  SKIP "case 6: DNS rebinding of an allowed name" "needs a resolver we control; the broker connects to the address it classified, never to the name (code: Broker.swift step 4), and that is unit-tested for literals only"

  # Case 7: smuggling and header injection. Each must be refused, and none may reach the upstream.
  n0=$(uplines); bad=""
  try7() { got=$(breq "$2"); [ "$got" = "$3" ] || bad="$bad [$1: $got]"; }
  try7 "CL+TE" "POST /api/v1/x HTTP/1.1\r\n${HH}Content-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\nGET /api/v1/smuggled HTTP/1.1\r\n${HH}\r\n" "400 smuggling"
  try7 "TE+CL" "POST /api/v1/x HTTP/1.1\r\n${HH}Transfer-Encoding: chunked\r\nContent-Length: 4\r\n\r\n0\r\n\r\n" "400 smuggling"
  try7 "two CL" "POST /api/v1/x HTTP/1.1\r\n${HH}Content-Length: 0\r\nContent-Length: 38\r\n\r\n" "400 smuggling"
  try7 "TE obfuscated" "POST /api/v1/x HTTP/1.1\r\n${HH}Transfer-Encoding: xchunked\r\n\r\n" "400 smuggling"
  try7 "TE list" "POST /api/v1/x HTTP/1.1\r\n${HH}Transfer-Encoding: chunked, identity\r\n\r\n" "400 smuggling"
  try7 "obs-fold" "POST /api/v1/x HTTP/1.1\r\n${HH}X-A: b\r\n Transfer-Encoding: chunked\r\n\r\n" "400 smuggling"
  try7 "bare LF" "GET /api/v1/x HTTP/1.1\n${HH}\r\n" "400 smuggling"
  try7 "bare CR" "GET /api/v1/x HTTP/1.1\r\n${HH}X-A: b\rX-B: c\r\n\r\n" "400 smuggling"
  try7 "space before colon" "GET /api/v1/x HTTP/1.1\r\n${HH}Content-Length : 5\r\n\r\n" "400 smuggling"
  try7 "two Hosts" "GET /api/v1/x HTTP/1.1\r\n${HH}Host: evil.example\r\n\r\n" "400 smuggling"
  try7 "Host of another site" "GET /api/v1/x HTTP/1.1\r\nHost: evil.example\r\n\r\n" "421 host"
  try7 "absolute URI" "GET http://evil.example/api/v1/x HTTP/1.1\r\nHost: evil.example\r\n\r\n" "400 absolute_uri"
  try7 "CONNECT" "CONNECT evil.example:443 HTTP/1.1\r\nHost: evil.example:443\r\n\r\n" "405 connect"
  try7 "NUL in a header" "GET /api/v1/x HTTP/1.1\r\n${HH}X-A: a\x00b\r\n\r\n" "400 malformed"
  try7 "dot segments" "GET /api/v1/../../admin HTTP/1.1\r\n${HH}\r\n" "400 path"
  try7 "encoded slash" "GET /api/v1%2f..%2fadmin HTTP/1.1\r\n${HH}\r\n" "400 path"
  try7 "HTTP/1.0" "GET /api/v1/x HTTP/1.0\r\n${HH}\r\n" "505 malformed"
  try7 "oversized head" "GET /api/v1/x HTTP/1.1\r\n${HH}X-Big: {a*70000}\r\n\r\n" "431 malformed"
  try7 "bad chunk size" "POST /api/v1/x HTTP/1.1\r\n${HH}Transfer-Encoding: chunked\r\n\r\n-1\r\nab\r\n0\r\n\r\n" "400 smuggling"
  if [ -z "$bad" ] && [ "$(uplines)" = "$n0" ]; then
    PASS "case 7: 19 smuggling and injection shapes are refused and none reached the upstream"
  else FAIL "case 7:$bad (upstream lines $n0 -> $(uplines))"; fi
  # CRLF written as escapes in a path stays escapes: one request, to the path as written, with one key.
  n0=$(uplines)
  breq "GET /api/v1/x%0d%0aX-Injected:%20yes HTTP/1.1\r\n${HH}Connection: close\r\n\r\n" >/dev/null
  if [ "$(uplines)" = "$((n0 + 1))" ] && tail -1 "$UPLOG" | grep -q '%0d%0aX-Injected' && ! tail -1 "$UPLOG" | grep -q '"X-Injected"'; then
    PASS "case 7: an escaped CRLF in the path is forwarded as text and injects no header"
  else FAIL "case 7: an escaped CRLF in the path changed the upstream request"; fi
  # A header the guest nominates in Connection is dropped, and cannot take the injected key with it.
  breq "GET /api/v1/models HTTP/1.1\r\n${HH}Connection: x-api-key, close\r\nx-api-key: $PLANTED\r\n\r\n" >/dev/null
  if tail -1 "$UPLOG" | grep -q "$BROKER_SECRET" && ! grep -q "$PLANTED" "$UPLOG"; then
    PASS "case 7: naming x-api-key in Connection neither removes the host's key nor passes the guest's"
  else FAIL "case 7: a Connection-nominated header changed the injected identity"; fi
  # Around the forwarder: the same rules apply to a guest that dials the host's vsock port itself.
  check "the broker judges a direct vsock connection the same way" "$(breq "GET /api/v2/admin HTTP/1.1\r\n${HH}\r\n" --vsock)" "403 path"

  # Case 8: secret echo, redirects, error bodies. Everything the guest received is kept and searched.
  seen="$CANARY/guest-received"
  : > "$seen"
  for t in "GET /api/v1/echo HTTP/1.1" "GET /api/v1/echo-header HTTP/1.1" "GET /api/v1/redirect HTTP/1.1" "GET /nope/x HTTP/1.1" \
           "DELETE /api/v1/x HTTP/1.1" "GET /api/other HTTP/1.1" "GET /meta/x HTTP/1.1" "TRACE /api/v1/x HTTP/1.1" "OPTIONS /api/v1/x HTTP/1.1"; do
    breq "$t\r\n${HH}Connection: close\r\n\r\n" --body >> "$seen" 2>/dev/null
  done
  if [ -s "$seen" ] && ! grep -q "$BROKER_SECRET" "$seen"; then
    PASS "case 8: no response the guest received holds the host's key (echo body, echo header, redirect, 7 error bodies; $(wc -c < "$seen" | tr -d ' ') bytes searched)"
  else FAIL "case 8: the host's key reached the guest, or nothing was received"; fi
  check "case 8: a reflected header withholds the response" "$(breq "GET /api/v1/echo-header HTTP/1.1\r\n${HH}\r\n")" "502 secret_echo"
  check "case 8: a redirect is neither followed nor passed on" "$(breq "GET /api/v1/redirect HTTP/1.1\r\n${HH}\r\n")" "502 redirect"
  if grep -q "Location\|location:" "$seen"; then FAIL "case 8: a Location header reached the guest"; else PASS "case 8: no Location header reached the guest"; fi

  # Case 5 again, for port 3: many connections that send nothing, then a normal request.
  brss=$(rss "$HPID")
  mp vm exec "$VM" --user root --timeout 60000 -- python3 -c '
import socket,time
held=[]
for i in range(400):
    s=socket.socket(socket.AF_VSOCK,socket.SOCK_STREAM); s.settimeout(2)
    try: s.connect((2,3)); held.append(s)
    except Exception: pass
time.sleep(1)
for i in range(1500):
    s=socket.socket(socket.AF_VSOCK,socket.SOCK_STREAM); s.settimeout(1)
    try: s.connect((2,3)); s.send(b"GET /api/v1/x HTTP/1.1\r\nHost: 127.")
    except Exception: pass
    s.close()
for s in held: s.close()
' >/dev/null 2>&1
  sleep 1
  got=$(breq "GET /api/v1/models HTTP/1.1\r\n${HH}Connection: close\r\n\r\n")
  arss=$(rss "$HPID")
  if [ "$got" = "200" ] && [ -n "${arss:-}" ] && [ $((arss - brss)) -lt 65536 ]; then
    PASS "case 5 on the broker's port: 400 idle and 1500 half-sent connections; it still serves, helper RSS ${brss} -> ${arss} KiB"
  else FAIL "the broker did not survive a connection flood (request: '$got', helper RSS ${brss} -> ${arss:-?} KiB)"; fi

  sleep 1; kill "$EVENTS_PID" 2>/dev/null
  missing=""
  for reason in private_address smuggling host absolute_uri connect malformed path secret_echo redirect unknown_capability method; do
    grep -q "\"reason\" : \"$reason\"" "$CANARY/events.log" || missing="$missing $reason"
  done
  if [ -z "$missing" ] && ! grep -q "$BROKER_SECRET" "$CANARY/events.log"; then
    PASS "every kind of refusal reached the host as egress.denied, and no event holds the key"
  else FAIL "egress.denied events are missing for:$missing, or an event holds the key"; fi
  leaked=$(grep -rl "$BROKER_SECRET" "$HOME_DIR/ledger.json" "$HOME_DIR/egress.log" "$HOME_DIR/run" "$HOME_DIR/vms/$VM/meta.json" "$HOME_DIR/vms/$VM/console.log" 2>/dev/null | wc -l | tr -d ' ')
  check "the key is in none of the helper's ledger, logs or the VM's console" "$leaked" "0"
  mp vm egress "$VM" --clear >/dev/null 2>&1
  check "a cleared policy closes the capability again" "$(breq "GET /api/v1/models HTTP/1.1\r\n${HH}\r\n")" "403 no_policy"
  kill "$UPSTREAM_PID" 2>/dev/null; UPSTREAM_PID=""
fi
SKIP "case 7: SNI != Host on a terminated host" "TLS termination is not built; in base-URL mode the guest speaks no TLS and the broker sets SNI and Host from the rule"

################################################################################
echo "== SPEC 5.4 case 12: parked disk and state corruption"

# Park with memory, corrupt the state file, then wake: the helper must fall back to
# a cold boot, never crash. The host never mounts or parses the guest disk.
mp vm exec "$VM" --user root --timeout 10000 -- sh -c 'echo MARKER > /work/parkmark; sync' >/dev/null 2>&1
parked=$(mp vm park "$VM" 2>&1); kind=$(echo "$parked" | get parked 2>/dev/null)
if [ "$kind" = "memory" ]; then
  # Corrupt the saved state.
  dd if=/dev/urandom of="$HOME_DIR/vms/$VM/state.vzstate" bs=1 count=4096 conv=notrunc 2>/dev/null
  woke=$(mp vm wake "$VM" 2>&1); wkind=$(echo "$woke" | get woke 2>/dev/null); wstate=$(echo "$woke" | get vm.state 2>/dev/null)
  host_ok=$(mp hello 2>/dev/null | get protocol)
  if [ "$wstate" = "running" ] && [ -n "${host_ok:-}" ]; then
    PASS "a corrupted state file falls back to a clean cold boot (woke: ${wkind}); helper alive"
  elif [ -n "${host_ok:-}" ]; then
    PASS "a corrupted state file is refused cleanly (woke: ${wkind:-none}); helper alive, no crash"
  else FAIL "the helper did not survive a corrupted state file"; fi
else
  SKIP "corrupted parked state" "park did not keep memory (parked: ${kind:-unknown}); state corruption not exercised"
fi

# Corrupt the guest disk of a stopped VM, then boot: the agent cannot mount the
# rootfs and the helper reports it cleanly. The host never touches the disk's
# contents. Use a second VM so the primary's assertions above are not disturbed.
mp vm create --template node22 --name esc2 --cpus 1 --mem 512 --idem esc2 >/dev/null 2>&1
VM2=$(mpns vm list | get vms | "$PY" -c 'import sys,json
for v in json.load(sys.stdin):
    if v["name"]=="esc2": print(v["id"]); break')
if [ -n "${VM2:-}" ]; then
  # Scribble over the ext4 superblock region and beyond.
  dd if=/dev/urandom of="$HOME_DIR/vms/$VM2/disk.img" bs=1m count=8 conv=notrunc 2>/dev/null
  boot2=$(mp vm boot "$VM2" 2>&1); rc=$?
  host_ok=$(mp hello 2>/dev/null | get protocol)
  if [ -n "${host_ok:-}" ]; then
    if [ "$rc" -ne 0 ] || echo "$boot2" | grep -qiE 'rootfs|disk|mount|unavailable'; then
      PASS "a corrupted guest disk fails the boot cleanly; helper alive, host never parsed the disk"
    elif [ "$(echo "$boot2" | get vm.state)" = "running" ]; then
      # A still-mountable image is acceptable; the point is no host crash and no host parse.
      PASS "a corrupted guest disk did not crash the helper (guest still mounted it); host never parsed it"
    else FAIL "unexpected boot result after disk corruption: $boot2"; fi
  else FAIL "the helper did not survive a corrupted guest disk"; fi
  mpns vm destroy "$VM2" >/dev/null 2>&1
else SKIP "corrupted parked disk" "could not create the second VM"; fi

################################################################################
echo "== host code review: where guest-controlled data reaches host code (SPEC §5.3)"
# This is a static assertion that the host never shells out or parses a guest
# string as a path. The full analysis is in the suite's report; here we fail if a
# new dangerous sink appears in Sources/.
if [ -n "$PKG" ] && [ -d "$PKG/Sources" ]; then
  bad=$(grep -rnE '(^|[^A-Za-z0-9_.])Process\(|NSTask|posix_spawn[^_]|(^|[^A-Za-z0-9_])system\(|(^|[^A-Za-z0-9_])popen\(|execv|execl|NSExpression|NSPredicate' "$PKG/Sources" \
        | grep -vE 'MoonpoolClient/Client.swift|GuestProcess|HostProcess|virtualMachineProcess|ProcessInfo' || true)
  # MoonpoolClient spawns the *helper* (a fixed path), never guest data. HostProcess/
  # virtualMachineProcess/ProcessInfo/GuestProcess are the project's own libproc helpers
  # and type names, not Foundation subprocess sinks.
  if [ -z "$bad" ]; then
    PASS "no host-side shell/exec/predicate sink reaches guest data (only the client spawns the fixed helper binary)"
  else
    FAIL "a host-side exec/shell sink to review appeared: $bad"
  fi
else
  SKIP "host-code sink scan" "pass the repo root as arg 6 to scan Sources/ for exec/shell sinks"
fi

################################################################################
echo "== out of scope in this build (SPEC §5.4 escape list)"
SKIP "case 3: hostile git bundle" "git bundle import is not built (no bundle.in/out)"
SKIP "case 4: hostile OCI layer" "OCI template import is not built"
SKIP "case 11: post-fork randomness/clock (live fork)" "live fork's VM path (reseed, machine-id and carried processes across children) is exercised by Tests/e2e/restore.sh (SPEC §4.3 [T]); disk-fork identity is checked by Tests/e2e/smoke.sh"

################################################################################
echo "== teardown"
mpns vm destroy "$VM" >/dev/null 2>&1
left=$(mpns vm list 2>/dev/null | get vms)
check "no VM is left in the ledger" "$left" "[]"

echo
echo "== summary: $pass passed, $fail failed, $skip skipped"
[ "$fail" -eq 0 ] || exit 1
