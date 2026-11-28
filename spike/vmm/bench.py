#!/usr/bin/env python3
"""Phases 1 and 2 on libkrun/HVF: boot, exec, the react-admin typecheck, disk, then park / lazy wake.

usage: bench.py --bin MPKRUN --kernel IMAGE --initrd CPIO --disk TEMPLATE_DISK --work DIR --out FILE.json
                [--reps 5] [--cpus 4] [--mem 4096] [--only boot,workload,idle,park,parkfull,parkcold,parkshared,parkanon,parkanoncold,stress]
                [--settle 0.3]

DIR must be on APFS and short enough for a unix socket path (under ~90 characters). The template
disk is never opened: every VM runs on a `cp -c` clone that is deleted when the VM stops. State
files are deleted after each cycle. No VM is left running.
"""
import ctypes, json, mmap, os, socket, statistics, subprocess, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import mpclient as c

A = sys.argv[1:]
def opt(name, default=None):
    return A[A.index(name) + 1] if name in A else default

BIN, KERNEL, INITRD, DISK = opt("--bin"), opt("--kernel"), opt("--initrd"), opt("--disk")
WORK, OUT = opt("--work"), opt("--out")
REPS, CPUS, MEM = int(opt("--reps", "5")), int(opt("--cpus", "4")), int(opt("--mem", "4096"))
ONLY = opt("--only", "boot,workload,idle,park,parkfull,parkcold,parkshared").split(",")
CMDLINE = opt("--cmdline", "console=hvc0 quiet panic=-1 init_on_free=1")
SETTLE = float(opt("--settle", "0.3"))  # seconds of quiet before a park
TYPECHECK = "npx tsc -p packages/ra-core --noEmit"
SOCK, CTL = os.path.join(WORK, "a.sock"), os.path.join(WORK, "c.sock")
os.makedirs(WORK, exist_ok=True)
RES = {"host": opt("--host", "unnamed"), "vmm": "libkrun 0fe2a58 + park/wake patch (HVF)", "cpus": CPUS, "memMib": MEM, "cmdline": CMDLINE,
       "macos": subprocess.run(["sw_vers", "-productVersion"], capture_output=True, text=True).stdout.strip(),
       "cpu": subprocess.run(["sysctl", "-n", "machdep.cpu.brand_string"], capture_output=True, text=True).stdout.strip(),
       "started": time.strftime("%Y-%m-%dT%H:%M:%S")}


def log(*a):
    print(*a, flush=True)


def quiet():
    """The benchmark host also runs the owner's PerfLoop: never measure while it shows."""
    while subprocess.run(["pgrep", "-fl", "perfloop"], capture_output=True, text=True).stdout.strip():
        log("perfloop is running; waiting 60 s")
        time.sleep(60)


def save():
    with open(OUT, "w") as f:
        json.dump(RES, f, indent=1)


def summ(xs):
    xs = [x for x in xs if x is not None]
    if not xs:
        return None
    return {"min": round(min(xs), 2), "median": round(statistics.median(xs), 2), "max": round(max(xs), 2), "n": len(xs)}


def ctl(cmd):
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect(CTL)
    s.sendall((cmd + "\n").encode())
    b = b""
    while not b.endswith(b"\n"):
        d = s.recv(65536)
        if not d:
            break
        b += d
    s.close()
    return json.loads(b)


def stats():
    r = ctl("stats")["result"]
    return {"footprintMb": round(r["footprintBytes"] / 1e6, 1), "residentMb": round(r["residentBytes"] / 1e6, 1)}


class VM:
    def __init__(self, extra=(), cmdline=None):
        quiet()
        self.disk = os.path.join(WORK, "disk.img")
        for p in (SOCK, CTL, self.disk):
            if os.path.exists(p):
                os.unlink(p)
        subprocess.run(["cp", "-c", DISK, self.disk], check=True)
        self.console = open(os.path.join(WORK, "console.log"), "w")
        self.t0 = time.perf_counter()
        self.p = subprocess.Popen([BIN, "--kernel", KERNEL, "--initrd", INITRD, "--disk", self.disk, "--sock", SOCK,
                                   "--ctl", CTL, "--cpus", str(CPUS), "--mem-mib", str(MEM), "--cmdline", cmdline or CMDLINE,
                                   "--console", os.path.join(WORK, "console.log"), *extra],
                                  cwd=WORK, stdout=self.console, stderr=subprocess.STDOUT)
        self.hello, _, self.attempts = c.wait_hello(SOCK, 60, step=0.001)
        self.boot_ms = (time.perf_counter() - self.t0) * 1000

    def stop(self):
        t = time.perf_counter()
        try:
            cn = c.Conn(SOCK, 5)
            cn.call("shutdown")
            cn.close()
        except Exception:
            pass
        try:
            self.p.wait(10)
        except subprocess.TimeoutExpired:
            self.p.kill()
            self.p.wait()
        self.console.close()
        for p in (SOCK, CTL, self.disk):
            if os.path.exists(p):
                os.unlink(p)
        return (time.perf_counter() - t) * 1000

    def __enter__(self):
        return self

    def __exit__(self, *a):
        self.stop()


def tsc():
    r = c.sh(SOCK, TYPECHECK + " >/dev/null 2>&1")
    if r.get("code") != 0:
        raise RuntimeError("typecheck failed: %s" % r)
    return r["cost"]["wallMs"]


def true_ms():
    return c.exec_(SOCK, ["/bin/true"])["hostMs"]


def root(cmd):
    r = c.exec_(SOCK, ["/bin/bash", "-c", cmd], user="root", cwd="/")
    if r.get("code") != 0:
        raise RuntimeError("%s: %s" % (cmd, r))
    return r


def incore_pct(path):
    """Share of a file's pages that are in the host page cache (mincore on a mapping of it)."""
    size = os.path.getsize(path)
    libc = ctypes.CDLL(None, use_errno=True)
    libc.mmap.restype = ctypes.c_void_p
    libc.mmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_longlong]
    libc.mincore.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_void_p]
    libc.munmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
    fd = os.open(path, os.O_RDONLY)
    try:
        addr = libc.mmap(None, size, mmap.PROT_READ, mmap.MAP_SHARED, fd, 0)
        if addr in (None, ctypes.c_void_p(-1).value):
            return None
        pages = (size + 16383) // 16384
        vec = (ctypes.c_ubyte * pages)()
        rc = libc.mincore(addr, size, vec)
        n = sum(1 for b in bytes(vec) if b & 1) if rc == 0 else -1
        libc.munmap(addr, size)
        return round(100.0 * n / pages, 1) if n >= 0 else None
    finally:
        os.close(fd)


def file_mb(path):
    st = os.stat(path)
    return round(st.st_blocks * 512 / 1e6, 1), round(st.st_size / 1e6, 1)


# ---------------------------------------------------------------- phase 1
def bench_boot():
    rows = []
    for i in range(REPS):
        vm = VM()
        try:
            trues = [true_ms() for _ in range(30)]
            guest_true = [c.exec_(SOCK, ["/bin/true"])["cost"]["wallMs"] for _ in range(10)]
            fp = stats()
        finally:
            stop = vm.stop()
        row = {"spawnToHelloMs": round(vm.boot_ms, 1), "agentBootMs": vm.hello["bootMs"], "helloAttempts": vm.attempts,
               "trueFirstMs": round(trues[0], 2), "trueMedianMs": round(statistics.median(trues[1:]), 2),
               "trueMinMs": round(min(trues), 2), "trueMaxMs": round(max(trues[1:]), 2),
               "trueGuestWallMedianMs": round(statistics.median(guest_true), 3), "idle": fp, "shutdownMs": round(stop, 1)}
        log("boot", row)
        rows.append(row)
    RES["boot"] = {"rows": rows, "spawnToHelloMs": summ([r["spawnToHelloMs"] for r in rows]),
                   "agentBootMs": summ([r["agentBootMs"] for r in rows]),
                   "trueMedianMs": summ([r["trueMedianMs"] for r in rows]),
                   "idleFootprintMb": summ([r["idle"]["footprintMb"] for r in rows])}
    save()


def bench_workload():
    with VM() as vm:
        w = {"spawnToHelloMs": round(vm.boot_ms, 1)}
        info = c.sh(SOCK, "nproc; grep MemTotal /proc/meminfo; cat /proc/cmdline; ls /sys/bus/virtio/devices | wc -l; "
                          "cat /sys/devices/system/clocksource/clocksource0/current_clocksource")
        w["guest"] = info["stdout"].split("\n")
        cold = tsc()
        warm = [tsc() for _ in range(5)]
        w["typecheckColdMs"] = round(cold, 1)
        w["typecheckWarmMs"] = summ(warm)
        w["typecheckWarmAll"] = [round(x, 1) for x in warm]
        w["afterTypecheck"] = stats()
        log("typecheck cold %.0f warm %s" % (cold, w["typecheckWarmMs"]))
        save_w = lambda: (RES.__setitem__("workload", w), save())
        save_w()

        def dd(cmd, n=3, pre=None):
            out = []
            for _ in range(n):
                if pre:
                    root(pre)
                r = root(cmd)
                out.append(r["cost"]["wallMs"])
            return out
        drop = "sync; echo 3 > /proc/sys/vm/drop_caches"
        d = dd("dd if=/dev/vda of=/dev/null bs=1M count=1024 iflag=direct 2>&1")
        w["ddRead1GDirectMs"] = summ(d); w["ddRead1GDirectMBps"] = round(1024 / (statistics.median(d) / 1000))
        d = dd("dd if=/dev/vda of=/dev/null bs=1M count=1024 2>&1", pre=drop)
        w["ddRead1GBufferedColdMs"] = summ(d); w["ddRead1GBufferedMBps"] = round(1024 / (statistics.median(d) / 1000))
        d = dd("dd if=/dev/vda of=/dev/null bs=4k count=65536 iflag=direct 2>&1")
        w["ddRead256M4kDirectMs"] = summ(d); w["ddRead4kDirectIops"] = round(65536 / (statistics.median(d) / 1000))
        d = dd("dd if=/dev/zero of=/home/agent/.ddtest bs=1M count=512 conv=fsync 2>&1; rm -f /home/agent/.ddtest")
        w["ddWrite512MFsyncMs"] = summ(d); w["ddWrite512MMBps"] = round(512 / (statistics.median(d) / 1000))
        cnt = root("find /work/repo/node_modules | wc -l")["stdout"].strip()
        w["findCount"] = cnt
        w["findColdMs"] = summ(dd("find /work/repo/node_modules | wc -l", pre=drop))
        w["findWarmMs"] = summ(dd("find /work/repo/node_modules | wc -l"))
        log("disk", {k: v for k, v in w.items() if k.startswith(("dd", "find"))})
        save_w()


def bench_idle():
    """Host memory of an idle and a used guest, with and without init_on_free and the balloon."""
    rows = []
    base = CMDLINE.replace(" init_on_free=1", "")
    for label, cmdline, extra in (("init_on_free=1, no balloon", base + " init_on_free=1", ()),
                                  ("no init_on_free, no balloon", base, ()),
                                  ("init_on_free=1, balloon default", base + " init_on_free=1", ("--balloon", "default")),
                                  ("init_on_free=1, balloon replace", base + " init_on_free=1", ("--balloon", "replace")),
                                  ("no init_on_free, balloon replace", base, ("--balloon", "replace"))):
        for i in range(min(REPS, 3)):
            with VM(extra=extra, cmdline=cmdline) as vm:
                row = {"label": label, "spawnToHelloMs": round(vm.boot_ms, 1), "agentBootMs": vm.hello["bootMs"]}
                time.sleep(3)
                row["idle3s"] = stats()
                row["typecheckColdMs"] = round(tsc(), 1)
                row["typecheckWarmMs"] = round(statistics.median([tsc() for _ in range(3)]), 1)
                row["afterTypecheck"] = stats()
                g = c.sh(SOCK, "grep -E 'MemFree|^Cached|MemAvailable' /proc/meminfo | tr -s ' ' | tr '\\n' ' '")
                row["guestMeminfo"] = g["stdout"].strip()
                time.sleep(5)
                row["afterTypecheck5s"] = stats()
                root("sync; echo 3 > /proc/sys/vm/drop_caches")
                time.sleep(5)
                row["afterDropCaches5s"] = stats()
                row["typecheckAfterDropMs"] = round(tsc(), 1)
            log("idle", json.dumps(row))
            rows.append(row)
            RES["idle"] = {"rows": rows}
            save()


# ---------------------------------------------------------------- phase 2
def park_cycle(label, park_opts="sparse", wake_opts="", second=True):
    """One fresh VM: warm it with typechecks, park, wake lazily, measure what the wake costs."""
    row = {"label": label}
    with VM() as vm:
        state = os.path.join(WORK, "state.bin")
        try:
            row["typecheckColdMs"] = round(tsc(), 1)
            warm = [tsc() for _ in range(3)]
            row["typecheckWarmMs"] = round(statistics.median(warm), 1)
            row["before"] = stats()
            quiet()
            # Nothing may be in flight: the device threads keep running while the vCPUs are
            # paused, and what they write to guest RAM after the copy is lost (see README, "the race").
            time.sleep(SETTLE)
            t = time.perf_counter()
            p = ctl("park %s %s" % (state, park_opts))
            row["parkHostMs"] = round((time.perf_counter() - t) * 1000, 1)
            if "error" in p["result"]:
                raise RuntimeError(p)
            row["park"] = p["result"]
            row["afterPark"] = {"footprintMb": round(p["footprintAfter"] / 1e6, 1), "residentMb": round(p["residentAfter"] / 1e6, 1)}
            row["stateOnDiskMb"], row["stateSizeMb"] = file_mb(state)
            row["stateInCachePct"] = incore_pct(state)
            t = time.perf_counter()
            w = ctl("wake %s %s" % (state, wake_opts))
            row["wakeHostMs"] = round((time.perf_counter() - t) * 1000, 2)
            if "error" in w["result"]:
                raise RuntimeError(w)
            row["firstTrueMs"] = round(true_ms(), 2)
            row["wakeToFirstTrueMs"] = round((time.perf_counter() - t) * 1000, 2)
            row["wake"] = w["result"]
            row["afterWake"] = {"footprintMb": round(w["footprintAfter"] / 1e6, 1), "residentMb": round(w["residentAfter"] / 1e6, 1)}
            row["afterFirstTrue"] = stats()
            row["typecheckFirstAfterWakeMs"] = round(tsc(), 1)
            row["afterFirstTypecheck"] = stats()
            row["typecheckSecondAfterWakeMs"] = round(tsc(), 1)
            row["typecheckThirdAfterWakeMs"] = round(tsc(), 1)
            row["afterThirdTypecheck"] = stats()
            row["penaltyMs"] = round(row["typecheckFirstAfterWakeMs"] - row["typecheckWarmMs"], 1)
            ok = c.sh(SOCK, "git -C /work/repo status --porcelain | wc -l; echo ok")
            row["sanity"] = ok["stdout"].split()
            if second:
                # park again from the file-backed mapping (to a second file), wake again
                state2 = os.path.join(WORK, "state2.bin")
                try:
                    time.sleep(SETTLE)
                    t = time.perf_counter()
                    p2 = ctl("park %s %s" % (state2, park_opts))
                    row["park2HostMs"] = round((time.perf_counter() - t) * 1000, 1)
                    row["park2"] = p2["result"]
                    row["state2OnDiskMb"], _ = file_mb(state2)
                    t = time.perf_counter()
                    w2 = ctl("wake %s %s" % (state2, wake_opts))
                    row["wake2HostMs"] = round((time.perf_counter() - t) * 1000, 2)
                    row["firstTrue2Ms"] = round(true_ms(), 2)
                    row["typecheckFirstAfterWake2Ms"] = round(tsc(), 1)
                    row["afterWake2Typecheck"] = stats()
                finally:
                    # the first file is no longer mapped once the second wake is done
                    pass
        finally:
            row["shutdownMs"] = round(vm.stop(), 1)
            for f in ("state.bin", "state2.bin"):
                p_ = os.path.join(WORK, f)
                if os.path.exists(p_):
                    os.unlink(p_)
    log(label, json.dumps(row))
    return row


def bench_park(key, reps, **kw):
    rows = []
    for i in range(reps):
        try:
            rows.append(park_cycle(key, **kw))
        except Exception as e:
            log("park cycle failed:", repr(e))
            rows.append({"label": key, "error": repr(e)})
        RES[key] = {"rows": rows}
        save()
    good = [r for r in rows if "error" not in r]
    def col(f):
        return summ([f(r) for r in good])
    RES[key]["summary"] = {
        "typecheckWarmMs": col(lambda r: r["typecheckWarmMs"]),
        "parkMs": col(lambda r: r["park"]["parkMs"]),
        "parkWriteMs": col(lambda r: r["park"]["writeMs"]),
        "parkFsyncMs": col(lambda r: r["park"]["fsyncMs"]),
        "stateOnDiskMb": col(lambda r: r["stateOnDiskMb"]),
        "stateInCachePct": col(lambda r: r["stateInCachePct"]),
        "wakeMs": col(lambda r: r["wake"]["wakeMs"]),
        "wakeDataExtents": col(lambda r: r["wake"].get("dataExtents")),
        "firstTrueMs": col(lambda r: r["firstTrueMs"]),
        "wakeToFirstTrueMs": col(lambda r: r["wakeToFirstTrueMs"]),
        "typecheckFirstAfterWakeMs": col(lambda r: r["typecheckFirstAfterWakeMs"]),
        "typecheckSecondAfterWakeMs": col(lambda r: r["typecheckSecondAfterWakeMs"]),
        "penaltyMs": col(lambda r: r["penaltyMs"]),
        "footprintBeforeMb": col(lambda r: r["before"]["footprintMb"]),
        "footprintAfterWakeMb": col(lambda r: r["afterWake"]["footprintMb"]),
        "residentAfterWakeMb": col(lambda r: r["afterWake"]["residentMb"]),
        "footprintAfterFirstTypecheckMb": col(lambda r: r["afterFirstTypecheck"]["footprintMb"]),
        "residentAfterFirstTypecheckMb": col(lambda r: r["afterFirstTypecheck"]["residentMb"]),
        "park2Ms": col(lambda r: r.get("park2", {}).get("parkMs")),
        "typecheckFirstAfterWake2Ms": col(lambda r: r.get("typecheckFirstAfterWake2Ms")),
    }
    log(key, "summary", json.dumps(RES[key]["summary"]))
    save()


def bench_stress(settle, n=40):
    """Park and wake in a loop right after an exec, to see how often state is lost when the device
    threads are not quiet. A lost update shows as a guest that stops answering."""
    res = {"settleS": settle, "cycles": 0, "failedAt": None, "parkMs": [], "wakeMs": []}
    vm = VM()
    states = [os.path.join(WORK, "state-a.bin"), os.path.join(WORK, "state-b.bin")]
    try:
        sha = c.sh(SOCK, "head -c 50000000 /dev/urandom > /tmp/blob; sha256sum < /tmp/blob")["stdout"].split()[0]
        for i in range(n):
            state = states[i % 2]  # never the file that is mapped under the guest now
            c.exec_(SOCK, ["/bin/true"], sock_timeout=15)
            if settle:
                time.sleep(settle)
            p = ctl("park %s sparse" % state)
            if "error" in p["result"]:
                raise RuntimeError(p)
            w = ctl("wake %s" % state)
            res["parkMs"].append(p["result"]["parkMs"]); res["wakeMs"].append(w["result"]["wakeMs"])
            try:
                c.exec_(SOCK, ["/bin/true"], sock_timeout=15)
                got = c.sh(SOCK, "sha256sum < /tmp/blob", sock_timeout=15)["stdout"].split()[0]
                if got != sha:
                    raise RuntimeError("checksum changed")
            except Exception as e:
                res["failedAt"] = i; res["error"] = repr(e)
                break
            res["cycles"] = i + 1
        if res["failedAt"] is not None:
            res["console"] = open(os.path.join(WORK, "console.log")).read()[-400:]
    finally:
        if res["failedAt"] is not None:
            vm.p.kill()
        vm.stop()
        for st in states:
            if os.path.exists(st):
                os.unlink(st)
    res["parkMs"] = summ(res["parkMs"]); res["wakeMs"] = summ(res["wakeMs"])
    log("stress", json.dumps(res))
    RES.setdefault("stress", []).append(res)
    save()


try:
    if "boot" in ONLY: bench_boot()
    if "workload" in ONLY: bench_workload()
    if "idle" in ONLY: bench_idle()
    if "park" in ONLY: bench_park("park", REPS, park_opts="sparse")
    if "parkfull" in ONLY: bench_park("parkfull", min(REPS, 3), park_opts="", second=False)
    if "parkcold" in ONLY: bench_park("parkcold", min(REPS, 3), park_opts="sparse nocache", second=False)
    if "parkshared" in ONLY: bench_park("parkshared", min(REPS, 3), park_opts="sparse", wake_opts="shared", second=False)
    if "parkanon" in ONLY: bench_park("parkanon", REPS, park_opts="sparse", wake_opts="anonholes")
    if "parkanoncold" in ONLY: bench_park("parkanoncold", min(REPS, 3), park_opts="sparse nocache", wake_opts="anonholes", second=False)
    if "stress" in ONLY:
        for settle in (0.3, 0.0, 0.0, 0.0, 0.05):
            bench_stress(settle)
finally:
    subprocess.run(["pkill", "-f", BIN])
    RES["finished"] = time.strftime("%Y-%m-%dT%H:%M:%S")
    save()
