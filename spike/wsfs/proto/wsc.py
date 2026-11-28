#!/usr/bin/env python3
"""Candidate C: no overlay. The workspace is a plain directory on a reflink filesystem (XFS). A daemon
keeps a fanotify journal of which paths changed, and a pre-image tree (a reflink copy of the
workspace as it was at the newest save point).

  wsc.py daemon            run the journal (a long-lived root exec); builds the pre-image tree if missing
  wsc.py begin NAME        store the old state of the paths changed since the previous save point
  wsc.py diff              what changed since the newest save point
  wsc.py rollback          revert those paths in place and drop the newest save point
  wsc.py commit            drop the newest save point (its changes stay)
  wsc.py branch NAME       a sibling writable copy of the workspace (reflinks, one per file)
  wsc.py run-branch NAME -- ARGV
  wsc.py stats | rescan    rescan: forget the journal and compare the whole tree (after a crash or overflow)

Environment: WS (default /work). State in /.mpc on the same filesystem.
"""
import ctypes, os, select, socket, stat, struct, sys
from wslib import *

WS = os.environ.get("WS", "/work")
ST = "/.mpc"
PRE = ST + "/pre"
SOCK = "\0mp-wsc"

FAN_CLOEXEC, FAN_NONBLOCK, FAN_UNLIMITED_QUEUE, FAN_UNLIMITED_MARKS = 1, 2, 0x10, 0x20
FAN_REPORT_DFID_NAME = 0x400 | 0x800
FAN_MARK_ADD, FAN_MARK_FILESYSTEM = 1, 0x100
FAN_MODIFY, FAN_ATTRIB, FAN_CLOSE_WRITE, FAN_MOVED_FROM, FAN_MOVED_TO, FAN_CREATE, FAN_DELETE = 0x2, 0x4, 0x8, 0x40, 0x80, 0x100, 0x200
FAN_Q_OVERFLOW, FAN_ONDIR = 0x4000, 0x40000000
MASK = FAN_MODIFY | FAN_ATTRIB | FAN_CLOSE_WRITE | FAN_MOVED_FROM | FAN_MOVED_TO | FAN_CREATE | FAN_DELETE | FAN_ONDIR
O_PATH = 0o10000000


class Journal:
    def __init__(self):
        libc.fanotify_init.argtypes = [ctypes.c_uint, ctypes.c_uint]
        libc.fanotify_mark.argtypes = [ctypes.c_int, ctypes.c_uint, ctypes.c_uint64, ctypes.c_int, ctypes.c_char_p]
        self.fd = libc.fanotify_init(FAN_CLOEXEC | FAN_NONBLOCK | FAN_UNLIMITED_QUEUE | FAN_UNLIMITED_MARKS | FAN_REPORT_DFID_NAME, os.O_RDONLY)
        if self.fd < 0:
            raise OSError(ctypes.get_errno(), "fanotify_init")
        if libc.fanotify_mark(self.fd, FAN_MARK_ADD | FAN_MARK_FILESYSTEM, MASK, -100, WS.encode()) != 0:
            raise OSError(ctypes.get_errno(), "fanotify_mark")
        self.mnt = os.open(WS, os.O_RDONLY)
        self.pid = os.getpid()
        self.dirty = set()     # paths relative to WS; "" is the whole tree
        self.handles = {}      # directory handle -> path, forgotten whenever a directory moves
        self.events = self.overflow = self.unresolved = 0

    def dir_of(self, handle):
        p = self.handles.get(handle)
        if p is None:
            fd = libc.open_by_handle_at(self.mnt, handle, O_PATH)
            if fd < 0:
                self.unresolved += 1   # the directory is gone; its own deletion is in the journal
                return None
            try:
                p = os.readlink("/proc/self/fd/%d" % fd)
            finally:
                os.close(fd)
            self.handles[handle] = p
        return p

    def drain(self):
        """Read every queued event. Events are queued inside the system call that caused them, so
        after this returns the dirty set covers everything that has happened so far."""
        while True:
            try:
                buf = os.read(self.fd, 1 << 18)
            except BlockingIOError:
                return
            off = 0
            while off < len(buf):
                ev_len, _, _, meta_len, mask, fd, pid = struct.unpack_from("<IBBHQii", buf, off)
                self.events += 1
                if mask & FAN_Q_OVERFLOW:
                    self.overflow += 1
                    self.dirty = {""}
                elif pid != self.pid:
                    o = off + meta_len
                    while o < off + ev_len:
                        info_type, _, info_len = struct.unpack_from("<BBH", buf, o)
                        if info_type == 2:   # FAN_EVENT_INFO_TYPE_DFID_NAME
                            hbytes = struct.unpack_from("<I", buf, o + 12)[0]
                            handle = bytes(buf[o + 12:o + 20 + hbytes])
                            name = buf[o + 20 + hbytes:o + info_len].split(b"\0", 1)[0].decode("utf-8", "surrogateescape")
                            if mask & (FAN_MOVED_FROM | FAN_MOVED_TO) and mask & FAN_ONDIR:
                                self.handles.clear()
                            d = self.dir_of(handle)
                            if d is not None and (d == WS or d.startswith(WS + "/")):
                                rel = os.path.relpath(d, WS)
                                rel = "" if rel == "." else rel
                                self.dirty.add(rel if name == "." else os.path.join(rel, name))
                        o += info_len
                off += ev_len

    def take(self):
        """The dirty paths, parents first, without paths that lie under another dirty path."""
        self.drain()
        if "" in self.dirty:
            return [""]
        res, kept = [], set()
        for p in sorted(self.dirty):   # a parent sorts before everything under it
            parts = p.split("/")
            if any("/".join(parts[:i]) in kept for i in range(1, len(parts))):
                continue
            res.append(p); kept.add(p)
        return res


def state():
    return load(ST + "/state.json", {"points": [], "next": 1})


def put_pre(j, paths, delta):
    """Bring the pre-image tree up to the live tree for `paths`, keeping what it held in `delta`."""
    absent = []
    n = 0
    for p in paths:
        live, pre = os.path.join(WS, p), os.path.join(PRE, p)
        if not os.path.isdir(os.path.dirname(pre)):
            continue   # under something that no longer exists on either side
        if os.path.lexists(pre):
            if p == "":
                os.rename(pre, delta + "/root")
            else:
                keep = os.path.join(delta, "files", p)
                os.makedirs(os.path.dirname(keep), exist_ok=True)
                os.rename(pre, keep)
        else:
            absent.append(p)
        if os.path.lexists(live):
            c = copy_tree(live, pre)
            n += c.get("files", 0) + c.get("dirs", 0)
    save(delta + "/absent.json", {"absent": absent, "paths": paths})
    return n


def pop_pre(delta):
    """Undo put_pre: the pre-image tree returns to the save point before. Returns the paths it touched."""
    d = load(delta + "/absent.json", {"absent": [], "paths": []})
    for p in d["paths"]:
        rmtree(os.path.join(PRE, p) if p else PRE)
        keep = (delta + "/root") if p == "" else os.path.join(delta, "files", p)
        if os.path.lexists(keep):
            os.rename(keep, os.path.join(PRE, p) if p else PRE)
    rmtree(delta)
    return d["paths"]


def handle(j, verb, args):
    t0 = now()
    s = state()
    if verb == "stats":
        j.drain()
        if args:
            return dict(dirty=sorted(j.dirty)[:200])
        return dict(events=j.events, overflow=j.overflow, unresolved=j.unresolved, dirty=len(j.dirty), points=len(s["points"]))
    if verb == "rescan":
        j.drain(); j.dirty = {""}
        return dict(rescan=True)
    if verb == "begin":
        paths = j.take()
        t1 = now()
        n = s["next"]
        delta = "%s/delta/%d" % (ST, n)
        rmtree(delta); os.makedirs(delta)
        copied = put_pre(j, paths, delta)
        s["points"].append({"n": n, "name": args[0] if args else "tx"}); s["next"] = n + 1
        save(ST + "/state.json", s)
        j.drain(); j.dirty = set()
        return dict(tx=n, dirty=len(paths), copied=copied, drainMs=round((t1 - t0) * 1000, 3))
    if verb in ("diff", "rollback"):
        paths = j.take()
        t1 = now()
        changes = []
        for p in paths:
            compare(WS, PRE, p, changes, verb == "rollback")
        if verb == "diff":
            return dict(total=len(changes), dirty=len(paths), drainMs=round((t1 - t0) * 1000, 3),
                        changes=[{"path": c[0], "kind": c[1], "bytes": c[2]} for c in changes[:int(args[0]) if args else 20]])
        t2 = now()
        p = s["points"].pop()
        save(ST + "/state.json", s)
        j.drain()   # our own reverts carry our pid and were ignored
        j.dirty = set(pop_pre("%s/delta/%d" % (ST, p["n"])))
        return dict(tx=p["n"], reverted=len(changes), dirty=len(paths), drainMs=round((t1 - t0) * 1000, 3), popMs=round((now() - t2) * 1000, 3))
    if verb == "commit":
        p = s["points"].pop()
        save(ST + "/state.json", s)
        j.drain()
        j.dirty |= set(pop_pre("%s/delta/%d" % (ST, p["n"])))
        return dict(tx=p["n"])
    if verb == "branch":
        os.makedirs(ST + "/br", exist_ok=True)
        c = copy_tree(WS, "%s/br/%s" % (ST, args[0]))
        return dict(branch=args[0], counts=c)
    return dict(error="unknown verb " + verb)


def daemon():
    os.makedirs(ST, mode=0o700, exist_ok=True)
    j = Journal()   # watching starts before the pre-image copy, so nothing falls between them
    t0 = now()
    built = None
    if not os.path.isdir(PRE):
        rmtree(PRE + ".tmp")
        built = copy_tree(WS, PRE + ".tmp")
        os.rename(PRE + ".tmp", PRE)
    elif os.environ.get("RESCAN"):
        j.dirty = {""}
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    srv.bind(SOCK); srv.listen(8)
    out(t0, ready=True, preImage=built)
    while True:
        r, _, _ = select.select([srv, j.fd], [], [])
        if j.fd in r:
            j.drain()
        if srv in r:
            c, _ = srv.accept()
            req = json.loads(c.makefile().readline())
            t0 = now()
            try:
                res = handle(j, req["verb"], req.get("args", []))
            except Exception as e:   # the client gets the failure; the journal keeps running
                import traceback
                res = dict(error="%s: %s" % (type(e).__name__, e), trace=traceback.format_exc()[-1500:])
            res["ms"] = round((now() - t0) * 1000, 3)
            c.sendall((json.dumps(res) + "\n").encode()); c.close()


def client(verb, args):
    c = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    c.connect(SOCK)
    c.sendall((json.dumps({"verb": verb, "args": args}) + "\n").encode())
    print(c.makefile().readline().strip(), flush=True)


if __name__ == "__main__":
    a = sys.argv[1:]
    if not a:
        raise SystemExit(__doc__)
    if a[0] == "daemon":
        daemon()
    elif a[0] == "run-branch":
        mount("%s/br/%s" % (ST, a[1]), WS, None, 4096)   # MS_BIND, private to this exec
        os.execvp("setpriv", ["setpriv", "--reuid=1000", "--regid=1000", "--init-groups", "--"] + a[a.index("--") + 1:])
    else:
        client(a[0], a[1:])
