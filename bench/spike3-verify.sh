#!/bin/sh
# verify.sh NAME...: clean-room verification of out/NAME.mppatch ("baseline" = no patch).
S=${SPIKE:-$HOME/moonpool-spike}; O=$S/out/spike3; BASE=$(cat $O/base)
T=${MP_TEMPLATE:-node22-workload}
for name in "$@"; do
  patch="--patch $O/$name.mppatch"; [ "$name" = baseline ] && patch=""
  $S/bin/mp verify --template "$T" $patch --base "$BASE" --cpus 2 --mem 3072 --timeout 900000 \
    --env LANG=en_US.UTF-8 --env NODE_ENV=test --env BABEL_ENV=cjs --env CI=true --env HUSKY=0 --env CYPRESS_INSTALL_BINARY=0 \
    --env HOME=/home/agent --env PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    -- npx tsc -p packages/ra-core --noEmit -- npx jest packages/ra-core/src/util > $O/verify-$name.json
  echo "exit $? $(/usr/bin/python3 - $O/verify-$name.json $name <<'PY'
import json,sys
r=json.load(open(sys.argv[1])); p=r["ms"]["phases"]
print("%-12s passed=%s error=%s" % (sys.argv[2], r["passed"], (r.get("error") or {}).get("message")))
print("   phases ms: clone %.1f boot %.0f apply %.1f checks %.0f destroy %.0f | helper %.0f | vmSeconds %.2f | overhead (helper - checks) %.0f ms" % (p["clone"],p["boot"],p["apply"],p["checks"],p["destroy"],r["ms"]["helper"],r["vmSeconds"],r["ms"]["helper"]-p["checks"]))
for c in r["checks"]:
    tail=[l for l in c["stderrTail"].splitlines() if l.startswith("Tests:") or "says the fake" in l]
    print("   %-40s code=%s ms=%.0f guestWall=%.0f cpuMs=%.0f rss=%sMB ref=%s %s" % (" ".join(c["argv"]), c["code"], c["ms"], c["cost"]["wallMs"], c["cost"]["cpuMs"], c["cost"]["peakRssMb"], c["outputRef"], tail[:1]))
PY
)"
done
$S/bin/mp vm list | /usr/bin/python3 -c 'import sys,json; print("VMs left:", [v["name"] for v in json.load(sys.stdin)["vms"]])'
