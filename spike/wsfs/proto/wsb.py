#!/usr/bin/env python3
"""Candidate B: one permanent overlay, snapshots of its upper directory, revert in place.

The overlay is the one the agent mounts at `ws.open` (template directory as lower, one upper) and
`ws.begin` is never called, so the mount is never switched. This script only reads the upper
directory (through a second mount of the root disk, private to its exec) and writes through the
merged view, never into the upper under the live overlay.

  wsb.py begin NAME        snapshot the upper: reflinks, hard links to the previous snapshot for
                           files that did not change since it
  wsb.py diff [N]          what changed since save point N (default: the newest)
  wsb.py rollback [N]      revert the merged view to save point N, in place, and drop N and later
  wsb.py commit            drop the newest save point (its changes stay)
  wsb.py branch NAME       a sibling writable view: overlay(upper=new, lower=snapshot-of-upper : base)
  wsb.py run-branch NAME -- ARGV    run ARGV as uid 1000 with that branch bound over the workspace
  wsb.py recover           finish a rollback that was interrupted

Environment: WS (merged path, default /work). Needs an XFS (reflink) root disk.
"""
import os, pickle, stat, subprocess, sys
from wslib import *

WS = os.environ.get("WS", "/work")
X = "/run/mpx"            # private mount of the root disk
STATE = X + "/.mpsnapb"   # snapshots and state, outside the overlay


def setup():
    os.makedirs(X, exist_ok=True)
    if not os.path.ismount(X):
        mount("/dev/vda", X, "xfs")
    os.makedirs(STATE, exist_ok=True)
    ups = [os.path.join(X, ".moonpool/ws", w, "l", l, "u") for w in os.listdir(X + "/.moonpool/ws")
           for l in os.listdir(os.path.join(X, ".moonpool/ws", w, "l"))]
    if len(ups) != 1:
        raise SystemExit("expected exactly one overlay layer (ws.open and no ws.begin), found %d" % len(ups))
    return ups[0], X + WS  # upper, base (the lower directory as it is on the disk)


def is_whiteout(st):
    return stat.S_ISCHR(st.st_mode) and st.st_rdev == 0


def sig(st, path):
    if stat.S_ISDIR(st.st_mode):
        return ("d", _opaque(path))   # a directory's own times change with its children
    return (st.st_ino, st.st_mode, st.st_size, st.st_mtime_ns, st.st_ctime_ns, st.st_uid, st.st_gid)


def _opaque(p):
    try:
        return os.getxattr(p, "trusted.overlay.opaque").decode()
    except OSError:
        return ""


def snapshot(upper, dst, prev, prev_manifest):
    """A copy of the upper tree that shares data: unchanged files are hard links to the previous
    snapshot's copy, changed ones reflinks. Returns the manifest {rel: sig of the upper entry}."""
    os.mkdir(dst)
    manifest, n_link, n_clone = {}, 0, 0
    dirs = []
    for rel, st in walk(upper):
        src, d = os.path.join(upper, rel), os.path.join(dst, rel)
        s = sig(st, src)
        manifest[rel] = s
        if stat.S_ISDIR(st.st_mode):
            os.mkdir(d)
            dirs.append((st, d, src))
        elif prev and prev_manifest.get(rel) == s and not stat.S_ISLNK(st.st_mode):
            os.link(os.path.join(prev, rel), d)
            n_link += 1
        elif stat.S_ISREG(st.st_mode):
            clone_into(src, d, st)
            copy_meta(st, d, src)
            n_clone += 1
        elif stat.S_ISLNK(st.st_mode):
            os.symlink(os.readlink(src), d)
            copy_meta(st, d)
        elif is_whiteout(st):
            os.mknod(d, stat.S_IFCHR, os.makedev(0, 0))
        # sockets, FIFOs, other device nodes: left out, as ws.export does
    for st, d, src in reversed(dirs):
        copy_meta(st, d, src)  # trusted.overlay.opaque travels with the xattrs
    return manifest, n_link, n_clone


def state():
    return load(STATE + "/state.json", {"points": [], "next": 1})


def manifest_of(n):
    with open("%s/%d.manifest" % (STATE, n), "rb") as f:
        return pickle.load(f)


def view(n, base):
    """The merged tree as it was at save point n: a read-only overlay of the snapshot over the base."""
    v = "/run/mpview-%d" % n
    os.makedirs(v, exist_ok=True)
    if not os.path.ismount(v):
        mount("none", v, "overlay", 1, "lowerdir=%s/%d:%s,redirect_dir=off,metacopy=off,index=off" % (STATE, n, base))  # MS_RDONLY
    return v


def begin(name):
    upper, base = setup()
    t0 = now()
    s = state()
    n = s["next"]
    prev = s["points"][-1]["n"] if s["points"] else None
    rmtree("%s/%d" % (STATE, n))   # what a killed begin may have left
    m, n_link, n_clone = snapshot(upper, "%s/%d" % (STATE, n), "%s/%d" % (STATE, prev) if prev else None, manifest_of(prev) if prev else {})
    with open("%s/%d.manifest" % (STATE, n), "wb") as f:
        pickle.dump(m, f)
    s["points"].append({"n": n, "name": name})
    s["next"] = n + 1
    save(STATE + "/state.json", s)
    out(t0, tx=n, name=name, upperEntries=len(m), linked=n_link, cloned=n_clone)


def candidates(upper, m, v):
    """Upper entries that differ from the manifest, reduced to the topmost path of each change.
    A directory that is new in the upper only because something beneath it was copied up is not a
    change by itself: its entries are looked at one by one."""
    seen, cand = set(), []
    skip = None
    for rel, st in walk(upper):
        seen.add(rel)
        if skip and rel.startswith(skip):
            continue
        old = m.get(rel)
        if stat.S_ISDIR(st.st_mode):
            new = sig(st, os.path.join(upper, rel))
            if old == new:
                continue
            if old is None and not new[1] and os.path.isdir(os.path.join(v, rel)) and not os.path.islink(os.path.join(v, rel)):
                continue   # merges with a directory that was there at the save point
            cand.append(rel); skip = rel + "/"
        elif old != sig(st, None):
            cand.append(rel)
    for rel in m:
        if rel not in seen:
            parent = os.path.dirname(rel)
            if parent == "" or parent in seen:
                cand.append(rel)   # an entry the upper lost (it only ever existed in the upper)
    return cand


def diff_or_rollback(n, fix):
    upper, base = setup()
    t0 = now()
    s = state()
    if not s["points"]:
        raise SystemExit("no save point")
    n = n or s["points"][-1]["n"]
    unjournaled = False
    if fix:
        s["rollback"] = n
        try:
            save(STATE + "/state.json", s)
        except OSError as e:
            if e.errno != errno.ENOSPC:
                raise
            unjournaled = True   # full disk: revert anyway (it frees space); a crash now is not recorded
    v = view(n, base)
    cand = candidates(upper, manifest_of(n), v)
    t1 = now()
    changes = []
    for rel in cand:
        compare(WS, v, rel, changes, fix)
    umount(v)
    if fix:
        syncfs(WS)   # the revert must be on disk before the state file stops saying "rolling back"
        dropped = [p for p in s["points"] if p["n"] >= n]
        s["points"] = [p for p in s["points"] if p["n"] < n]
        s.pop("rollback", None)
        save(STATE + "/state.json", s)
        t2 = now()
        for p in dropped:
            rmtree("%s/%d" % (STATE, p["n"]))
            os.unlink("%s/%d.manifest" % (STATE, p["n"]))
        out(t0, tx=n, reverted=len(changes), unjournaled=unjournaled, candidates=len(cand), scanMs=round((t1 - t0) * 1000, 2), dropMs=round((now() - t2) * 1000, 2))
    else:
        out(t0, tx=n, total=len(changes), candidates=len(cand), scanMs=round((t1 - t0) * 1000, 2),
            changes=[{"path": c[0], "kind": c[1], "bytes": c[2]} for c in changes[:int(os.environ.get("LIMIT", "20"))]])


def commit():
    setup()
    t0 = now()
    s = state()
    p = s["points"].pop()
    save(STATE + "/state.json", s)
    t1 = now()
    rmtree("%s/%d" % (STATE, p["n"]))
    os.unlink("%s/%d.manifest" % (STATE, p["n"]))
    out(t0, tx=p["n"], stateMs=round((t1 - t0) * 1000, 2))


def branch(name):
    upper, base = setup()
    t0 = now()
    d = "%s/br-%s" % (STATE, name)
    os.makedirs(d)
    m, _, n_clone = snapshot(upper, d + "/snap", None, {})
    os.mkdir(d + "/u"); os.mkdir(d + "/w")
    st = os.stat(upper)
    os.chown(d + "/u", st.st_uid, st.st_gid); os.chmod(d + "/u", stat.S_IMODE(st.st_mode))
    out(t0, branch=name, upperEntries=len(m), cloned=n_clone)


def run_branch(name, argv):
    upper, base = setup()
    d = "%s/br-%s" % (STATE, name)
    mount("none", WS, "overlay", 0, "lowerdir=%s/snap:%s,upperdir=%s/u,workdir=%s/w,redirect_dir=off,metacopy=off,index=off" % (d, base, d, d))
    os.execvp("setpriv", ["setpriv", "--reuid=1000", "--regid=1000", "--init-groups", "--"] + argv)


def recover():
    setup()
    s = state()
    if "rollback" in s:
        diff_or_rollback(s["rollback"], True)
    else:
        out(now(), recovered=False)


if __name__ == "__main__":
    a = sys.argv[1:]
    v = a[0] if a else ""
    if v == "begin": begin(a[1] if len(a) > 1 else "tx")
    elif v == "diff": diff_or_rollback(int(a[1]) if len(a) > 1 else None, False)
    elif v == "rollback": diff_or_rollback(int(a[1]) if len(a) > 1 else None, True)
    elif v == "commit": commit()
    elif v == "branch": branch(a[1])
    elif v == "run-branch": run_branch(a[1], a[a.index("--") + 1:])
    elif v == "recover": recover()
    else: raise SystemExit(__doc__)
