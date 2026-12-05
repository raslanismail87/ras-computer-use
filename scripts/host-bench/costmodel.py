"""Honest end-to-end speed & token cost model for RCU vs competitor computer-use systems.

Separates measured numbers (M) from competitor model estimates (E). Standard library only.
"""
import math

CHARS_PER_TOKEN = 3.5          # dense structured UI/DSL text
DEFAULT_IMG_DIMS = (1425, 841) # measured bench/host picture dimensions -> ~1,598 Claude tokens
DEFAULT_SYS_TOKENS = 8443      # measured host-doc.md (29,551 chars / 3.5)
REASONING_TOK_PER_TURN = 150   # estimated host chain-of-thought/wrapper outside tool args
FAILED_CAP_SECONDS = 600.0     # failed trials are capped at 600 s in geomean speedup

# Realistic host-LLM speed profiles. `opus` is calibrated against 135 measured host-bench turns
# (inter-call gap p25=3.6 s, p50=5.4 s, p75=9.6 s, mean=8.4 s).
PROFILES = {
    "opus": {
        "label": "Frontier Reasoning (Opus-class, measured anchor)",
        "ttft_s": 2.0,
        "prefill_tok_s": 8000.0,
        "output_tok_s": 50.0,
        "measured_turn_p50_s": 5.4,
        "measured_turn_text_s": 4.1,
        "measured_turn_image_s": 8.0,
    },
    "sonnet": {
        "label": "Fast Frontier (Sonnet-class)",
        "ttft_s": 1.2,
        "prefill_tok_s": 15000.0,
        "output_tok_s": 80.0,
        "measured_turn_p50_s": 2.8,
        "measured_turn_text_s": 2.2,
        "measured_turn_image_s": 4.0,
    },
    "codex_fast": {
        "label": "Fast Coding Model (Codex-fast class)",
        "ttft_s": 1.0,
        "prefill_tok_s": 20000.0,
        "output_tok_s": 100.0,
        "measured_turn_p50_s": 2.2,
        "measured_turn_text_s": 1.8,
        "measured_turn_image_s": 3.2,
    },
}

# Competitor model assumptions — ALWAYS labeled "estimate (E)" unless manually measured under
# the exact same goal, disk verifier, and arena_watch.py (M-manual).
COMPETITOR_MODELS = {
    "claude_cu": {
        "name": "Anthropic Claude Computer Use (computer_2025xxxx)",
        "basis": "estimate (E)",
        "sys_plus_tool_tok": 1220,     # ~485 sys + ~735 tool definition
        "img_tok_per_turn": 1050,      # XGA screenshot (~1024x768 / 750)
        "text_tok_per_turn": 60,
        "out_tok_per_turn": 115,
        "harness_overhead_s": 2.5,     # ~2 s post-action wait + capture/encoding
        "turn_wall_s": 8.0,            # 5.4 s measured Opus host p50 + ~2.5 s harness
        "turn_wall_range_s": (6.5, 12.0),
        "step_inflation": 1.4,         # retries/verification over minimal primitive actions
    },
    "codex_cu": {
        "name": "OpenAI Codex Computer Use (macOS background)",
        "basis": "estimate (E)",
        "sys_plus_tool_tok": 1200,
        "img_tok_per_turn": 765,
        "text_tok_per_turn": 1000,     # compact AX + screenshot
        "out_tok_per_turn": 115,
        "harness_overhead_s": 1.1,
        "turn_wall_s": 6.5,            # 5.4 s measured host p50 + ~1.1 s harness
        "turn_wall_range_s": (5.0, 11.0),
        "step_inflation": 1.35,
    },
}

# Canonical per-archetype minimal primitive action counts & competitor estimates (E).
ARCHETYPE_BASELINES = {
    "A1": {
        "label": "Single-app control & menus",
        "primary": "preview-menu",
        "primitive_actions": 9,
        "claude_turns_range": (10, 14),
        "claude_wall_range_s": (80.0, 110.0),
        "codex_turns_range": (8, 12),
        "codex_wall_range_s": (50.0, 80.0),
    },
    "A2": {
        "label": "Multi-field form & table entry",
        "primary": "form-grid",
        "primitive_actions": 28,
        "claude_turns_range": (30, 50),
        "claude_wall_range_s": (240.0, 400.0),
        "codex_turns_range": (25, 40),
        "codex_wall_range_s": (160.0, 260.0),
    },
    "A3": {
        "label": "Cross-app read + write workflow",
        "primary": "cross-transfer",
        "primitive_actions": 16,
        "claude_turns_range": (18, 26),
        "claude_wall_range_s": (145.0, 210.0),
        "codex_turns_range": (15, 22),
        "codex_wall_range_s": (100.0, 145.0),
    },
    "A4": {
        "label": "File creation, save & export dialogs",
        "primary": "textedit-files",
        "primitive_actions": 18,
        "claude_turns_range": (20, 30),
        "claude_wall_range_s": (160.0, 240.0),
        "codex_turns_range": (16, 25),
        "codex_wall_range_s": (105.0, 165.0),
    },
    "A5": {
        "label": "Canvas drawing & region work",
        "primary": "canvas-scene",
        "primitive_actions": 28,
        "claude_turns_range": (30, 45),
        "claude_wall_range_s": (240.0, 360.0),
        "codex_turns_range": (25, 40),
        "codex_wall_range_s": (160.0, 260.0),
    },
}


def image_tokens(count, dims=DEFAULT_IMG_DIMS):
    """Claude-formula image tokens: width * height / 750 per attached image."""
    w, h = dims
    return count * (w * h / 750.0)


def estimate_call_tokens(calls, sys_tokens=DEFAULT_SYS_TOKENS, img_dims=DEFAULT_IMG_DIMS):
    """Computes fresh input tokens, estimated output tokens, and cumulative billed input tokens."""
    fresh_in = 0.0
    out_tok = 0.0
    cum_in = 0.0
    ctx = 0.0
    for c in calls:
        res = c.get("text_chars", 0) / CHARS_PER_TOKEN + image_tokens(c.get("images", 0), img_dims)
        out = c.get("args_chars", 0) / CHARS_PER_TOKEN + REASONING_TOK_PER_TURN
        cum_in += sys_tokens + ctx
        fresh_in += res
        out_tok += out
        ctx += res + out
    return {
        "fresh_in_tok": round(fresh_in),
        "out_tok_est": round(out_tok),
        "cum_in_tok": round(cum_in),
    }


def estimate_llm_wall_s(calls, profile="opus", img_dims=DEFAULT_IMG_DIMS):
    """Deterministic lower-bound host-LLM wall seconds from call counts, payload tokens, and profile."""
    p = PROFILES[profile]
    total = 0.0
    for c in calls:
        res_tok = c.get("text_chars", 0) / CHARS_PER_TOKEN + image_tokens(c.get("images", 0), img_dims)
        out_tok = c.get("args_chars", 0) / CHARS_PER_TOKEN + REASONING_TOK_PER_TURN
        total += p["ttft_s"] + res_tok / p["prefill_tok_s"] + out_tok / p["output_tok_s"]
    return round(total, 2)


def competitor_estimate(archetype):
    """Returns mid-point and range competitor wall-clock & turn estimates (E) for an archetype."""
    spec = ARCHETYPE_BASELINES.get(archetype)
    if not spec:
        return None
    cl_lo, cl_hi = spec["claude_wall_range_s"]
    cx_lo, cx_hi = spec["codex_wall_range_s"]
    return {
        "basis": "estimate (E)",
        "claude_cu_mid_s": round((cl_lo + cl_hi) / 2.0, 1),
        "claude_cu_range_s": spec["claude_wall_range_s"],
        "claude_cu_turns": spec["claude_turns_range"],
        "codex_cu_mid_s": round((cx_lo + cx_hi) / 2.0, 1),
        "codex_cu_range_s": spec["codex_wall_range_s"],
        "codex_cu_turns": spec["codex_turns_range"],
    }


def geomean(values):
    """Geometric mean of positive numbers; returns None if empty or any value <= 0."""
    vals = [float(v) for v in values if v is not None]
    if not vals or any(v <= 0 for v in vals):
        return None
    return math.exp(sum(math.log(v) for v in vals) / len(vals))


def arena_violations(report):
    """Returns a list of non-intrusion violations from an arena_watch.py JSON report (empty = clean)."""
    if not report:
        return []
    bad = []
    if report.get("focus_steal_count", 0) > 0:
        bad.append(f"focus_steal_count={report['focus_steal_count']} ({report.get('focus_steal_ms', 0):.0f} ms)")
    if report.get("cursor_hijack_pt", 0) > 2.0:
        bad.append(f"cursor_hijack_pt={report['cursor_hijack_pt']:.1f}")
    if report.get("clipboard_clobber") and not report.get("clipboard_restored", False):
        bad.append("clipboard_clobber=true")
    return bad
