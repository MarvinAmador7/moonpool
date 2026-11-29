#!/usr/bin/env python3
"""Runs inside the guest, for Tests/e2e/workspace.py. Python 3 standard library only.

  wstree.py gen DIR FILES      a project tree of FILES small files, plus DIR/../.cache with a hard link to every fifth
  wstree.py manifest DIR       one line: "<entries> <sha256>" over every entry's type, mode, owner, size, mtime,
                               link group and content. Two trees with the same line are the same tree.
  wstree.py churn DIR SEED     change about a third of the tree: edit in place, replace, delete, add, rename
  wstree.py hold FILE DIR      keep FILE open and DIR as the working directory; on a line of stdin print
                               "<what the open descriptor reads> <entries the working directory lists>"
  wstree.py fill DIR           write files into DIR until the disk is full; prints the bytes written
"""
import hashlib, os, random, stat, sys


def gen(root, n):
    cache = os.path.join(os.path.dirname(root.rstrip("/")), ".cache")
    os.makedirs(cache, exist_ok=True)
    rnd = random.Random(1)
    for i in range(n):
        d = os.path.join(root, "pkg%02d" % (i % 37), "src%d" % (i % 5))
        os.makedirs(d, exist_ok=True)
        p = os.path.join(d, "f%05d.txt" % i)
        with open(p, "wb") as f:
            f.write(("file %d\n" % i).encode() * rnd.randint(1, 400))
        if i % 5 == 0:
            os.link(p, os.path.join(cache, "c%05d" % i))
        if i % 97 == 0:
            os.symlink("f%05d.txt" % i, os.path.join(d, "l%05d" % i))
    with open(os.path.join(root, "big.bin"), "wb") as f:
        f.write(os.urandom(8 << 20))


def manifest(root):
    h = hashlib.sha256()
    count = 0
    first = {}   # inode -> the first path that has it, so hard links are part of the result
    for base, dirs, files in os.walk(root):
        dirs.sort()
        for name in sorted(dirs + files):
            p = os.path.join(base, name)
            st = os.lstat(p)
            rel = os.path.relpath(p, root)
            what = ""
            if stat.S_ISLNK(st.st_mode):
                what = os.readlink(p)
            elif stat.S_ISREG(st.st_mode):
                g = hashlib.sha256()
                with open(p, "rb") as f:
                    for block in iter(lambda: f.read(1 << 20), b""):
                        g.update(block)
                what = g.hexdigest() + " link:" + first.setdefault(st.st_ino, rel)
            size = 0 if stat.S_ISDIR(st.st_mode) else st.st_size
            h.update(("%s|%o|%d|%d|%d|%d|%s\n" % (rel, st.st_mode, st.st_uid, st.st_gid, size, st.st_mtime_ns, what)).encode("utf-8", "surrogateescape"))
            count += 1
    print(count, h.hexdigest())


def churn(root, seed):
    rnd = random.Random(seed)
    files = []
    for base, dirs, names in os.walk(root):
        dirs.sort()
        files += [os.path.join(base, n) for n in sorted(names) if n.endswith(".txt")]
    for p in files:
        r = rnd.random()
        if r < 0.10:
            with open(p, "ab") as f:      # in place: the inode stays
                f.write(b"edited\n")
        elif r < 0.15:
            tmp = p + ".tmp"              # replaced, as an editor's atomic save does
            with open(tmp, "wb") as f:
                f.write(b"replaced\n")
            os.rename(tmp, p)
        elif r < 0.22:
            os.unlink(p)
        elif r < 0.25:
            os.rename(p, p + ".moved")
        elif r < 0.27:
            os.chmod(p, 0o600)
        elif r < 0.33:
            with open(p + ".new", "wb") as f:
                f.write(b"new\n" * rnd.randint(1, 50))
    os.rename(os.path.join(root, "pkg01"), os.path.join(root, "pkg-renamed"))
    os.makedirs(os.path.join(root, "added/deep/tree"))
    with open(os.path.join(root, "added/deep/tree/x"), "w") as f:
        f.write("x")
    with open(os.path.join(root, "big.bin"), "r+b") as f:
        f.seek(1 << 20)
        f.write(os.urandom(1 << 20))


def hold(path, cwd):
    os.chdir(cwd)
    fd = os.open(path, os.O_RDONLY)
    print("ready", flush=True)
    for _ in sys.stdin:
        os.lseek(fd, 0, 0)
        print(os.read(fd, 4096).decode().strip(), len(os.listdir(".")), flush=True)


def fill(root):
    os.makedirs(root, exist_ok=True)
    total, i = 0, 0
    block = os.urandom(1 << 20)
    try:
        while True:
            with open(os.path.join(root, "fill%04d" % i), "wb") as f:
                i += 1
                for _ in range(256):
                    f.write(block)
                    total += len(block)
    except OSError:
        pass
    # then small files, which need metadata space rather than data space
    try:
        for j in range(200000):
            with open(os.path.join(root, "small%06d" % j), "wb") as f:
                f.write(b"x" * 100)
                total += 100
    except OSError:
        pass
    print(total)


if __name__ == "__main__":
    a = sys.argv[1:]
    if a[0] == "gen": gen(a[1], int(a[2]))
    elif a[0] == "manifest": manifest(a[1])
    elif a[0] == "churn": churn(a[1], int(a[2]))
    elif a[0] == "hold": hold(a[1], a[2])
    elif a[0] == "fill": fill(a[1])
    else: raise SystemExit(__doc__)
