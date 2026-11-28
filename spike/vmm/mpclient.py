#!/usr/bin/env python3
"""Minimal client for the Moonpool guest agent's wire protocol (guest/README.md):
frames are `u32 BE length | u8 type | payload`, the length counts the type byte.
Type 0 = JSON, 1 = stdin, 2 = stdout, 3 = stderr, 4 = data.

CLI:  mpclient.py SOCK hello
      mpclient.py SOCK exec [--user U] [--cwd D] [--workload-env] -- argv...
"""
import json, socket, struct, sys, time

WORKLOAD_ENV = {
    "HOME": "/home/agent", "PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
    "LANG": "en_US.UTF-8", "NODE_ENV": "test", "BABEL_ENV": "cjs", "CI": "true", "HUSKY": "0",
}


class Conn:
    def __init__(self, path, timeout=None):
        self.s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.s.settimeout(timeout)
        self.s.connect(path)
        self.next_id = 1

    def close(self):
        self.s.close()

    def send(self, ftype, payload):
        self.s.sendall(struct.pack(">IB", len(payload) + 1, ftype) + payload)

    def _read(self, n):
        buf = b""
        while len(buf) < n:
            c = self.s.recv(n - len(buf))
            if not c:
                raise ConnectionError("agent closed the connection")
            buf += c
        return buf

    def recv(self):
        n, ftype = struct.unpack(">IB", self._read(5))
        return ftype, self._read(n - 1)

    def call(self, method, params=None):
        rid = self.next_id
        self.next_id += 1
        self.send(0, json.dumps({"id": rid, "method": method, "params": params or {}}).encode())
        while True:
            ftype, payload = self.recv()
            if ftype != 0:
                continue
            m = json.loads(payload)
            if m.get("id") == rid:
                if "error" in m:
                    raise RuntimeError("%s: %s" % (method, m["error"]))
                return m["result"]


def hello(path, timeout=5.0):
    c = Conn(path, timeout)
    try:
        return c.call("hello", {"protocol": {"min": 1, "max": 99}})
    finally:
        c.close()


def wait_hello(path, deadline_s=60.0, step=0.002):
    """Poll until the agent answers hello. Returns (result, seconds waited, attempts)."""
    t0 = time.perf_counter()
    n = 0
    while True:
        n += 1
        try:
            r = hello(path, timeout=2.0)
            return r, time.perf_counter() - t0, n
        except (OSError, ConnectionError, RuntimeError, struct.error):
            if time.perf_counter() - t0 > deadline_s:
                raise
            time.sleep(step)


def exec_(path, argv, env=None, cwd=None, user=None, timeout_ms=900_000, cap=1 << 20, sock_timeout=180.0):
    """Run argv. Returns dict(exit event + stdout, stderr, wallMs measured on the host).
    A guest that stops answering raises socket.timeout after `sock_timeout` seconds of silence."""
    t0 = time.perf_counter()
    c = Conn(path, sock_timeout)
    try:
        p = {"argv": argv, "env": env or {}, "timeoutMs": timeout_ms, "outputCapBytes": cap}
        if cwd: p["cwd"] = cwd
        if user: p["user"] = user
        rid = c.next_id
        c.send(0, json.dumps({"id": rid, "method": "exec.start", "params": p}).encode())
        out, err, started = b"", b"", None
        while True:
            ftype, payload = c.recv()
            if ftype == 2: out += payload
            elif ftype == 3: err += payload
            elif ftype == 0:
                m = json.loads(payload)
                if "error" in m:
                    raise RuntimeError("exec.start: %s" % m["error"])
                r = m.get("result", m)
                if r.get("event") == "exit":
                    r = dict(r)
                    r.update(stdout=out.decode(errors="replace"), stderr=err.decode(errors="replace"),
                             hostMs=(time.perf_counter() - t0) * 1000, startMs=started)
                    return r
                if started is None:
                    started = (time.perf_counter() - t0) * 1000
    finally:
        c.close()


def sh(path, cmd, **kw):
    """A shell command as the workload user in the repo, with the workload environment."""
    kw.setdefault("env", WORKLOAD_ENV)
    kw.setdefault("cwd", "/work/repo")
    return exec_(path, ["/bin/bash", "-c", cmd], **kw)


if __name__ == "__main__":
    path, verb = sys.argv[1], sys.argv[2]
    if verb == "hello":
        print(json.dumps(hello(path)))
    elif verb == "call":
        c = Conn(path)
        print(json.dumps(c.call(sys.argv[3], json.loads(sys.argv[4]) if len(sys.argv) > 4 else {})))
    elif verb == "exec":
        a = sys.argv[3:]
        kw = {}
        while a and a[0] != "--":
            if a[0] == "--user": kw["user"] = a[1]; a = a[2:]
            elif a[0] == "--cwd": kw["cwd"] = a[1]; a = a[2:]
            elif a[0] == "--workload-env": kw["env"] = WORKLOAD_ENV; a = a[1:]
            else: raise SystemExit("unknown option " + a[0])
        r = exec_(path, a[1:], **kw)
        sys.stdout.write(r.pop("stdout")); sys.stderr.write(r.pop("stderr"))
        print(json.dumps(r), file=sys.stderr)
        sys.exit(r.get("code") or 0)
