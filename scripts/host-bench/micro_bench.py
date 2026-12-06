#!/usr/bin/env python3
"""L0 Engine Micro-Benchmark for RCU 3.0 (repeatable per-cycle raw latency & token profiler).

Compatible with the Cycle 0 JSON schema so cycle reports can be compared directly across runs.

usage:
  micro_bench.py [--bin PATH] [--cycle LABEL] [--out JSON] [--reps N] [--skip-krita]
  micro_bench.py --selftest
"""
import argparse
import json
import os
import re
import statistics
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
DEFAULT_BIN = os.path.join(REPO, "plugin", "ras-computer-use", "libexec", "rcu")
FALLBACK_BIN = os.path.join(REPO, ".build", "release", "rcu")


class MCPProc:
    """Persistent JSON-RPC stdio client for one `rcu mcp` process."""

    def __init__(self, binary, extra_env=None):
        env = dict(os.environ)
        env["RCU_NO_PERMISSION_PROMPT"] = "1"
        if extra_env:
            env.update(extra_env)
        self.stderr_lines = []
        self.t_spawn = time.perf_counter()
        self.proc = subprocess.Popen(
            [binary, "mcp"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
        )
        self._id = 0

    def _drain_stderr(self):
        import select
        out = []
        fd = self.proc.stderr.fileno()
        while select.select([fd], [], [], 0)[0]:
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            out.append(chunk.decode("utf-8", errors="replace"))
        if out:
            self.stderr_lines.extend("".join(out).splitlines())

    def rpc(self, method, params=None, notify=False, timeout=30.0):
        msg = {"jsonrpc": "2.0", "method": method}
        if params is not None:
            msg["params"] = params
        if not notify:
            self._id += 1
            msg["id"] = self._id
        self.proc.stdin.write((json.dumps(msg) + "\n").encode())
        self.proc.stdin.flush()
        if notify:
            return None
        deadline = time.perf_counter() + timeout
        import select
        while time.perf_counter() < deadline:
            r, _, _ = select.select([self.proc.stdout], [], [], max(0.05, deadline - time.perf_counter()))
            if not r:
                continue
            line = self.proc.stdout.readline()
            if not line:
                raise RuntimeError("rcu mcp closed stdout")
            try:
                parsed = json.loads(line)
            except ValueError:
                continue
            if parsed.get("id") == msg["id"] and ("result" in parsed or "error" in parsed):
                self._drain_stderr()
                return parsed
        raise TimeoutError(f"MCP RPC timeout on {method}")

    def handshake(self):
        init = self.rpc("initialize", {
            "protocolVersion": "2025-06-18",
            "capabilities": {},
            "clientInfo": {"name": "rcu-micro-bench", "version": "3.0"},
        })
        self.rpc("notifications/initialized", notify=True)
        init_ms = (time.perf_counter() - self.t_spawn) * 1000.0
        tools = self.rpc("tools/list", {}).get("result", {}).get("tools", [])
        instructions = (init.get("result") or {}).get("instructions") or ""
        return {
            "spawn_to_initialized_ms": round(init_ms, 1),
            "tools_list_bytes": len(json.dumps(tools)),
            "instructions_bytes": len(instructions),
        }

    def call(self, tool, args, timeout=30.0):
        self._drain_stderr()
        before_err = len(self.stderr_lines)
        t0 = time.perf_counter()
        resp = self.rpc("tools/call", {"name": tool, "arguments": args}, timeout=timeout)
        ms = (time.perf_counter() - t0) * 1000.0
        self._drain_stderr()
        err_delta = self.stderr_lines[before_err:]
        res = resp.get("result") or {}
        blocks = res.get("content") or []
        text = "\n".join(b.get("text", "") for b in blocks if b.get("type") == "text")
        img_bytes = sum(len(b.get("data", "")) * 3 // 4 for b in blocks if b.get("type") == "image")
        return {
            "ms": ms,
            "text": text,
            "text_chars": len(text),
            "est_tokens": round(len(text) / 4.0),
            "image_bytes": img_bytes,
            "struct": res.get("structuredContent"),
            "is_error": bool(res.get("isError") or resp.get("error")),
            "stderr": err_delta,
        }

    def close(self):
        try:
            self.proc.stdin.close()
            self.proc.wait(timeout=3)
        except Exception:
            self.proc.kill()


def resolve_binary(given):
    if given:
        return os.path.abspath(given)
    for cand in (DEFAULT_BIN, FALLBACK_BIN):
        if os.access(cand, os.X_OK):
            return cand
    raise SystemExit(f"no executable rcu binary found at {DEFAULT_BIN} or {FALLBACK_BIN}")


def app_running(bundle):
    out = subprocess.run(["lsappinfo", "info", "-only", "bundleid", "-app", bundle], capture_output=True, text=True)
    return bundle in out.stdout


def measure_startup(binary, trials=3):
    on_init, off_init = [], []
    tools_bytes = instr_bytes = 0
    with tempfile.TemporaryDirectory(prefix="rcu-micro-") as tmp:
        disabled_copy = os.path.join(tmp, "disabled")
        for _ in range(trials):
            s = MCPProc(binary)
            h = s.handshake()
            s.close()
            on_init.append(h["spawn_to_initialized_ms"])
            tools_bytes = h["tools_list_bytes"]
            instr_bytes = h["instructions_bytes"]

            s = MCPProc(binary, {"RCU_PRIVATE_COPY": disabled_copy})
            h2 = s.handshake()
            s.close()
            off_init.append(h2["spawn_to_initialized_ms"])
    return {
        "private_copy_on_init_ms": round(statistics.median(on_init), 1),
        "private_copy_off_init_ms": round(statistics.median(off_init), 1),
        "tools_list_bytes": tools_bytes,
        "instructions_bytes": instr_bytes,
    }


def measure_suite(binary, reps=3, include_krita=True):
    tmp_dir = tempfile.TemporaryDirectory(prefix="rcu-micro-suite-")
    scratch = os.path.join(tmp_dir.name, "rcu-micro-scratch.txt")
    with open(scratch, "w") as f:
        f.write("RCU micro-bench scratch line one\nline two\n")
    subprocess.run(["open", "-g", "-a", "Calculator"], check=False)
    subprocess.run(["open", "-g", "-a", "TextEdit", scratch], check=False)
    time.sleep(0.5)

    apps = ["Finder", "Calculator", "TextEdit"]
    if include_krita and app_running("org.krita"):
        apps.append("krita")

    env = {"RCU_DEBUG_STEPTIME": "1", "RCU_DEBUG_SNAPSHOT": "1", "RCU_DEBUG_PROBE": "1"}
    s = MCPProc(binary, env)
    s.handshake()
    out = {"look": {}, "act": {}}
    try:
        for app in apps:
            variants = [("default", {}), ("image", {"image": True}), ("menu", {"menu": True})]
            if app in ("Finder", "krita"):
                variants.append(("marks", {"overlay": "grid+marks"}))
            for vname, vargs in variants:
                times = []
                last = None
                for _ in range(max(2, reps)):
                    last = s.call("look", {"app": app, **vargs})
                    times.append(last["ms"])
                warm = times[1:]
                out["look"][f"{app}/{vname}"] = {
                    "first_ms": round(times[0], 1),
                    "warm_med_ms": round(statistics.median(warm), 1),
                    "chars": last["text_chars"],
                    "est_tok": last["est_tokens"],
                    "img_bytes": last["image_bytes"],
                }

        krita_ref = None
        if "krita" in apps:
            lk = s.call("look", {"app": "krita"})
            m = re.search(r'(e\d+)\s+(?:AXCheckBox|chk)\s+"Lock Docker"', lk["text"])
            krita_ref = m.group(1) if m else None

        act_cases = [
            ("press_1_changes", "Calculator", "press @AXButton#Seven", "changes",
             "press @AXButton#AllClear | @AXButton#Delete"),
            ("press_1_none", "Calculator", "press @AXButton#Seven", "none",
             "press @AXButton#AllClear | @AXButton#Delete"),
            ("press_10_changes", "Calculator", "\n".join([
                "press @AXButton#Seven", "press @AXButton#Eight", "press @AXButton#Add",
                "press @AXButton#One", "press @AXButton#Two", "press @AXButton#Equals",
                "press @AXButton#Multiply", "press @AXButton#Three", "press @AXButton#Equals",
                "press @AXButton#AllClear | @AXButton#Delete",
            ]), "changes", None),
            ("press_10_none", "Calculator", "\n".join([
                "press @AXButton#Seven", "press @AXButton#Eight", "press @AXButton#Add",
                "press @AXButton#One", "press @AXButton#Two", "press @AXButton#Equals",
                "press @AXButton#Multiply", "press @AXButton#Three", "press @AXButton#Equals",
                "press @AXButton#AllClear | @AXButton#Delete",
            ]), "none", None),
            ("set_1_textedit", "TextEdit", 'set @AXTextArea "RCU set test"', "changes", None),
            ("set_10_textedit", "TextEdit", "\n".join(f'set @AXTextArea "RCU set {i}"' for i in range(1, 11)),
             "changes", None),
            ("type_1_textedit", "TextEdit", 'type "hello"', "changes",
             'set @AXTextArea "RCU micro-bench scratch line one\\nline two\\n"'),
            ("type_10_textedit", "TextEdit", "\n".join(f'type "w{i} "' for i in range(1, 11)), "changes",
             'set @AXTextArea "RCU micro-bench scratch line one\\nline two\\n"'),
            ("key_10_textedit", "TextEdit", "\n".join(["key right"] * 10), "changes", None),
            ("key_10_finder", "Finder", "\n".join(["key down", "key up"] * 5), "changes", None),
            ("draw_1_svg_circle", "TextEdit", 'draw w1 "M 50 10 A 40 40 0 1 0 49.9 10 Z" box=0,0,100,100',
             "none", None),
            ("draw_10_strokes", "TextEdit",
             "\n".join(f'draw w1 "20,{20 + i * 5} 80,{20 + i * 5}" box=0,0,100,100' for i in range(10)),
             "none", None),
        ]
        if krita_ref:
            act_cases.append(("krita_ref_toggle10", "krita", "\n".join([f"press {krita_ref}"] * 10), "changes", None))

        for name, app, prog, obs, cleanup in act_cases:
            s.call("look", {"app": app})
            walls, obss, acts, waits, snaps = [], [], [], [], []
            last = None
            for _ in range(max(2, reps - 1)):
                last = s.call("act", {"app": app, "program": prog, "observe": obs})
                t = (last["struct"] or {}).get("timing", {})
                walls.append(last["ms"])
                obss.append(t.get("observe_ms", 0))
                acts.append(t.get("action_ms", 0))
                waits.append(t.get("wait_ms", 0))
                snaps.append(sum(1 for l in last["stderr"] if l.startswith("snapshot:")))
                if cleanup:
                    s.call("act", {"app": app, "program": cleanup, "observe": "none"})
            out["act"][name] = {
                "wall_ms": round(statistics.median(walls), 1),
                "obs_ms": round(statistics.median(obss), 1),
                "act_ms": round(statistics.median(acts), 1),
                "wait_ms": round(statistics.median(waits), 1),
                "full_snaps": snaps[-1],
                "est_tok": last["est_tokens"],
                "status": (last["struct"] or {}).get("status"),
            }
    finally:
        s.close()
        tmp_dir.cleanup()
    return out


def selftest():
    """Verifies MCPProc framing & metric extraction against an in-process synthetic mock server."""
    mock = (
        "import json, sys\n"
        "for line in sys.stdin:\n"
        "    m = json.loads(line)\n"
        "    if 'id' not in m: continue\n"
        "    meth = m['method']\n"
        "    if meth == 'initialize': res = {'instructions': 'hi'}\n"
        "    elif meth == 'tools/list': res = {'tools': [{'name': 'look'}, {'name': 'act'}]}\n"
        "    else: res = {'content': [{'type': 'text', 'text': 'status: completed'}], "
        "'structuredContent': {'status': 'completed', 'timing': {'observe_ms': 5, 'action_ms': 10, 'wait_ms': 0}}}\n"
        "    sys.stdout.write(json.dumps({'jsonrpc': '2.0', 'id': m['id'], 'result': res}) + '\\n')\n"
        "    sys.stdout.flush()\n"
    )
    with tempfile.NamedTemporaryFile("w", suffix=".py", delete=False) as tf:
        tf.write("#!/usr/bin/env python3\n" + mock)
        path = tf.name
    os.chmod(path, 0o755)
    try:
        s = MCPProc(path)
        h = s.handshake()
        r = s.call("act", {"app": "Finder", "program": "key down"})
        s.close()
        assert h["tools_list_bytes"] > 0 and h["instructions_bytes"] == 2, h
        assert r["struct"]["timing"]["action_ms"] == 10 and not r["is_error"], r
        print("micro_bench selftest PASS")
    finally:
        os.unlink(path)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--bin", help="Path to rcu binary")
    ap.add_argument("--cycle", default="cycleN")
    ap.add_argument("--out", help="Write JSON report here")
    ap.add_argument("--reps", type=int, default=3)
    ap.add_argument("--skip-krita", action="store_true")
    ap.add_argument("--selftest", action="store_true")
    args = ap.parse_args()
    if args.selftest:
        selftest()
        return
    binary = resolve_binary(args.bin)
    data = {
        "cycle": args.cycle,
        "binary": binary,
        "ts": time.strftime("%Y-%m-%d %H:%M:%S"),
        "startup": measure_startup(binary),
        **measure_suite(binary, reps=args.reps, include_krita=not args.skip_krita),
    }
    if args.out:
        os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)
        with open(args.out, "w") as f:
            json.dump(data, f, indent=2)
    print(json.dumps(data, indent=2))


if __name__ == "__main__":
    main()
