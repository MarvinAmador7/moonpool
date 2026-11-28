#!/usr/bin/env python3
"""Phase 0 driver: runs hvfbench over the matrix and appends one JSON line per run.

usage: run.py <hvfbench> <work-dir> <out.jsonl> [--reps N] [--only SECTION[,SECTION]] [--sizes 1,4,8]
Sections: matrix, wp, persist, reclaim, prefault, forkn
The work dir must be on APFS (clonefile). Base files are made there and removed at the end.
"""
import json, os, subprocess, sys, time

exe, work, out = sys.argv[1:4]
args = sys.argv[4:]
def opt(name, default):
    return args[args.index(name) + 1] if name in args else default
reps = int(opt("--reps", "3"))
only = opt("--only", "matrix,wp,persist,reclaim,prefault,forkn").split(",")
sizes = [int(x) for x in opt("--sizes", "1,4,8").split(",")]
os.makedirs(work, exist_ok=True)

def base(gib):
    """A file of `gib` GiB filled with 0x01. At 8 GiB only the first GiB is written (rest is a hole)."""
    p = f"{work}/base-{gib}g.bin"
    if not os.path.exists(p):
        chunk = b"\x01" * (1 << 20)
        with open(p, "wb") as f:
            for _ in range(min(gib, 4) * 1024 if gib < 8 else 1024):
                f.write(chunk)
            f.truncate(gib << 30)
    return p

def warm(path, mb):
    with open(path, "rb") as f:
        left = mb << 20
        while left > 0:
            b = f.read(min(left, 8 << 20))
            if not b: break
            left -= len(b)

def quiet():
    """The benchmark host also runs the owner's PerfLoop: never measure while it shows."""
    while subprocess.run(["pgrep", "-fl", "perfloop"], capture_output=True, text=True).stdout.strip():
        print("perfloop is running; waiting 60 s", flush=True)
        time.sleep(60)

def run(label, mode, gib, touch_mb, rw, extra=(), warm_first=True, rep=0):
    quiet()
    file = None; clone = None
    cmd = [exe, "--label", label, "--gib", str(gib), "--touch-mb", str(touch_mb), "--rw", rw]
    rec = {"t_clone_ms": None}
    if mode != "anon":
        file = base(gib)
        if mode.startswith("clone") or (mode == "shared" and rw == "w"):
            # shared+write always goes to a clone so the base file stays intact
            clone = f"{work}/clone-{os.getpid()}.bin"
            t = time.perf_counter()
            subprocess.run(["cp", "-c", file, clone], check=True)
            rec["t_clone_ms"] = round((time.perf_counter() - t) * 1000, 3)
            file = clone
        if warm_first:
            warm(file, touch_mb if touch_mb else gib * 1024)
        cmd += ["--file", file]
    hv_mode = {"anon": "anon", "priv": "priv", "shared": "shared", "clonepriv": "priv", "cloneshared": "shared"}[mode]
    cmd += ["--mode", hv_mode] + [a.replace("@WORK", work) for a in extra]
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=900)
        try:
            d = json.loads(p.stdout)
        except Exception:
            d = {"error": p.stderr.strip() or p.stdout[-400:], "rc": p.returncode}
    except subprocess.TimeoutExpired:
        d = {"error": "timeout"}
    d.update(rec); d["case"] = mode; d["label"] = label; d["rep"] = rep; d["warmed"] = warm_first
    d["argv"] = " ".join(cmd[1:])
    with open(out, "a") as f:
        f.write(json.dumps(d) + "\n")
    t1 = d.get("touch1", {})
    print(f"{label:10s} {mode:11s} {gib}G touch={touch_mb:5d}MB {rw} map={d.get('hv_vm_map_ms')} "
          f"t1={t1.get('ms')}ms ({t1.get('us_per_page')}us/pg) fp={d.get('fp_touch1',{}).get('footprint_mb')} "
          f"res={d.get('fp_touch1',{}).get('resident_mb')} {d.get('error','')}", flush=True)
    if clone: os.unlink(clone)
    for f_ in ("writeall.bin", "dirty.bin"):
        try: os.unlink(f"{work}/{f_}")
        except FileNotFoundError: pass
    return d

for gib in sizes:
    all_mb = gib * 1024
    if "matrix" in only:
        touches = [64, 512] + ([all_mb] if gib <= 4 else [])
        for mode in ("anon", "priv", "shared", "clonepriv", "cloneshared"):
            for t in touches:
                for rw in ("r", "w"):
                    if "shared" in mode and rw == "w" and t > 2048:
                        t = 2048  # disk budget: a clone that diverges by 4 GiB next to its 4 GiB base is too much
                    n = reps if t < 4096 else max(1, reps - 1)
                    for r in range(n):
                        run("matrix", mode, gib, t, rw, rep=r)
        # a clone that nobody has read yet: is the base file's page cache shared with it?
        for r in range(reps):
            run("coldclone", "clonepriv", gib, 64, "r", warm_first=False, rep=r)
    if gib > 4:
        continue
    if "wp" in only:
        for mode in ("anon", "priv"):
            for t in (64, 512):
                for r in range(reps):
                    run("wp", mode, gib, t, "w", ["--wp", "--dirtyout", "@WORK/dirty.bin"], rep=r)
    if "persist" in only:
        for t in (64, 512, min(all_mb, 2048)):
            for r in range(reps):
                run("msync", "cloneshared", gib, t, "w", ["--msync"], rep=r)
    if "reclaim" in only:
        for mode, hows in (("anon", ("free", "reusable", "dontneed", "remap", "remap-range")),
                           ("priv", ("free", "reusable", "dontneed", "remap")),
                           ("shared", ("dontneed", "remap"))):
            for how in hows:
                for r in range(reps):
                    run("reclaim-" + how, mode, gib, 512, "w", ["--reclaim", how], rep=r)
    if "prefault" in only:
        for mode in ("anon", "priv"):
            for rw in ("r", "w"):
                for r in range(reps):
                    run("prefault", mode, gib, 512, rw, ["--prefault-host"], rep=r)

    try: os.unlink(f"{work}/base-{gib}g.bin")   # one base file on disk at a time
    except FileNotFoundError: pass
    if "persist" in only and gib <= 4:
        # the eager way, for comparison: 512 MB dirtied, then every byte of RAM written to a file
        for r in range(reps):
            run("writeall", "anon", gib, 512, "w", ["--writeall", "@WORK/writeall.bin"], rep=r)

if "forkn" in only:
    # One memory file, N clonefile copies, N processes each MAP_PRIVATE and dirtying 64 MB after reading 512 MB.
    gib = 1
    b = base(gib); warm(b, 1024)
    for n in (4,):
        for variant in ("clone-cold", "clone-warm", "samefile"):
            quiet()
            procs = []
            for i in range(n):
                c = b
                if variant != "samefile":
                    c = f"{work}/fork-{i}.bin"
                    subprocess.run(["cp", "-c", b, c], check=True)
                    if variant == "clone-warm": warm(c, 512)
                procs.append((c, subprocess.Popen([exe, "--label", "forkn", "--mode", "priv", "--file", c, "--gib", str(gib),
                                                   "--touch-mb", "512", "--rw", "r", "--hold", "3"], stdout=subprocess.PIPE, text=True)))
            for i, (c, p) in enumerate(procs):
                o = p.communicate()[0]
                try: d = json.loads(o)
                except Exception: d = {"error": o[-300:]}
                d.update(case="priv-" + variant, label=f"forkn-{n}-{variant}", rep=i)
                open(out, "a").write(json.dumps(d) + "\n")
                print("forkn", variant, i, d.get("touch1"), d.get("fp_after_hold"), flush=True)
                if c != b: os.unlink(c)
            vm = subprocess.run(["vm_stat"], capture_output=True, text=True).stdout
            open(out, "a").write(json.dumps({"label": f"forkn-{n}-{variant}-vm_stat", "vm_stat": vm}) + "\n")

for gib in (1, 4, 8):
    try: os.unlink(f"{work}/base-{gib}g.bin")
    except FileNotFoundError: pass
