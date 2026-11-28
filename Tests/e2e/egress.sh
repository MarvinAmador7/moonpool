#!/bin/sh
# End-to-end check of the capability broker in base-URL mode (SPEC §5.1 mode 1, §5.2 rule 3, §11.1 spike 5),
# with a real VM and a fake upstream on this Mac. No API key is needed and no real API host is contacted.
#
#   Tests/e2e/egress.sh <bin dir> <kernel Image> <initramfs.cpio> <rootfs.img> <scratch dir>
#
#   <bin dir>         holds a signed moonpoold and mp (scripts/build.sh <bin dir>)
#   <initramfs.cpio>  carries moonpool-agent with the loopback forwarder (scripts/build-guest.sh)
#   <rootfs.img>      a raw ext4 image with curl, node and python3 (the node22 template)
#   <scratch dir>     on APFS; the Moonpool home, a test CA and the fake upstream's log are made inside it
#                     and removed at the end
#
# The fake upstream (Tests/e2e/fake_upstream.py) serves HTTPS on 127.0.0.1 with a certificate from a CA
# made here; the rule names that CA (caFile) and sets allowPrivateAddress, the switch that exists for this.
# It boots one 512 MiB VM, stops everything and leaves no helper and no server behind.
set -eu

[ "$#" -eq 5 ] || { sed -n '2,15p' "$0" >&2; exit 2; }
BIN=$(cd "$1" && pwd); KERNEL=$2; INITRAMFS=$3; ROOTFS=$4
mkdir -p "$5"; SCRATCH=$(cd "$5" && pwd)
HERE=$(cd "$(dirname "$0")" && pwd)
HOME_DIR="$SCRATCH/egress-home-$$"
WORK="$SCRATCH/egress-work-$$"
PY=/usr/bin/python3
SECRET="sk-host-REAL-$$-0123456789abcdefghijklmnopqrstuv"
ATTACKER="sk-attacker-OWN-KEY-$$"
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
verdict() { gx "curl -sS -m 20 -o /dev/null -D - $1 | tr -d '\r' | awk 'NR==1{s=\$2} tolower(\$1)==\"x-moonpool-denied:\"{r=\$2} END{print s, r}'"; }
# The same for bytes no client would send: $1 is the request with \r and \n written as escapes, and
# {a*70000} for a run of one byte. Tests/e2e/rawreq.py, copied into the guest, sends it and prints
# "<status> <reason>" for every response that came back on the connection.
raw() { gx "python3 /tmp/rawreq.py '$1'"; }
rss() { ps -o rss= -p "$1" 2>/dev/null | tr -d ' '; }
upstream_saw() { "$PY" -c 'import sys,json
# upstream_saw <log> <expr>: evaluates expr over the list of logged requests.
rows=[json.loads(l) for l in open(sys.argv[1]) if l.strip()]
print(eval(sys.argv[2]))' "$WORK/upstream.log" "$1"; }

# found <needle> <file or directory>...: the files that hold the needle, read in blocks (a disk image is
# 8 GiB of mostly holes with no line ends; grep would hold it in memory as one line).
found() { "$PY" - "$@" <<'FOUND'
import os, sys
needle = sys.argv[1].encode()
def holds(path):
    try:
        f = open(path, "rb")
    except OSError:
        return False
    with f:
        size, offset, tail = os.fstat(f.fileno()).st_size, 0, b""
        while offset < size:
            try:
                data = os.lseek(f.fileno(), offset, os.SEEK_DATA)   # skip holes
            except (OSError, AttributeError):
                data = offset
            if data != offset:
                offset, tail = data, b""
            f.seek(offset)
            block = f.read(8 << 20)
            if not block:
                break
            if needle in tail + block:
                return True
            tail = block[-len(needle):]
            offset += len(block)
    return False
for root in sys.argv[2:]:
    paths = [root] if os.path.isfile(root) else [os.path.join(d, n) for d, _, names in os.walk(root) for n in names]
    for path in paths:
        if os.path.isfile(path) and not os.path.islink(path) and holds(path):
            print(path)
FOUND
}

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

echo "== a fake upstream with TLS from a CA made for this run"
(
  cd "$WORK"
  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.pem -subj "/CN=moonpool e2e CA" -days 7 2>/dev/null
  /usr/bin/openssl req -newkey rsa:2048 -nodes -keyout leaf.key -out leaf.csr -subj "/CN=localhost" 2>/dev/null
  printf 'subjectAltName=DNS:localhost\nextendedKeyUsage=serverAuth\nbasicConstraints=CA:FALSE\n' > ext.cnf
  /usr/bin/openssl x509 -req -in leaf.csr -CA ca.pem -CAkey ca.key -CAcreateserial -out leaf.pem -days 7 -sha256 -extfile ext.cnf 2>/dev/null
)
"$PY" "$HERE/fake_upstream.py" --port-file "$WORK/port" --log "$WORK/upstream.log" --cert "$WORK/leaf.pem" --key "$WORK/leaf.key" &
UPSTREAM_PID=$!
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do [ -s "$WORK/port" ] && break; sleep 0.1; done
PORT=$(cat "$WORK/port")
check "the fake upstream listens" "$([ -n "$PORT" ] && echo yes)" "yes"

echo "== secrets (SPEC 3.2): a value goes in, names come out"
printf '%s\n' "$SECRET" | mp secret set FAKE_API_KEY >/dev/null
check "secret.list names it" "$(mp secret list | get secrets.0.name)" "FAKE_API_KEY"
check "and never holds the value" "$(mp secret list | grep -c "$SECRET" || true)" "0"
check "the file is 0600 in a 0700 directory" "$(stat -f %Lp "$HOME_DIR/secrets/FAKE_API_KEY") $(stat -f %Lp "$HOME_DIR/secrets")" "600 700"
check "a value on the command line is refused" "$(mp secret set X oops 2>&1 | grep -c 'value comes from stdin')" "1"

echo "== boot, with no policy yet"
mp template create base --disk "$ROOTFS" >/dev/null
VM=$(mp vm create --template base --name egress --cpus 2 --mem 512 | get vm.id)
check "running" "$(mp vm boot "$VM" | get vm.state)" "running"
HELPER=$(cat "$HOME_DIR/run/moonpoold.lock")
mp events > "$WORK/events.log" 2>/dev/null &
EVENTS_PID=$!
mp vm copy-in "$VM" "$HERE/rawreq.py" /tmp/rawreq.py >/dev/null
check "the guest still has only lo" "$(gx 'ls /sys/class/net | tr "\n" " "')" "lo "
check "without a policy every request is refused, and told why" "$(verdict http://127.0.0.1:3128/fake/v1/models)" "403 no_policy"

echo "== vm.setEgress with real rules, live"
"$PY" - "$WORK" "$PORT" > "$WORK/rules.json" <<'EOF'
import json, sys
work, port = sys.argv[1], sys.argv[2]
local = "https://localhost:" + port
paths = ["/v1/messages", "/v1/files", "/v1/models", "/v1/echo", "/v1/echo-header", "/v1/redirect", "/v1/big"]
print(json.dumps([
    {"name": "fake", "upstream": local, "methods": ["GET", "POST"], "paths": paths, "caFile": work + "/ca.pem",
     "allowPrivateAddress": True, "inject": {"secret": "FAKE_API_KEY", "header": "x-api-key"}},
    {"name": "bearer", "upstream": local, "methods": ["POST"], "paths": ["/v1/messages"], "caFile": work + "/ca.pem",
     "allowPrivateAddress": True, "inject": {"secret": "FAKE_API_KEY", "header": "authorization"}},
    {"name": "meta", "upstream": "https://169.254.169.254", "paths": ["/**"]},
    {"name": "loop", "upstream": "https://127.0.0.1:" + port, "paths": ["/**"], "caFile": work + "/ca.pem"},
    {"name": "name", "upstream": local, "paths": ["/**"], "caFile": work + "/ca.pem"},
    {"name": "sysroots", "upstream": local, "paths": ["/**"], "allowPrivateAddress": True},
    {"name": "wrongname", "upstream": "https://127.0.0.1:" + port, "paths": ["/**"], "caFile": work + "/ca.pem", "allowPrivateAddress": True},
]))
EOF
set_out=$(mp vm egress "$VM" --rules "$WORK/rules.json")
check "seven rules set" "$(echo "$set_out" | get egress.policy.rules | "$PY" -c 'import sys,json; print(len(json.load(sys.stdin)))')" "7"
check "rules at loopback and link-local literals are flagged to the owner" "$(echo "$set_out" | get warnings | "$PY" -c 'import sys,json; print(len(json.load(sys.stdin)))')" "2"
check "an http:// upstream without the switch is not accepted" "$(mp vm egress "$VM" --rule '{"name":"x","upstream":"http://example.com","paths":["/"]}' 2>&1 | grep -c 'in clear')" "1"

echo "== the attacker's own key (SPEC 5.2): planted in the guest, never seen by the upstream"
out=$(gx "curl -sS -m 20 http://127.0.0.1:3128/fake/v1/messages -H 'x-api-key: $ATTACKER' -H 'Authorization: Bearer $ATTACKER' -H 'Cookie: s=$ATTACKER' -H 'content-type: application/json' -d '{\"stream\":false}'")
check "curl gets the upstream's answer" "$(echo "$out" | get content.0.text)" "hello from the fake upstream"
check "the upstream got the host's secret" "$(upstream_saw 'dict((k.lower(),v) for k,v in rows[-1]["headers"]).get("x-api-key")')" "$SECRET"
check "and nothing the guest planted" "$(grep -c "$ATTACKER" "$WORK/upstream.log" || true)" "0"
check "no Authorization or Cookie header at all" "$(upstream_saw 'sorted(k.lower() for k,v in rows[-1]["headers"] if k.lower() in ("authorization","cookie"))')" "[]"
check "the upstream's Host is the rule's, not the guest's" "$(upstream_saw 'dict((k.lower(),v) for k,v in rows[-1]["headers"]).get("host")')" "localhost:$PORT"
out=$(gx "node -e 'fetch(\"http://127.0.0.1:3128/bearer/v1/messages\",{method:\"POST\",headers:{\"authorization\":\"Bearer $ATTACKER\",\"x-api-key\":\"$ATTACKER\",\"content-type\":\"application/json\"},body:JSON.stringify({stream:false})}).then(r=>r.json()).then(j=>console.log(j.content[0].text))'")
check "node fetch works through an authorization rule" "$out" "hello from the fake upstream"
check "the upstream got Bearer and the host's secret" "$(upstream_saw 'dict((k.lower(),v) for k,v in rows[-1]["headers"]).get("authorization")')" "Bearer $SECRET"
check "still nothing the guest planted" "$(grep -c "$ATTACKER" "$WORK/upstream.log" || true)" "0"
check "Set-Cookie from the upstream does not reach the guest" "$(gx "curl -sS -m 20 -D - -o /dev/null http://127.0.0.1:3128/fake/v1/models | grep -ci set-cookie || true")" "0"

echo "== streaming: server-sent events arrive as they are sent"
stamps=$(gx "curl -sS -N -m 30 http://127.0.0.1:3128/fake/v1/messages -H 'content-type: application/json' -d '{\"stream\":true}' | while IFS= read -r line; do case \"\$line\" in data:*) echo \"\$(date +%s.%N) \$line\";; esac; done")
echo "$stamps" | sed 's/^/     /'
check "five events" "$(echo "$stamps" | grep -c data:)" "5"
spread=$(echo "$stamps" | "$PY" -c 'import sys
t=[float(l.split()[0]) for l in sys.stdin if l.strip()]
gaps=[b-a for a,b in zip(t,t[1:])]
print("incremental" if len(t)==5 and min(gaps)>0.15 and t[-1]-t[0]>0.9 else "batched: %s" % gaps)')
check "spread over time, not delivered at once (the upstream waits 300 ms between events)" "$spread" "incremental"

echo "== a 50 MB upload is relayed with bounded helper memory"
gx 'head -c 52428800 /dev/urandom > /tmp/blob; sha256sum /tmp/blob | cut -d" " -f1 > /tmp/blob.sha' >/dev/null
want=$(gx 'cat /tmp/blob.sha')
rss_before=$(rss "$HELPER")
out=$(GX_TIMEOUT=180000 gx "curl -sS -m 170 -X POST http://127.0.0.1:3128/fake/v1/files -H 'x-api-key: $ATTACKER' -H 'content-type: application/octet-stream' --data-binary @/tmp/blob")
rss_after=$(rss "$HELPER")
check "the upstream received 52428800 bytes" "$(echo "$out" | get bytes)" "52428800"
check "with the same SHA-256 as in the guest" "$(echo "$out" | get sha256)" "$want"
out=$(GX_TIMEOUT=180000 gx "curl -sS -m 170 -X POST http://127.0.0.1:3128/fake/v1/files -H 'Transfer-Encoding: chunked' -H 'content-type: application/octet-stream' --data-binary @/tmp/blob")
rss_chunked=$(rss "$HELPER")
check "a chunked upload of the same file arrives whole too" "$(echo "$out" | get sha256)" "$want"
check "the upload carried the host's key, not the planted one" "$(upstream_saw 'dict((k.lower(),v) for k,v in rows[-2]["headers"]).get("x-api-key")')" "$SECRET"
rss_downs=""
for round in 1 2 3; do
  down=$(GX_TIMEOUT=180000 gx 'curl -sS -m 170 "http://127.0.0.1:3128/fake/v1/big?n=52428800" | wc -c')
  check "a 50 MB download arrives whole ($round)" "$down" "52428800"
  rss_down=$(rss "$HELPER"); rss_downs="$rss_downs $rss_down"
done
echo "     helper RSS in KiB: before $rss_before, after the 50 MB upload $rss_after, after the chunked one $rss_chunked, after each of three 50 MB downloads:$rss_downs"
grew=$((rss_down - rss_before))
check "helper memory grew by less than 32 MiB over 250 MB relayed" "$([ "$grew" -lt 32768 ] && echo bounded || echo "grew ${grew} KiB")" "bounded"

echo "== everything outside a capability is refused (status, reason)"
before=$(wc -l < "$WORK/upstream.log" | tr -d ' ')
check "an unknown capability" "$(verdict http://127.0.0.1:3128/npm/left-pad)" "404 unknown_capability"
check "a method the rule does not list" "$(verdict '-X DELETE http://127.0.0.1:3128/fake/v1/models')" "403 method"
check "a path the rule does not list" "$(verdict http://127.0.0.1:3128/fake/v1/admin)" "403 path"
check "a dot segment past the allowed path" "$(verdict '--path-as-is http://127.0.0.1:3128/fake/v1/models/../admin')" "400 path"
check "CONNECT (the proxy does not tunnel)" "$(gx "curl -sS -m 20 -o /dev/null -w '%{http_connect}' -x http://127.0.0.1:3128 https://api.anthropic.com/v1/messages 2>/dev/null || true")" "405"
check "an absolute URI to another host" "$(verdict '-x http://127.0.0.1:3128 http://evil.example/fake/v1/models')" "400 absolute_uri"
check "a Host header naming another host" "$(verdict "-H 'Host: evil.example' http://127.0.0.1:3128/fake/v1/models")" "421 host"
check "a redirect to another host is not followed and not passed on" "$(verdict '-L http://127.0.0.1:3128/fake/v1/redirect')" "502 redirect"
check "a rule at 169.254.169.254 without the switch" "$(verdict http://127.0.0.1:3128/meta/latest/meta-data/)" "403 private_address"
check "a rule at 127.0.0.1 without the switch" "$(verdict http://127.0.0.1:3128/loop/v1/models)" "403 private_address"
check "a rule at a name that resolves to loopback, without the switch" "$(verdict http://127.0.0.1:3128/name/v1/models)" "403 private_address"
check "an upstream whose certificate is not from a trusted root is an error" "$(verdict http://127.0.0.1:3128/sysroots/v1/models)" "502 upstream"
check "so is one whose certificate is for another name (it says localhost, the rule says 127.0.0.1)" "$(verdict http://127.0.0.1:3128/wrongname/v1/models)" "502 upstream"
H='Host: 127.0.0.1:3128\r\n'
check "smuggling: Content-Length with Transfer-Encoding" "$(raw "POST /fake/v1/messages HTTP/1.1\r\n${H}Content-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\nGET /fake/v1/admin HTTP/1.1\r\n${H}\r\n")" "400 smuggling"
check "smuggling: two Content-Length headers" "$(raw "POST /fake/v1/messages HTTP/1.1\r\n${H}Content-Length: 0\r\nContent-Length: 44\r\n\r\n")" "400 smuggling"
check "smuggling: a folded header line (obs-fold)" "$(raw "POST /fake/v1/messages HTTP/1.1\r\n${H}Transfer-Encoding: chunked\r\n Content-Length: 4\r\n\r\n")" "400 smuggling"
check "smuggling: a bare LF as a line end" "$(raw "GET /fake/v1/models HTTP/1.1\n${H}\r\n")" "400 smuggling"
check "smuggling: a space before the colon" "$(raw "POST /fake/v1/messages HTTP/1.1\r\n${H}Transfer-Encoding : chunked\r\n\r\n")" "400 smuggling"
check "smuggling: a chunk size with an extension" "$(raw "POST /fake/v1/messages HTTP/1.1\r\n${H}Transfer-Encoding: chunked\r\n\r\n2;x=y\r\n{}\r\n0\r\n\r\n")" "400 smuggling"
check "a head larger than 64 KiB" "$(raw "GET /fake/v1/models HTTP/1.1\r\n${H}X-Big: {a*70000}\r\n\r\n")" "431 malformed"
check "a second request hidden after a body is judged on its own" "$(raw "POST /fake/v1/messages HTTP/1.1\r\n${H}Content-Length: 2\r\n\r\n{}GET /fake/v1/admin HTTP/1.1\r\n${H}x-api-key: $ATTACKER\r\n\r\n")" "200, 403 path"
check "of all those, the upstream saw only the redirect probe and the one honest request" "$(upstream_saw "sorted(r['path'] for r in rows[$before:])")" "['/v1/messages', '/v1/redirect']"
check "a refusal teaches: it lists what is allowed" "$(gx 'curl -sS -m 20 http://127.0.0.1:3128/npm/left-pad' | get error.message | grep -c 'its capabilities: fake, bearer')" "1"

echo "== an upstream that reflects the request (SPEC 5.4 case 8)"
echo_out=$(gx 'curl -sS -m 20 http://127.0.0.1:3128/fake/v1/echo 2>&1 || true')
check "the body is cut before the host's key" "$(echo "$echo_out" | grep -c "$SECRET" || true)" "0"
check "a reflected header withholds the response" "$(verdict http://127.0.0.1:3128/fake/v1/echo-header)" "502 secret_echo"

echo "== the secret is nowhere in the guest"
check "not in any process's environment or command line" "$(mp vm exec "$VM" --user root --timeout 60000 -- sh -c "cat /proc/*/environ /proc/*/cmdline 2>/dev/null | tr '\0' '\n' | grep -c 'sk-host-[R]EAL' || true")" "0"
check "not in the exec environment" "$(gx "env | grep -c 'sk-host-[R]EAL' || true")" "0"
check "not in a file on the guest's disk, as the guest sees it" "$(GX_TIMEOUT=170000 mp vm exec "$VM" --user root --timeout 170000 -- sh -c "grep -rIls 'sk-host-[R]EAL' / --exclude-dir=proc --exclude-dir=sys --exclude-dir=dev 2>/dev/null | wc -l")" "0"
check "the planted key is found by the same search (the search works)" "$(gx "echo $ATTACKER > /tmp/planted; grep -rIls '$ATTACKER' /tmp | wc -l")" "1"

echo "== events: the host hears every kind of refusal"
sleep 1
for reason in no_policy unknown_capability method path connect absolute_uri host redirect private_address smuggling malformed secret_echo; do
  check "egress.denied with reason $reason" "$(grep -c "\"reason\" : \"$reason\"" "$WORK/events.log" | "$PY" -c 'import sys; print("yes" if int(sys.stdin.read())>0 else "no")')" "yes"
done
check "events name the VM" "$(grep -c "\"vm\" : \"$VM\"" "$WORK/events.log" | "$PY" -c 'import sys; print("yes" if int(sys.stdin.read())>10 else "no")')" "yes"

echo "== counters, budget and the audit log"
stats=$(mp vm egress "$VM")
check "requests counted for the capability" "$([ "$(echo "$stats" | get capabilities.0.requests)" -ge 8 ] && echo yes)" "yes"
check "bytes out include the uploads" "$([ "$(echo "$stats" | get capabilities.0.bytesOut)" -gt 104857600 ] && echo yes)" "yes"
check "bytes in include the downloads" "$([ "$(echo "$stats" | get capabilities.0.bytesIn)" -gt 52428800 ] && echo yes)" "yes"
check "refusals counted" "$([ "$(echo "$stats" | get capabilities.0.denied)" -ge 5 ] && echo yes)" "yes"
check "one audit line per request, mode 0600" "$([ "$(wc -l < "$HOME_DIR/egress.log")" -ge 30 ] && echo yes) $(stat -f %Lp "$HOME_DIR/egress.log")" "yes 600"
mp vm egress "$VM" --rules "$WORK/rules.json" --max-requests 2 >/dev/null
check "a budget of two requests: the first passes" "$(verdict http://127.0.0.1:3128/fake/v1/models)" "200 "
check "the second passes" "$(verdict http://127.0.0.1:3128/fake/v1/models)" "200 "
check "the third is refused" "$(verdict http://127.0.0.1:3128/fake/v1/models)" "403 budget"
mp vm egress "$VM" --rules "$WORK/rules.json" >/dev/null

echo "== keep-alive, then park, wake and a new request"
cat > "$WORK/keepalive.js" <<'KEEPALIVE'
const http = require("http");
const agent = new http.Agent({ keepAlive: true, maxSockets: 1 });
const get = () => new Promise((done) => http.get({ host: "127.0.0.1", port: 3128, path: "/fake/v1/models", agent }, (r) => {
  const port = r.socket.localPort;
  r.resume(); r.on("end", () => done([r.statusCode, port]));
}).on("error", (e) => done([e.code, 0])));
(async () => {
  const one = await get();
  await new Promise((r) => setTimeout(r, 500));
  const two = await get();
  console.log(one[0], two[0], one[1] === two[1] ? "same-connection" : "new-connection");
  agent.destroy();
})();
KEEPALIVE
mp vm copy-in "$VM" "$WORK/keepalive.js" /tmp/keepalive.js >/dev/null
check "two requests on one guest connection" "$(gx 'node /tmp/keepalive.js')" "200 200 same-connection"
parked=$(mp vm park "$VM")
check "parked with memory" "$(echo "$parked" | get parked)" "memory"
check "woke from memory" "$(mp vm wake "$VM" | get woke)" "memory"
check "a new request works after the wake" "$(verdict http://127.0.0.1:3128/fake/v1/models)" "200 "
check "and still carries the host's secret" "$(upstream_saw 'dict((k.lower(),v) for k,v in rows[-1]["headers"]).get("x-api-key")')" "$SECRET"
check "a second park and wake, and a streamed answer after it" "$(mp vm park "$VM" | get parked) $(mp vm wake "$VM" | get woke) $(gx "curl -sS -N -m 30 http://127.0.0.1:3128/fake/v1/messages -H 'content-type: application/json' -d '{\"stream\":true}' | grep -c data:")" "memory memory 5"

echo "== the secret is nowhere on the host but in its own file"
mp vm park "$VM" >/dev/null
kill "$EVENTS_PID" 2>/dev/null || true; EVENTS_PID=""
check "the secret is in exactly one file of the home: its own (ledger, logs, disk image and parked state searched)" "$(found "$SECRET" "$HOME_DIR")" "$HOME_DIR/secrets/FAKE_API_KEY"
check "not in the events the host received" "$(grep -c "$SECRET" "$WORK/events.log" || true)" "0"
check "the planted key is in the guest's disk image (the raw search works)" "$(found "$ATTACKER" "$HOME_DIR/vms/$VM/disk.img")" "$HOME_DIR/vms/$VM/disk.img"
check "the attacker's key is not in the audit log either" "$(grep -c "$ATTACKER" "$HOME_DIR/egress.log" || true)" "0"

echo "== stop"
mp secret delete FAKE_API_KEY >/dev/null
check "secret.delete removes the file" "$([ -e "$HOME_DIR/secrets/FAKE_API_KEY" ] && echo present || echo gone)" "gone"
mp vm destroy "$VM" >/dev/null
check "no VM left" "$(mp vm list | get vms)" "[]"
kill -TERM "$HELPER"
for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$HELPER" 2>/dev/null || break; sleep 0.3; done
check "the helper exits" "$(kill -0 "$HELPER" 2>/dev/null && echo alive || echo gone)" "gone"

if [ "$failures" -eq 0 ]; then echo "all checks passed"; else echo "$failures check(s) failed"; exit 1; fi
