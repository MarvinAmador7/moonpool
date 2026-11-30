"""Shared helpers for the spike benchmarks. They drive the real helper through `mp`.

Timings come from the results themselves (`ms.guest`, `ms.helper`, `cost.wallMs`), not from
the time `mp` took to start, so a process per call does not distort them.
"""
import json, os, subprocess, sys, time

MP = os.environ.get("MP", os.path.expanduser("~/moonpool-spike/bin/mp"))
ENV = {
    "HOME": "/home/agent", "PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
    "LANG": "en_US.UTF-8", "NODE_ENV": "test", "BABEL_ENV": "cjs", "CI": "true", "HUSKY": "0",
    "CYPRESS_INSTALL_BINARY": "0",
}
# MP_ENV="K=V,K2=V2" adds to every exec's environment (a btrfs template keeps bun's cache inside /work).
ENV.update(kv.split("=", 1) for kv in os.environ.get("MP_ENV", "").split(",") if "=" in kv)
REPO = "/work/repo"


def log(*a):
    print(*a, flush=True)


def _json_tail(text):
    """The last top-level JSON object in mp's output (guest stdout may come before it)."""
    lines = text.split("\n")
    for i in range(len(lines)):
        if lines[i] == "{":
            try:
                return json.loads("\n".join(lines[i:]))
            except ValueError:
                continue
    raise ValueError("no JSON in: " + text[-400:])


def mp(*args, check=True):
    p = subprocess.run([MP, *args], capture_output=True, text=True, errors="replace")
    if p.returncode != 0 and check:
        raise RuntimeError("mp %s failed (%d): %s %s" % (" ".join(args)[:200], p.returncode, p.stdout[-300:], p.stderr[-300:]))
    try:
        return _json_tail(p.stdout)
    except ValueError:
        if check:
            raise
        return {"error": p.stdout[-300:] + p.stderr[-300:]}


def call(method, params):
    return mp("call", method, json.dumps(params))


def create(name, template, cpus, mem):
    mp("vm", "destroy", name, check=False)
    mp("vm", "create", "--template", template, "--name", name, "--cpus", str(cpus), "--mem", str(mem))
    return mp("vm", "boot", name)


def destroy(name):
    mp("vm", "destroy", name, check=False)


def sh_args(vm, cmd, ws=None, branch=None, user=None, timeout=900_000, cwd=REPO, quiet=True):
    a = ["vm", "exec", vm, "--json", "--cwd", cwd, "--timeout", str(timeout)]
    for k, v in ENV.items():
        a += ["--env", "%s=%s" % (k, v)]
    if ws:
        a += ["--ws", ws]
    if branch:
        a += ["--branch", branch]
    if user:
        a += ["--user", user]
    if quiet:
        cmd = "{ %s ; } >/tmp/mpbench.$$.log 2>&1; rc=$?; tail -c 600 /tmp/mpbench.$$.log; rm -f /tmp/mpbench.$$.log; exit $rc" % cmd
    return a + ["--", "/bin/bash", "-c", cmd]


def sh(vm, cmd, check=True, **kw):
    """Run a shell command in the guest. Returns (exit event, tail of output)."""
    p = subprocess.run([MP, *sh_args(vm, cmd, **kw)], capture_output=True, text=True, errors="replace")
    try:
        r = _json_tail(p.stderr)  # with --json, mp prints the exit event on stderr
    except ValueError:
        raise RuntimeError("exec failed: %s | %s %s" % (cmd[:120], p.stdout[-400:], p.stderr[-400:]))
    out = p.stdout
    if check and r.get("code") != 0:
        raise RuntimeError("exit %s: %s | %s" % (r.get("code"), cmd[:120], out[-500:]))
    return r, out


def spawn(vm, cmd, **kw):
    """A long-running exec; the caller reads its stdout."""
    return subprocess.Popen([MP, *sh_args(vm, cmd, quiet=False, **kw)], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace")


def drop_caches(vm):
    sh(vm, "sync; echo 3 > /proc/sys/vm/drop_caches", user="root", cwd="/")


def ws_open(vm, path=REPO):
    return mp("ws", "open", vm, path)["result"]["ws"]


def ws(verb, vm, *a):
    r = mp("ws", verb, vm, *a)
    return r


def gms(r):
    """Guest-side milliseconds of a result."""
    return r.get("ms", {}).get("guest", r.get("result", {}).get("ms"))


def hms(r):
    return r.get("ms", {}).get("helper")


def pct(xs, p):
    s = sorted(xs)
    return s[min(len(s) - 1, int(len(s) * p))] if s else float("nan")


def summary(xs):
    return "p50=%.2f p95=%.2f min=%.2f max=%.2f n=%d" % (pct(xs, 0.5), pct(xs, 0.95), min(xs), max(xs), len(xs))


def med(xs):
    return pct(xs, 0.5)


def stats(vm):
    return mp("vm", "stats", vm)["stats"]


def footprint_mb(vm):
    return stats(vm)["hostFootprintBytes"] / 1e6
