"""Shared pieces of the wsfs prototypes. They run as root inside the guest (python3 3.11, no packages).

Every verb prints one JSON object. `ms` in it is the time the operation itself took, measured inside
the process: the interpreter's start (about 15 ms) is not in it, because a real implementation would
live in the agent.
"""
import ctypes, errno, fcntl, json, os, stat, struct, sys, time

libc = ctypes.CDLL(None, use_errno=True)
FICLONE = 0x40049409


def now():
    return time.monotonic()


def out(t0, **kw):
    kw["ms"] = round((now() - t0) * 1000, 3)
    print(json.dumps(kw), flush=True)


def syncfs(path):
    fd = os.open(path, os.O_RDONLY)
    try:
        if libc.syncfs(fd) != 0:
            raise OSError(ctypes.get_errno(), "syncfs")
    finally:
        os.close(fd)


def mount(src, target, fstype, flags=0, data=None):
    r = libc.mount(src.encode() if src else None, target.encode(), fstype.encode() if fstype else None,
                   ctypes.c_ulong(flags), data.encode() if data else None)
    if r != 0:
        e = ctypes.get_errno()
        raise OSError(e, "mount %s on %s (%s): %s" % (src, target, data, os.strerror(e)))


def umount(target, flags=2):  # MNT_DETACH
    libc.umount2(target.encode(), flags)


def copy_meta(st, dst, xattr_src=None):
    """Owner, mode, times and xattrs of a file or directory (never follows a symlink)."""
    try:
        os.chown(dst, st.st_uid, st.st_gid, follow_symlinks=False)
    except OSError:
        pass
    if not stat.S_ISLNK(st.st_mode):
        os.chmod(dst, stat.S_IMODE(st.st_mode))
    if xattr_src:
        try:
            for k in os.listxattr(xattr_src, follow_symlinks=False):
                os.setxattr(dst, k, os.getxattr(xattr_src, k, follow_symlinks=False), follow_symlinks=False)
        except OSError:
            pass
    os.utime(dst, ns=(st.st_atime_ns, st.st_mtime_ns), follow_symlinks=False)


def clone_into(src, dst, st=None):
    """Make the existing or new regular file `dst` hold `src`'s bytes, in place, sharing extents.
    `dst` keeps its inode, so a watcher on it sees a modification. Falls back to a copy on EXDEV etc."""
    st = st or os.stat(src)
    sfd = os.open(src, os.O_RDONLY)
    try:
        dfd = os.open(dst, os.O_WRONLY | os.O_CREAT | os.O_NOFOLLOW, 0o600)
        try:
            os.ftruncate(dfd, st.st_size) if os.fstat(dfd).st_size > st.st_size else None
            if st.st_size:
                try:
                    fcntl.ioctl(dfd, FICLONE, sfd)
                except OSError as e:
                    if e.errno not in (errno.EXDEV, errno.EOPNOTSUPP, errno.EINVAL, errno.ENOTTY):
                        raise
                    copy_fd(sfd, dfd, st.st_size)
        finally:
            os.close(dfd)
    finally:
        os.close(sfd)


def copy_fd(sfd, dfd, size):
    """Plain data copy, in place (the overlay prototype cannot reflink into the merged view)."""
    os.ftruncate(dfd, 0)
    off = 0
    while off < size:
        n = os.sendfile(dfd, sfd, off, min(size - off, 1 << 24))
        if n == 0:
            break
        off += n


def rmtree(path):
    """Remove a file or a whole tree, without following symlinks. Missing is fine."""
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        return 0
    if not stat.S_ISDIR(st.st_mode):
        os.unlink(path)
        return 1
    n = 0
    stack = [path]
    dirs = []
    while stack:
        d = stack.pop()
        dirs.append(d)
        with os.scandir(d) as it:
            for e in it:
                if e.is_dir(follow_symlinks=False):
                    stack.append(e.path)
                else:
                    os.unlink(e.path)
                    n += 1
    for d in reversed(dirs):
        os.rmdir(d)
        n += 1
    return n


def copy_tree(src, dst, link_from=None, counters=None):
    """Recreate `src` (file, symlink or tree) at `dst` with reflinks. `link_from(st)` may return an
    existing path to hard-link instead of cloning (used to keep hard links)."""
    c = counters if counters is not None else {}
    st = os.lstat(src)
    if stat.S_ISDIR(st.st_mode):
        os.mkdir(dst)
        with os.scandir(src) as it:
            for e in it:
                copy_tree(e.path, os.path.join(dst, e.name), link_from, c)
        copy_meta(st, dst, src)
        c["dirs"] = c.get("dirs", 0) + 1
    elif stat.S_ISLNK(st.st_mode):
        os.symlink(os.readlink(src), dst)
        copy_meta(st, dst)
        c["files"] = c.get("files", 0) + 1
    elif stat.S_ISREG(st.st_mode):
        lf = link_from(st) if (link_from and st.st_nlink > 1) else None
        if lf:
            os.link(lf, dst)
            c["links"] = c.get("links", 0) + 1
        else:
            clone_into(src, dst, st)
            copy_meta(st, dst, src)
            c["files"] = c.get("files", 0) + 1
        c["bytes"] = c.get("bytes", 0) + st.st_size
    return c


def load(path, default):
    try:
        with open(path) as f:
            return json.load(f)
    except FileNotFoundError:
        return default


def save(path, obj):
    """Atomic and durable: the state file is the recovery record."""
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(obj, f)
        f.flush()
        os.fsync(f.fileno())
    os.rename(tmp, path)
    d = os.open(os.path.dirname(path), os.O_RDONLY)   # without this XFS may lose the rename in a power cut
    try:
        os.fsync(d)
    finally:
        os.close(d)


def same_file(a, b):
    """Cheap equality of two lstat results: type, size, mtime, mode, owner."""
    return (a.st_mode == b.st_mode and a.st_size == b.st_size and a.st_mtime_ns == b.st_mtime_ns
            and a.st_uid == b.st_uid and a.st_gid == b.st_gid) if not stat.S_ISDIR(a.st_mode) else stat.S_ISDIR(b.st_mode)


def walk(root):
    """Every entry under root as (relative path, lstat), parents first."""
    stack = [""]
    while stack:
        rel = stack.pop()
        with os.scandir(os.path.join(root, rel)) as it:
            for e in it:
                r = os.path.join(rel, e.name)
                st = e.stat(follow_symlinks=False)
                yield r, st
                if stat.S_ISDIR(st.st_mode):
                    stack.append(r)


def compare(live, v, rel, changes, fix, link_from=None):
    """Compare the live tree with the tree as it was at the save point (v) at `rel`, recursively.
    With fix=True make the live one equal to v with ordinary file operations, in place."""
    a, b = os.path.join(live, rel), os.path.join(v, rel)
    try:
        sa = os.lstat(a)
    except FileNotFoundError:
        sa = None
    try:
        sb = os.lstat(b)
    except FileNotFoundError:
        sb = None
    if sa is None and sb is None:
        return
    if sb is None:
        changes.append((rel, "added", sa.st_size if stat.S_ISREG(sa.st_mode) else 0))
        if stat.S_ISDIR(sa.st_mode) and not fix:
            for r, st in walk(a):
                changes.append((os.path.join(rel, r), "added", st.st_size if stat.S_ISREG(st.st_mode) else 0))
        if fix:
            rmtree(a)
        return
    if sa is None:
        changes.append((rel, "deleted", 0))
        if fix:
            copy_tree(b, a, link_from)   # reflinks; between two overlays FICLONE fails (EXDEV) and this copies data
        return
    if stat.S_ISDIR(sa.st_mode) and stat.S_ISDIR(sb.st_mode):
        names = set(os.listdir(a)) | set(os.listdir(b))
        for nme in sorted(names):
            compare(live, v, os.path.join(rel, nme), changes, fix, link_from)
        if fix and (sa.st_mode != sb.st_mode or sa.st_uid != sb.st_uid or sa.st_mtime_ns != sb.st_mtime_ns):
            copy_meta(sb, a)
        return
    if stat.S_IFMT(sa.st_mode) != stat.S_IFMT(sb.st_mode):
        changes.append((rel, "modified", 0))
        if fix:
            rmtree(a); copy_tree(b, a, link_from)
        return
    if same_file(sa, sb) and (not stat.S_ISLNK(sa.st_mode) or os.readlink(a) == os.readlink(b)):
        return
    changes.append((rel, "modified", sa.st_size))
    if fix:
        if stat.S_ISREG(sa.st_mode):
            clone_into(b, a, sb)   # in place: the overlay inode stays, watchers see IN_MODIFY
            copy_meta(sb, a)
        else:
            rmtree(a); copy_tree(b, a, link_from)
