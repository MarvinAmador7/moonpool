"""Parking a VM that holds page cache: keep the cache in the state, or drop it first.

VZ leaves zero pages out of a saved state, so with `init_on_free=1` on the kernel command line a
dropped cache costs nothing in the state file. This measures both sides of that trade on the
react-admin workload: what init_on_free costs while running, and what a park, a wake and the
first typecheck after it cost with the cache kept or dropped.

Usage: parkcache.py [rounds=3]. Rewrites the kernel's meta.json and restores it. Every VM is destroyed.
"""
import json, os, sys
from mpbench import *

R = int(sys.argv[1]) if len(sys.argv) > 1 else 3
HOME = os.environ["MOONPOOL_HOME"]
KERNEL = os.path.join(HOME, "kernel", "6.18.56", "meta.json")
BASE = "console=hvc0 quiet panic=-1"
CPUS, MEM = 4, 4096
TYPECHECK = "npx tsc -p packages/ra-core --noEmit"
TEST = "npx jest 'packages/ra-core/src/(?!dataProvider/)'"
VM = "pc"


def state_mb():
    d = os.path.join(HOME, "vms")
    return sum(os.stat(os.path.join(d, v, "state.vzstate")).st_blocks * 512 for v in os.listdir(d) if os.path.exists(os.path.join(d, v, "state.vzstate"))) / 1e6


def run(label, cmdline):
    with open(KERNEL, "w") as f:
        json.dump({"cmdline": cmdline}, f)
    create(VM, "node22-workload", CPUS, MEM)
    _, out = sh(VM, "cat /proc/cmdline", cwd="/")
    log("## %s: %s" % (label, out.strip()))
    tc = [sh(VM, TYPECHECK)[0]["cost"]["wallMs"] for _ in range(6)]
    ts = [sh(VM, TEST)[0]["cost"]["wallMs"] for _ in range(4)]
    log("running: typecheck warm %s | tests warm %s" % (summary(tc[1:]), summary(ts[1:])))
    res = {"typecheck": med(tc[1:]), "test": med(ts[1:])}
    for mode in ("keep", "drop1", "drop3"):
        rows = []
        for _ in range(R):
            sh(VM, TYPECHECK)  # warm again
            fp = footprint_mb(VM)
            drop = 0.0
            if mode != "keep":
                e, _ = sh(VM, "sync; echo %s > /proc/sys/vm/drop_caches" % mode[-1], user="root", cwd="/")
                drop = e["ms"]["helper"]
            p = mp("vm", "park", VM); mb = state_mb()
            w = mp("vm", "wake", VM)
            first = sh(VM, TYPECHECK)[0]["cost"]["wallMs"]
            rows.append((drop, hms(p), mb, hms(w), first, fp))
        m = [med([r[i] for r in rows]) for i in range(6)]
        log("%-5s drop=%.0fms park=%.0fms state=%.0fMB wake=%.0fms first typecheck=%.0fms | park+drop=%.0f, wake+typecheck=%.0f (footprint before %.0fMB)"
            % (mode, m[0], m[1], m[2], m[3], m[4], m[0] + m[1], m[3] + m[4], m[5]))
    destroy(VM)
    return res


if __name__ == "__main__":
    try:
        a = run("default", BASE)
        b = run("init_on_free", BASE + " init_on_free=1")
        for k in a:
            log("init_on_free while running, %s: %.0f -> %.0f ms (%+.1f%%)" % (k, a[k], b[k], (b[k] / a[k] - 1) * 100))
    finally:
        destroy(VM)
        os.remove(KERNEL)
