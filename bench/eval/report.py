#!/usr/bin/env python3
"""Aggregate the evaluation fixtures' records (eval.jsonl, written by `RCU_EVAL_OUT=bench/eval swift test
--filter /evaluation`) into evaluation-set.md: verified completion, elapsed distribution, attempted requests and cost."""
import collections
import json
import os

here = os.path.dirname(os.path.abspath(__file__))
rows = [json.loads(l) for l in open(os.path.join(here, "eval.jsonl"))]
groups = collections.OrderedDict()
for r in rows:
    groups.setdefault((r["scenario"], r["condition"]), []).append(r)
lines = ["# Evaluation set", "",
         "Declared fixtures run by `RCU_EVAL_OUT=bench/eval swift test --filter /evaluation` (stubbed providers and a "
         "simulated desktop: elapsed times compare policies and code paths, not live providers). A sample meets its "
         "expectation only when the declared outcome holds. Cost counts provider-reported cost only; requests without one "
         "are listed as unknown, never as free.", "",
         "| Scenario | Condition | Expected | Samples | Met | Elapsed p50 ms | Elapsed max ms | Requests/sample | Known cost | Unknown-cost requests |",
         "|---|---|---|---:|---:|---:|---:|---:|---:|---:|"]
for (scenario, condition), rs in groups.items():
    el = sorted(r["elapsedMs"] for r in rs)
    known = [r["knownCost"] for r in rs if r["knownCost"] is not None]
    lines.append(f"| {scenario} | {condition} | {rs[0]['expected']} | {len(rs)} | {sum(r['met'] for r in rs)}/{len(rs)} | "
                 f"{el[len(el) // 2]:.0f} | {el[-1]:.0f} | {sum(r['requests'] for r in rs) / len(rs):.1f} | "
                 + (f"${sum(known):.5f}" if known else "—") + f" | {sum(r['unknownCostRequests'] for r in rs)} |")
total = len(rows)
lines += ["", f"Overall: {sum(r['met'] for r in rows)}/{total} samples met their declared outcome."]
open(os.path.join(here, "evaluation-set.md"), "w").write("\n".join(lines) + "\n")
print("\n".join(lines))
