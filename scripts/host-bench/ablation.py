#!/usr/bin/env python3
"""4-way Visual Pilot ablation evaluator (master plan §7.3).

Evaluates the four required arms before promoting `RCU_PILOT_MODE=auto_cold_visual`:
  1. `do`
  2. `do_sse_adaptive`
  3. `stateful_text_pilot`
  4. `stateful_multimodal_pilot`

Promotion gate (all must hold):
  - All 4 arms present with non-empty, finite, valid measurements (attempts, wall time > 0, and latency samples)
  - Net throughput ratio (`stateful_multimodal_pilot` / `do`, incl. H+R+C wall time) >= 5.0x
  - Verified success rate >= baseline `do`
  - Observation-to-admitted-plan latency p50 <= 800 ms and p95 <= 1800 ms

Usage:
  python3 -I scripts/host-bench/ablation.py --input results.json [--out-json out.json] [--out-md out.md]
  python3 -I scripts/host-bench/ablation.py --selftest
"""
import argparse
import json
import math
import sys

REQUIRED_ARMS = (
    "do",
    "do_sse_adaptive",
    "stateful_text_pilot",
    "stateful_multimodal_pilot",
)

MIN_SPEEDUP_RATIO = 5.0
MAX_P50_MS = 800.0
MAX_P95_MS = 1800.0


def _finite_float(value):
    if value is None or isinstance(value, bool):
        return None
    try:
        f = float(value)
    except (TypeError, ValueError):
        return None
    return f if math.isfinite(f) else None


def percentile(values, p):
    if not values:
        return None
    xs = sorted(float(v) for v in values)
    if len(xs) == 1:
        return xs[0]
    k = (len(xs) - 1) * (p / 100.0)
    lo = int(math.floor(k))
    hi = int(math.ceil(k))
    if lo == hi:
        return xs[lo]
    return xs[lo] + (xs[hi] - xs[lo]) * (k - lo)


def summarize_arm(entry):
    """Normalizes either pre-aggregated metrics or raw per-attempt records for one arm."""
    arm = entry["arm"]
    errors = []
    if "attempts" in entry:
        attempts = entry["attempts"]
        if not isinstance(attempts, list) or len(attempts) == 0:
            errors.append(f"arm '{arm}' has no attempts")
            attempts = []
        valid_attempts = 0
        passed = 0
        wall_s = 0.0
        latencies = []
        for idx, a in enumerate(attempts):
            if not isinstance(a, dict):
                errors.append(f"arm '{arm}' attempt {idx} is not an object")
                continue
            w = _finite_float(a.get("total_wall_s"))
            if w is None or w <= 0.0:
                errors.append(f"arm '{arm}' attempt {idx} has missing or non-positive total_wall_s")
                continue
            if not isinstance(a.get("verified"), bool):
                errors.append(f"arm '{arm}' attempt {idx} has missing boolean verified field")
                continue
            raw_lats = a.get("admit_latencies_ms")
            attempt_lat_count = 0
            if isinstance(raw_lats, list):
                for lv in raw_lats:
                    lf = _finite_float(lv)
                    if lf is None or lf < 0.0:
                        errors.append(f"arm '{arm}' attempt {idx} has invalid latency sample")
                    else:
                        latencies.append(lf)
                        attempt_lat_count += 1
            elif raw_lats is not None:
                errors.append(f"arm '{arm}' attempt {idx} admit_latencies_ms is not a list")
            if a["verified"] and attempt_lat_count == 0:
                errors.append(f"arm '{arm}' attempt {idx} is verified but has no admit_latencies_ms samples")
            valid_attempts += 1
            wall_s += w
            if a["verified"]:
                passed += 1
        if valid_attempts == 0:
            tph = None
            rate = None
        else:
            tph = (passed / wall_s * 3600.0) if wall_s > 0.0 else None
            rate = passed / valid_attempts
        if not latencies:
            errors.append(f"arm '{arm}' has no admit_latencies_ms samples")
        p50 = percentile(latencies, 50)
        p95 = percentile(latencies, 95)
    else:
        tph = _finite_float(entry.get("tasks_per_hour"))
        rate = _finite_float(entry.get("verified_success_rate"))
        p50 = _finite_float(entry.get("p50_admit_latency_ms"))
        p95 = _finite_float(entry.get("p95_admit_latency_ms"))
        if tph is None or tph < 0.0:
            errors.append(f"arm '{arm}' has missing or invalid tasks_per_hour")
        if rate is None or rate < 0.0 or rate > 1.0:
            errors.append(f"arm '{arm}' has missing or invalid verified_success_rate")
        if p50 is None or p50 < 0.0:
            errors.append(f"arm '{arm}' has missing or invalid p50_admit_latency_ms")
        if p95 is None or p95 < 0.0:
            errors.append(f"arm '{arm}' has missing or invalid p95_admit_latency_ms")
        if p50 is not None and p95 is not None and p50 > p95:
            errors.append(f"arm '{arm}' has inverted percentiles (p50={p50} > p95={p95})")
        valid_attempts = entry.get("attempt_count")
        if valid_attempts is not None and (not isinstance(valid_attempts, int) or valid_attempts <= 0):
            errors.append(f"arm '{arm}' has invalid attempt_count")

    return {
        "arm": arm,
        "tasks_per_hour": round(tph, 3) if tph is not None else None,
        "verified_success_rate": round(rate, 6) if rate is not None else None,
        "p50_admit_latency_ms": round(p50, 2) if p50 is not None else None,
        "p95_admit_latency_ms": round(p95, 2) if p95 is not None else None,
        "valid": len(errors) == 0,
        "errors": errors,
        "_raw": {"tph": tph, "rate": rate, "p50": p50, "p95": p95},
    }


def _public_arm(summary):
    return {k: v for k, v in summary.items() if k != "_raw"}


def evaluate(raw_arms):
    by_arm = {}
    reasons = []
    for entry in raw_arms:
        s = summarize_arm(entry)
        if s["arm"] in by_arm:
            reasons.append(f"duplicate ablation arm '{s['arm']}'")
            continue
        by_arm[s["arm"]] = s

    for req in REQUIRED_ARMS:
        if req not in by_arm:
            reasons.append(f"missing ablation arm '{req}'")
        elif by_arm[req]["errors"]:
            reasons.extend(by_arm[req]["errors"])

    base = by_arm.get("do")
    cand = by_arm.get("stateful_multimodal_pilot")
    if not base or not cand:
        return {
            "promote": False,
            "speedup_ratio": 0.0,
            "reasons": reasons,
            "arms": [_public_arm(v) for v in by_arm.values()],
        }

    br = base["_raw"]
    cr = cand["_raw"]
    if br["tph"] is not None and br["tph"] > 0.0 and cr["tph"] is not None:
        ratio = cr["tph"] / br["tph"]
        if ratio < MIN_SPEEDUP_RATIO:
            reasons.append(f"net throughput ratio {ratio:.4f}x < {MIN_SPEEDUP_RATIO:.1f}x")
    else:
        ratio = 0.0
        reasons.append("cannot compute net throughput ratio from missing/zero baseline or candidate throughput")

    if br["rate"] is not None and cr["rate"] is not None and cr["rate"] < br["rate"]:
        reasons.append(f"verified success {cr['rate']:.4f} < baseline {br['rate']:.4f}")
    if cr["p50"] is not None and cr["p50"] > MAX_P50_MS:
        reasons.append(f"p50 latency {cr['p50']:.2f} ms > {MAX_P50_MS:.0f} ms")
    if cr["p95"] is not None and cr["p95"] > MAX_P95_MS:
        reasons.append(f"p95 latency {cr['p95']:.2f} ms > {MAX_P95_MS:.0f} ms")

    return {
        "promote": len(reasons) == 0,
        "speedup_ratio": round(ratio, 3),
        "reasons": reasons,
        "arms": [_public_arm(by_arm[k]) for k in REQUIRED_ARMS if k in by_arm],
    }


def _fmt(val, suffix="", fmt=".2f"):
    if val is None:
        return "n/a"
    return f"{val:{fmt}}{suffix}"


def render_markdown(verdict):
    lines = [
        "# 4-Way Visual Pilot Ablation",
        "",
        f"**Verdict:** {'PROMOTE (`auto_cold_visual` eligible)' if verdict['promote'] else 'DO NOT PROMOTE (keep explicit opt-in)'}",
        f"**Net throughput ratio (`stateful_multimodal_pilot` / `do`):** {verdict['speedup_ratio']:.2f}x",
        "",
        "| Arm | Verified tasks/hr | Success rate | p50 admit (ms) | p95 admit (ms) |",
        "|---|---:|---:|---:|---:|",
    ]
    for a in verdict["arms"]:
        rate_str = _fmt(a["verified_success_rate"] * 100.0 if a["verified_success_rate"] is not None else None, "%", ".1f")
        lines.append(
            f"| `{a['arm']}` | {_fmt(a['tasks_per_hour'])} | {rate_str} "
            f"| {_fmt(a['p50_admit_latency_ms'], '', '.0f')} | {_fmt(a['p95_admit_latency_ms'], '', '.0f')} |"
        )
    if verdict["reasons"]:
        lines.append("")
        lines.append("## Blocking reasons")
        for r in verdict["reasons"]:
            lines.append(f"- {r}")
    return "\n".join(lines) + "\n"


def selftest():
    assert percentile([], 50) is None
    passing = evaluate([
        {"arm": "do", "tasks_per_hour": 10.0, "verified_success_rate": 0.80, "p50_admit_latency_ms": 2200, "p95_admit_latency_ms": 4000},
        {"arm": "do_sse_adaptive", "tasks_per_hour": 14.0, "verified_success_rate": 0.80, "p50_admit_latency_ms": 1800, "p95_admit_latency_ms": 3200},
        {"arm": "stateful_text_pilot", "tasks_per_hour": 32.0, "verified_success_rate": 0.75, "p50_admit_latency_ms": 600, "p95_admit_latency_ms": 1400},
        {"arm": "stateful_multimodal_pilot", "tasks_per_hour": 55.0, "verified_success_rate": 0.85, "p50_admit_latency_ms": 520, "p95_admit_latency_ms": 1250},
    ])
    assert passing["promote"] is True, passing
    assert passing["speedup_ratio"] == 5.5

    slow = evaluate([
        {"arm": "do", "tasks_per_hour": 10.0, "verified_success_rate": 0.80, "p50_admit_latency_ms": 2000, "p95_admit_latency_ms": 3500},
        {"arm": "do_sse_adaptive", "tasks_per_hour": 12.0, "verified_success_rate": 0.80, "p50_admit_latency_ms": 1700, "p95_admit_latency_ms": 3000},
        {"arm": "stateful_text_pilot", "tasks_per_hour": 25.0, "verified_success_rate": 0.70, "p50_admit_latency_ms": 700, "p95_admit_latency_ms": 1500},
        {"arm": "stateful_multimodal_pilot", "tasks_per_hour": 60.0, "verified_success_rate": 0.85, "p50_admit_latency_ms": 900, "p95_admit_latency_ms": 1900},
    ])
    assert slow["promote"] is False and len(slow["reasons"]) == 2, slow

    missing = evaluate([
        {"arm": "do", "tasks_per_hour": 10.0, "verified_success_rate": 0.80, "p50_admit_latency_ms": 2000, "p95_admit_latency_ms": 3500},
        {"arm": "stateful_multimodal_pilot", "tasks_per_hour": 80.0, "verified_success_rate": 0.90, "p50_admit_latency_ms": 400, "p95_admit_latency_ms": 900},
    ])
    assert missing["promote"] is False and len(missing["reasons"]) == 2, missing

    # Regression (P2-19): empty intermediate arms and missing latency samples must be rejected.
    hollow = evaluate([
        {"arm": "do", "attempts": [{"verified": True, "total_wall_s": 60.0, "admit_latencies_ms": [2000]}]},
        {"arm": "do_sse_adaptive", "attempts": []},
        {"arm": "stateful_text_pilot", "attempts": []},
        {"arm": "stateful_multimodal_pilot", "attempts": [{"verified": True, "total_wall_s": 10.0, "admit_latencies_ms": []}]},
    ])
    assert hollow["promote"] is False, hollow
    assert any("no attempts" in r for r in hollow["reasons"]), hollow
    assert any("no admit_latencies_ms" in r for r in hollow["reasons"]), hollow
    assert "n/a" in render_markdown(hollow)

    # Regression (P2-19): non-finite latency and rounding-boundary rejection.
    bad_round = evaluate([
        {"arm": "do", "tasks_per_hour": 10.0, "verified_success_rate": 0.80, "p50_admit_latency_ms": 2000, "p95_admit_latency_ms": 3500},
        {"arm": "do_sse_adaptive", "tasks_per_hour": 12.0, "verified_success_rate": 0.80, "p50_admit_latency_ms": 1700, "p95_admit_latency_ms": 3000},
        {"arm": "stateful_text_pilot", "tasks_per_hour": 25.0, "verified_success_rate": 0.80, "p50_admit_latency_ms": 700, "p95_admit_latency_ms": 1500},
        {"arm": "stateful_multimodal_pilot", "tasks_per_hour": 50.0, "verified_success_rate": 0.80, "p50_admit_latency_ms": 800.004, "p95_admit_latency_ms": 1200},
    ])
    assert bad_round["promote"] is False, bad_round

    from_attempts = summarize_arm({
        "arm": "stateful_multimodal_pilot",
        "attempts": [
            {"verified": True, "total_wall_s": 60.0, "admit_latencies_ms": [400, 600]},
            {"verified": True, "total_wall_s": 60.0, "admit_latencies_ms": [800, 1000]},
        ],
    })
    assert from_attempts["tasks_per_hour"] == 60.0, from_attempts
    assert from_attempts["verified_success_rate"] == 1.0
    assert from_attempts["p50_admit_latency_ms"] == 700.0
    assert "PROMOTE" in render_markdown(passing)

    # Regressions (R2-41): partial latency coverage, inverted percentiles, and duplicate arms.
    partial_lat = summarize_arm({
        "arm": "stateful_multimodal_pilot",
        "attempts": [
            {"verified": True, "total_wall_s": 10.0, "admit_latencies_ms": [200]},
            {"verified": True, "total_wall_s": 10.0, "admit_latencies_ms": []},
        ],
    })
    assert not partial_lat["valid"], partial_lat
    inverted = evaluate([
        {"arm": "do", "tasks_per_hour": 10.0, "verified_success_rate": 0.80, "p50_admit_latency_ms": 2000, "p95_admit_latency_ms": 3500},
        {"arm": "do_sse_adaptive", "tasks_per_hour": 12.0, "verified_success_rate": 0.80, "p50_admit_latency_ms": 1700, "p95_admit_latency_ms": 3000},
        {"arm": "stateful_text_pilot", "tasks_per_hour": 25.0, "verified_success_rate": 0.80, "p50_admit_latency_ms": 700, "p95_admit_latency_ms": 1500},
        {"arm": "stateful_multimodal_pilot", "tasks_per_hour": 60.0, "verified_success_rate": 0.90, "p50_admit_latency_ms": 500, "p95_admit_latency_ms": 1},
    ])
    assert inverted["promote"] is False and any("inverted" in r for r in inverted["reasons"]), inverted
    dup = evaluate([
        {"arm": "do", "tasks_per_hour": 10.0, "verified_success_rate": 0.80, "p50_admit_latency_ms": 2000, "p95_admit_latency_ms": 3500},
        {"arm": "do", "tasks_per_hour": 10.0, "verified_success_rate": 0.80, "p50_admit_latency_ms": 2000, "p95_admit_latency_ms": 3500},
        {"arm": "do_sse_adaptive", "tasks_per_hour": 12.0, "verified_success_rate": 0.80, "p50_admit_latency_ms": 1700, "p95_admit_latency_ms": 3000},
        {"arm": "stateful_text_pilot", "tasks_per_hour": 25.0, "verified_success_rate": 0.80, "p50_admit_latency_ms": 700, "p95_admit_latency_ms": 1500},
        {"arm": "stateful_multimodal_pilot", "tasks_per_hour": 60.0, "verified_success_rate": 0.90, "p50_admit_latency_ms": 400, "p95_admit_latency_ms": 900},
    ])
    assert dup["promote"] is False and any("duplicate" in r for r in dup["reasons"]), dup
    print("ablation selftest PASS")


def main():
    parser = argparse.ArgumentParser(description="Evaluate 4-way visual pilot ablation.")
    parser.add_argument("--input", help="Path to JSON file containing a list of arm records (or {'arms': [...]}).")
    parser.add_argument("--out-json", help="Optional output JSON path.")
    parser.add_argument("--out-md", help="Optional output Markdown path.")
    parser.add_argument("--selftest", action="store_true", help="Run built-in self-test.")
    args = parser.parse_args()

    if args.selftest:
        selftest()
        return 0
    if not args.input:
        parser.error("--input is required unless --selftest is given")

    with open(args.input, "r", encoding="utf-8") as fh:
        data = json.load(fh)
    arms = data["arms"] if isinstance(data, dict) else data
    verdict = evaluate(arms)
    if args.out_json:
        with open(args.out_json, "w", encoding="utf-8") as fh:
            json.dump(verdict, fh, indent=2)
    if args.out_md:
        with open(args.out_md, "w", encoding="utf-8") as fh:
            fh.write(render_markdown(verdict))
    print(render_markdown(verdict), end="")
    return 0


if __name__ == "__main__":
    sys.exit(main())
