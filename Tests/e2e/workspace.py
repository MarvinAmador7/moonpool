#!/usr/bin/env python3
"""End-to-end tests of workspaces (ws.*) in a real VM, driven through the helper with mp.

  Tests/e2e/workspace.py <bin dir> <kernel Image> <initramfs.cpio> <rootfs.img> <scratch dir> [section...]

  <bin dir>      holds a signed moonpoold and mp (scripts/build.sh)
  <rootfs.img>   a template disk with python3 in it: btrfs for the snapshot workspaces
  <scratch dir>  on APFS; the Moonpool home is made inside it and removed at the end

Sections (default: all but the slow ones are quick; all run when none is named):
  basic     every kind of change is listed by diff and undone by rollback, exactly
  nested    transactions inside transactions, commit, rollback of an outer one, the root
  inplace   a process keeps its open file, its working directory and inode numbers through begin and rollback
  links     hard links between the workspace and a cache beside it survive a rollback
  branches  branches are isolated, listed, exported and dropped
  patch     ws.export, then verify applies the patch to a new VM
  reboot    the log and the snapshots survive a reboot
  adopt     a plain directory with content becomes a workspace
  full      the disk is filled inside a transaction; rollback still works and the space comes back
  cut       the VM loses power during rollback, begin and commit; after the next boot the tree is whole

Environment: WS_FILES (files in the generated tree, default 3000), WS_CUTS (power cuts, default 12),
WS_MEM (MiB, default 1024). One VM at a time (two during `patch`). Leaves no VM and no helper.
"""
import json, os, shutil, signal, subprocess, sys, time

if len(sys.argv) < 6:
    raise SystemExit(__doc__)
BIN, KERNEL, INITRAMFS, ROOTFS, SCRATCH = [os.path.abspath(a) for a in sys.argv[1:6]]
SECTIONS = sys.argv[6:] or ["basic", "nested", "inplace", "links", "branches", "patch", "reboot", "adopt", "full", "cut"]
HOME = os.path.join(SCRATCH, "ws-e2e-home-%d" % os.getpid())
MP = os.path.join(BIN, "mp")
HERE = os.path.dirname(os.path.abspath(__file__))
FILES = int(os.environ.get("WS_FILES", "3000"))
CUTS = int(os.environ.get("WS_CUTS", "12"))
MEM = os.environ.get("WS_MEM", "1024")
VOL, REPO = "/work", "/work/repo"
failures = 0
passed = 0


def log(*a):
    print(*a, flush=True)


def check(what, got, want=True):
    global failures, passed
    if got == want:
        passed += 1
        log("ok   " + what)
    else:
        failures += 1
        log("FAIL %s: got %r, expected %r" % (what, got, want))


def run(*args, timeout=600):
    return subprocess.run([MP, "--home", HOME, *args], capture_output=True, text=True, errors="replace", timeout=timeout)


def mp(*args, **kw):
    """The JSON a command printed, or {"error": text} when it failed."""
    p = run(*args, **kw)
    if p.returncode != 0:
        return {"error": (p.stdout + p.stderr).strip()}
    try:
        return json.loads(p.stdout)
    except ValueError:
        return {"error": "not JSON: " + p.stdout[-300:]}


def call(method, **params):
    r = mp("call", method, json.dumps(params))
    return r if "error" in r else r.get("result", r)


def sh(vm, cmd, user="agent", cwd="/", ws=None, branch=None, timeout=600):
    """Runs a shell command in the guest. Returns (exit code, stdout)."""
    a = ["vm", "exec", vm, "--user", user, "--cwd", cwd, "--timeout", str(timeout * 1000)]
    if ws:
        a += ["--ws", ws]
    if branch:
        a += ["--branch", str(branch)]
    p = run(*a, "--", "/bin/sh", "-c", cmd, timeout=timeout + 30)
    return p.returncode, p.stdout.strip()


def out(vm, cmd, **kw):
    code, text = sh(vm, cmd, **kw)
    if code != 0:
        raise RuntimeError("guest command failed (%d): %s\n%s" % (code, cmd, text[-400:]))
    return text


def new_vm(name, tree=True):
    mp("vm", "destroy", name)
    r = mp("vm", "create", "--template", "base", "--name", name, "--cpus", "2", "--mem", MEM)
    if "error" not in r:
        name = r["vm"]["id"]   # raw calls take the id, not the name
        r = mp("vm", "boot", name)
    if "error" in r:
        raise RuntimeError("cannot create a VM: " + r["error"])
    r = mp("vm", "copy-in", name, os.path.join(HERE, "wstree.py"), "/usr/local/bin/wstree", "--mode", "755")
    if "error" in r:
        raise RuntimeError("copy-in failed: " + r["error"])
    if tree:
        out(name, "rm -rf %s/* %s/.cache; mkdir -p %s && wstree gen %s %d" % (REPO, VOL, REPO, REPO, FILES))
    return name


def manifest(vm, path=VOL):
    return out(vm, "wstree manifest " + path, user="root")


def ws_open(vm, path=REPO):
    r = call("ws.open", vm=vm, path=path)
    if "error" in r:
        raise RuntimeError("ws.open failed: " + r["error"])
    return r["ws"]


def paths(r):
    return sorted("%s %s" % (c["kind"], c["path"]) for c in r.get("changes", []))


def states(vm, w):
    return {t["name"]: t["state"] for t in call("ws.log", vm=vm, ws=w).get("log", [])}


# ---- sections ---------------------------------------------------------------------------------

def basic():
    vm = new_vm("ws-basic")
    w = ws_open(vm)
    check("opening the same path again gives the same workspace", ws_open(vm), w)
    before = manifest(vm)
    tx = call("ws.begin", vm=vm, ws=w, name="edits")
    check("begin answers with the transaction", tx.get("name"), "edits")
    check("an untouched transaction has no changes", call("ws.diff", vm=vm, ws=w).get("total"), 0)
    out(vm, """set -e
cd %s/pkg00/src0
f=$(ls f*.txt | head -1); g=$(ls f*.txt | sed -n 2p); h=$(ls f*.txt | sed -n 3p); k=$(ls f*.txt | sed -n 4p)
echo more >> $f                      # modified in place
echo new > added.txt                 # added
rm $g                                # deleted
mv $h renamed.txt                    # renamed: deleted and added
chmod 600 $k                         # mode only
mkdir -p newdir/sub && echo x > newdir/sub/x
ln -s added.txt link-to-added
cd %s && mv pkg02 pkg02-moved && rm -rf pkg03
echo "$f $g $h $k" > /tmp/names
""" % (REPO, REPO), ws=w)
    f, g, h, k = out(vm, "cat /tmp/names").split()
    d = call("ws.diff", vm=vm, ws=w, limit=100000)
    got = paths(d)
    base = "pkg00/src0/"
    for want in ["modified " + base + f, "added " + base + "added.txt", "deleted " + base + g, "deleted " + base + h,
                 "added " + base + "renamed.txt", "modified " + base + k, "added " + base + "newdir", "added " + base + "newdir/sub",
                 "added " + base + "newdir/sub/x", "added " + base + "link-to-added", "deleted pkg02", "added pkg02-moved", "deleted pkg03"]:
        check("diff has: " + want, want in got)
    rest = [p for p in got if not p.startswith("added pkg02-moved/") and p.split(" ", 1)[1].startswith(("pkg00/src0/", "pkg02", "pkg03")) is False]
    check("diff lists nothing outside what was touched", rest, [])
    check("diff is in the workspace's own paths (nothing from the cache beside it)", any(".cache" in p for p in got), False)
    check("changedSince agrees with diff", call("ws.changedSince", vm=vm, ws=w, tx="edits").get("total"), d.get("total"))
    code, _ = sh(vm, "true", ws=w)
    r = call("ws.rollback", vm=vm, ws=w)
    check("rollback names what it dropped", [x["name"] for x in r.get("dropped", [])], ["edits"])
    check("rollback reports the changes it undid", r.get("dropped", [{}])[0].get("changed", 0) > 10)
    check("after rollback the tree is exactly as before", manifest(vm), before)
    check("after rollback the root has no changes", call("ws.diff", vm=vm, ws=w).get("total"), 0)
    # a file rewritten with its size and time put back is still seen
    call("ws.begin", vm=vm, ws=w, name="sneaky")
    out(vm, "cd %s/pkg00/src0 && f=$(ls f*.txt | head -1) && touch -r $f /tmp/ref && sed -i 's/file/FILE/' $f && touch -r /tmp/ref $f && echo $f" % REPO)
    check("a rewrite with the old size and time is listed", call("ws.diff", vm=vm, ws=w).get("total"), 1)
    call("ws.rollback", vm=vm, ws=w)
    check("and undone", manifest(vm), before)
    # a large random change
    call("ws.begin", vm=vm, ws=w, name="churn")
    out(vm, "wstree churn %s 7" % REPO)
    check("a third of the tree changed", manifest(vm) != before)
    t0 = time.time()
    r = call("ws.rollback", vm=vm, ws=w)
    log("     rollback of the churn: guest %.1f ms, undone %s" % (r.get("ms", -1), json.dumps(r.get("undone"))))
    check("the churn is undone exactly", manifest(vm), before)
    check("refused: rolling back a transaction twice", "rolled back" in call("ws.rollback", vm=vm, ws=w, to="churn").get("error", ""))
    mp("vm", "destroy", vm)


def nested():
    vm = new_vm("ws-nested")
    w = ws_open(vm)
    m0 = manifest(vm)
    call("ws.begin", vm=vm, ws=w, name="outer")
    out(vm, "echo a > %s/a" % REPO)
    m1 = manifest(vm)
    call("ws.begin", vm=vm, ws=w, name="inner")
    out(vm, "echo b > %s/b && echo a2 >> %s/a" % (REPO, REPO))
    check("the inner transaction's diff is its own", paths(call("ws.diff", vm=vm, ws=w)), ["added b", "modified a"])
    check("the outer one's diff stops where the inner began", paths(call("ws.diff", vm=vm, ws=w, tx="outer")), ["added a"])
    check("changedSince the outer one covers both", paths(call("ws.changedSince", vm=vm, ws=w, tx="outer")), ["added a", "added b"])
    check("refused: committing the outer one first", "innermost" in call("ws.commit", vm=vm, ws=w, tx="outer").get("error", ""))
    call("ws.rollback", vm=vm, ws=w)
    check("inner rolled back: the outer state is back", manifest(vm), m1)
    call("ws.begin", vm=vm, ws=w, name="inner2")
    out(vm, "echo c > %s/c" % REPO)
    r = call("ws.commit", vm=vm, ws=w)
    check("commit reports what it kept", (r.get("changed"), r.get("head") is not None), (1, True))
    check("the outer one now owns the committed change", paths(call("ws.diff", vm=vm, ws=w)), ["added a", "added c"])
    check("refused: rolling back a committed transaction", "committed" in call("ws.rollback", vm=vm, ws=w, to="inner2").get("error", ""))
    call("ws.begin", vm=vm, ws=w, name="deep1")
    call("ws.begin", vm=vm, ws=w, name="deep2")
    out(vm, "rm %s/c && echo d > %s/d" % (REPO, REPO))
    r = call("ws.rollback", vm=vm, ws=w, to="outer")
    check("rolling back the outer one drops all inside it", sorted(x["name"] for x in r.get("dropped", [])), ["deep1", "deep2", "outer"])
    check("and returns to the state before it", manifest(vm), m0)
    s = states(vm, w)
    check("the log keeps every record", (s.get("outer"), s.get("inner"), s.get("inner2"), s.get("deep2")), ("rolledBack", "rolledBack", "committed", "rolledBack"))
    out(vm, "echo root-change > %s/r" % REPO)
    check("refused: committing the root", "root transaction" in call("ws.commit", vm=vm, ws=w).get("error", ""))
    call("ws.rollback", vm=vm, ws=w)
    check("rolling back the root returns to the base", manifest(vm), m0)
    out(vm, "echo again > %s/r2" % REPO)
    call("ws.rollback", vm=vm, ws=w)
    check("and can be done again", manifest(vm), m0)
    mp("vm", "destroy", vm)


def inplace():
    vm = new_vm("ws-inplace")
    w = ws_open(vm)
    out(vm, "mkdir -p %s/keep && echo original > %s/keep/file && echo other > %s/keep/other" % (REPO, REPO, REPO))
    ino = out(vm, "stat -c %%i %s/keep/file %s/keep %s/pkg05" % (REPO, REPO, REPO))
    holder = subprocess.Popen([MP, "--home", HOME, "vm", "exec", vm, "--stdin", "--cwd", "/", "--", "wstree", "hold", REPO + "/keep/file", REPO + "/keep"],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    check("a process holds a file open and a working directory", holder.stdout.readline().strip(), "ready")

    def ask():
        holder.stdin.write("\n"); holder.stdin.flush()
        return holder.stdout.readline().strip()

    check("it reads the file", ask(), "original 2")
    call("ws.begin", vm=vm, ws=w, name="t")
    out(vm, "echo changed > %s/keep/file && echo third > %s/keep/third" % (REPO, REPO))
    check("after begin it sees the edit through the same descriptor and directory", ask(), "changed 3")
    call("ws.rollback", vm=vm, ws=w)
    check("after rollback it reads the old content and lists the old directory", ask(), "original 2")
    check("inode numbers are unchanged by begin and rollback", out(vm, "stat -c %%i %s/keep/file %s/keep %s/pkg05" % (REPO, REPO, REPO)), ino)
    holder.stdin.close(); holder.wait(timeout=20)
    mp("vm", "destroy", vm)


def links():
    vm = new_vm("ws-links")
    w = ws_open(vm)
    code, _ = sh(vm, "ln %s/.cache/c00000 %s/linked-from-cache" % (VOL, REPO))
    check("a hard link from the cache beside the workspace into it works", code, 0)
    out(vm, "rm %s/linked-from-cache" % REPO)
    before = manifest(vm)
    call("ws.begin", vm=vm, ws=w, name="reinstall")
    # what a package manager does: delete the installed tree and link it again from the cache
    out(vm, "cd %s && rm -rf pkg00 pkg05 && rm -f %s/.cache/c00005 && echo edit >> %s/.cache/c00010" % (REPO, VOL, VOL))
    check("the tree changed", manifest(vm) != before)
    r = call("ws.rollback", vm=vm, ws=w)
    check("rollback restores files and their hard links", manifest(vm), before)
    check("links were recreated as links, not copies", r.get("undone", {}).get("linked", 0) > 0)
    mp("vm", "destroy", vm)


def branches():
    vm = new_vm("ws-branches")
    w = ws_open(vm)
    before = manifest(vm)
    call("ws.begin", vm=vm, ws=w, name="work")
    out(vm, "echo head > %s/head-file" % REPO)
    b = call("ws.branch", vm=vm, ws=w, count=3, name="try")
    ids = [x["id"] for x in b.get("branches", [])]
    check("three branches", [x["name"] for x in b.get("branches", [])], ["try-1", "try-2", "try-3"])
    for n, i in enumerate(ids):
        out(vm, "echo %d > only-%d && rm -rf pkg1%d && cat head-file" % (n, n, n), cwd=REPO, ws=w, branch=i)
    for n, i in enumerate(ids):
        check("branch %d sees only its own work" % n, out(vm, "ls | grep -c only-; ls -d pkg1* | wc -l", cwd=REPO, ws=w, branch=i).split(), ["1", "9"])
        check("branch %d: diff" % n, paths(call("ws.diff", vm=vm, ws=w, tx=i)), ["added only-%d" % n, "deleted pkg1%d" % n])
    check("the head sees none of it", out(vm, "ls | grep -c only-; true", cwd=REPO, ws=w), "0")
    out(vm, "echo later > %s/head-later" % REPO)
    check("a branch does not see later work on the head", sh(vm, "test -e head-later", cwd=REPO, ws=w, branch=ids[0])[0], 1)
    check("refused: committing a branch", "branch" in call("ws.commit", vm=vm, ws=w, tx=ids[0]).get("error", ""))
    r = call("ws.rollback", vm=vm, ws=w, to=ids[0])
    check("dropping one branch", [x["kind"] for x in r.get("dropped", [])], ["branch"])
    check("its exec is refused afterwards", "dropped" in run("vm", "exec", vm, "--ws", w, "--branch", str(ids[0]), "--", "true").stderr)
    check("the others still work", out(vm, "cat only-1", cwd=REPO, ws=w, branch=ids[1]), "1")
    r = call("ws.rollback", vm=vm, ws=w, to="work")
    check("rolling back the transaction drops the branches made inside it", sorted(x["kind"] for x in r.get("dropped", [])), ["branch", "branch", "tx"])
    check("and the tree is as before", manifest(vm), before)
    mp("vm", "destroy", vm)


def patch():
    vm = new_vm("ws-patch", tree=False)
    out(vm, "mkdir -p %s && cd %s && echo one > a && echo two > b && mkdir d && echo three > d/c" % (REPO, REPO))
    r = mp("template", "create", "patch-base", "--vm", vm)
    check("a template from the VM", "error" in r, False)
    w = ws_open(vm)
    call("ws.begin", vm=vm, ws=w, name="change")
    out(vm, "cd %s && echo ONE > a && rm b && echo four > d/e && ln -s a s" % REPO)
    file = os.path.join(SCRATCH, "ws-e2e-%d.mppatch" % os.getpid())
    r = mp("ws", "export", vm, w, "change", file)
    check("export wrote a patch", os.path.exists(file) and open(file, "rb").read(8) == b"MPPATCH1")
    p = run("verify", "--template", "patch-base", "--patch", file, "--path", REPO, "--mem", MEM, "--run-all",
            "--", "/bin/sh", "-c", "cd %s && test \"$(cat a)\" = ONE && test ! -e b && test \"$(cat d/e)\" = four && test \"$(readlink s)\" = a" % REPO)
    check("the patch applied to a new VM gives the same tree", p.returncode, 0)
    if p.returncode != 0:
        log(p.stdout[-800:] + p.stderr[-400:])
    os.remove(file)
    mp("vm", "destroy", vm)
    mp("template", "delete", "patch-base")


def reboot():
    vm = new_vm("ws-reboot")
    w = ws_open(vm)
    m0 = manifest(vm)
    call("ws.begin", vm=vm, ws=w, name="before-reboot")
    out(vm, "wstree churn %s 3 && sync" % REPO)
    m1 = manifest(vm)
    b = call("ws.branch", vm=vm, ws=w, count=1)
    bid = b["branches"][0]["id"]
    out(vm, "echo in-branch > x && sync", cwd=REPO, ws=w, branch=bid)
    kill_vm(vm)
    r = mp("vm", "boot", vm)
    check("it boots after losing power", "error" in r, False)
    check("the tree is as it was", manifest(vm), m1)
    check("the workspace is still open, by the same id", ws_open(vm), w)
    check("the branch survived", out(vm, "cat x", cwd=REPO, ws=w, branch=bid), "in-branch")
    check("the log survived", states(vm, w).get("before-reboot"), "open")
    call("ws.rollback", vm=vm, ws=w, to="before-reboot")
    check("rollback after the reboot returns to the state before", manifest(vm), m0)
    mp("vm", "destroy", vm)


def adopt():
    vm = new_vm("ws-adopt", tree=False)
    out(vm, "mkdir -p /home/agent/proj/sub && cd /home/agent/proj && echo one > a && ln a hard && ln -s a soft && echo two > sub/b && chmod 750 sub")
    before = manifest(vm, "/home/agent/proj")
    r = call("ws.open", vm=vm, path="/home/agent/proj")
    check("a plain directory with content opens as a workspace", "error" in r, False)
    w = r.get("ws")
    check("its content, links and modes are the same", manifest(vm, "/home/agent/proj"), before)
    call("ws.begin", vm=vm, ws=w, name="t")
    out(vm, "cd /home/agent/proj && rm -rf sub && echo x >> a")
    check("diff", paths(call("ws.diff", vm=vm, ws=w)), ["deleted sub", "modified a", "modified hard"])
    call("ws.rollback", vm=vm, ws=w)
    check("rollback", manifest(vm, "/home/agent/proj"), before)
    r = call("ws.open", vm=vm, path="/home/agent/fresh/new")
    check("a path that does not exist becomes an empty workspace owned by the agent user", out(vm, "stat -c %U /home/agent/fresh/new && touch /home/agent/fresh/new/x && echo ok").split(), ["agent", "ok"])
    check("refused: a second workspace in the same subvolume", "same subvolume" in call("ws.open", vm=vm, path="/home/agent/proj/sub").get("error", ""))
    mp("vm", "destroy", vm)


def avail(vm):
    return int(out(vm, "df --output=avail -B1 %s | tail -1" % VOL))


def full():
    vm = new_vm("ws-full")
    w = ws_open(vm)
    m0 = manifest(vm)
    free0 = avail(vm)
    log("     free before: %.0f MiB" % (free0 / 2**20))
    for round in range(3):
        r = call("ws.begin", vm=vm, ws=w, name="fill-%d" % round)
        check("round %d: begin" % round, "error" in r, False)
        out(vm, "wstree churn %s %d" % (REPO, 20 + round))
        t0 = time.time()
        wrote = int(out(vm, "wstree fill %s/fill" % REPO, timeout=900))
        left = avail(vm)
        log("     round %d: wrote %.0f MiB in %.0f s, %.1f MiB left" % (round, wrote / 2**20, time.time() - t0, left / 2**20))
        check("round %d: the disk is full" % round, left < 16 << 20)
        check("round %d: a write fails" % round, sh(vm, "head -c 64000000 /dev/urandom > %s/more" % REPO)[0] != 0)
        r = call("ws.begin", vm=vm, ws=w, name="on-full")
        check("round %d: begin on a full disk is refused with noSpace" % round, "noSpace" in r.get("error", "") or "free" in r.get("error", ""))
        d = call("ws.diff", vm=vm, ws=w)
        check("round %d: diff still answers on a full disk" % round, d.get("total", 0) > 0)
        if round == 1:
            # deleting inside the transaction frees nothing while the snapshot exists; rollback must still work
            sh(vm, "rm -rf %s/pkg2*" % REPO)
        t0 = time.time()
        r = call("ws.rollback", vm=vm, ws=w)
        check("round %d: rollback on a full disk succeeds" % round, "error" in r, False)
        if "error" in r:
            log("     " + r["error"][-600:])
        else:
            log("     rollback: %.0f ms, undone %s" % (r.get("ms", -1), json.dumps(r.get("undone"))))
        check("round %d: the tree is exactly as before" % round, manifest(vm), m0)
        back = 0
        for _ in range(120):
            back = avail(vm)
            if back > free0 - (320 << 20):
                break
            time.sleep(0.5)
        log("     space back after %.1f s: %.0f MiB free" % (time.time() - t0, back / 2**20))
        check("round %d: the space comes back" % round, back > free0 - (320 << 20))
    # full, then a power cut during the rollback
    call("ws.begin", vm=vm, ws=w, name="fill-cut")
    out(vm, "wstree churn %s 31" % REPO)
    out(vm, "wstree fill %s/fill; sync" % REPO, timeout=900)
    rb = subprocess.Popen([MP, "--home", HOME, "call", "ws.rollback", json.dumps({"vm": vm, "ws": w})], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    time.sleep(0.15)
    kill_vm(vm)
    rb.wait()
    check("full disk and power cut during rollback: it boots", "error" in mp("vm", "boot", vm), False)
    st = states(vm, w).get("fill-cut")
    if st == "open":
        log("     the cut came before the rollback was recorded; rolling back now")
        check("rollback after the cut", "error" in call("ws.rollback", vm=vm, ws=w), False)
    check("after the boot the tree is exactly as before", manifest(vm), m0)
    check("a new transaction can begin once the space is back", wait_begin(vm, w), True)
    mp("vm", "destroy", vm)


def wait_begin(vm, w):
    for _ in range(120):
        r = call("ws.begin", vm=vm, ws=w, name="after")
        if "error" not in r:
            call("ws.rollback", vm=vm, ws=w)
            return True
        time.sleep(0.5)
    return False


def kill_vm(vm):
    """A power cut: the process that runs the VM is killed. Nothing in the guest is flushed."""
    pid = mp("vm", "stats", vm).get("stats", {}).get("hostPid")
    if not pid:
        raise RuntimeError("no host pid for " + vm)
    os.kill(pid, signal.SIGKILL)
    for _ in range(100):
        if mp("vm", "stats", vm).get("stats", {}).get("state") != "running":
            return
        time.sleep(0.1)
    raise RuntimeError("the helper still shows %s running after its process was killed" % vm)


def cut():
    vm = new_vm("ws-cut")
    w = ws_open(vm)
    m0 = manifest(vm)
    # how long a rollback of this churn takes, to spread the cuts over it
    call("ws.begin", vm=vm, ws=w, name="measure")
    out(vm, "wstree churn %s 100 && sync" % REPO)
    t0 = time.time()
    r = call("ws.rollback", vm=vm, ws=w)
    span = time.time() - t0
    log("     an uninterrupted rollback: %.0f ms in the guest, %.0f ms seen from here" % (r.get("ms", -1), span * 1000))
    check("uninterrupted rollback", manifest(vm), m0)
    finished = recovered = unrecorded = 0
    for i in range(CUTS):
        name = "cut-%d" % i
        call("ws.begin", vm=vm, ws=w, name=name)
        out(vm, "wstree churn %s %d && sync" % (REPO, 200 + i))
        m1 = manifest(vm)
        rb = subprocess.Popen([MP, "--home", HOME, "call", "ws.rollback", json.dumps({"vm": vm, "ws": w})], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        time.sleep(span * (i + 0.5) / CUTS)
        try:
            kill_vm(vm)
        except RuntimeError as e:
            log("     " + str(e))
        answered = rb.wait() == 0
        r = mp("vm", "boot", vm)
        if "error" in r:
            check("cut %d: the VM boots" % i, r["error"][-300:], "")
            break
        st = states(vm, w).get(name)
        m = manifest(vm)
        if st == "rolledBack":
            ok = m == m0
            recovered += 0 if answered else 1
            finished += 1 if answered else 0
        elif st == "open":
            # the cut came before the intent reached the disk: nothing may have changed
            ok = m == m1 and not answered
            unrecorded += 1
            if ok:
                ok = "error" not in call("ws.rollback", vm=vm, ws=w) and manifest(vm) == m0
        else:
            ok = False
        check("cut %d at %.0f ms: state '%s', the tree is whole" % (i, span * (i + 0.5) / CUTS * 1000, st), ok)
        if not ok:
            log("     answered=%s tree=%s" % (answered, "before" if m == m0 else "after-churn" if m == m1 else "NEITHER"))
            break
    log("     %d cuts: %d finished at boot, %d had already answered, %d came before the rollback was recorded" % (CUTS, recovered, finished, unrecorded))
    check("at least one rollback was finished at boot", recovered > 0)
    # cuts during begin, commit and branch: the tree does not change, the log stays readable
    call("ws.begin", vm=vm, ws=w, name="steady")
    out(vm, "wstree churn %s 300 && sync" % REPO)
    m1 = manifest(vm)
    for i, (method, extra) in enumerate([("ws.begin", {"name": "b0"}), ("ws.branch", {"count": 4}), ("ws.begin", {"name": "b1"}), ("ws.commit", {}), ("ws.begin", {"name": "b2"}), ("ws.commit", {})]):
        op = subprocess.Popen([MP, "--home", HOME, "call", method, json.dumps(dict(vm=vm, ws=w, **extra))], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        time.sleep(0.004 * (i + 1))
        try:
            kill_vm(vm)
        except RuntimeError as e:
            log("     " + str(e))
        op.wait()
        if "error" in mp("vm", "boot", vm):
            check("cut during %s: the VM boots" % method, False)
            break
        lg = call("ws.log", vm=vm, ws=w)
        check("cut during %s: the log is readable and the tree unchanged" % method, ("error" in lg, manifest(vm)), (False, m1))
    r = call("ws.rollback", vm=vm, ws=w, to="steady")
    check("after all of it, rolling back the outer transaction returns to the first state", ("error" in r, manifest(vm)), (False, m0))
    mp("vm", "destroy", vm)


def main():
    os.makedirs(os.path.join(HOME, "kernel", "e2e"))
    shutil.copy(KERNEL, os.path.join(HOME, "kernel", "e2e", "Image"))
    shutil.copy(INITRAMFS, os.path.join(HOME, "kernel", "e2e", "initramfs.cpio"))
    r = mp("template", "create", "base", "--disk", ROOTFS)
    if "error" in r:
        raise SystemExit("cannot create the template: " + r["error"])
    probe = new_vm("ws-probe", tree=False)
    kind = mp("vm", "stats", probe).get("stats", {}).get("guest", {}).get("workspaces", {})
    log("== workspaces on this disk: %s" % json.dumps(kind))
    mp("vm", "destroy", probe)
    table = {"basic": basic, "nested": nested, "inplace": inplace, "links": links, "branches": branches, "patch": patch,
             "reboot": reboot, "adopt": adopt, "full": full, "cut": cut}
    for name in SECTIONS:
        log("== " + name)
        t0 = time.time()
        try:
            table[name]()
        except Exception as e:  # a section that cannot go on is one failure; the others still run
            check("%s ran to its end" % name, "%s: %s" % (type(e).__name__, str(e)[-600:]), "")
        log("   (%.0f s)" % (time.time() - t0))


def cleanup():
    try:
        for v in mp("--no-start", "vm", "list").get("vms", []):
            mp("--no-start", "vm", "destroy", v["id"])
    except Exception:
        pass
    try:
        pid = int(open(os.path.join(HOME, "run", "moonpoold.lock")).read().strip())
        cmd = subprocess.run(["ps", "-p", str(pid), "-o", "command="], capture_output=True, text=True).stdout
        if "moonpoold" in cmd and os.path.basename(HOME) in cmd:
            os.kill(pid, signal.SIGTERM)
            for _ in range(20):
                time.sleep(0.3)
                os.kill(pid, 0)
            os.kill(pid, signal.SIGKILL)
    except (OSError, ValueError):
        pass
    shutil.rmtree(HOME, ignore_errors=True)


if __name__ == "__main__":
    try:
        main()
    finally:
        cleanup()
    log("\n%d passed, %d failed" % (passed, failures))
    sys.exit(1 if failures else 0)
