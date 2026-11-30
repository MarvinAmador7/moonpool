"""Spike 7 (SPEC §11): templates keyed by content, shared by every clone.

Two projects' templates, 10 VMs cloned from each, and what APFS says each clone adds.
Keep: the second and later clones add < 1% of the template's size.

Project A is the react-admin workload image. Project B is built here: a VM from the base template
gets a project tree copied in (B_TAR, a tarball with its node_modules) and becomes a template.

Usage: spike7.py B_TAR B_LOCKFILE [clones-per-template=10]. Every VM and both templates are removed.
"""
import os, subprocess, sys, time
from mpbench import *

HOME = os.environ["MOONPOOL_HOME"]
BASE = os.environ.get("MP_TEMPLATE", "node22")
A_DISK = os.environ.get("MP_A_DISK") or os.path.join(os.path.dirname(HOME.rstrip("/")), "templates/node22-workload/disk.img")
B_TAR, B_LOCK = sys.argv[1], sys.argv[2]
N = int(sys.argv[3]) if len(sys.argv) > 3 else 10
TOOLCHAIN = ["--with", "node=22.23.5", "--with", "bun=1.4.5", "--with", "base=" + BASE]
MB = 1e6


def volume_used():
    """Bytes in use on the home's volume. Other work on the host moves it, so it is a cross-check only."""
    s = os.statvfs(HOME)
    return (s.f_blocks - s.f_bfree) * s.f_frsize


def allocated(path):
    return os.stat(path).st_blocks * 512


def key(lockfile):
    return subprocess.run([MP, "template", "key", *TOOLCHAIN, lockfile], capture_output=True, text=True, check=True).stdout.strip()


def templates():
    return {t["name"]: t for t in mp("template", "list")["templates"]}


def private(vm):
    return stats(vm).get("diskPrivateBytes", 0)


def main():
    log("# spike 7, %s, %d clones per template" % (time.strftime("%Y-%m-%d %H:%M:%S"), N))
    for t in ("s7-a", "s7-b", "s7-a2", "s7-b2"):
        mp("template", "delete", t, check=False)
    used0 = volume_used()

    # Project A: the workload image, under a key made from its lockfile and the toolchain.
    lock_a = os.path.join(os.path.dirname(A_DISK), "bun.lock")
    key_a = key(lock_a) if os.path.exists(lock_a) else key(os.path.join(os.path.dirname(A_DISK), "meta.json"))
    r = mp("template", "create", "s7-a", "--disk", A_DISK, "--key", key_a)
    log("A: template.create created=%s helper=%.1fms key=%s..." % (r["created"], hms(r), key_a[:23]))

    # Project B: built in a VM cloned from the base template.
    key_b = key(B_LOCK)
    create("s7-build", BASE, 2, 2048)
    t0 = time.time()
    mp("vm", "copy-in", "s7-build", B_TAR, "/home/agent/b.tgz")
    sh("s7-build", "mkdir projb && tar -xzf b.tgz -C projb && rm b.tgz && sync && find projb -type f | wc -l", cwd="/home/agent")
    build_ms = (time.time() - t0) * 1000
    r = mp("template", "create", "s7-b", "--vm", "s7-build", "--key", key_b)
    log("B: built in %.0fms (copy in and unpack, %.0f MB tarball); template.create created=%s helper=%.1fms" % (build_ms, os.path.getsize(B_TAR) / MB, r["created"], hms(r)))
    destroy("s7-build")

    # The same content asked for again, under other names: nothing is built.
    again = []
    for i in range(20):
        ra = mp("template", "create", "s7-a2", "--disk", A_DISK, "--key", key_a)
        rb = mp("template", "create", "s7-b2", "--disk", A_DISK, "--key", key_b)
        assert not ra["created"] and ra["template"]["name"] == "s7-a", ra
        assert not rb["created"] and rb["template"]["name"] == "s7-b", rb
        again += [hms(ra), hms(rb)]
    log("asked again by key, 40 calls: created=False every time, the first template returned; helper %s ms" % summary(again))

    ts = templates()
    size = {}
    for name in ("s7-a", "s7-b"):
        size[name] = allocated(os.path.join(HOME, "templates", name, "disk.img"))
        log("%s: logical %.0f MB, allocated %.0f MB, private %.0f MB" % (name, ts[name]["diskBytes"] / MB, size[name] / MB, ts[name].get("diskPrivateBytes", 0) / MB))
    base_alloc = allocated(os.path.join(HOME, "templates", BASE, "disk.img"))
    log("B over its base (%s, %.0f MB allocated): the volume grew %.0f MB for both templates" % (BASE, base_alloc / MB, (volume_used() - used0) / MB))
    used1 = volume_used()

    # Clones: created, then booted, then one command, then real work.
    vms = {"s7-a": [], "s7-b": []}
    clone_ms = []
    for name in vms:
        for i in range(N):
            vm = "%s-%02d" % (name, i)
            mp("vm", "destroy", vm, check=False)
            big = name == "s7-a" and i < 2   # these two run a typecheck later, which needs the memory
            r = mp("vm", "create", "--template", name, "--name", vm, "--cpus", "2" if big else "1", "--mem", "2048" if big else "512")
            clone_ms.append(r["ms"]["phases"]["clone"])
            vms[name].append(vm)
    log("%d clones: clone %s ms; the volume grew %.2f MB" % (2 * N, summary(clone_ms), (volume_used() - used1) / MB))
    for name, ids in vms.items():
        p = [private(v) for v in ids]
        log("%s created, not booted: private per clone max=%.2f MB (%.4f%% of the template)" % (name, max(p) / MB, 100 * max(p) / size[name]))
    for name, ids in vms.items():
        for v in ids:
            mp("vm", "boot", v)
            sh(v, "true; sync", cwd="/")
        time.sleep(2)
        p = [private(v) for v in ids]
        log("%s booted, one command, sync: private per clone p50=%.2f max=%.2f MB (%.3f%% of the template); first clone %.2f, later clones max %.2f"
            % (name, med(p) / MB, max(p) / MB, 100 * max(p) / size[name], p[0] / MB, max(p[1:]) / MB))
    log("all %d booted: the volume grew %.1f MB since before the clones" % (2 * N, (volume_used() - used1) / MB))

    # Real work in two of A's clones: a typecheck inside a workspace transaction.
    for v in vms["s7-a"][:2]:
        w = ws_open(v)
        ws("begin", v, w, "work")
        sh(v, "echo 'export const s7 = 1;' >> packages/ra-core/src/util/removeKey.ts && npx tsc -p packages/ra-core --noEmit", ws=w)
        sh(v, "sync", cwd="/")
    time.sleep(2)
    p = [private(v) for v in vms["s7-a"][:2]]
    log("s7-a after an edit and a typecheck in a transaction: private %.1f and %.1f MB (%.2f%% of the template)" % (p[0] / MB, p[1] / MB, 100 * max(p) / size["s7-a"]))

    # A template that still has clones can be deleted; the clones keep their blocks.
    mp("template", "delete", "s7-b")
    v = vms["s7-b"][0]
    _, out = sh(v, "ls projb | wc -l", cwd="/home/agent")
    log("s7-b deleted with %d clones alive: a clone still reads its project (%s entries); its private size is now %.2f MB" % (N, out.strip(), private(v) / MB))


if __name__ == "__main__":
    used = volume_used()
    try:
        main()
    finally:
        for v in mp("vm", "list").get("vms", []):
            if v.get("name", "").startswith("s7-"):
                destroy(v["id"])
        for t in ("s7-a", "s7-b", "s7-a2", "s7-b2"):
            mp("template", "delete", t, check=False)
        time.sleep(2)
        log("after cleanup: the volume is %.1f MB from where it started" % ((volume_used() - used) / MB))
