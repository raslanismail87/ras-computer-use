#!/usr/bin/env python3
"""Unified Per-Cycle Speed Scoreboard for RCU 3.0 (L0 Engine Micro + L1 Oracle + L2 Live Host).

Compares Cycle 0 -> Cycle 1 -> Cycle 2 ... across raw engine latency (ms), host-LLM turns/tokens,
verified pass rate, and arena_watch non-intrusion, keeping Cold vs Warm strictly separated and
clearly marking competitor columns as Estimates (E).

usage:
  scoreboard.py --cycle 1 [--l0-base FILE --l0-cur FILE] [--base-run DIR --cur-run DIR] [--warm-run DIR]
                [--profile opus|sonnet|codex_fast] [--out-md FILE] [--out-json FILE]
  scoreboard.py compare --l0 cycle0.json cycle1.json [cycle2.json ...] [--out-md FILE] [--out-json FILE]
  scoreboard.py --selftest
"""
import argparse
import collections
import json
import os
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.dont_write_bytecode = True

import costmodel as CM  # noqa: E402
import tasks as T  # noqa: E402

TASK_ARCHETYPE = {t.id: getattr(t, "archetype", "") for t in T.TASKS}


def load_json(path):
    if not path or not os.path.exists(path):
        return None
    with open(path) as f:
        return json.load(f)


def compare_l0(base, cur):
    """Computes per-metric L0 speedups & geomean between two micro-bench / profiler JSON files."""
    if not base or not cur:
        return {"rows": [], "geomean_speedup": None, "top_bottleneck": None}
    rows = []

    def add(group, key, b_val, c_val, unit="ms"):
        if b_val is None or c_val is None or b_val <= 0 or c_val <= 0:
            return
        rows.append({
            "group": group, "metric": key, "unit": unit,
            "base": round(b_val, 1), "cur": round(c_val, 1),
            "speedup": round(b_val / c_val, 2),
        })

    sb, sc = base.get("startup", {}), cur.get("startup", {})
    add("startup", "private_copy_on_init", sb.get("private_copy_on_init_ms"), sc.get("private_copy_on_init_ms"))
    add("prompt", "tools_list_bytes", sb.get("tools_list_bytes"), sc.get("tools_list_bytes"), unit="B")

    for k, bv in base.get("look", {}).items():
        cv = cur.get("look", {}).get(k)
        if cv:
            add("look_ms", k, bv.get("warm_med_ms"), cv.get("warm_med_ms"))
            add("look_tok", k, bv.get("est_tok"), cv.get("est_tok"), unit="tok")

    for k, bv in base.get("act", {}).items():
        cv = cur.get("act", {}).get(k)
        if cv:
            add("act_ms", k, bv.get("wall_ms"), cv.get("wall_ms"))

    ms_ratios = [r["speedup"] for r in rows if r["unit"] == "ms"]
    tok_ratios = [r["speedup"] for r in rows if r["unit"] in ("tok", "B")]
    ms_rows = [r for r in rows if r["unit"] == "ms"]
    worst = max(ms_rows, key=lambda r: r["cur"]) if ms_rows else None
    return {
        "rows": rows,
        "geomean_ms_speedup": round(CM.geomean(ms_ratios), 2) if CM.geomean(ms_ratios) else None,
        "geomean_tok_reduction": round(CM.geomean(tok_ratios), 2) if CM.geomean(tok_ratios) else None,
        "top_bottleneck": worst,
    }


def summarize_run(run_dir, profile="opus"):
    """Reads calls.jsonl, verify.json, and optional arena-watch.json from a host-bench run directory."""
    if not run_dir or not os.path.isdir(run_dir):
        return {}
    calls_path = os.path.join(run_dir, "logs", "calls.jsonl")
    by_tag = collections.defaultdict(list)
    if os.path.exists(calls_path):
        with open(calls_path) as f:
            for line in f:
                if not line.strip():
                    continue
                rec = json.loads(line)
                if rec.get("tag") and rec["tag"] != "preflight":
                    by_tag[rec["tag"]].append(rec)
    verified = load_json(os.path.join(run_dir, "verify.json")) or {}
    arena = load_json(os.path.join(run_dir, "arena-watch.json"))
    global_violations = CM.arena_violations(arena)

    out = {}
    task_ids = sorted(set(by_tag.keys()) | set(verified.keys()))
    for tid in task_ids:
        calls = by_tag.get(tid, [])
        v = verified.get(tid)
        passed = bool(v and v.get("pass"))
        task_arena = load_json(os.path.join(run_dir, "out", tid, "arena-watch.json"))
        violations = CM.arena_violations(task_arena) + global_violations
        if calls:
            wall_s = calls[-1]["ts"] + calls[-1]["ms"] / 1000.0 - calls[0]["ts"]
            server_s = sum(c["ms"] for c in calls) / 1000.0
            host_s = max(0.0, wall_s - server_s)
            toks = CM.estimate_call_tokens(calls)
            est_llm_s = CM.estimate_llm_wall_s(calls, profile=profile)
            imgs = sum(c.get("images", 0) for c in calls)
        else:
            wall_s = server_s = host_s = est_llm_s = 0.0
            toks = {"fresh_in_tok": 0, "out_tok_est": 0, "cum_in_tok": 0}
            imgs = 0
        disqualified = bool(violations)
        effective_wall_s = wall_s if (passed and not disqualified and wall_s > 0) else CM.FAILED_CAP_SECONDS
        out[tid] = {
            "task": tid,
            "archetype": TASK_ARCHETYPE.get(tid, ""),
            "calls": len(calls),
            "wall_s": round(wall_s, 2),
            "effective_wall_s": round(effective_wall_s, 2),
            "server_s": round(server_s, 2),
            "host_s": round(host_s, 2),
            "est_llm_s": est_llm_s,
            "images": imgs,
            **toks,
            "verified": passed,
            "verify_note": (v or {}).get("note", ""),
            "arena_violations": violations,
            "disqualified": disqualified,
        }
    return out


def build_scoreboard(cycle, l0_base=None, l0_cur=None, base_run=None, cur_run=None, warm_run=None, profile="opus"):
    l0 = compare_l0(load_json(l0_base), load_json(l0_cur))
    base_tasks = summarize_run(base_run, profile=profile)
    cur_tasks = summarize_run(cur_run, profile=profile)
    warm_tasks = summarize_run(warm_run, profile=profile)

    task_ids = sorted(set(base_tasks.keys()) | set(cur_tasks.keys()))
    rows = []
    vs_base_ratios, vs_claude_ratios, vs_codex_ratios, warm_ratios = [], [], [], []
    for tid in task_ids:
        b = base_tasks.get(tid)
        c = cur_tasks.get(tid)
        w = warm_tasks.get(tid)
        arch = (c or b or {}).get("archetype", "")
        comp = CM.competitor_estimate(arch)
        sp_base = round(b["effective_wall_s"] / c["effective_wall_s"], 2) if (b and c) else None
        sp_claude = round(comp["claude_cu_mid_s"] / c["effective_wall_s"], 2) if (comp and c) else None
        sp_codex = round(comp["codex_cu_mid_s"] / c["effective_wall_s"], 2) if (comp and c) else None
        sp_warm = round(b["effective_wall_s"] / w["effective_wall_s"], 2) if (b and w) else None
        if sp_base is not None:
            vs_base_ratios.append(sp_base)
        if sp_claude is not None:
            vs_claude_ratios.append(sp_claude)
        if sp_codex is not None:
            vs_codex_ratios.append(sp_codex)
        if sp_warm is not None:
            warm_ratios.append(sp_warm)
        rows.append({
            "task": tid,
            "archetype": arch,
            "base": b,
            "cur": c,
            "warm": w,
            "competitors": comp,
            "speedup_vs_base": sp_base,
            "speedup_vs_claude_est": sp_claude,
            "speedup_vs_codex_est": sp_codex,
            "warm_speedup_vs_base": sp_warm,
        })

    passed_cur = sum(1 for r in rows if r["cur"] and r["cur"]["verified"] and not r["cur"]["disqualified"])
    total_cur = sum(1 for r in rows if r["cur"])
    # Rank remaining wall-clock bottleneck across current tasks
    cur_list = [r["cur"] for r in rows if r["cur"]]
    top_task = max(cur_list, key=lambda x: x["wall_s"]) if cur_list else None
    return {
        "cycle": cycle,
        "profile": profile,
        "l0": l0,
        "tasks": rows,
        "headline": {
            "cold_pass_rate": f"{passed_cur}/{total_cur}" if total_cur else "n/a",
            "cold_geomean_vs_base": round(CM.geomean(vs_base_ratios), 2) if CM.geomean(vs_base_ratios) else None,
            "cold_geomean_vs_claude_est": round(CM.geomean(vs_claude_ratios), 2) if CM.geomean(vs_claude_ratios) else None,
            "cold_geomean_vs_codex_est": round(CM.geomean(vs_codex_ratios), 2) if CM.geomean(vs_codex_ratios) else None,
            "warm_geomean_vs_base": round(CM.geomean(warm_ratios), 2) if CM.geomean(warm_ratios) else None,
            "competitor_basis": "estimate (E)",
            "top_task_bottleneck": top_task["task"] if top_task else None,
        },
    }


def render_markdown(board):
    lines = [f"# RCU 3.0 Scoreboard — Cycle {board['cycle']} (profile: {board['profile']})", ""]
    l0 = board["l0"]
    if l0["rows"]:
        lines += [
            "## L0 Engine Micro-Bench (Measured)",
            f"- Engine latency geomean speedup: **{l0.get('geomean_ms_speedup') or '–'}×** | "
            f"Token/byte geomean reduction: **{l0.get('geomean_tok_reduction') or '–'}×**",
        ]
        if l0.get("top_bottleneck"):
            tb = l0["top_bottleneck"]
            lines.append(f"- Remaining #1 engine bottleneck: `{tb['metric']}` ({tb['cur']} {tb['unit']})")
        lines += ["", "| Group | Metric | Base | Current | Speedup |", "|---|---|---:|---:|---:|"]
        for r in l0["rows"]:
            lines.append(f"| {r['group']} | `{r['metric']}` | {r['base']} {r['unit']} | {r['cur']} {r['unit']} | **{r['speedup']}×** |")
        lines.append("")

    if board["tasks"]:
        h = board["headline"]
        lines += [
            "## L1/L2 Archetype Tasks (Cold Headline; Competitors = Estimate `(E)`)",
            f"- Pass rate (verified & clean `arena_watch`): **{h['cold_pass_rate']}**",
            f"- Cold geomean vs base: **{h['cold_geomean_vs_base'] or '–'}×** | "
            f"vs Claude CU `(E)`: **{h['cold_geomean_vs_claude_est'] or '–'}×** | "
            f"vs Codex CU `(E)`: **{h['cold_geomean_vs_codex_est'] or '–'}×**",
        ]
        if h["warm_geomean_vs_base"] is not None:
            lines.append(f"- Warm skill replay geomean vs base (separate column): **{h['warm_geomean_vs_base']}×**")
        lines += [
            "",
            "| Arch | Task | Calls | Wall (s) | Server (s) | Host (s) | Fresh In | Out (est) | Imgs | Status | vs Base | vs Claude (E) | vs Codex (E) | Warm |",
            "|---|---|---:|---:|---:|---:|---:|---:|---:|---|---:|---:|---:|---:|",
        ]
        for r in board["tasks"]:
            c = r["cur"] or {}
            st = "DQ(arena)" if c.get("disqualified") else ("PASS" if c.get("verified") else "FAIL")
            lines.append(
                f"| {r['archetype'] or '–'} | `{r['task']}` | {c.get('calls', '–')} | {c.get('wall_s', '–')} | "
                f"{c.get('server_s', '–')} | {c.get('host_s', '–')} | {c.get('fresh_in_tok', '–')} | "
                f"{c.get('out_tok_est', '–')} | {c.get('images', '–')} | {st} | "
                f"{(str(r['speedup_vs_base']) + '×') if r['speedup_vs_base'] else '–'} | "
                f"{(str(r['speedup_vs_claude_est']) + '×') if r['speedup_vs_claude_est'] else '–'} | "
                f"{(str(r['speedup_vs_codex_est']) + '×') if r['speedup_vs_codex_est'] else '–'} | "
                f"{(str(r['warm_speedup_vs_base']) + '×') if r['warm_speedup_vs_base'] else '–'} |"
            )
    return "\n".join(lines) + "\n"


def _extract_l0_metrics(data):
    """Flattens an L0 micro-bench JSON into an ordered list of (group, metric, unit, value)."""
    out = {}
    st = data.get("startup", {})
    if st.get("private_copy_on_init_ms") is not None:
        out[("startup", "private_copy_on_init", "ms")] = float(st["private_copy_on_init_ms"])
    if st.get("tools_list_bytes") is not None:
        out[("prompt", "tools_list_bytes", "B")] = float(st["tools_list_bytes"])
    for k, v in data.get("look", {}).items():
        if v.get("warm_med_ms") is not None:
            out[("look_ms", k, "ms")] = float(v["warm_med_ms"])
        if v.get("est_tok") is not None:
            out[("look_tok", k, "tok")] = float(v["est_tok"])
    for k, v in data.get("act", {}).items():
        if v.get("wall_ms") is not None:
            out[("act_ms", k, "ms")] = float(v["wall_ms"])
    return out


def compare_cycles(l0_paths):
    """Compares N L0 cycle JSON files side-by-side (Cycle 0 -> Cycle 1 -> Cycle 2 -> ...)."""
    loaded = []
    for idx, spec in enumerate(l0_paths):
        if "=" in spec and not os.path.exists(spec):
            label, path = spec.split("=", 1)
        else:
            path = spec
            raw = load_json(path)
            label = (raw or {}).get("cycle") or f"cycle{idx}"
        data = load_json(path)
        if not data:
            raise SystemExit(f"cannot read L0 file: {path}")
        loaded.append({"label": label, "path": path, "metrics": _extract_l0_metrics(data)})
    if len(loaded) < 2:
        raise SystemExit("compare needs at least 2 L0 JSON files")

    keys = sorted(set().union(*(c["metrics"].keys() for c in loaded)))
    rows = []
    ms_ratios_per_cycle = [[] for _ in loaded]
    tok_ratios_per_cycle = [[] for _ in loaded]
    for group, metric, unit in keys:
        vals = [c["metrics"].get((group, metric, unit)) for c in loaded]
        base = vals[0]
        cum_sp = round(base / vals[-1], 2) if (base and vals[-1] and base > 0 and vals[-1] > 0) else None
        for i, v in enumerate(vals):
            if base and v and base > 0 and v > 0:
                if unit == "ms":
                    ms_ratios_per_cycle[i].append(base / v)
                else:
                    tok_ratios_per_cycle[i].append(base / v)
        rows.append({
            "group": group, "metric": metric, "unit": unit,
            "values": [round(v, 1) if v is not None else None for v in vals],
            "cum_speedup": cum_sp,
        })

    geomean_ms = [round(CM.geomean(r), 2) if CM.geomean(r) else None for r in ms_ratios_per_cycle]
    geomean_tok = [round(CM.geomean(r), 2) if CM.geomean(r) else None for r in tok_ratios_per_cycle]
    ms_rows = [r for r in rows if r["unit"] == "ms" and r["values"][-1] is not None]
    worst = max(ms_rows, key=lambda r: r["values"][-1]) if ms_rows else None
    return {
        "cycles": [c["label"] for c in loaded],
        "rows": rows,
        "geomean_ms_vs_c0": geomean_ms,
        "geomean_tok_vs_c0": geomean_tok,
        "top_bottleneck": worst,
    }


def render_compare_markdown(comp):
    cycles = comp["cycles"]
    hdr = "| Group | Metric | " + " | ".join(cycles) + f" | {cycles[0]}→{cycles[-1]} |"
    sep = "|---|---|" + "|".join("---:" for _ in cycles) + "|---:|"
    lines = [
        f"# RCU 3.0 Multi-Cycle Speed Progression ({' → '.join(cycles)})", "",
        f"- Engine ms geomean vs `{cycles[0]}`: " + " → ".join(f"**{v or '–'}×**" for v in comp["geomean_ms_vs_c0"]),
        f"- Token/byte geomean reduction vs `{cycles[0]}`: " + " → ".join(f"**{v or '–'}×**" for v in comp["geomean_tok_vs_c0"]),
    ]
    if comp.get("top_bottleneck"):
        tb = comp["top_bottleneck"]
        lines.append(f"- Remaining #1 engine bottleneck in `{cycles[-1]}`: `{tb['metric']}` ({tb['values'][-1]} {tb['unit']})")
    lines += ["", hdr, sep]
    for r in comp["rows"]:
        cells = [f"{v} {r['unit']}" if v is not None else "–" for v in r["values"]]
        sp = f"**{r['cum_speedup']}×**" if r["cum_speedup"] is not None else "–"
        lines.append(f"| {r['group']} | `{r['metric']}` | " + " | ".join(cells) + f" | {sp} |")
    return "\n".join(lines) + "\n"


def selftest():
    """Tests L0 comparison, L2 run scoring, 600 s fail cap, arena_watch DQ, and cold/warm separation."""
    with tempfile.TemporaryDirectory() as tmp:
        l0_b = os.path.join(tmp, "l0_base.json")
        l0_c = os.path.join(tmp, "l0_cur.json")
        json.dump({
            "startup": {"private_copy_on_init_ms": 300.0, "tools_list_bytes": 9300},
            "look": {"Finder/default": {"warm_med_ms": 100.0, "est_tok": 1800}},
            "act": {"key_10_finder": {"wall_ms": 1600.0}},
        }, open(l0_b, "w"))
        json.dump({
            "startup": {"private_copy_on_init_ms": 20.0, "tools_list_bytes": 4650},
            "look": {"Finder/default": {"warm_med_ms": 25.0, "est_tok": 600}},
            "act": {"key_10_finder": {"wall_ms": 160.0}},
        }, open(l0_c, "w"))

        def mk_run(name, wall_s, server_ms, passed=True, steals=0):
            root = os.path.join(tmp, name)
            os.makedirs(os.path.join(root, "logs"), exist_ok=True)
            t0 = 1000.0
            calls = [
                {"ts": t0, "tag": "preview-menu", "tool": "act", "ms": server_ms, "text_chars": 400, "images": 0, "args_chars": 200},
            ]
            if wall_s > server_ms / 1000.0:
                calls.append({"ts": t0 + wall_s - 0.1, "tag": "preview-menu", "tool": "act", "ms": 100, "text_chars": 200, "images": 0, "args_chars": 100})
            with open(os.path.join(root, "logs", "calls.jsonl"), "w") as f:
                for rec in calls:
                    f.write(json.dumps(rec) + "\n")
            json.dump({"preview-menu": {"pass": passed, "note": "ok" if passed else "bad"}},
                      open(os.path.join(root, "verify.json"), "w"))
            if steals:
                json.dump({"focus_steal_count": steals, "focus_steal_ms": 120.0, "cursor_hijack_pt": 0.0,
                           "clipboard_clobber": False, "clipboard_restored": True},
                          open(os.path.join(root, "arena-watch.json"), "w"))
            return root

        base_r = mk_run("base", 60.0, 5000, passed=True)
        cur_r = mk_run("cur", 6.0, 500, passed=True)
        warm_r = mk_run("warm", 2.0, 400, passed=True)
        dq_r = mk_run("dq", 3.0, 400, passed=True, steals=1)

        b = build_scoreboard("1", l0_base=l0_b, l0_cur=l0_c, base_run=base_r, cur_run=cur_r, warm_run=warm_r)
        assert b["l0"]["geomean_ms_speedup"] > 8.0, b["l0"]
        assert b["headline"]["cold_geomean_vs_base"] == 10.0, b["headline"]
        assert b["headline"]["warm_geomean_vs_base"] == 30.0, b["headline"]
        assert b["headline"]["cold_geomean_vs_claude_est"] > 10.0, b["headline"]
        md = render_markdown(b)
        assert "Estimate `(E)`" in md and "Warm skill replay" in md

        # Disqualified run must be capped at 600 s and marked DQ
        bdq = build_scoreboard("1-dq", base_run=base_r, cur_run=dq_r)
        assert bdq["tasks"][0]["cur"]["disqualified"] is True
        assert bdq["tasks"][0]["cur"]["effective_wall_s"] == CM.FAILED_CAP_SECONDS
        assert bdq["headline"]["cold_pass_rate"] == "0/1"

        # Multi-cycle compare test (Cycle 0 -> Cycle 1 -> Cycle 2)
        l0_c2 = os.path.join(tmp, "l0_c2.json")
        json.dump({
            "cycle": "cycle2",
            "startup": {"private_copy_on_init_ms": 15.0, "tools_list_bytes": 4650},
            "look": {"Finder/default": {"warm_med_ms": 12.0, "est_tok": 500}},
            "act": {"key_10_finder": {"wall_ms": 100.0}},
        }, open(l0_c2, "w"))
        comp = compare_cycles([f"c0={l0_b}", f"c1={l0_c}", f"c2={l0_c2}"])
        assert comp["cycles"] == ["c0", "c1", "c2"], comp
        assert comp["geomean_ms_vs_c0"][-1] > 12.0, comp
        cmd_md = render_compare_markdown(comp)
        assert "c0→c2" in cmd_md and "key_10_finder" in cmd_md
        print("scoreboard selftest PASS")


def main():
    if len(sys.argv) > 1 and sys.argv[1] == "compare":
        ap = argparse.ArgumentParser(prog="scoreboard.py compare")
        ap.add_argument("--l0", nargs="+", required=True, help="Two or more L0 JSON paths (optional label=path)")
        ap.add_argument("--out-md")
        ap.add_argument("--out-json")
        args = ap.parse_args(sys.argv[2:])
        comp = compare_cycles(args.l0)
        md = render_compare_markdown(comp)
        if args.out_json:
            with open(args.out_json, "w") as f:
                json.dump(comp, f, indent=2)
        if args.out_md:
            with open(args.out_md, "w") as f:
                f.write(md)
        print(md)
        return

    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--cycle", default="1")
    ap.add_argument("--l0-base")
    ap.add_argument("--l0-cur")
    ap.add_argument("--base-run")
    ap.add_argument("--cur-run")
    ap.add_argument("--warm-run")
    ap.add_argument("--profile", choices=sorted(CM.PROFILES.keys()), default="opus")
    ap.add_argument("--out-md")
    ap.add_argument("--out-json")
    ap.add_argument("--selftest", action="store_true")
    args = ap.parse_args()
    if args.selftest:
        selftest()
        return
    board = build_scoreboard(
        args.cycle,
        l0_base=args.l0_base, l0_cur=args.l0_cur,
        base_run=args.base_run, cur_run=args.cur_run, warm_run=args.warm_run,
        profile=args.profile,
    )
    md = render_markdown(board)
    if args.out_json:
        with open(args.out_json, "w") as f:
            json.dump(board, f, indent=2)
    if args.out_md:
        with open(args.out_md, "w") as f:
            f.write(md)
    print(md)


if __name__ == "__main__":
    main()
