#!/usr/bin/env python3
"""Send a sparse disk image over a pipe without its zero blocks, and write it sparse on the other side.

  sparse-send.py send disk.img | ssh host 'python3 sparse-send.py recv /path/disk.img'
  sparse-send.py send disk.img | xz -T4 -1 | ssh host 'python3 sparse-send.py recvxz /path/disk.img'   (slow link)
"""
import os, struct, sys
CHUNK = 1 << 20
if sys.argv[1] == "send":
    f = open(sys.argv[2], "rb"); out = sys.stdout.buffer
    size = os.fstat(f.fileno()).st_size
    out.write(struct.pack("<Q", size))
    off, zero = 0, bytes(CHUNK)
    while off < size:
        b = f.read(CHUNK)
        if b != zero[:len(b)]:
            out.write(struct.pack("<QI", off, len(b))); out.write(b)
        off += len(b)
    out.write(struct.pack("<QI", size, 0))
else:
    inp = sys.stdin.buffer
    if sys.argv[1] == "recvxz":
        import lzma
        inp = lzma.open(inp, "rb")
    def rd(n):
        b = b""
        while len(b) < n:
            c = inp.read(n - len(b))
            if not c:
                raise SystemExit("short stream")
            b += c
        return b
    size = struct.unpack("<Q", rd(8))[0]
    f = open(sys.argv[2], "wb")
    n = 0
    while True:
        off, ln = struct.unpack("<QI", rd(12))
        if ln == 0:
            break
        f.seek(off); f.write(rd(ln)); n += ln
    f.truncate(size); f.close()
    print("wrote %d MB of data into a %d MB image" % (n >> 20, size >> 20))
