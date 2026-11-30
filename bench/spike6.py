"""Spike 6 (SPEC §11): idle parking. 20 VMs parked, woken at random, parked again.

Keep: wake p95 <= 1 s at <= 1 GB resident, and <= 20 GB written per agent per day.
Kill: wake p95 > 3 s.

Usage: spike6.py [vms=20] [wakes=80]. Every VM is destroyed.
"""
import os, random, sys, time
from mpbench import *

TEMPLATE = os.environ.get("MP_TEMPLATE", "node22")
CPUS, MEM = 1, 1024   # the scheduler caps vCPUs at twice the host cores: 12 two-vCPU VMs fill the mini
N = int(sys.argv[1]) if len(sys.argv) > 1 else 20
WAKES = int(sys.argv[2]) if len(sys.argv) > 2 else 80
LOADED = 4          # this many VMs hold 300 MB of page cache when parked
HOME = os.environ["MOONPOOL_HOME"]


def state_bytes(vid):
    p = os.path.join(HOME, "vms", vid, "state.vzstate")
    try:
        return os.stat(p).st_blocks * 512
    except OSError:
        return 0


def park(vid):
    r = mp("vm", "park", vid)
    return r, state_bytes(vid)


def main():
    random.seed(6)
    log("# spike 6, %s, %d VMs of %d MiB, %d loaded with 300 MB of page cache" % (time.strftime("%Y-%m-%d %H:%M:%S"), N, MEM, LOADED))
    vms = []
    for i in range(N):
        name = "s6-%02d" % i
        mp("vm", "destroy", name, check=False)
        vid = mp("vm", "create", "--template", TEMPLATE, "--name", name, "--cpus", str(CPUS), "--mem", str(MEM))["vm"]["id"]
        mp("vm", "boot", vid)
        vms.append(vid)
    loaded = set(vms[:LOADED])
    for vid in loaded:
        sh(vid, "head -c 300000000 /dev/urandom > /home/agent/blob && cat /home/agent/blob > /dev/null", cwd="/home/agent")
    fps = [footprint_mb(v) for v in vms]
    log("all running: footprint idle med=%.0fMB, loaded med=%.0fMB, total=%.0fMB" % (med(fps[LOADED:]), med(fps[:LOADED]), sum(fps)))
    stats = {"idle": {"park": [], "wake": [], "first": [], "bytes": []}, "loaded": {"park": [], "wake": [], "first": [], "bytes": []}}
    kinds = {}
    for vid in vms:
        r, b = park(vid)
        k = "loaded" if vid in loaded else "idle"
        stats[k]["park"].append(hms(r)); stats[k]["bytes"].append(b)
        kinds[r.get("parked")] = kinds.get(r.get("parked"), 0) + 1
    log("all parked (%s): helper RSS and VM processes left: %s" % (kinds, os.popen("pgrep -f com.apple.Virtualization.VirtualMachine | wc -l").read().strip()))
    woke = {}
    for n in range(WAKES):
        vid = random.choice(vms)
        k = "loaded" if vid in loaded else "idle"
        t0 = time.time()
        r = mp("vm", "wake", vid)
        e, _ = sh(vid, "true", cwd="/")
        woke[r.get("woke")] = woke.get(r.get("woke"), 0) + 1
        stats[k]["wake"].append(hms(r)); stats[k]["first"].append(hms(r) + e["ms"]["helper"])
        if vid in loaded and n % 5 == 0:  # the page cache must have survived
            _, out = sh(vid, "grep -E '^Cached' /proc/meminfo", cwd="/")
            log("  loaded VM after wake: %s" % " ".join(out.split()))
        time.sleep(random.uniform(0.2, 1.0))
        r, b = park(vid)
        stats[k]["park"].append(hms(r)); stats[k]["bytes"].append(b)
    log("wakes: %s" % woke)
    for k in ("idle", "loaded"):
        s = stats[k]
        if not s["wake"]:
            continue
        log("%-6s park: %s" % (k, summary(s["park"])))
        log("%-6s wake (helper: restore + resume + handshake): %s" % (k, summary(s["wake"])))
        log("%-6s wake to first exec answered: %s" % (k, summary(s["first"])))
        log("%-6s state written per park: med=%.0fMB max=%.0fMB" % (k, med(s["bytes"]) / 1e6, max(s["bytes"]) / 1e6))
    for parks in (20, 100):
        log("at %d parks a day: idle %.1f GB/day, loaded %.1f GB/day" % (parks, parks * med(stats["idle"]["bytes"]) / 1e9, parks * med(stats["loaded"]["bytes"]) / 1e9))
    # integrity: wake everything once more and check the blob and a clean exec
    bad = 0
    for vid in vms:
        mp("vm", "wake", vid)
        e, out = sh(vid, "test ! -e /home/agent/blob || wc -c < /home/agent/blob", cwd="/", check=False)
        if e.get("code") != 0 or (vid in loaded and out.strip() != "300000000"):
            bad += 1
    log("final wake of all %d: failures=%d" % (N, bad))


if __name__ == "__main__":
    try:
        main()
    finally:
        for v in mp("vm", "list").get("vms", []):
            if v.get("name", "").startswith("s6-"):
                destroy(v["id"])
