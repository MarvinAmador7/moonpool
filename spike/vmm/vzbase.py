#!/usr/bin/env python3
"""The Virtualization.framework baseline for bench.py, through the real helper (`mp`), on the same
kernel, initramfs, disk template and command line.

usage: MP=<bin>/mp MOONPOOL_HOME=<home> PYTHONPATH=<repo>/bench vzbase.py OUT.json [reps=5]

Needs the template `node22-workload` registered in the home. Rewrites the kernel's meta.json for
the run and restores what was there. Every VM is destroyed.
"""
import json, os, statistics, subprocess, sys, time
from mpbench import *

OUT = sys.argv[1]
R = int(sys.argv[2]) if len(sys.argv) > 2 else 5
HOME = os.environ["MOONPOOL_HOME"]
KERNEL = os.path.join(HOME, "kernel", "6.18.56", "meta.json")
CMDLINE = "console=hvc0 quiet panic=-1 init_on_free=1"
CPUS, MEM = 4, 4096
TYPECHECK = "npx tsc -p packages/ra-core --noEmit"
VM = "vzb"
RES = {"vmm": "Virtualization.framework via moonpoold", "cpus": CPUS, "memMib": MEM, "cmdline": CMDLINE,
       "macos": subprocess.run(["sw_vers", "-productVersion"], capture_output=True, text=True).stdout.strip(),
       "started": time.strftime("%Y-%m-%dT%H:%M:%S")}


def quiet():
    while subprocess.run(["pgrep", "-fl", "perfloop"], capture_output=True, text=True).stdout.strip():
        log("perfloop is running; waiting 60 s")
        time.sleep(60)


def save():
    with open(OUT, "w") as f:
        json.dump(RES, f, indent=1)


def summ(xs):
    xs = [x for x in xs if x is not None]
    return {"min": round(min(xs), 2), "median": round(statistics.median(xs), 2), "max": round(max(xs), 2), "n": len(xs)} if xs else None


def state_mb():
    d = os.path.join(HOME, "vms")
    return sum(os.stat(os.path.join(d, v, "state.vzstate")).st_blocks * 512
               for v in os.listdir(d) if os.path.exists(os.path.join(d, v, "state.vzstate"))) / 1e6


def tsc():
    return sh(VM, TYPECHECK)[0]["cost"]["wallMs"]


def true_exec():
    """An exec of /bin/true without the bash wrapper: (helper ms, guest wall ms, mp process wall ms)."""
    t = time.perf_counter()
    p = subprocess.run([MP, "vm", "exec", VM, "--json", "--", "/bin/true"], capture_output=True, text=True)
    wall = (time.perf_counter() - t) * 1000
    r = json.loads(p.stderr[p.stderr.index("{"):])
    return r.get("ms", {}).get("helper"), r["cost"]["wallMs"], wall


def fp():
    s = stats(VM)
    return round(s["hostFootprintBytes"] / 1e6, 1)


old_meta = open(KERNEL).read() if os.path.exists(KERNEL) else None
try:
    with open(KERNEL, "w") as f:
        json.dump({"cmdline": CMDLINE}, f)

    # boot and exec
    rows = []
    for i in range(R):
        quiet()
        t = time.perf_counter()
        b = create(VM, "node22-workload", CPUS, MEM)
        wall = (time.perf_counter() - t) * 1000
        trues = [true_exec() for _ in range(30)]
        row = {"bootHelperMs": hms(b), "createAndBootWallMs": round(wall, 1), "boot": b.get("ms"),
               "trueHelperMedianMs": round(statistics.median([x[0] for x in trues[1:]]), 3),
               "trueGuestWallMedianMs": round(statistics.median([x[1] for x in trues[1:]]), 3),
               "trueMpProcessMedianMs": round(statistics.median([x[2] for x in trues[1:]]), 2),
               "idleFootprintMb": fp()}
        if i == 0:
            row["stats"] = stats(VM)
            row["cmdline"] = sh(VM, "cat /proc/cmdline", cwd="/")[1].strip()
        destroy(VM)
        log("boot", row)
        rows.append(row)
    RES["boot"] = {"rows": rows, "bootHelperMs": summ([r["bootHelperMs"] for r in rows]),
                   "trueHelperMedianMs": summ([r["trueHelperMedianMs"] for r in rows]),
                   "idleFootprintMb": summ([r["idleFootprintMb"] for r in rows])}
    save()

    # workload and disk
    quiet()
    create(VM, "node22-workload", CPUS, MEM)
    w = {}
    cold = tsc()
    warm = [tsc() for _ in range(5)]
    w["typecheckColdMs"] = round(cold, 1); w["typecheckWarmMs"] = summ(warm); w["afterTypecheckFootprintMb"] = fp()

    def dd(cmd, n=3, pre=None):
        out = []
        for _ in range(n):
            if pre:
                sh(VM, pre, user="root", cwd="/")
            out.append(sh(VM, cmd, user="root", cwd="/")[0]["cost"]["wallMs"])
        return out
    drop = "sync; echo 3 > /proc/sys/vm/drop_caches"
    d = dd("dd if=/dev/vda of=/dev/null bs=1M count=1024 iflag=direct")
    w["ddRead1GDirectMs"] = summ(d); w["ddRead1GDirectMBps"] = round(1024 / (statistics.median(d) / 1000))
    d = dd("dd if=/dev/vda of=/dev/null bs=1M count=1024", pre=drop)
    w["ddRead1GBufferedColdMs"] = summ(d); w["ddRead1GBufferedMBps"] = round(1024 / (statistics.median(d) / 1000))
    d = dd("dd if=/dev/vda of=/dev/null bs=4k count=65536 iflag=direct")
    w["ddRead256M4kDirectMs"] = summ(d); w["ddRead4kDirectIops"] = round(65536 / (statistics.median(d) / 1000))
    d = dd("dd if=/dev/zero of=/home/agent/.ddtest bs=1M count=512 conv=fsync; rm -f /home/agent/.ddtest")
    w["ddWrite512MFsyncMs"] = summ(d); w["ddWrite512MMBps"] = round(512 / (statistics.median(d) / 1000))
    w["findColdMs"] = summ(dd("find /work/repo/node_modules | wc -l", pre=drop))
    w["findWarmMs"] = summ(dd("find /work/repo/node_modules | wc -l"))
    destroy(VM)
    RES["workload"] = w
    log("workload", w)
    save()

    # park / wake: a fresh VM per cycle, as bench.py does
    rows = []
    for i in range(R):
        quiet()
        create(VM, "node22-workload", CPUS, MEM)
        row = {"typecheckColdMs": round(tsc(), 1)}
        row["typecheckWarmMs"] = round(statistics.median([tsc() for _ in range(3)]), 1)
        row["footprintBeforeMb"] = fp()
        p = mp("vm", "park", VM)
        row["parkMs"] = hms(p); row["stateOnDiskMb"] = round(state_mb(), 1)
        t = time.perf_counter()
        wk = mp("vm", "wake", VM)
        row["wakeMs"] = hms(wk)
        h, g, wall = true_exec()
        row["firstTrueHelperMs"] = h; row["firstTrueMpProcessMs"] = round(wall, 2)
        row["wakeToFirstTrueWallMs"] = round((time.perf_counter() - t) * 1000, 1)
        row["footprintAfterWakeMb"] = fp()
        row["typecheckFirstAfterWakeMs"] = round(tsc(), 1)
        row["footprintAfterFirstTypecheckMb"] = fp()
        row["typecheckSecondAfterWakeMs"] = round(tsc(), 1)
        row["penaltyMs"] = round(row["typecheckFirstAfterWakeMs"] - row["typecheckWarmMs"], 1)
        destroy(VM)
        log("park", row)
        rows.append(row)
        RES["park"] = {"rows": rows}
        save()
    RES["park"]["summary"] = {k: summ([r[k] for r in rows]) for k in rows[0] if isinstance(rows[0][k], (int, float))}
    log("park summary", json.dumps(RES["park"]["summary"]))
finally:
    destroy(VM)
    if old_meta is None:
        if os.path.exists(KERNEL):
            os.remove(KERNEL)
    else:
        open(KERNEL, "w").write(old_meta)
    RES["finished"] = time.strftime("%Y-%m-%dT%H:%M:%S")
    save()
