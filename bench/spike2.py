"""Spike 2 (SPEC §11): N attempts as branches in one VM, against one attempt and against disk forks.

An attempt edits one file (differently in each branch) and typechecks ra-core.
Keep: 8 attempts in <= 2x one attempt's time, and memory <= 2x. Kill: no speedup over sequential.

Usage: spike2.py [one] [branches] [forks]   (default: all). Every VM is destroyed.
"""
import os, sys, time, threading
from mpbench import *

TEMPLATE = os.environ.get("MP_TEMPLATE", "node22-workload")
N = 8
BIG = (8, 12288)     # the VM that holds all branches
SMALL = (2, 2048)    # one VM per attempt, for the disk-fork comparison
JOB = "echo \"export const mpAttempt%d = %d;\" >> packages/ra-core/src/util/removeKey.ts && npx tsc -p packages/ra-core --noEmit"


def run_all(jobs):
    """jobs: [(vm, cmd, kwargs)] run at once. Returns (wall ms, [exit events])."""
    out = [None] * len(jobs)
    def one(i, vm, cmd, kw):
        out[i] = sh(vm, cmd, **kw)[0]
    ts = [threading.Thread(target=one, args=(i, *j)) for i, j in enumerate(jobs)]
    t0 = time.time()
    for t in ts: t.start()
    for t in ts: t.join()
    return (time.time() - t0) * 1000, out


def part_one():
    log("## one attempt at a time, one %d-vCPU %d MiB VM" % BIG)
    vm = "s2-one"
    create(vm, TEMPLATE, *BIG)
    w = ws_open(vm)
    f0 = footprint_mb(vm)
    walls = []
    for i in range(4):
        ws("begin", vm, w, "attempt-%d" % i)
        r, _ = sh(vm, JOB % (i, i), ws=w)
        walls.append(r["cost"]["wallMs"])
        peak = r["cost"]["peakRssMb"]
        if i == 0:
            f1 = footprint_mb(vm)
        ws("rollback", vm, w)
    log("one attempt: cold=%.0fms warm: %s | peakRss=%.0fMB | footprint idle=%.0fMB after first attempt=%.0fMB" % (walls[0], summary(walls[1:]), peak, f0, f1))
    t0 = time.time()
    for i in range(N):
        ws("begin", vm, w, "seq-%d" % i); sh(vm, JOB % (i, i), ws=w); ws("rollback", vm, w)
    log("%d attempts one after another (warm, each in its own transaction): %.0fms" % (N, (time.time() - t0) * 1000))
    destroy(vm)
    return med(walls[1:]), walls[0], f1


def part_branches():
    log("## %d branches in one %d-vCPU %d MiB VM" % (N, *BIG))
    for rep in range(3):
        vm = "s2-br"
        create(vm, TEMPLATE, *BIG)
        w = ws_open(vm)
        if rep > 0:  # warm the page cache the way a working agent's VM would be
            ws("begin", vm, w, "warm"); sh(vm, JOB % (99, 99), ws=w); ws("rollback", vm, w)
        b = ws("branch", vm, w, str(N))
        ids = [x["name"] for x in b["result"]["branches"]]  # mp passes a string, and the agent reads a string as a name
        wall, evs = run_all([(vm, JOB % (i, i), {"ws": w, "branch": ids[i]}) for i in range(N)])
        f = footprint_mb(vm)
        per = [e["cost"]["wallMs"] for e in evs]
        log("run %d (%s cache): ws.branch guest=%.1fms | all %d done in %.0fms | per attempt: %s | sum peakRss=%.0fMB | VM footprint=%.0fMB"
            % (rep, "cold" if rep == 0 else "warm", gms(b), N, wall, summary(per), sum(e["cost"]["peakRssMb"] for e in evs), f))
        if rep == 2:
            ok = True
            for i in range(N):
                _, out = sh(vm, "grep -o 'mpAttempt[0-9]*' packages/ra-core/src/util/removeKey.ts | tr '\\n' ' '", ws=w, branch=ids[i])
                ok = ok and out.split() == ["mpAttempt%d" % i]
            _, head = sh(vm, "grep -c mpAttempt packages/ra-core/src/util/removeKey.ts; true", ws=w)
            d = mp("ws", "diff", vm, w)
            log("isolation: each branch sees only its own edit=%s; the head sees none=%s" % (ok, head.strip() == "0"))
            drops = [gms(mp("ws", "rollback", vm, w, i)) for i in ids]
            log("dropping the branches: %s" % summary(drops))
        destroy(vm)


def part_forks():
    log("## %d disk forks, one %d-vCPU %d MiB VM each" % (N, *SMALL))
    for rep in range(3):
        parent = "s2-parent"
        create(parent, TEMPLATE, *SMALL)
        t0 = time.time()
        r = mp("vm", "fork", parent, "--count", str(N))
        kids = [v["id"] for v in r.get("vms", r.get("forks", []))]
        if not kids:
            log("fork result: %s" % str(r)[:400]); destroy(parent); return
        boots = [None] * N
        def boot(i):
            boots[i] = mp("vm", "boot", kids[i])
        ts = [threading.Thread(target=boot, args=(i,)) for i in range(N)]
        for t in ts: t.start()
        for t in ts: t.join()
        ready = (time.time() - t0) * 1000
        wall, evs = run_all([(kids[i], JOB % (i, i), {}) for i in range(N)])
        total = (time.time() - t0) * 1000
        fps = [footprint_mb(k) for k in kids]
        log("run %d: fork helper=%.1fms | all booted at %.0fms | attempts done in %.0fms | fork to all done=%.0fms | per attempt: %s | footprints sum=%.0fMB (%.0f each)"
            % (rep, hms(r), ready, wall, total, summary([e["cost"]["wallMs"] for e in evs]), sum(fps), sum(fps) / N))
        for k in kids: destroy(k)
        destroy(parent)


if __name__ == "__main__":
    parts = sys.argv[1:] or ["one", "branches", "forks"]
    log("# spike 2, %s, template %s" % (time.strftime("%Y-%m-%d %H:%M:%S"), TEMPLATE))
    try:
        if "one" in parts: part_one()
        if "branches" in parts: part_branches()
        if "forks" in parts: part_forks()
    finally:
        for v in ("s2-one", "s2-br", "s2-parent"):
            destroy(v)
        for v in mp("vm", "list").get("vms", []):
            if v.get("name", "").startswith("s2-") or (v.get("labels") or {}).get("forkOf"):
                destroy(v["id"])
