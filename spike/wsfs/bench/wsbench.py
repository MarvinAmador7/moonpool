"""wsfs spike: workspace mechanisms compared on the react-admin workload.

  wsbench.py MODE PART [PART...]

MODE  ext4   plain ext4, no transactions (template node22-workload)              baseline
      ovl    today's agent: overlay layers, ws.open /work/repo, bun cache in $HOME
      ovlc   today's agent, ws.open /work with the bun cache moved inside it (ext4)
      ovlx   the same on the XFS template (copy-up reflinks)
      xfs    plain XFS, no transactions;  btrfs: plain btrfs, no transactions
      A      btrfs subvolume + read-only snapshots + in-place revert      (proto/wsa.py)
      B      one permanent overlay + snapshots of its upper + in-place revert (proto/wsb.py)
      C      flat XFS + fanotify journal + pre-image tree                  (proto/wsc.py)
      fuse   fuse-overlayfs over the workspace: what a FUSE layer costs here (no transactions)
PART  S  steady state: typecheck, tests, build, reinstall (cold + warm), with begin/diff/rollback around each
      T  transaction steps: 100 x 13-file change; 40 nested save points; commit of a build
      W  tsc --watch, an open descriptor and a working directory across begin and rollback
      H  hard link from the bun cache into the workspace
      R  8 branches, an edit and a typecheck in each, at once
      F  failures: kill -9 in begin and in rollback, a crash image taken mid-rollback, ENOSPC, park/wake

Environment: MP (the mp binary), MOONPOOL_HOME, WS_KERNEL / WS_KERNEL_BTRFS (kernel versions for the
xfs and btrfs templates), WS_CPUS, WS_MEM, WS_RUNS (scale of repetitions, default 1.0), FUSE_DEBS.
One VM at a time (R on the mini: 8 vCPUs, 12 GiB); every VM is destroyed.
"""
import glob, json, os, subprocess, sys, threading, time

HERE = os.path.dirname(os.path.abspath(__file__))
for d in (os.environ.get("MPBENCH_DIR", ""), os.path.join(HERE, "../../../bench")):
    if d and os.path.exists(os.path.join(d, "mpbench.py")):
        sys.path.insert(0, d)
        break
import mpbench
from mpbench import MP, REPO, log, mp, sh, spawn, gms, hms, med, summary, drop_caches, stats, destroy

PROTO = os.path.join(HERE, "../proto")
KX = os.environ.get("WS_KERNEL", "0-fs-kata")
KB = os.environ.get("WS_KERNEL_BTRFS", "0-fs-own")
CPUS, MEM = int(os.environ.get("WS_CPUS", "4")), int(os.environ.get("WS_MEM", "4096"))
SCALE = float(os.environ.get("WS_RUNS", "1"))
CACHE_IN = "/work/.cache/bun"

MODES = {
    #        template           kernel  tx     workspace root  cache inside
    "ext4":  ("node22-workload", os.environ.get("WS_KERNEL_BASE"), None, None, False),   # WS_KERNEL_BASE: same disk, another kernel
    "ovl":   ("node22-workload", None,  "agent", REPO,        False),
    "ovlc":  ("node22-workload", None,  "agent", "/work",     True),
    "ovlx":  ("fs-xfs",          KX,    "agent", "/work",     True),
    "xfs":   ("fs-xfs",          KX,    None,  None,          True),
    "btrfs": ("fs-btrfs",        KB,    None,  None,          True),
    "A":     ("fs-btrfs",        KB,    "wsa", "/work",       True),
    "B":     ("fs-xfs",          KX,    "wsb", "/work",       True),
    "C":     ("fs-xfs",          KX,    "wsc", "/work",       True),
    "fuse":  ("fs-xfs",          KX,    None,  None,          True),
}
CMDS = {
    "typecheck": "npx tsc -p packages/ra-core --noEmit",
    "test": "npx jest 'packages/ra-core/src/(?!dataProvider/)'",
    "build": "cd packages/ra-core && npx zshy",
    "reinstall": "find . -name node_modules -type d -prune -exec rm -rf {} + && bun install --frozen-lockfile",
}
UNDO = {"build": "git checkout packages/ra-core/package.json && rm -rf packages/ra-core/dist", "reinstall": "true"}
RUNS = {"typecheck": 5, "test": 3, "build": 5, "reinstall": 3}
EDIT13 = "for i in 1 2 3 4 5 6 7 8 9 10; do echo \"// e$i\" >> packages/ra-core/src/util/removeKey.ts.$i; done; echo x >> README.md; rm -f LICENSE.md; mkdir -p d && echo y > d/y"
TREESUM = "find . \\( -path ./node_modules -o -path ./.git \\) -prune -o -type f -print0 | sort -z | xargs -0 md5sum | md5sum | cut -c1-32; git status --short | wc -l"


class VM:
    def __init__(self, mode, name, cpus=CPUS, mem=MEM, template=None):
        self.mode, self.name = mode, name
        tpl, self.kernel, self.tx, self.root, self.cache_in = MODES[mode]
        self.template = template or tpl
        self.ws = None
        self.daemon = None
        self.fuse = None
        destroy(name)
        a = ["vm", "create", "--template", self.template, "--name", name, "--cpus", str(cpus), "--mem", str(mem)]
        if self.kernel:
            a += ["--kernel", self.kernel]
        mp(*a)
        b = mp("vm", "boot", name)
        self.boot = (hms(b), gms(b))
        self.setup()

    def setup(self):
        if self.cache_in:
            mpbench.ENV["BUN_INSTALL_CACHE_DIR"] = CACHE_IN
        else:
            mpbench.ENV.pop("BUN_INSTALL_CACHE_DIR", None)
        if self.tx in ("wsa", "wsb", "wsc") or self.mode == "fuse":
            for f in glob.glob(PROTO + "/*.py"):
                mp("vm", "copy-in", self.name, f, "/opt/wsfs/" + os.path.basename(f), "--mode", "755")
        if self.mode == "ovlc" and self.root_sh("test -d /home/agent/.bun/install/cache && echo y || echo n").strip() == "y":
            # the cache moves next to the project: a rename on the same filesystem, hard links kept
            self.root_sh("mkdir -p /work/.cache && mv /home/agent/.bun/install/cache %s && chown agent:agent /work/.cache" % CACHE_IN)
        if self.tx in ("agent", "wsb"):
            self.ws = mp("ws", "open", self.name, self.root if self.tx == "agent" else "/work")["result"]["ws"]
        if self.tx == "wsc":
            self.start_daemon()
        if self.mode == "fuse":
            self.start_fuse()

    def start_daemon(self, rescan=False):
        t0 = time.time()
        self.daemon = subprocess.Popen([MP, "vm", "exec", self.name, "--user", "root", "--cwd", "/", "--timeout", "3600000", "--",
                                        "/bin/sh", "-c", "%sexec python3 /opt/wsfs/wsc.py daemon" % ("RESCAN=1 " if rescan else "")],
                                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        line = self.daemon.stdout.readline()
        log("C daemon ready after %.1fs: %s" % (time.time() - t0, line.strip()[:300]))

    def start_fuse(self):
        debs = os.environ.get("FUSE_DEBS", os.path.join(HERE, "../debs"))
        for f in glob.glob(debs + "/*.deb"):
            mp("vm", "copy-in", self.name, f, "/tmp/debs/" + os.path.basename(f))
        self.root_sh("dpkg -i /tmp/debs/*.deb >/dev/null 2>&1; mkdir -p /fu /fw; chown agent:agent /fu /fw; which fuse-overlayfs")

    def root_sh(self, cmd, check=True, timeout=900_000):
        return sh(self.name, cmd, user="root", cwd="/", check=check, timeout=timeout)[1]

    def run(self, cmd, check=True, **kw):
        """A workload command as uid 1000 in the repository."""
        if self.mode == "fuse":
            # one exec owns the FUSE mount: mount, run as agent, done (mounts are private to an exec)
            env = " ".join("%s='%s'" % kv for kv in mpbench.ENV.items())
            inner = "cd /work/repo && %s" % cmd
            wrapped = ("fuse-overlayfs -o allow_other,lowerdir=/work,upperdir=/fu,workdir=/fw /work && cd / && "
                       "t0=$(date +%%s%%N); setpriv --reuid=1000 --regid=1000 --init-groups env %s bash -c %s; rc=$?; "
                       "echo WALLMS=$(( ($(date +%%s%%N) - t0) / 1000000 )); exit $rc") % (env, shq(inner))
            r, out = sh(self.name, wrapped, user="root", cwd="/", check=check, quiet=False, **kw)
            for line in out.split("\n"):
                if line.startswith("WALLMS="):
                    r["cost"]["wallMs"] = int(line[7:])
            return r, out
        return sh(self.name, cmd, check=check, **({"ws": self.ws} if self.tx == "agent" else {}), **kw)

    def proto(self, *args, check=True, env=None):
        script = {"wsa": "wsa.py", "wsb": "wsb.py", "wsc": "wsc.py"}[self.tx]
        a = ["vm", "exec", self.name, "--user", "root", "--cwd", "/", "--timeout", "900000"]
        for k, v in (env or {}).items():
            a += ["--env", "%s=%s" % (k, v)]
        p = subprocess.run([MP, *a, "--", "python3", "/opt/wsfs/" + script, *args], capture_output=True, text=True, errors="replace")
        lines = [l for l in p.stdout.split("\n") if l.startswith("{")]
        if not lines:
            if check:
                raise RuntimeError("%s %s: %s %s" % (script, args, p.stdout[-600:], p.stderr[-600:]))
            return {"error": (p.stdout + p.stderr)[-600:]}
        r = json.loads(lines[-1])
        if check and "error" in r:
            raise RuntimeError("%s %s: %s" % (script, args, json.dumps(r)[:900]))
        return r

    # -- the five verbs, each returning (milliseconds inside the guest, detail) --
    def begin(self, name):
        if self.tx == "agent":
            r = mp("ws", "begin", self.name, self.ws, name); return gms(r), r["result"]
        r = self.proto("begin", name); return r["ms"], r

    def diff(self):
        if self.tx == "agent":
            r = mp("ws", "diff", self.name, self.ws); return gms(r), r["result"]["total"]
        r = self.proto("diff"); return r["ms"], r["total"]

    def rollback(self, to=None):
        if self.tx == "agent":
            r = mp("ws", "rollback", self.name, self.ws, *([to] if to else [])); return gms(r), r["result"]
        r = self.proto("rollback", *([str(to)] if to else [])); return r["ms"], r

    def commit(self):
        if self.tx == "agent":
            r = mp("ws", "commit", self.name, self.ws); return gms(r), r["result"]
        r = self.proto("commit"); return r["ms"], r

    def disk(self):
        s = stats(self.name)
        return s["diskAllocatedBytes"] / 1e6

    def close(self):
        if self.daemon:
            self.daemon.kill()
        destroy(self.name)


def shq(s):
    return "'" + s.replace("'", "'\\''") + "'"


def n(k):
    return max(1, int(round(RUNS[k] * SCALE)))


# ------------------------------------------------------------------------------------------- S
def part_s(mode, only=None):
    vm = VM(mode, "wsfs-s")
    log("## S %s: boot helper=%.0fms guest=%.0fms disk=%.0fMB" % (mode, vm.boot[0], vm.boot[1], vm.disk()))
    for name, cmd in CMDS.items():
        if only and name not in only:
            continue
        walls, cpus, steps, written = [], [], [], []
        for i in range(n(name) + 1):   # run 0 is cold (page cache dropped)
            if i == 0:
                drop_caches(vm.name)
            if vm.tx:
                b = vm.begin("%s-%d" % (name, i))[0]
            r, out = vm.run(cmd)
            walls.append(r["cost"]["wallMs"]); cpus.append(r["cost"]["cpuMs"]); written.append(r["cost"].get("diskWrittenMb", 0))
            if vm.tx:
                d = vm.diff(); rb = vm.rollback()
                steps.append((b, d[0], d[1], rb[0]))
            elif name in UNDO and mode != "fuse":
                vm.run(UNDO[name])
            elif mode == "fuse":
                vm.root_sh("rm -rf /fu/* /fu/.[!.]* /fw/*; true")
        warm = walls[1:]
        log("%-5s %-9s cold=%.0fms warm: %s cpu(med)=%.0fms written(med)=%.0fMB" % (mode, name, walls[0], summary(warm), med(cpus[1:]), med(written[1:])))
        if steps:
            log("      steps (guest ms): begin med=%.2f | diff med=%.2f entries=%d | rollback med=%.1f max=%.1f"
                % (med([s[0] for s in steps]), med([s[1] for s in steps]), steps[-1][2], med([s[3] for s in steps]), max(s[3] for s in steps)))
    if vm.tx:
        r, out = vm.run(TREESUM)
        log("%s: after all rollbacks: tree sum and git status lines: %s" % (mode, " ".join(out.split())))
    log("%s: footprint=%.0fMB disk allocated=%.0fMB" % (mode, stats(vm.name)["hostFootprintBytes"] / 1e6, vm.disk()))
    vm.close()


# ------------------------------------------------------------------------------------------- T
def part_t(mode):
    vm = VM(mode, "wsfs-t")
    rounds = max(5, int(100 * SCALE))
    bg, df, rb = [], [], []
    for i in range(rounds):
        bg.append(vm.begin("step-%d" % i)[0])
        vm.run(EDIT13)
        d = vm.diff(); df.append(d[0])
        rb.append(vm.rollback()[0])
    log("## T %s: %d x (begin, 13 file changes, diff, rollback)" % (mode, rounds))
    log("begin    %s" % summary(bg)); log("diff     %s (entries %d)" % (summary(df), d[1])); log("rollback %s" % summary(rb))
    deep = 40
    bgd = []
    for i in range(deep):
        bgd.append(vm.begin("deep-%d" % i)[0])
        vm.run("echo \"// deep %d\" >> packages/ra-core/src/util/removeKey.ts; echo %d > deep.%d" % (i, i, i))
    b = vm.begin("top")[0]
    walls = [vm.run(CMDS["typecheck"])[0]["cost"]["wallMs"] for _ in range(4)]
    log("depth %d: begin of each: %s; begin on top=%.2fms; typecheck warm: %s" % (deep + 1, summary(bgd), b, summary(walls[1:])))
    t0 = time.time()
    if vm.tx == "agent":
        r = vm.rollback("deep-0"); ms = r[0]
    elif vm.tx == "wsc":
        ms = sum(vm.rollback()[0] for _ in range(deep + 1))   # C keeps deltas, so it unwinds one by one
    else:
        first = vm.proto("begin", "probe")["tx"] - deep - 1   # save point numbers are consecutive
        ms = vm.rollback(first)[0]
    log("rollback of %d nested save points: guest=%.1fms (wall %.0fms)" % (deep + 1, ms, (time.time() - t0) * 1000))
    r, out = vm.run("ls deep.* 2>/dev/null | wc -l; git status --short | wc -l")
    log("after it: deep.* files and git status lines: %s" % " ".join(out.split()))
    vm.begin("build")
    vm.run(CMDS["build"])
    c = vm.commit()
    log("commit of the build save point: guest=%.1fms %s" % (c[0], json.dumps(c[1])[:160]))
    vm.close()


# ------------------------------------------------------------------------------------------- W
def reader(p, sink):
    for line in p.stdout:
        sink.append(line.rstrip())


def wait_for(sink, needle, start, timeout=40):
    t0 = time.time()
    while time.time() - t0 < timeout:
        if any(needle in l for l in sink[start:]):
            return True
        time.sleep(0.2)
    return False


PROBE = ("import os,time\nfd=os.open('probe.txt',os.O_RDONLY)\n"
         "def rd(p):\n  try: return open(p).read().strip()\n  except OSError as e: return 'ERR'\n"
         "while True:\n  print('PROBE fd=%s rel=%s abs=%s' % (os.pread(fd,64,0).decode().strip(), rd('probe.txt'), rd('/work/repo/packages/ra-core/probe.txt')), flush=True); time.sleep(0.25)\n")


def part_w(mode):
    vm = VM(mode, "wsfs-w")
    target = "packages/ra-core/src/util/removeKey.ts"
    breakit = "echo 'const mpBroken: number = \"x\";' >> %s/%s" % (REPO, target)
    log("## W %s: a watcher, an open descriptor and a working directory, all started before begin" % mode)
    vm.run("echo v0 > packages/ra-core/probe.txt")
    sink, psink = [], []
    p = spawn(vm.name, "exec npx tsc -p packages/ra-core --noEmit --watch --preserveWatchOutput", **({"ws": vm.ws} if vm.tx == "agent" else {}))
    threading.Thread(target=reader, args=(p, sink), daemon=True).start()
    q = spawn(vm.name, "cd packages/ra-core && exec python3 -c %s" % shq(PROBE), **({"ws": vm.ws} if vm.tx == "agent" else {}))
    threading.Thread(target=reader, args=(q, psink), daemon=True).start()
    log("  watcher: first compile clean=%s" % wait_for(sink, "Found 0 errors", 0, 180))
    vm.begin("watch-tx")
    mark = len(sink)
    vm.run(breakit)
    log("  edit after begin:      watcher reported the error=%s" % wait_for(sink, "Found 1 error", mark))
    vm.run("echo v1 > /work/repo/packages/ra-core/probe.txt"); time.sleep(1)
    log("  after begin + write of v1 by absolute path, the old process sees: %s" % psink[-1])
    mark = len(sink)
    rb = vm.rollback()
    log("  rollback (%.1f ms):     watcher alive=%s, reported clean again=%s" % (rb[0], p.poll() is None, wait_for(sink, "Found 0 errors", mark)))
    time.sleep(1)
    log("  after rollback, the old process sees: %s   (v0 everywhere = it follows the revert)" % psink[-1])
    r, out = vm.run("grep -c mpBroken %s; true" % target)
    log("  a new exec sees the file reverted: %s" % (out.strip().split("\n")[0] == "0"))
    mark = len(sink)
    vm.run(breakit)
    log("  edit after rollback:   watcher reported it=%s" % wait_for(sink, "Found 1 error", mark))
    vm.run("echo v2 > /work/repo/packages/ra-core/probe.txt"); time.sleep(1)
    log("  after a later write of v2, the old process sees: %s" % psink[-1])
    p.terminate(); q.terminate()
    vm.close()


# ------------------------------------------------------------------------------------------- H
def part_h(mode):
    vm = VM(mode, "wsfs-h")
    cache = CACHE_IN if vm.cache_in else "/home/agent/.bun/install/cache"
    log("## H %s: hard links from the bun cache (%s) into the workspace" % (mode, cache))
    if vm.tx:
        vm.begin("h")
    r, out = vm.run("f=$(ls %s/typescript@*/lib/typescript.js | head -1); ln $f hl-test 2>&1 && echo LINK_OK nlink=$(stat -c %%h hl-test); rm -f hl-test" % cache, check=False)
    log("  ln cache -> workspace: %s" % out.strip().replace("\n", " | ")[-200:])
    r, out = vm.run("ln /home/agent/.bashrc hl-home 2>&1 && echo LINK_OK; rm -f hl-home", check=False)
    log("  ln $HOME -> workspace: %s" % out.strip().replace("\n", " | ")[-200:])
    d0 = vm.disk()
    r, out = vm.run(CMDS["reinstall"])
    r2, out2 = vm.run("stat -c %h node_modules/typescript/lib/typescript.js; sync")
    log("  reinstall: wall=%.0fms written=%sMB host disk +%.0fMB; nlink of an installed file=%s" % (r["cost"]["wallMs"], r["cost"].get("diskWrittenMb"), vm.disk() - d0, out2.strip()))
    if vm.root_sh("which strace >/dev/null && echo y || echo n").strip() == "y" and mode != "fuse":
        r, out = sh(vm.name, "find . -name node_modules -type d -prune -exec rm -rf {} + ; strace -f -c -e trace=link,linkat,copy_file_range,ioctl,sendfile,openat,write -o /tmp/st.txt bun install --frozen-lockfile >/dev/null 2>&1; grep -E 'linkat|copy_file_range|ioctl|sendfile|openat|write' /tmp/st.txt | awk '{print $NF\"=\"$4\"(err \"$5\")\"}' | tr '\\n' ' '",
                    quiet=False, **({"ws": vm.ws} if vm.tx == "agent" else {}))
        log("  bun install syscalls (calls, errors): %s" % out.strip()[-400:])
    vm.close()


# ------------------------------------------------------------------------------------------- R
def part_r(mode):
    cpus, mem = int(os.environ.get("WS_CPUS_R", "8")), int(os.environ.get("WS_MEM_R", "12288"))
    k = int(os.environ.get("WS_BRANCHES", "8"))
    vm = VM(mode, "wsfs-r", cpus, mem)
    target = "packages/ra-core/src/util/removeKey.ts"
    job = "echo '// branch %s' >> " + target + " && npx tsc -p packages/ra-core --noEmit && grep -c '// branch' " + target
    vm.run(CMDS["typecheck"])
    one = vm.run(CMDS["typecheck"])[0]["cost"]["wallMs"]
    names = ["b%d" % i for i in range(k)]
    t0 = time.time()
    if vm.tx == "agent":
        r = mp("ws", "branch", vm.name, vm.ws, str(k)); ms = gms(r); names = [b["name"] for b in r["result"]["branches"]]
    elif vm.tx == "wsa":
        ms = vm.proto("branch", *names)["ms"]
    else:
        ms = sum(vm.proto("branch", b)["ms"] for b in names)
    log("## R %s: %d branches created in %.1f ms guest (%.0f ms wall); one warm typecheck alone = %.0f ms" % (mode, k, ms, (time.time() - t0) * 1000, one))
    env = " ".join("%s='%s'" % kv for kv in mpbench.ENV.items())
    procs = []
    t0 = time.time()
    for b in names:
        if vm.tx == "agent":
            a = mpbench.sh_args(vm.name, job % b, ws=vm.ws, branch=b, quiet=False)
        else:
            script = {"wsa": "wsa.py", "wsb": "wsb.py", "wsc": "wsc.py"}[vm.tx]
            a = ["vm", "exec", vm.name, "--user", "root", "--cwd", "/", "--timeout", "900000", "--", "python3", "/opt/wsfs/" + script, "run-branch", b, "--",
                 "env", *["%s=%s" % kv for kv in mpbench.ENV.items()], "bash", "-c", "cd /work/repo && " + (job % b)]
        procs.append(subprocess.Popen([MP, *a], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True))
    outs = [p.communicate()[0].strip().split("\n")[-1] for p in procs]
    wall = (time.time() - t0) * 1000
    r, out = vm.run("grep -c '// branch' %s; true" % target)
    log("  all %d done in %.0f ms; marker lines each branch sees (1 = only its own edit): %s; the trunk sees: %s; footprint=%.0fMB"
        % (k, wall, outs, out.strip(), stats(vm.name)["hostFootprintBytes"] / 1e6))
    vm.close()


# ------------------------------------------------------------------------------------------- F
BIGEDIT = ("for f in $(find packages -name '*.ts' -path '*/src/*' | head -1500); do echo '// x' >> $f; done; rm -rf docs examples/demo; "
           "mv packages/ra-core/src/util packages/ra-core/src/util2; mkdir -p junk && cp -r packages/ra-ui-materialui/src junk/")


def killed_run(vm, verb, delay):
    script = {"wsa": "wsa.py", "wsb": "wsb.py"}[vm.tx]
    p = subprocess.Popen([MP, "vm", "exec", vm.name, "--user", "root", "--cwd", "/", "--", "python3", "/opt/wsfs/" + script, verb],
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    time.sleep(delay)
    done = p.poll() is not None
    p.kill()   # the helper kills the exec's cgroup when the client goes away: kill -9 for everything in it
    p.wait()
    time.sleep(0.3)
    return done


def part_f(mode):
    if MODES[mode][2] not in ("wsa", "wsb"):
        log("## F %s: the failure tests drive the A and B prototypes only" % mode); return
    vm = VM(mode, "wsfs-f")
    log("## F %s" % mode)
    base = " ".join(vm.run(TREESUM)[1].split())
    # 1. kill -9 during begin, at ten points
    r = vm.begin("warm"); vm.run(EDIT13); vm.rollback()
    res = []
    for i in range(10):
        finished = killed_run(vm, "begin", 0.02 + 0.012 * i)
        rec = vm.proto("recover", check=False)
        ok = vm.proto("begin", "after-kill", check=False)
        res.append("%s:%s" % ("done" if finished else "killed", "ok" if "tx" in ok else "FAIL " + json.dumps(ok)[:120]))
        while True:   # unwind whatever save points exist
            d = vm.proto("rollback", check=False)
            if "tx" not in d:
                break
    log("  kill -9 during begin, then recover and begin again: %s" % " ".join(res))
    log("  tree unchanged: %s" % (" ".join(vm.run(TREESUM)[1].split()) == base))
    # 2. kill -9 during rollback of a large change
    res = []
    for delay in [float(x) for x in os.environ.get("WS_KILL_DELAYS", "0.15,0.4,0.8,1.5").split(",")]:
        vm.begin("big"); vm.run(BIGEDIT)
        finished = killed_run(vm, "rollback", delay)
        mid = vm.run("git status --short | wc -l")[1].strip()
        t0 = time.time(); rec = vm.proto("recover", check=False)
        after = " ".join(vm.run(TREESUM)[1].split())
        res.append("kill@%.2fs(%s, %s changed paths left) -> recover %s in %.0fms -> intact=%s" % (delay, "had finished" if finished else "mid-way", mid, "ok" if "error" not in rec else rec["error"][-200:], rec.get("ms", 0), after == base))
        while "tx" in vm.proto("rollback", check=False):
            pass
    for l in res:
        log("  rollback " + l)
    # 3. power cut: pause the VM in the middle of a rollback, clone its disk, boot the clone
    vm.begin("big"); vm.run(BIGEDIT)
    script = {"wsa": "wsa.py", "wsb": "wsb.py"}[vm.tx]
    p = subprocess.Popen([MP, "vm", "exec", vm.name, "--user", "root", "--cwd", "/", "--", "python3", "/opt/wsfs/" + script, "rollback"], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    time.sleep(float(os.environ.get("WS_CUT_DELAY", "0.25")))
    mp("vm", "pause", vm.name)
    vid = [v for v in mp("vm", "list")["vms"] if v.get("name") == vm.name][0]["id"]
    home = os.environ.get("MOONPOOL_HOME", os.path.expanduser("~/.moonpool"))
    crash = os.path.join(home, "wsfs-crash.img")
    subprocess.run(["cp", "-c", os.path.join(home, "vms", vid, "disk.img"), crash], check=True)
    finished = p.poll() is not None
    mp("vm", "resume", vm.name); p.wait()
    mp("template", "delete", "fs-crash", check=False)
    mp("template", "create", "fs-crash", "--disk", crash); os.unlink(crash)
    vm.close()
    vm2 = VM(mode, "wsfs-f2", template="fs-crash")
    mid = vm2.run("git status --short | wc -l", check=False)[1].strip()
    rec = vm2.proto("recover", check=False)
    after = " ".join(vm2.run(TREESUM, check=False)[1].split())
    fsck = vm2.root_sh("dmesg | grep -i -E 'btrfs|xfs' | grep -i -E 'error|corrupt|recover|replay' | tail -3; true", check=False).strip()
    log("  power cut mid-rollback (rollback %s when the disk was cloned): the clone boots=%s, %s changed paths; recover: %s; tree intact=%s; kernel log: %s"
        % ("had finished" if finished else "was running", vm2.boot[1] is not None, mid, json.dumps(rec)[:200], after == base, fsck[-300:] or "nothing"))
    vm2.close(); mp("template", "delete", "fs-crash", check=False)
    # 4. ENOSPC with a save point open (quiet=False: the harness's own log file would not fit either)
    vm = VM(mode, "wsfs-f3")
    vm.begin("fill"); vm.run(EDIT13)
    r, out = vm.run("dd if=/dev/urandom of=fill.bin bs=1M 2>&1 | tail -1; df -h /work | tail -1; echo more >> README.md; echo append_rc=$?", check=False, quiet=False)
    log("  ENOSPC: %s" % out.strip().replace("\n", " | ")[-300:])
    b2 = vm.proto("begin", "when-full", check=False)
    log("  begin on a full disk: %s" % json.dumps(b2)[-260:])
    if "tx" in b2:
        log("  rollback of that save point: %s" % json.dumps(vm.proto("rollback", check=False))[-200:])
    rb = vm.proto("rollback", check=False)
    after = " ".join(vm.run(TREESUM, check=False, quiet=False)[1].split())
    log("  rollback on a full disk: %s; tree intact=%s; df: %s" % (json.dumps(rb)[-300:], after == base, sh(vm.name, "df -h / | tail -1", user="root", cwd="/", check=False, quiet=False)[1].strip()))
    vm.close()
    # 5. park and wake with a save point open
    vm = VM(mode, "wsfs-f4", 2, 2048)
    vm.begin("parked"); vm.run(EDIT13)
    d0 = vm.diff()[1]
    try:
        pk = mp("vm", "park", vm.name); wk = mp("vm", "wake", vm.name)
        d1 = vm.diff()[1]; rb = vm.rollback()
        after = " ".join(vm.run(TREESUM)[1].split())
        log("  park %.0f ms, wake %.0f ms with a save point open: diff before=%d after=%d; rollback %.1f ms; tree intact=%s" % (hms(pk), hms(wk), d0, d1, rb[0], after == base))
    except Exception as e:
        log("  park/wake: FAILED %s" % str(e)[:300])
    vm.close()


if __name__ == "__main__":
    if len(sys.argv) < 3 or sys.argv[1] not in MODES:
        raise SystemExit(__doc__)
    mode, parts = sys.argv[1], sys.argv[2:]
    log("# wsfs %s %s, %s, VM %d vCPU %d MiB, runs x%.2f" % (mode, " ".join(parts), time.strftime("%Y-%m-%d %H:%M:%S"), CPUS, MEM, SCALE))
    try:
        for part in parts:
            if part.startswith("S"):
                part_s(mode, part[2:].split(",") if ":" in part else None)
            else:
                {"T": part_t, "W": part_w, "H": part_h, "R": part_r, "F": part_f}[part](mode)
    finally:
        subprocess.run(["pkill", "-f", "wsc.py daemon"], capture_output=True)
        for v in ("wsfs-s", "wsfs-t", "wsfs-w", "wsfs-h", "wsfs-r", "wsfs-f", "wsfs-f2", "wsfs-f3", "wsfs-f4"):
            destroy(v)
        mp("template", "delete", "fs-crash", check=False)
