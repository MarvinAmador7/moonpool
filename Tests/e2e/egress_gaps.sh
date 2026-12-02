#!/bin/sh
# End-to-end check of the egress broker gaps that were unit-tested but not yet exercised by the VM e2e suite
# (SPEC §5.1 "As built"): encoded and compressed secret-echo detection, query-string credential stripping on
# an injected host, and counter/budget persistence across a helper restart. Optionally (SLOW=1) the total
# request deadline. A real VM and a local TLS stand-in; no real API host is contacted and no key is needed.
#
#   [SLOW=1] Tests/e2e/egress_gaps.sh <bin dir> <kernel Image> <initramfs.cpio> <rootfs.img> <scratch dir>
#
#   <rootfs.img>   a raw image with curl and python3 (the node22 template)
#   <scratch dir>  on APFS; the Moonpool home, a test CA and the stand-in's log are made inside it
#
# SLOW=1 adds the request-deadline case, which waits out the broker's 120 s deadline (not configurable), so it
# is off by default. It boots one 512 MiB VM and leaves no helper and no server behind.
set -eu

[ "$#" -eq 5 ] || { sed -n '2,16p' "$0" >&2; exit 2; }
BIN=$(cd "$1" && pwd); KERNEL=$2; INITRAMFS=$3; ROOTFS=$4
mkdir -p "$5"; SCRATCH=$(cd "$5" && pwd)
HERE=$(cd "$(dirname "$0")" && pwd)
HOME_DIR="$SCRATCH/gaps-home-$$"
WORK="$SCRATCH/gaps-work-$$"
PY=/usr/bin/python3
SECRET="sk-host-SECRET-$$-abcdefghijklmnopqrstuvwxyz0123"
PLANTED="sk-guest-PLANTED-$$"
failures=0
UPSTREAM_PID=""; EVENTS_PID=""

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
gx() { mp vm exec "$VM" --timeout "${GX_TIMEOUT:-60000}" -- sh -c "$1"; }
# The status and the refusal's reason of one request from the guest: "<status> <x-moonpool-denied>".
verdict() { gx "curl -sS -m ${CURL_M:-25} -o /dev/null -D - $1 | tr -d '\r' | awk 'NR==1{s=\$2} tolower(\$1)==\"x-moonpool-denied:\"{r=\$2} END{print s, r}'"; }
upstream_saw() { "$PY" -c 'import sys,json
rows=[json.loads(l) for l in open(sys.argv[1]) if l.strip()]
print(eval(sys.argv[2]))' "$WORK/upstream.log" "$1"; }
# The whole secret in every encoding the broker scans for, one per line, so the guest-side search is complete.
secret_forms() { "$PY" -c 'import sys,base64
s=sys.argv[1].encode()
print(sys.argv[1]); print(base64.b64encode(s).decode()); print(s.hex())
print("".join("%%%02X"%b for b in s)); print("".join("%%%02x"%b for b in s))' "$SECRET"; }
# One capability counter from vm.egress, by capability name.
cap() { mp vm egress "$VM" | "$PY" -c 'import sys,json
s=json.load(sys.stdin)
for c in s["capabilities"]:
    if c["name"]==sys.argv[1]: print(c[sys.argv[2]]); break
else: print("")' "$1" "$2"; }

cleanup() {
  [ -n "$EVENTS_PID" ] && kill "$EVENTS_PID" 2>/dev/null || true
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
  [ -n "$UPSTREAM_PID" ] && kill "$UPSTREAM_PID" 2>/dev/null || true
  rm -rf "$HOME_DIR" "$WORK"
}
trap cleanup EXIT INT TERM

mkdir -p "$HOME_DIR/kernel/e2e" "$WORK"
cp "$KERNEL" "$HOME_DIR/kernel/e2e/Image"
cp "$INITRAMFS" "$HOME_DIR/kernel/e2e/initramfs.cpio"

echo "== a TLS stand-in with a CA made for this run, and the host's secret"
(
  cd "$WORK"
  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.pem -subj "/CN=moonpool gaps CA" -days 7 2>/dev/null
  /usr/bin/openssl req -newkey rsa:2048 -nodes -keyout leaf.key -out leaf.csr -subj "/CN=localhost" 2>/dev/null
  printf 'subjectAltName=DNS:localhost\nextendedKeyUsage=serverAuth\nbasicConstraints=CA:FALSE\n' > ext.cnf
  /usr/bin/openssl x509 -req -in leaf.csr -CA ca.pem -CAkey ca.key -CAcreateserial -out leaf.pem -days 7 -sha256 -extfile ext.cnf 2>/dev/null
)
"$PY" "$HERE/fake_upstream.py" --port-file "$WORK/port" --log "$WORK/upstream.log" --cert "$WORK/leaf.pem" --key "$WORK/leaf.key" &
UPSTREAM_PID=$!
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do [ -s "$WORK/port" ] && break; sleep 0.1; done
PORT=$(cat "$WORK/port")
check "the TLS stand-in listens" "$([ -n "$PORT" ] && echo yes)" "yes"
printf '%s' "$SECRET" | mp secret set GAPS_KEY >/dev/null

echo "== boot and set an injected capability"
mp template create base --disk "$ROOTFS" >/dev/null
VM=$(mp vm create --template base --name gaps --cpus 2 --mem 512 | get vm.id)
check "running" "$(mp vm boot "$VM" | get vm.state)" "running"
mp events > "$WORK/events.log" 2>/dev/null &
EVENTS_PID=$!
mp vm copy-in "$VM" "$WORK/ca.pem" /tmp/ca.pem >/dev/null
"$PY" - "$WORK" "$PORT" > "$WORK/rules.json" <<'EOF'
import json, sys
work, port = sys.argv[1], sys.argv[2]
print(json.dumps([{
    "name": "fake", "upstream": "https://localhost:" + port, "methods": ["GET", "POST"],
    "paths": ["/v1/models", "/v1/reflect-header", "/v1/reflect-body", "/v1/reflect-gzip", "/v1/reflect-deflate", "/v1/slow"],
    "caFile": work + "/ca.pem", "allowPrivateAddress": True,
    "inject": {"secret": "GAPS_KEY", "header": "x-api-key"},
}]))
EOF
mp vm egress "$VM" --rules "$WORK/rules.json" >/dev/null
check "a baseline request works and injects the host's secret" "$(gx "curl -sS -m 25 http://127.0.0.1:3128/fake/v1/models | $PY -c 'import sys,json; print(json.load(sys.stdin)[\"data\"][0][\"id\"])'")" "fake-model"
check "the upstream got the host's secret" "$(upstream_saw 'dict((k.lower(),v) for k,v in rows[-1]["headers"]).get("x-api-key")')" "$SECRET"

echo "== an echoed secret is withheld: encoded in a response header (502 secret_echo)"
for enc in base64 hex percent; do
  check "header echo ($enc) is withheld" "$(verdict "http://127.0.0.1:3128/fake/v1/reflect-header?enc=$enc")" "502 secret_echo"
done

echo "== an echoed secret is withheld: compressed in the body (502 secret_echo)"
check "a gzip-compressed echo is withheld" "$(verdict http://127.0.0.1:3128/fake/v1/reflect-gzip)" "502 secret_echo"
check "a deflate-compressed echo is withheld" "$(verdict http://127.0.0.1:3128/fake/v1/reflect-deflate)" "502 secret_echo"

echo "== an uncompressed body echo is cut before the secret"
secret_forms > "$WORK/forms"
for enc in base64 hex percent; do
  body=$(gx "curl -sS -m 25 'http://127.0.0.1:3128/fake/v1/reflect-body?enc=$enc' 2>&1 || true")
  hit=$(printf '%s' "$body" | grep -Ff "$WORK/forms" | wc -l | tr -d ' ')
  check "the guest never receives the $enc-encoded secret in the body" "$hit" "0"
done

echo "== the guest never receives the secret in any encoding, from any of those responses"
all=$(for p in 'reflect-header?enc=base64' 'reflect-header?enc=hex' 'reflect-header?enc=percent' reflect-gzip reflect-deflate 'reflect-body?enc=base64' 'reflect-body?enc=hex' 'reflect-body?enc=percent'; do
  gx "curl -sS -m 25 -D - 'http://127.0.0.1:3128/fake/v1/$p' 2>&1 || true"
done)
check "no secret form reached the guest across all reflect endpoints" "$(printf '%s' "$all" | grep -Ff "$WORK/forms" | wc -l | tr -d ' ')" "0"
check "the reason reached the host as secret_echo" "$(grep -c '"reason" : "secret_echo"' "$WORK/events.log" | "$PY" -c 'import sys; print("yes" if int(sys.stdin.read())>0 else "no")')" "yes"

echo "== query-string credential stripping on an injected host"
gx "curl -sS -m 25 'http://127.0.0.1:3128/fake/v1/models?api_key=$PLANTED&token=$PLANTED&foo=bar' >/dev/null"
check "the upstream kept the harmless query parameter" "$(upstream_saw '"foo=bar" in rows[-1]["path"]')" "True"
check "the upstream never saw the guest's api_key" "$(upstream_saw '"api_key" in rows[-1]["path"]')" "False"
check "nor its token" "$(upstream_saw '"token" in rows[-1]["path"]')" "False"
check "and the planted value is nowhere in the upstream log" "$(grep -c "$PLANTED" "$WORK/upstream.log" || true)" "0"

echo "== counters and budget survive a helper restart"
before_req=$(cap fake requests)
before_used=$(mp vm egress "$VM" | get used.requests)
check "some requests have been counted" "$([ "${before_req:-0}" -ge 5 ] && echo yes)" "yes"
# Give the opportunistic flush a moment, then stop the helper cleanly (teardown forces a final flush).
sleep 3
kill "$EVENTS_PID" 2>/dev/null || true; EVENTS_PID=""
HELPER=$(cat "$HOME_DIR/run/moonpoold.lock")
kill -TERM "$HELPER"
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do kill -0 "$HELPER" 2>/dev/null || break; sleep 0.3; done
check "the helper exited" "$(kill -0 "$HELPER" 2>/dev/null && echo alive || echo gone)" "gone"
check "a new helper starts" "$(mp hello | get helper | cut -d/ -f1)" "moonpoold"
after_req=$(cap fake requests)
after_used=$(mp vm egress "$VM" | get used.requests)
check "the capability's request counter survived the restart" "$after_req" "$before_req"
check "the budget's use survived the restart" "$after_used" "$before_used"
check "the counters are on disk at vms/<id>/egress.counters (0600)" "$(stat -f %Lp "$HOME_DIR/vms/$VM/egress.counters")" "600"

if [ "${SLOW:-0}" = "1" ]; then
  echo "== the request deadline cuts an over-long request (SLOW=1; waits out the 120 s deadline)"
  # The VM may have stopped when the helper restarted; bring it back so the broker can serve.
  state=$(mp vm list | "$PY" -c 'import sys,json; print(json.load(sys.stdin)["vms"][0]["state"])')
  [ "$state" = "parked" ] && mp vm wake "$VM" >/dev/null
  [ "$state" = "stopped" ] && mp vm boot "$VM" >/dev/null
  mp vm egress "$VM" --rules "$WORK/rules.json" >/dev/null
  check "an upstream that never answers in time is cut with 504 deadline" "$(CURL_M=150 GX_TIMEOUT=160000 verdict 'http://127.0.0.1:3128/fake/v1/slow?delay=130')" "504 deadline"
else
  echo "== (set SLOW=1 to also exercise the 120 s request deadline; skipped by default)"
fi

echo "== stop"
for id in $(mp --no-start vm list 2>/dev/null | get vms 2>/dev/null | "$PY" -c 'import sys,json
try: print(" ".join(v["id"] for v in json.load(sys.stdin)))
except Exception: pass'); do mp vm destroy "$id" >/dev/null 2>&1 || true; done
check "no VM left" "$(mp vm list | get vms)" "[]"
mp secret delete GAPS_KEY >/dev/null
HELPER=$(cat "$HOME_DIR/run/moonpoold.lock")
kill -TERM "$HELPER"
for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$HELPER" 2>/dev/null || break; sleep 0.3; done
check "the helper exits" "$(kill -0 "$HELPER" 2>/dev/null && echo alive || echo gone)" "gone"

if [ "$failures" -eq 0 ]; then echo "all checks passed"; else echo "$failures check(s) failed"; exit 1; fi
