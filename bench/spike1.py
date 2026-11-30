"""Spike 1 (SPEC §11): workspace transactions on a real toolchain.

  A. Build overhead: typecheck, tests, a build that writes 3,152 files and a full reinstall of
     node_modules (302,520 files), on plain ext4 against inside a transaction.
  B. Transaction steps: begin, diff, rollback, 200 times; and the same toolchain 40 layers deep.
  C. Rollback with a real watcher (tsc --watch) holding the workspace open.

  D. Large transactions: what diff, rollback and the next command cost after a reinstall and after
     node_modules is renamed.

Usage: spike1.py [A] [B] [C] [D]   (default: all). One VM at a time; every VM is destroyed.
"""
import os, sys, time, threading
from mpbench import *

TEMPLATE = os.environ.get("MP_TEMPLATE", "node22-workload")
CPUS, MEM = 4, 4096
CMDS = {
    "typecheck": "npx tsc -p packages/ra-core --noEmit",
    "test": "npx jest 'packages/ra-core/src/(?!dataProvider/)'",
    "build": "cd packages/ra-core && npx zshy",
    "reinstall": "find . -name node_modules -type d -prune -exec rm -rf {} + && bun install --frozen-lockfile",
}
UNDO = {"build": "git checkout packages/ra-core/package.json && rm -rf packages/ra-core/dist", "reinstall": "true"}
RUNS = {"typecheck": 5, "test": 5, "build": 5, "reinstall": 3}


def part_a():
    res = {}
    for mode in ("plain", "tx"):
        vm = "s1a-" + mode
        b = create(vm, TEMPLATE, CPUS, MEM)
        log("## A %s: boot helper=%.0fms guest=%.0fms" % (mode, hms(b), gms(b)))
        w = ws_open(vm) if mode == "tx" else None
        if w:
            log("ws.open: guest=%.1fms" % gms(mp("ws", "open", vm, REPO)))
        for name, cmd in CMDS.items():
            walls, cpus, extra = [], [], []
            for i in range(RUNS[name] + 1):  # run 0 is cold (page cache dropped)
                if i == 0:
                    drop_caches(vm)
                if w:
                    bg = ws("begin", vm, w, "%s-%d" % (name, i))
                r, out = sh(vm, cmd, ws=w)
                walls.append(r["cost"]["wallMs"]); cpus.append(r["cost"]["cpuMs"])
                if w:
                    d = ws("diff", vm, w); rb = ws("rollback", vm, w)
                    extra.append((gms(bg), gms(d), d["result"]["total"], gms(rb), hms(rb)))
                elif name in UNDO:
                    sh(vm, UNDO[name])
            res[(mode, name)] = (walls[0], med(walls[1:]), med(cpus[1:]))
            log("%-5s %-9s cold=%.0fms warm: %s cpu(med)=%.0fms" % (mode, name, walls[0], summary(walls[1:]), med(cpus[1:])))
            if extra:
                log("      tx steps (guest ms): begin med=%.2f diff med=%.2f (entries %d) rollback med=%.1f max=%.1f | rollback helper med=%.1f"
                    % (med([e[0] for e in extra]), med([e[1] for e in extra]), extra[-1][2], med([e[3] for e in extra]), max(e[3] for e in extra), med([e[4] for e in extra])))
        s = stats(vm)
        log("%s: footprint=%.0fMB disk allocated=%.0fMB" % (mode, s["hostFootprintBytes"] / 1e6, s["diskAllocatedBytes"] / 1e6))
        destroy(vm)
    log("## A overhead of a transaction over plain ext4 (warm medians; cold in brackets)")
    for name in CMDS:
        p, t = res[("plain", name)], res[("tx", name)]
        log("%-9s plain=%.0fms tx=%.0fms overhead=%+.1f%%  [cold %.0f -> %.0f, %+.1f%%]" % (name, p[1], t[1], (t[1] / p[1] - 1) * 100, p[0], t[0], (t[0] / p[0] - 1) * 100))


def part_b():
    vm = "s1b"
    create(vm, TEMPLATE, CPUS, MEM)
    w = ws_open(vm)
    edit = "for i in 1 2 3 4 5 6 7 8 9 10; do echo \"// e$i\" >> packages/ra-core/src/util/removeKey.ts.$i; done; echo x >> README.md; rm -f LICENSE.md; mkdir -p d && echo y > d/y"
    bg, df, rb, bgh, rbh, ex = [], [], [], [], [], []
    for i in range(200):
        r = ws("begin", vm, w, "step-%d" % i); bg.append(gms(r)); bgh.append(hms(r))
        e, _ = sh(vm, edit, ws=w); ex.append(e["ms"]["helper"])
        d = ws("diff", vm, w); df.append(gms(d))
        r = ws("rollback", vm, w); rb.append(gms(r)); rbh.append(hms(r))
    log("## B 200 x (begin, 13 file changes, diff, rollback), head depth 1")
    log("begin    guest: %s | helper: %s" % (summary(bg), summary(bgh)))
    log("diff     guest: %s (entries %d)" % (summary(df), d["result"]["total"]))
    log("rollback guest: %s | helper: %s" % (summary(rb), summary(rbh)))
    log("exec of the edit, helper round trip: %s" % summary(ex))
    # depth: 40 open transactions, each with an edit, then the toolchain on top
    for i in range(40):
        ws("begin", vm, w, "deep-%d" % i)
        sh(vm, "echo \"// deep %d\" >> packages/ra-core/src/util/removeKey.ts; echo %d > deep.%d" % (i, i, i), ws=w)
    r0 = ws("begin", vm, w, "top")
    walls = [sh(vm, CMDS["typecheck"], ws=w)[0]["cost"]["wallMs"] for _ in range(4)]
    log("## B depth 41: begin guest=%.2fms; typecheck warm: %s" % (gms(r0), summary(walls[1:])))
    r = mp("ws", "rollback", vm, w, "deep-0")
    log("rollback of 41 nested transactions: guest=%.1fms helper=%.1fms dropped=%d" % (gms(r), hms(r), len(r["result"]["dropped"])))
    # commit cost: a transaction that wrote the 3,152-file build
    ws("begin", vm, w, "build")
    sh(vm, CMDS["build"], ws=w)
    r = ws("commit", vm, w)
    log("commit of the build transaction (%s entries): guest=%.1fms flattened=%s" % (r["result"].get("changed"), gms(r), r["result"].get("flattened")))
    destroy(vm)


def part_d():
    vm = "s1d"
    create(vm, TEMPLATE, CPUS, MEM)
    w = ws_open(vm)
    log("## D large transactions")
    cases = (("reinstall", CMDS["reinstall"]), ("rename node_modules", "mv node_modules node_modules.moved"),
             ("delete node_modules", "rm -rf node_modules"))
    for label, cmd in cases:
        for i in range(3):
            ws("begin", vm, w, "big")
            e, _ = sh(vm, cmd, ws=w)
            after = [sh(vm, "true", ws=w)[0] for _ in range(3)]
            d = ws("diff", vm, w)
            r = ws("rollback", vm, w)
            log("%-20s wall=%.0fms round trip=%.0fms changed=%s | next `true` round trip: %s | diff guest=%.0fms entries=%s | rollback guest=%.0fms undone=%s"
                % (label, e["cost"]["wallMs"], e["ms"]["helper"], e.get("changed"), " ".join("%.0f" % x["ms"]["helper"] for x in after),
                   gms(d), d["result"]["total"], gms(r), json.dumps(r["result"].get("undone"))))
    e, _ = sh(vm, "git status --porcelain | wc -l; ls node_modules | wc -l", ws=w, quiet=False)
    log("after all of it: typecheck exit=%s" % sh(vm, CMDS["typecheck"], ws=w)[0].get("code"))
    destroy(vm)


def reader(p, sink):
    for line in p.stdout:
        sink.append((time.time(), line.rstrip()))


def wait_for(sink, needle, start, timeout=120):
    t0 = time.time()
    while time.time() - t0 < timeout:
        for ts, line in sink[start:]:
            if needle in line:
                return True
        time.sleep(0.2)
    return False


def part_c():
    vm = "s1c"
    create(vm, TEMPLATE, CPUS, MEM)
    w = ws_open(vm)
    target = "packages/ra-core/src/util/removeKey.ts"
    breakit = "echo 'const mpBroken: number = \"x\";' >> %s/%s" % (REPO, target)  # absolute path
    log("## C tsc --watch across begin and rollback")
    for label, when in (("watcher started before begin", "before"), ("watcher started inside the transaction", "inside")):
        if when == "inside":
            ws("begin", vm, w, "watch-tx")
        sink = []
        p = spawn(vm, "exec npx tsc -p packages/ra-core --noEmit --watch --preserveWatchOutput", ws=w)
        threading.Thread(target=reader, args=(p, sink), daemon=True).start()
        ok = wait_for(sink, "Found 0 errors", 0)
        log("%s: first compile clean=%s" % (label, ok))
        if when == "before":
            ws("begin", vm, w, "watch-tx")
        mark = len(sink)
        sh(vm, breakit, ws=w)
        saw_edit = wait_for(sink, "Found 1 error", mark, timeout=25)
        log("  edit by absolute path inside the transaction: watcher reported the error=%s" % saw_edit)
        mark = len(sink)
        r = ws("rollback", vm, w)
        saw_undo = wait_for(sink, "Found 0 errors", mark, timeout=25)
        alive = p.poll() is None
        log("  rollback: guest=%.1fms pendingDelete=%s | watcher alive=%s, reported clean again=%s" % (gms(r), r["result"].get("pendingDelete"), alive, saw_undo))
        e, out = sh(vm, "grep -c mpBroken %s; true" % target, ws=w)
        log("  a new exec sees the file reverted: %s" % (out.strip().split("\n")[0] == "0"))
        mark = len(sink)
        sh(vm, breakit, ws=w)  # after the rollback, does the old watcher still follow the workspace?
        log("  edit after the rollback: watcher reported it=%s" % wait_for(sink, "Found 1 error", mark, timeout=25))
        sh(vm, "git checkout %s" % target, ws=w)
        p.terminate(); p.wait()
        time.sleep(1)
        log("  after the watcher exits: pendingDelete=%s" % mp("ws", "log", vm, w)["result"].get("pendingDelete"))
    destroy(vm)


if __name__ == "__main__":
    parts = sys.argv[1:] or ["A", "B", "C", "D"]
    log("# spike 1, %s, VM %d vCPU %d MiB, template %s" % (time.strftime("%Y-%m-%d %H:%M:%S"), CPUS, MEM, TEMPLATE))
    try:
        if "A" in parts: part_a()
        if "B" in parts: part_b()
        if "C" in parts: part_c()
        if "D" in parts: part_d()
    finally:
        for v in ("s1a-plain", "s1a-tx", "s1b", "s1c"):
            destroy(v)
