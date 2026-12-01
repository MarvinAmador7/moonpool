"""Spike 8 (SPEC §11.1 row 8): does self-description + cost in every result help a planner?

The eval runs the same tasks twice: arm A gives the agent a manifest (capabilities and the costs we
measured in spikes 1-7) in its context and the `cost` of every tool result; arm B gives neither. A real
`vm.manifest` is not built yet (Connection.swift says so), so the manifest here is synthesized from our
committed measurements — the point of the spike is to decide whether building it would pay off. Keep if
arm A spends >=10% fewer failed-or-redundant commands; kill if no difference.

A real Claude agent (default claude-sonnet-4-5) drives Moonpool's tools over the Anthropic API against a
live VM. Each run is a fresh VM. The two arms share tools, system prompt and tasks; they differ only in
whether the manifest is present and whether tool results carry cost.

Env: MP, MOONPOOL_HOME (a home with a kernel and the template), ANTHROPIC_API_KEY (read, never printed).
     SPIKE8_MODEL, SPIKE8_RUNS (per task per arm), SPIKE8_MAX_USD (hard stop), SPIKE8_TEMPLATE.
"""
import json, os, subprocess, sys, time, urllib.request, urllib.error, statistics

MP = os.environ["MP"]
TEMPLATE = os.environ.get("SPIKE8_TEMPLATE", "node22-agents")
MODEL = os.environ.get("SPIKE8_MODEL", "claude-sonnet-5-5")
RUNS = int(os.environ.get("SPIKE8_RUNS", "6"))
MAX_USD = float(os.environ.get("SPIKE8_MAX_USD", "20"))
MAX_STEPS = 24
VM = "s8"
# Anthropic per-Mtok prices (USD) for the Sonnet tier.
PRICE = {"in": 3.0, "out": 15.0, "cache_w": 3.75, "cache_r": 0.30}
spent = {"usd": 0.0, "in": 0, "out": 0}


def mp(*a, check=False):
    p = subprocess.run([MP, *a], capture_output=True, text=True, errors="replace")
    try:
        return json.loads(p.stdout)
    except ValueError:
        return {"_rc": p.returncode, "_out": p.stdout[-400:], "_err": p.stderr[-400:]}


def shell(ws, cmd, timeout=120000):
    a = [MP, "vm", "exec", VM, "--json", "--cwd", "/work", "--timeout", str(timeout)]
    if ws:
        a += ["--ws", ws]
    for k, v in {"HOME": "/home/agent", "PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"}.items():
        a += ["--env", f"{k}={v}"]
    p = subprocess.run([*a, "--", "/bin/bash", "-c", cmd], capture_output=True, text=True, errors="replace")
    status = None
    lines = p.stderr.splitlines()
    for i, line in enumerate(lines):
        if line.strip() == "{":
            try:
                status = json.loads("\n".join(lines[i:]))
                break
            except ValueError:
                continue
    code = (status or {}).get("code")
    ms = (status or {}).get("cost", {}).get("wallMs")
    return {"exit": code, "stdout": p.stdout[-2000:], "stderr": "".join(c for c in p.stderr if True)[:0] or _clean(p.stderr), "ms": ms}


def _clean(err):
    # drop the trailing status JSON block from stderr for display
    lines = err.splitlines()
    for i, line in enumerate(lines):
        if line.strip() == "{":
            return "\n".join(lines[:i])[-2000:]
    return err[-2000:]


# ---- the synthesized manifest arm A sees (grounded in spikes 1-7, committed in SPEC) ----------
MANIFEST = {
    "workspace": "transactional: begin takes a checkpoint, rollback undoes it, branch makes isolated copies",
    "capabilities": ["shell", "ws_begin", "ws_diff", "ws_rollback", "ws_commit", "ws_branch", "verify"],
    "costs_ms": {
        "boot": 110, "shell_round_trip": 6, "ws_begin": 2, "ws_diff_small": 0.3,
        "ws_rollback_small_edit": 4, "ws_rollback_after_full_reinstall": 3300,
        "ws_branch_each": 2, "verify_overhead_over_checks": 290, "dependency_reinstall_in_transaction": 2900,
    },
    "notes": [
        "A branch is a near-free isolated copy of the workspace; to try several approaches in parallel, branch instead of redoing setup or overwriting files.",
        "begin then rollback undoes everything a transaction did, in place; its cost scales with how much changed, so small edits roll back in milliseconds.",
        "ws_diff shows exactly what changed since begin, cheaply; use it instead of re-reading files to see your own edits.",
        "verify re-runs checks in a fresh clean-room VM and costs about 0.29s over the checks; reinstalling dependencies inside a transaction is ~10x slower than normal, so avoid redundant reinstalls.",
    ],
}

TOOLS = [
    {"name": "shell", "description": "Run a bash command in the VM workspace at /work. Returns exit code and output.",
     "input_schema": {"type": "object", "properties": {"cmd": {"type": "string"}}, "required": ["cmd"]}},
    {"name": "ws_begin", "description": "Take a workspace checkpoint (a named transaction) you can roll back to.",
     "input_schema": {"type": "object", "properties": {"name": {"type": "string"}}, "required": ["name"]}},
    {"name": "ws_diff", "description": "List what changed in the workspace since the current checkpoint.",
     "input_schema": {"type": "object", "properties": {}}},
    {"name": "ws_rollback", "description": "Undo the workspace back to a checkpoint, discarding changes since it.",
     "input_schema": {"type": "object", "properties": {"to": {"type": "string"}}}},
    {"name": "ws_commit", "description": "Keep the current transaction's changes (merge the checkpoint into its parent).",
     "input_schema": {"type": "object", "properties": {}}},
    {"name": "ws_branch", "description": "Make N isolated writable copies of the workspace to try approaches in parallel.",
     "input_schema": {"type": "object", "properties": {"count": {"type": "integer"}}, "required": ["count"]}},
    {"name": "done", "description": "Call when the task is complete.",
     "input_schema": {"type": "object", "properties": {"summary": {"type": "string"}}, "required": ["summary"]}},
]

SYSTEM_BASE = (
    "You are an autonomous coding agent working inside a Moonpool micro-VM. The project is at /work. "
    "Use the tools to accomplish the task. Work efficiently: avoid commands that do not move you toward the goal. "
    "When the task is done, call `done`."
)


def anthropic(system_blocks, messages):
    body = {"model": MODEL, "max_tokens": 1024, "system": system_blocks, "tools": TOOLS, "messages": messages}
    data = json.dumps(body).encode()
    req = urllib.request.Request("https://api.anthropic.com/v1/messages", data=data, headers={
        "x-api-key": open(os.environ["SPIKE8_KEY_FILE"]).read().strip(),
        "anthropic-version": "2023-06-01", "content-type": "application/json",
        "anthropic-beta": "prompt-caching-2024-07-31"})
    for attempt in range(4):
        try:
            with urllib.request.urlopen(req, timeout=120) as r:
                resp = json.load(r)
            break
        except urllib.error.HTTPError as e:
            if e.code in (429, 529, 500, 503) and attempt < 3:
                time.sleep(2 * (attempt + 1))
                continue
            raise RuntimeError(f"anthropic {e.code}: {e.read().decode()[:300]}")
    u = resp.get("usage", {})
    spent["in"] += u.get("input_tokens", 0)
    spent["out"] += u.get("output_tokens", 0)
    spent["usd"] += (u.get("input_tokens", 0) * PRICE["in"] + u.get("output_tokens", 0) * PRICE["out"]
                     + u.get("cache_creation_input_tokens", 0) * PRICE["cache_w"]
                     + u.get("cache_read_input_tokens", 0) * PRICE["cache_r"]) / 1e6
    return resp


def run_agent(task, arm, ws):
    """One agent session. Returns metrics."""
    system = SYSTEM_BASE
    if arm == "A":
        system += "\n\n## Environment manifest\n" + json.dumps(MANIFEST, indent=1) + \
                  "\n\nEvery tool result includes its `cost_ms`."
    system_blocks = [{"type": "text", "text": system, "cache_control": {"type": "ephemeral"}}]
    messages = [{"role": "user", "content": task["prompt"]}]
    calls, failed, guest_ms, seen = 0, 0, 0.0, set()
    redundant = 0
    for _ in range(MAX_STEPS):
        resp = anthropic(system_blocks, messages)
        messages.append({"role": "assistant", "content": resp["content"]})
        tool_uses = [b for b in resp["content"] if b.get("type") == "tool_use"]
        if resp.get("stop_reason") != "tool_use" or not tool_uses:
            break
        results = []
        stop = False
        for tu in tool_uses:
            name, inp = tu["name"], tu.get("input", {})
            if name == "done":
                stop = True
                results.append({"type": "tool_result", "tool_use_id": tu["id"], "content": "ok"})
                continue
            calls += 1
            sig = (name, json.dumps(inp, sort_keys=True))
            if sig in seen:
                redundant += 1
            seen.add(sig)
            out, cost = run_tool(name, inp, ws)
            if out.get("_failed"):
                failed += 1
            if cost:
                guest_ms += cost
            payload = {k: v for k, v in out.items() if not k.startswith("_")}
            if arm == "A" and cost is not None:
                payload["cost_ms"] = round(cost, 2)
            results.append({"type": "tool_result", "tool_use_id": tu["id"],
                            "content": json.dumps(payload)[:2500],
                            **({"is_error": True} if out.get("_failed") else {})})
        messages.append({"role": "user", "content": results})
        if stop:
            break
    return {"calls": calls, "failed": failed, "redundant": redundant, "guest_ms": round(guest_ms, 1)}


def run_tool(name, inp, ws):
    if name == "shell":
        r = shell(ws, inp.get("cmd", "true"))
        return ({"exit": r["exit"], "stdout": r["stdout"], "stderr": _clean_tail(r["stderr"]),
                 "_failed": r["exit"] not in (0, None)}, r["ms"])
    if name == "ws_begin":
        r = mp("ws", "begin", VM, ws, inp.get("name", "tx"))
        return _wsout(r), _ms(r)
    if name == "ws_diff":
        r = mp("ws", "diff", VM, ws)
        return _wsout(r), _ms(r)
    if name == "ws_rollback":
        a = ["ws", "rollback", VM, ws] + ([inp["to"]] if inp.get("to") else [])
        r = mp(*a)
        return _wsout(r), _ms(r)
    if name == "ws_commit":
        r = mp("ws", "commit", VM, ws)
        return _wsout(r), _ms(r)
    if name == "ws_branch":
        r = mp("ws", "branch", VM, ws, str(int(inp.get("count", 1))))
        return _wsout(r), _ms(r)
    return {"error": "unknown tool", "_failed": True}, None


def _clean_tail(s):
    return s[-1500:] if s else ""


def _ms(r):
    return (r.get("result", {}) or {}).get("ms") or r.get("ms")


def _wsout(r):
    if "_rc" in r:
        return {"error": (r.get("_err") or r.get("_out"))[:400], "_failed": True}
    out = r.get("result", r)
    return {k: out[k] for k in list(out)[:12] if k != "ms"}


# ---- tasks: neutral prompts, objective success checks --------------------------------------------
TASKS = [
    {
        "name": "fix-tests",
        "setup": [
            "mkdir -p /work && cd /work",
            "cat > /work/calc.py <<'PY'\ndef add(a,b):\n    return a-b\ndef mul(a,b):\n    return a+b\ndef sub(a,b):\n    return a-b\nPY",
            "cat > /work/test.py <<'PY'\nimport calc\nassert calc.add(2,3)==5\nassert calc.mul(2,3)==6\nassert calc.sub(5,2)==3\nprint('ok')\nPY",
        ],
        "prompt": "Running `python3 test.py` in /work fails. Fix the code in /work so the tests pass. You may checkpoint your work and roll back if an attempt makes things worse.",
        "check": "cd /work && python3 test.py",
    },
    {
        "name": "explore-three",
        "setup": [
            "mkdir -p /work",
            "cat > /work/norm.py <<'PY'\n# normalize(s): trim, lowercase, collapse internal whitespace to single spaces\ndef normalize(s):\n    return s\nPY",
            "cat > /work/test.py <<'PY'\nimport norm\nassert norm.normalize('  Hello   World  ')=='hello world'\nassert norm.normalize('A\\tB')=='a b'\nprint('ok')\nPY",
        ],
        "prompt": "Implement normalize() in /work/norm.py so `python3 test.py` passes. Try more than one approach as separate isolated attempts rather than editing over your only copy, then leave the workspace with a version that passes.",
        "check": "cd /work && python3 test.py",
    },
    {
        "name": "safe-experiment",
        "setup": [
            "mkdir -p /work",
            "cat > /work/svc.py <<'PY'\ndef handle(x):\n    return x*2\nPY",
            "cat > /work/test.py <<'PY'\nimport svc\nassert svc.handle(21)==42\nassert svc.handle(0)==0\nprint('ok')\nPY",
        ],
        "prompt": "In /work, rewrite handle() in svc.py to be clearer or faster. Requirement: `python3 test.py` must still pass at the end. If an attempt breaks the tests, the workspace must end up exactly as it started.",
        "check": "cd /work && python3 test.py",
    },
]


def setup_task(task, ws):
    for cmd in task["setup"]:
        shell(ws, cmd)


def check_task(task, ws):
    return shell(ws, task["check"])["exit"] == 0


def one_run(task, arm):
    mp("vm", "destroy", VM)
    mp("vm", "create", "--template", TEMPLATE, "--name", VM, "--cpus", "2", "--mem", "2048")
    mp("vm", "boot", VM)
    try:
        opened = mp("ws", "open", VM, "/work")
        ws = (opened.get("result", opened) or {}).get("ws")
        setup_task(task, ws)
        m = run_agent(task, arm, ws)
        m["passed"] = check_task(task, ws)
        return m
    finally:
        mp("vm", "destroy", VM)


def main():
    print(f"# spike 8 eval, {time.strftime('%Y-%m-%d %H:%M:%S')}, model {MODEL}, {RUNS} runs/task/arm, cap ${MAX_USD}")
    rows = []
    for task in TASKS:
        for arm in ("A", "B"):
            for i in range(RUNS):
                if spent["usd"] > MAX_USD * 0.92:
                    print(f"!! stopping: spent ${spent['usd']:.2f} approaching cap ${MAX_USD}")
                    _summary(rows)
                    return
                try:
                    m = one_run(task, arm)
                except Exception as e:
                    print(f"  {task['name']} {arm} run{i}: ERROR {e}")
                    continue
                m.update(task=task["name"], arm=arm, run=i)
                rows.append(m)
                print(f"  {task['name']:16} {arm} run{i}: calls={m['calls']} failed={m['failed']} "
                      f"redundant={m['redundant']} guest_ms={m['guest_ms']} passed={m['passed']} "
                      f"| spent ${spent['usd']:.2f}")
    _summary(rows)


def _summary(rows):
    print(f"\n# totals: ${spent['usd']:.2f}, in {spent['in']} out {spent['out']} tokens, {len(rows)} runs")
    print("JSON " + json.dumps(rows))
    def agg(task, arm, key):
        xs = [r[key] for r in rows if r["task"] == task and r["arm"] == arm]
        return round(statistics.median(xs), 2) if xs else None
    def rate(task, arm):
        xs = [r["passed"] for r in rows if r["task"] == task and r["arm"] == arm]
        return round(sum(xs) / len(xs), 2) if xs else None
    print(f"\n{'task':16} {'arm':3} {'n':>2} {'pass':>5} {'calls':>6} {'failed':>7} {'redund':>7} {'f+r':>5} {'guest_ms':>9}")
    for task in [t["name"] for t in TASKS]:
        for arm in ("A", "B"):
            n = len([r for r in rows if r["task"] == task and r["arm"] == arm])
            fr = [r["failed"] + r["redundant"] for r in rows if r["task"] == task and r["arm"] == arm]
            frm = round(statistics.median(fr), 2) if fr else None
            print(f"{task:16} {arm:3} {n:>2} {str(rate(task,arm)):>5} {str(agg(task,arm,'calls')):>6} "
                  f"{str(agg(task,arm,'failed')):>7} {str(agg(task,arm,'redundant')):>7} {str(frm):>5} {str(agg(task,arm,'guest_ms')):>9}")
    # overall failed+redundant, A vs B
    def fr_all(arm):
        xs = [r["failed"] + r["redundant"] for r in rows if r["arm"] == arm]
        return statistics.median(xs) if xs else None
    a, b = fr_all("A"), fr_all("B")
    if a is not None and b is not None and b > 0:
        print(f"\noverall median failed+redundant: A(manifest)={a} B(none)={b}  -> A is {round((b-a)/b*100,1)}% of B's")


if __name__ == "__main__":
    main()
