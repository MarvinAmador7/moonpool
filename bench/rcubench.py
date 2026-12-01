#!/usr/bin/env python3
"""Measure the effect of expedited RCU on guest workloads. Our kernel boots with
rcupdate.rcu_expedited=1; /sys/kernel/rcu_normal (writable) forces normal grace periods, so the same
kernel and VM can run each workload both ways. Env: MP, MOONPOOL_HOME, MP_TEMPLATE."""
import json, os, statistics, subprocess, time

MP = os.environ["MP"]
VM = "rcubench"
TEMPLATE = os.environ.get("MP_TEMPLATE", "node22-workload-btrfs")
ENV = {"LANG": "en_US.UTF-8", "NODE_ENV": "test", "CI": "true", "HOME": "/home/agent",
       "PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"}


def mp(*a):
    return subprocess.run([MP, *a], capture_output=True, text=True)


def _tail_json(text):
    lines = text.splitlines()
    for i, line in enumerate(lines):
        if line.strip() == "{":
            try:
                return json.loads("\n".join(lines[i:]))
            except ValueError:
                continue
    return None


def guest(cmd, root=False, cwd="/work/repo", timeout=900000):
    a = [MP, "vm", "exec", VM, "--json", "--cwd", cwd, "--timeout", str(timeout)]
    if root:
        a += ["--user", "root"]
    for k, v in ENV.items():
        a += ["--env", f"{k}={v}"]
    p = subprocess.run([*a, "--", "/bin/bash", "-c", cmd], capture_output=True, text=True, errors="replace")
    return p.stdout, _tail_json(p.stderr)  # program stdout, and the pretty-printed status from stderr


def set_mode(normal):
    out, _ = guest(f"echo {normal} > /sys/kernel/rcu_normal; "
                   f"echo exp=$(cat /sys/kernel/rcu_expedited) normal=$(cat /sys/kernel/rcu_normal)",
                   root=True, cwd="/")
    return out.strip()


def netns(n, reps=3):
    # time n net-namespace create+teardown cycles inside the guest (cleanup_net -> synchronize_rcu),
    # in pure bash to avoid nested quoting. Prints total milliseconds.
    cmd = f"t0=$(date +%s%N); for i in $(seq {n}); do unshare -n true; done; t1=$(date +%s%N); echo $(( (t1 - t0) / 1000000 ))"
    xs = []
    for _ in range(reps):
        out, _ = guest(cmd, root=True, cwd="/")
        try:
            xs.append(int(out.strip().splitlines()[-1]) / n)  # ms per op
        except (ValueError, IndexError):
            pass
    return xs


def workload(cmd, reps=3):
    xs = []
    for _ in range(reps):
        _, status = guest(cmd)
        ms = (status or {}).get("cost", {}).get("wallMs")
        if ms:
            xs.append(ms)
    return xs


def roundtrip(n):
    xs = []
    for _ in range(n):
        t = time.monotonic()
        guest("true")
        xs.append((time.monotonic() - t) * 1000.0)
    return xs


def med(xs):
    return round(statistics.median(xs), 3) if xs else None


def main():
    mp("vm", "destroy", VM)
    mp("vm", "create", "--template", TEMPLATE, "--name", VM, "--cpus", "4", "--mem", "3072")
    mp("vm", "boot", VM)
    try:
        guest("true")  # warm the agent
        workload("npx tsc -p packages/ra-core --noEmit")  # warm caches
        print(f"# expedited RCU effect, {time.strftime('%Y-%m-%d %H:%M:%S')}, template {TEMPLATE}, 4 vCPU")
        results = {}
        for label, normal in [("expedited", 0), ("normal", 1), ("expedited#2", 0)]:
            state = set_mode(normal)
            nn = netns(2000)
            tsc = workload("npx tsc -p packages/ra-core --noEmit")
            jest = workload("npx jest packages/ra-core/src/util")
            results[label] = {"rcu(exp/normal)": state, "netns_ms_per_op": med(nn),
                              "tsc_wallMs": med(tsc), "jest_wallMs": med(jest),
                              "netns_raw": [round(x, 3) for x in nn], "tsc_raw": tsc, "jest_raw": jest}
            print(f"{label:11} {state}  netns {med(nn)} ms/op  tsc {med(tsc)} ms  jest {med(jest)} ms")
        # exec round-trip under each mode (the agent's own per-exec namespace work)
        for label, normal in [("expedited", 0), ("normal", 1)]:
            set_mode(normal)
            rt = roundtrip(200)
            rt.sort()
            print(f"exec round-trip ({label}): median {med(rt)} ms, p95 {round(rt[int(len(rt)*0.95)],3)} ms over {len(rt)}")
            results[f"roundtrip_{label}"] = {"median": med(rt), "p95": round(rt[int(len(rt) * 0.95)], 3)}
        print("JSON " + json.dumps(results))
    finally:
        mp("vm", "destroy", VM)


if __name__ == "__main__":
    main()
