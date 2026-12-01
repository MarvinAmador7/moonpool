#!/usr/bin/env python3
"""Prove fx completes a turn inside the guest through the broker, reaching the Vercel AI Gateway with the
host's key injected and only a dummy in the guest. Benign ('pong'); the second-CLI demonstration for the
broker (SPEC §11.1 row 5). Env: MP, MOONPOOL_HOME, FX_TOKEN_FILE (the vck_ key, already `mp secret set`)."""
import json, os, subprocess, tempfile, time

MP = os.environ["MP"]
VM = "fx-proof"
TEMPLATE = os.environ.get("MP_TEMPLATE", "node22-fx")
PROXY = "http://127.0.0.1:3128"
MODEL = os.environ.get("FX_MODEL", "deepseek/deepseek-v4.1-flash")
UPSTREAM = "https://ai-gateway.vercel.sh"
ENV = {"HOME": "/home/agent", "PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"}


def mp(*a, check=True):
    p = subprocess.run([MP, *a], capture_output=True, text=True, errors="replace")
    try:
        return json.loads(p.stdout)
    except ValueError:
        if check and p.returncode:
            raise RuntimeError(f"mp {' '.join(a)} -> {p.returncode}: {p.stderr[-300:]}")
        return {"_out": p.stdout, "_err": p.stderr}


def guest(cmd, env=None, timeout=180000, cwd="/home/agent/w"):
    a = [MP, "vm", "exec", VM, "--json", "--cwd", cwd, "--timeout", str(timeout)]
    for k, v in {**ENV, **(env or {})}.items():
        a += ["--env", f"{k}={v}"]
    p = subprocess.run([*a, "--", "/bin/bash", "-c", cmd], capture_output=True, text=True, errors="replace")
    code, lines = None, p.stderr.splitlines()
    for i, l in enumerate(lines):
        if l.strip() == "{":
            try:
                code = json.loads("\n".join(lines[i:])).get("code"); break
            except ValueError:
                pass
    return code, p.stdout, p.stderr


def set_rules():
    rules = {"rules": [{
        "name": "gateway", "upstream": UPSTREAM, "methods": ["GET", "POST"],
        "paths": ["/v4/ai/language-model", "/coding-agent/v1/models", "/coding-agent/v1/credits", "/coding-agent/v1/*"],
        "inject": {"secret": "GATEWAY_KEY", "header": "authorization"},
    }], "budget": {"requests": 80, "bytesOut": 16 << 20, "bytesIn": 64 << 20}}
    with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
        json.dump(rules, f)
    try:
        r = mp("vm", "egress", VM, "--rules", f.name)
    finally:
        os.unlink(f.name)
    for w in r.get("warnings", []):
        print("  warning:", w)


def main():
    print(f"# fx broker proof, {time.strftime('%H:%M:%S')}, template {TEMPLATE}, model {MODEL}")
    mp("vm", "destroy", VM, check=False)
    mp("vm", "create", "--template", TEMPLATE, "--name", VM, "--cpus", "2", "--mem", "2048")
    mp("vm", "boot", VM)
    try:
        set_rules()
        genv = {"FX_GATEWAY_BASE_URL": PROXY + "/gateway",
                "FX_GATEWAY_CHAT_URL": PROXY + "/gateway/v4/ai/language-model",
                "AI_GATEWAY_API_KEY": "dummy-the-broker-replaces-this",
                "FX_MODEL": MODEL, "FX_AUTO_UPGRADE": "0", "FX_NO_OPEN_BROWSER": "1"}
        c0, ver, _ = guest("mkdir -p /home/agent/w && fx --version", cwd="/home/agent")
        print("fx in guest:", (ver or "").strip(), f"(exit {c0})")
        t0 = time.time()
        code, out, err = guest("fx ask 'reply with the single word: pong'", genv)
        dt = time.time() - t0
        said = "pong" in (out or "").lower()
        st = mp("vm", "stats", VM).get("stats", {}).get("egress", {})
        cap = next((c for c in st.get("capabilities", []) if c["name"] == "gateway"), {})
        tok = open(os.environ["FX_TOKEN_FILE"]).read().strip()
        _, leak, _ = guest("grep -rln -- %s /home/agent /tmp /work 2>/dev/null | head" % json.dumps(tok))
        print(f"turn: exit={code} pong={said} wall={dt:.1f}s requests={cap.get('requests')} "
              f"denied={cap.get('denied')} bytesOut={cap.get('bytesOut')} bytesIn={cap.get('bytesIn')}")
        print("real key visible in guest:", repr((leak or "").strip()) or "no")
        if not said:
            print("out tail:", (out or "")[-400:].replace("\n", " | "))
            print("err tail:", (err or "")[-700:].replace("\n", " | "))
        print("fx broker proof:", "PASS" if (said and not (leak or "").strip()) else "NOT MET")
    finally:
        mp("vm", "destroy", VM, check=False)


if __name__ == "__main__":
    main()
