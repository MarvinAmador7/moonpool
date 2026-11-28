#!/usr/bin/env python3
"""Candidate A: the workspace is a btrfs subvolume that is never switched; save points are read-only
snapshots; diff is a generation search of the live tree; rollback reverts files in place.

  wsa.py begin NAME        read-only snapshot of the subvolume (one ioctl)
  wsa.py diff [N]          what changed since save point N (default: the newest)
  wsa.py rollback [N]      revert the live tree to save point N, in place, and drop N and later
  wsa.py commit            drop the newest save point (its changes stay)
  wsa.py branch NAME       a writable snapshot of the live tree
  wsa.py run-branch NAME -- ARGV   run ARGV as uid 1000 with that branch bound over the workspace
  wsa.py recover           finish a rollback that was interrupted; drop snapshots no state names

Environment: WS (the subvolume, default /work). Snapshots live in /.mpsnap on the same filesystem.

How the diff works. A snapshot keeps inode numbers. Every change to a file or to a directory's
entries rewrites that inode's item with the current transaction id, and BTRFS_IOC_TREE_SEARCH with
min_transid skips every subtree older than that, so "which inodes changed since the snapshot" costs
in proportion to the changes, not to the tree. Changed directories are then compared name by name
with the same directory in the snapshot; changed files are compared by stat. The search reads the
on-disk tree, so a diff first commits the filesystem (syncfs).
"""
import os, stat, struct, sys
from wslib import *

WS = os.environ.get("WS", "/work")
SNAP = "/.mpsnap"

IOC_SNAP_CREATE_V2 = 0x50009417
IOC_SNAP_DESTROY = 0x5000940F
IOC_TREE_SEARCH_V2 = 0xC0709411
IOC_INO_LOOKUP = 0xD0009412
IOC_GET_SUBVOL_INFO = 0x81F8943C
SUBVOL_RDONLY = 2
BUF = 1 << 20


def snap_create(src, parent, name, readonly):
    sfd = os.open(src, os.O_RDONLY)
    pfd = os.open(parent, os.O_RDONLY)
    try:
        args = bytearray(struct.pack("<qQQ4Q", sfd, 0, SUBVOL_RDONLY if readonly else 0, 0, 0, 0, 0) + name.encode().ljust(4040, b"\0"))
        fcntl.ioctl(pfd, IOC_SNAP_CREATE_V2, args)
    finally:
        os.close(sfd); os.close(pfd)


def snap_destroy(parent, name):
    pfd = os.open(parent, os.O_RDONLY)
    try:
        fcntl.ioctl(pfd, IOC_SNAP_DESTROY, bytearray(struct.pack("<q", 0) + name.encode().ljust(4088, b"\0")))
    finally:
        os.close(pfd)


def subvol_generation(path):
    """The transaction that created this snapshot (its root item's generation at creation)."""
    fd = os.open(path, os.O_RDONLY)
    try:
        buf = bytearray(504)
        fcntl.ioctl(fd, IOC_GET_SUBVOL_INFO, buf)
        # treeid, name[256], parent_id, dirid, generation, flags, 3 uuids, ctransid, otransid
        return struct.unpack_from("<Q", buf, 8 + 256 + 8 + 8 + 8 + 8 + 48 + 8)[0]
    finally:
        os.close(fd)


def changed_inodes(fd, since):
    """{inode number: mode} of every inode whose item was written in a transaction after `since`."""
    res = {}
    min_obj = 256
    while True:
        key = struct.pack("<7Q4I4Q", 0, min_obj, 0xFFFFFFFFFFFFFEFF, 0, 0xFFFFFFFFFFFFFFFF, since + 1, 0xFFFFFFFFFFFFFFFF,
                          1, 1, 100000, 0, 0, 0, 0, 0)   # tree 0 = the fd's subvolume; type 1 = INODE_ITEM
        buf = bytearray(key + struct.pack("<Q", BUF) + bytes(BUF))
        fcntl.ioctl(fd, IOC_TREE_SEARCH_V2, buf)
        n = struct.unpack_from("<I", buf, 64)[0]
        if n == 0:
            return res
        off = 112
        for _ in range(n):
            _, objectid, _, typ, ln = struct.unpack_from("<QQQII", buf, off)
            off += 32
            if typ == 1 and ln >= 56:
                transid = struct.unpack_from("<Q", buf, off + 8)[0]
                if transid > since:
                    res[objectid] = struct.unpack_from("<I", buf, off + 52)[0]
            off += ln
        min_obj = objectid + 1


def ino_path(fd, ino):
    """One path of an inode inside the fd's subvolume, or None when the inode is not there."""
    if ino == 256:
        return ""
    buf = bytearray(struct.pack("<QQ", 0, ino) + bytes(4080))
    try:
        fcntl.ioctl(fd, IOC_INO_LOOKUP, buf)
    except OSError:
        return None
    return buf[16:buf.index(b"\0", 16)].decode("utf-8", "surrogateescape").rstrip("/")


def listing(path):
    try:
        with os.scandir(path) as it:
            return {e.name: (e.inode(), e.is_dir(follow_symlinks=False)) for e in it}
    except (FileNotFoundError, NotADirectoryError):
        return None


def state():
    return load(SNAP + "/state.json", {"points": [], "next": 1})


class Delta:
    """The differences between the live subvolume and one snapshot."""

    def __init__(self, n):
        self.snap = "%s/%d" % (SNAP, n)
        t0 = now()
        syncfs(WS)
        self.sync_ms = (now() - t0) * 1000
        self.live_fd = os.open(WS, os.O_RDONLY)
        self.snap_fd = os.open(self.snap, os.O_RDONLY)
        t1 = now()
        self.changed = changed_inodes(self.live_fd, subvol_generation(self.snap))
        self.search_ms = (now() - t1) * 1000
        self.added, self.deleted, self.modified = [], [], []   # (path, is_dir[, inode])
        self.replaced = []
        self.dirs = []                                         # changed directories that the snapshot has: (snap path, live path)
        t2 = now()
        for ino, mode in self.changed.items():
            live_p = ino_path(self.live_fd, ino)
            if live_p is None:
                continue
            if live_p == ".mp-stash" or live_p.startswith(".mp-stash/"):
                continue
            snap_p = ino_path(self.snap_fd, ino)
            if stat.S_ISDIR(mode):
                if snap_p is None:
                    continue   # a new directory: its parent's listing reports it, with everything in it
                self.dirs.append((snap_p, live_p, ino))
                a, b = listing(os.path.join(WS, live_p)) or {}, listing(os.path.join(self.snap, snap_p)) or {}
                for name, (i, d) in a.items():
                    if name in b and b[name][0] != i and live_p == snap_p:
                        self.replaced.append(os.path.join(live_p, name))   # same name, another inode: compare contents
                    elif name not in b or b[name][0] != i:
                        if not (live_p == "" and name == ".mp-stash"):
                            self.added.append((os.path.join(live_p, name), d, i))
                for name, (i, d) in b.items():
                    if name not in a or (a[name][0] != i and live_p != snap_p):
                        self.deleted.append((os.path.join(snap_p, name), d, i))
            elif snap_p is not None:
                # the same inode on both sides: modified unless only its link count or ctime moved
                try:
                    sa, sb = os.lstat(os.path.join(WS, live_p)), os.lstat(os.path.join(self.snap, snap_p))
                except FileNotFoundError:
                    continue
                if not same_file(sa, sb) or (stat.S_ISLNK(sa.st_mode) and os.readlink(os.path.join(WS, live_p)) != os.readlink(os.path.join(self.snap, snap_p))):
                    self.modified.append((snap_p, live_p, sb))
        self.walk_ms = (now() - t2) * 1000

    def close(self):
        os.close(self.live_fd); os.close(self.snap_fd)


def count_tree(path):
    n = 1
    try:
        with os.scandir(path) as it:
            for e in it:
                n += count_tree(e.path) if e.is_dir(follow_symlinks=False) else 1
    except NotADirectoryError:
        pass
    return n


def begin(name):
    t0 = now()
    os.makedirs(SNAP, mode=0o700, exist_ok=True)
    s = state()
    n = s["next"]
    snap_create(WS, SNAP, str(n), True)
    t1 = now()
    s["points"].append({"n": n, "name": name})
    s["next"] = n + 1
    try:
        save(SNAP + "/state.json", s)
    except OSError as e:
        snap_destroy(SNAP, str(n))   # a snapshot nobody names would pin every block it shares (a full disk stays full)
        raise SystemExit(json.dumps({"error": "begin refused: %s" % e, "ms": round((now() - t0) * 1000, 3)}))
    out(t0, tx=n, name=name, snapshotMs=round((t1 - t0) * 1000, 3))


def diff(n):
    t0 = now()
    s = state()
    n = n or s["points"][-1]["n"]
    d = Delta(n)
    total = len(d.modified) + sum(count_tree(os.path.join(WS, p)) if isdir else 1 for p, isdir, _ in d.added) + len(d.deleted)
    limit = int(os.environ.get("LIMIT", "20"))
    rep = []
    for p in d.replaced:
        compare(WS, d.snap, p, rep, False)
    total += len(rep)
    ch = [{"path": c[0], "kind": c[1]} for c in rep] + [{"path": p, "kind": "modified"} for p, _, _ in d.modified] + [{"path": p, "kind": "added"} for p, _, _ in d.added] + \
         [{"path": p, "kind": "deleted"} for p, _, _ in d.deleted]
    d.close()
    out(t0, tx=n, total=total, changedInodes=len(d.changed), syncMs=round(d.sync_ms, 2), searchMs=round(d.search_ms, 2), walkMs=round(d.walk_ms, 2), changes=ch[:limit])


def rollback(n, record=True):
    t0 = now()
    s = state()
    n = n or s["points"][-1]["n"]
    unjournaled = False
    if record:
        s["rollback"] = n
        try:
            save(SNAP + "/state.json", s)
        except OSError as e:
            if e.errno != errno.ENOSPC:
                raise
            unjournaled = True   # full disk: revert anyway (it frees space); a crash now is not recorded
    d = Delta(n)
    snap = d.snap
    stash = os.path.join(WS, ".mp-stash")
    rmtree(stash)
    stashed = {}
    c = {}
    # 1. Names the snapshot does not have at that place. A directory that the snapshot has elsewhere
    #    (it was renamed or moved) is set aside and moved back in step 2; everything else goes.
    for p, isdir, ino in sorted(d.added, key=lambda x: -x[0].count("/")):   # deepest first
        full = os.path.join(WS, p)
        if isdir and ino_path(d.snap_fd, ino) is not None:
            os.makedirs(stash, exist_ok=True)
            os.rename(full, os.path.join(stash, str(ino)))
            stashed[ino] = os.path.join(stash, str(ino))
        else:
            c["removed"] = c.get("removed", 0) + rmtree(full)

    def link_from(st):
        # A hard-linked file whose inode is still alive in the live tree gets a link, not a clone.
        p = ino_path(d.live_fd, st.st_ino)
        if p is None or p.startswith(".mp-stash"):
            return None
        try:
            return os.path.join(WS, p) if os.lstat(os.path.join(WS, p)).st_ino == st.st_ino else None
        except FileNotFoundError:
            return None

    def restore(rel, ino):
        dst = os.path.join(WS, rel)
        if ino in stashed:
            os.rename(stashed.pop(ino), dst)
            c["movedBack"] = c.get("movedBack", 0) + 1
            return
        src = os.path.join(snap, rel)
        st = os.lstat(src)
        if stat.S_ISDIR(st.st_mode):
            os.mkdir(dst)
            with os.scandir(src) as it:
                for e in it:
                    restore(os.path.join(rel, e.name), e.inode())
            copy_meta(st, dst, src)
        else:
            copy_tree(src, dst, link_from, c)

    # 1b. A name that now holds another inode (deleted and made again): make its contents equal.
    rep = []
    for p in d.replaced:
        compare(WS, snap, p, rep, True, link_from)
    if rep:
        c["replacedFixed"] = len(rep)
    # 2. Names the snapshot has and the live tree lost, parents first.
    for p, isdir, ino in sorted(d.deleted):
        if not os.path.lexists(os.path.join(WS, p)) and os.path.isdir(os.path.dirname(os.path.join(WS, p))):
            restore(p, ino)
    for path in stashed.values():
        rmtree(path)
    rmtree(stash)
    # 3. Files that kept their inode: clone the old bytes over them in place.
    for snap_p, live_p, sb in d.modified:
        src, dst = os.path.join(snap, snap_p), os.path.join(WS, snap_p)
        if stat.S_ISREG(sb.st_mode):
            clone_into(src, dst, sb)
        copy_meta(sb, dst, src)
        c["reverted"] = c.get("reverted", 0) + 1
    # 4. Directory times and modes.
    for snap_p, live_p, ino in d.dirs:
        try:
            copy_meta(os.lstat(os.path.join(snap, snap_p)), os.path.join(WS, snap_p))
        except FileNotFoundError:
            pass
    d.close()
    syncfs(WS)   # the revert must be on disk before the state file stops saying "rolling back"
    t1 = now()
    dropped = [p for p in s["points"] if p["n"] >= n]
    s["points"] = [p for p in s["points"] if p["n"] < n]
    s.pop("rollback", None)
    # Snapshots go before the state file is written: on a full disk they are what holds the space.
    # A crash here leaves "rolling back to n" with no snapshot n, which recover reads as finished.
    for p in dropped:
        snap_destroy(SNAP, str(p["n"]))
    syncfs(WS)
    save(SNAP + "/state.json", s)
    out(t0, tx=n, dropped=len(dropped), unjournaled=unjournaled, counts=c, changedInodes=len(d.changed), syncMs=round(d.sync_ms, 2), searchMs=round(d.search_ms, 2),
        walkMs=round(d.walk_ms, 2), revertMs=round((t1 - t0) * 1000 - d.sync_ms - d.search_ms - d.walk_ms, 2), dropMs=round((now() - t1) * 1000, 2))


def commit():
    t0 = now()
    s = state()
    p = s["points"].pop()
    save(SNAP + "/state.json", s)
    snap_destroy(SNAP, str(p["n"]))
    out(t0, tx=p["n"])


def branch(names):
    t0 = now()
    os.makedirs(SNAP, mode=0o700, exist_ok=True)
    for name in names:
        snap_create(WS, SNAP, "br-" + name, False)
    out(t0, branches=names)


def run_branch(name, argv):
    mount("%s/br-%s" % (SNAP, name), WS, None, 4096)  # MS_BIND, private to this exec's mount namespace
    os.execvp("setpriv", ["setpriv", "--reuid=1000", "--regid=1000", "--init-groups", "--"] + argv)


def recover():
    t0 = now()
    s = state()
    known = {str(p["n"]) for p in s["points"]}
    orphans = [e for e in os.listdir(SNAP) if e.isdigit() and e not in known] if os.path.isdir(SNAP) else []
    for e in orphans:
        snap_destroy(SNAP, e)
    if "rollback" in s and not os.path.isdir("%s/%d" % (SNAP, s["rollback"])):
        s["points"] = [p for p in s["points"] if p["n"] < s["rollback"]]
        s.pop("rollback")
        save(SNAP + "/state.json", s)
        out(t0, recovered="rollback had finished", orphans=orphans)
    elif "rollback" in s:
        rollback(s["rollback"], record=False)
    else:
        out(t0, recovered=False, orphans=orphans)


if __name__ == "__main__":
    a = sys.argv[1:]
    v = a[0] if a else ""
    if v == "begin": begin(a[1] if len(a) > 1 else "tx")
    elif v == "diff": diff(int(a[1]) if len(a) > 1 else None)
    elif v == "rollback": rollback(int(a[1]) if len(a) > 1 else None)
    elif v == "commit": commit()
    elif v == "branch": branch(a[1:])
    elif v == "run-branch": run_branch(a[1], a[a.index("--") + 1:])
    elif v == "recover": recover()
    else: raise SystemExit(__doc__)
