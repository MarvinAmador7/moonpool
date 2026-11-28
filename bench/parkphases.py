"""Where a park and a wake spend their time: the helper's phases, for an idle and a loaded VM.

Usage: parkphases.py [rounds=8] [mem=1024]. Every VM is destroyed.
"""
import sys
from mpbench import *

R = int(sys.argv[1]) if len(sys.argv) > 1 else 8
MEM = int(sys.argv[2]) if len(sys.argv) > 2 else 1024


def main():
    for kind in ("idle", "loaded"):
        vm = "pp-" + kind
        create(vm, "node22", 1, MEM)
        if kind == "loaded":
            sh(vm, "head -c 300000000 /dev/urandom > /home/agent/blob && cat /home/agent/blob > /dev/null", cwd="/home/agent")
        acc = {}
        for i in range(R):
            p = mp("vm", "park", vm)
            w = mp("vm", "wake", vm)
            e, _ = sh(vm, "true", cwd="/")
            for pre, r in (("park", p), ("wake", w)):
                acc.setdefault(pre + ".total", []).append(hms(r))
                for k, v in (r["ms"].get("phases") or {}).items():
                    acc.setdefault(pre + "." + k, []).append(v)
            acc.setdefault("exec.true", []).append(e["ms"]["helper"])
        log("## %s (%d MiB), medians of %d, ms" % (kind, MEM, R))
        for k in sorted(acc):
            log("  %-16s %7.1f  (min %.1f max %.1f)" % (k, med(acc[k]), min(acc[k]), max(acc[k])))
        destroy(vm)


if __name__ == "__main__":
    try:
        main()
    finally:
        destroy("pp-idle"); destroy("pp-loaded")
