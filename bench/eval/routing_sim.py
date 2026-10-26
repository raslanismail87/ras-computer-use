#!/usr/bin/env python3
"""Compare Mercury planning policies by resampling the latencies and outcomes recorded in the model log.

Each planning round is simulated from measured request attempts (latency and whether a draft came back): OpenRouter
attempts ("plan", "plan.hedge", "replan", "replan.hedge") and direct Inception attempts ("*.inception"). Draft quality is
assumed equal across providers (the same model); attempts are drawn independently, which ignores bursts of provider
slowness, so tails are if anything understated for policies that wait on one provider.

Usage: routing_sim.py [--days 2026-10-13,2026-10-14] [--rounds 20000] [--out bench/eval]
"""
import argparse
import json
import os
import random

DEADLINE = 21.0      # MercuryPlanner deadline per request (s)
HEDGE = 3.5          # MercuryPlanner.hedgeAfterMs
MAX_HEDGES = 3
GRACE_MIN, GRACE_SHARE = 0.4, 0.3


def load(days):
    rows = [json.loads(l) for l in open(os.path.join(os.path.expanduser(os.environ.get("RCU_LOG_DIR", "~/Library/Logs/ras-computer-use")), "models.jsonl"))]
    orr, inc, cost = [], [], []
    for r in rows:
        purpose = r.get("purpose") or ""
        if not purpose.startswith(("plan", "replan")) or (days and r["ts"][:10] not in days):
            continue
        if r.get("outcome") == "http 401" or "429" in (r.get("outcome") or ""):
            continue  # a rejected key or a rate limit is no latency sample
        sample = (min(r.get("latencyMs", 0) / 1000, DEADLINE), r.get("outcome") == "ok")
        if "inception" in purpose:
            inc.append(sample)
        elif r.get("model") == "inception/mercury-2.5":
            orr.append(sample)
            if r.get("outcome") == "ok" and r.get("cost") is not None:
                cost.append(r["cost"])
    return orr, inc, (sum(cost) / len(cost) if cost else None)


def first_valid(attempts):
    """attempts: list of (start, latency, ok). Returns (time of first valid draft or None, end of last attempt)."""
    valid = [s + l for s, l, ok in attempts if ok and s + l <= s + DEADLINE]
    return (min(valid) if valid else None), max(s + l for s, l, _ in attempts)


def round_or(orr, samples, inc=None, early_fallback=False, start=0.0):
    """One round on OpenRouter with hedges (and optionally an Inception draft joining at the first hedge)."""
    attempts = [(start, *random.choice(orr)) for _ in range(samples)]
    requests, t, hedges = samples, start + HEDGE, 0
    joined = False
    while True:
        fv, _ = first_valid(attempts)
        if fv is not None and fv <= t:
            break
        if hedges >= MAX_HEDGES and (not early_fallback or joined):
            break
        if early_fallback and not joined and inc:
            attempts.append((t, *random.choice(inc)))
            joined = True
        elif hedges < MAX_HEDGES:
            attempts.append((t, *random.choice(orr)))
            hedges += 1
        requests += 1
        t += HEDGE
    fv, last = first_valid(attempts)
    if fv is None:
        return None, last, requests
    grace = max(GRACE_MIN, GRACE_SHARE * (fv - start))
    return fv + min(grace, max(0, last - fv)), last, requests


def simulate(policy, orr, inc, rounds):
    times, reqs, or_reqs, fails = [], [], [], 0
    for _ in range(rounds):
        if policy == "current (3 drafts, fallback after failure)":
            t, last, n = round_or(orr, 3)
            ornum = n
            if t is None and inc:
                lat, ok = random.choice(inc)
                t, n = (last + lat) if ok else None, n + 1
        elif policy == "fewer drafts (1, fallback after failure)":
            t, last, n = round_or(orr, 1)
            ornum = n
            if t is None and inc:
                lat, ok = random.choice(inc)
                t, n = (last + lat) if ok else None, n + 1
        elif policy == "earlier bounded fallback (3 drafts, Inception joins at 3.5 s)":
            t, last, n = round_or(orr, 3, inc, early_fallback=True)
            ornum = n - 1 if n > 3 else n
        elif policy == "Inception first (1 draft, OpenRouter on failure)":
            lat, ok = random.choice(inc)
            ornum = 0
            if ok:
                t, n = lat, 1
            else:
                t, last, m = round_or(orr, 3, start=lat)
                n, ornum = m + 1, m
        if t is None:
            fails += 1
            t = 2 * DEADLINE
        times.append(t)
        reqs.append(n)
        or_reqs.append(ornum)
    times.sort()
    q = lambda p: times[min(len(times) - 1, int(p * len(times)))]
    return {"p50": q(0.5), "p90": q(0.9), "p99": q(0.99), "over10s": sum(t > 10 for t in times) / len(times),
            "failed": fails / rounds, "requests": sum(reqs) / rounds, "openrouterRequests": sum(or_reqs) / rounds}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--days", default="")
    ap.add_argument("--rounds", type=int, default=20000)
    ap.add_argument("--out", default=os.path.join(os.path.dirname(os.path.abspath(__file__))))
    a = ap.parse_args()
    random.seed(7)
    cohorts = {"all recorded days": set(), "overlap 13–14 Oct (both providers live)": {"2026-10-13", "2026-10-14"}}
    if a.days:
        cohorts = {"chosen days": set(a.days.split(","))}
    policies = ["current (3 drafts, fallback after failure)", "fewer drafts (1, fallback after failure)",
                "earlier bounded fallback (3 drafts, Inception joins at 3.5 s)", "Inception first (1 draft, OpenRouter on failure)"]
    report = {}
    lines = ["# Mercury routing comparison", "",
             "Resampled from the model log (`~/Library/Logs/ras-computer-use/models.jsonl`), %d rounds per policy. Draft "
             "quality is assumed equal across providers (same model); attempts are independent draws, so bursts of "
             "provider slowness are not modelled. OpenRouter cost per request is the recorded mean; direct Inception "
             "reports no cost (unknown, not zero)." % a.rounds, ""]
    for name, days in cohorts.items():
        orr, inc, cost = load(days)
        lines += [f"## {name}", "",
                  f"Samples: OpenRouter {len(orr)} attempts ({sum(ok for _, ok in orr)} drafts), Inception {len(inc)} attempts "
                  f"({sum(ok for _, ok in inc)} drafts). OpenRouter mean cost per answered request: "
                  + (f"${cost:.5f}" if cost else "unknown") + ".", "",
                  "| Policy | p50 s | p90 s | p99 s | rounds > 10 s | rounds failed | requests/round | known cost/round |",
                  "|---|---:|---:|---:|---:|---:|---:|---:|"]
        report[name] = {}
        for pol in policies:
            r = simulate(pol, orr, inc, a.rounds)
            report[name][pol] = r
            known = f"${r['openrouterRequests'] * cost:.5f} + Inception unknown" if cost else "unknown"
            lines.append(f"| {pol} | {r['p50']:.2f} | {r['p90']:.2f} | {r['p99']:.2f} | {r['over10s']:.1%} | {r['failed']:.1%} | "
                         f"{r['requests']:.2f} | {known} |")
        lines.append("")
    open(os.path.join(a.out, "routing-comparison.md"), "w").write("\n".join(lines) + "\n")
    json.dump(report, open(os.path.join(a.out, "routing-comparison.json"), "w"), indent=1)
    print("\n".join(lines))


if __name__ == "__main__":
    main()
