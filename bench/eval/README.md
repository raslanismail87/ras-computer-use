# Evaluation tools

## Evaluation set (stubbed providers)

Declared fixtures in `Tests/RCUModelsTests/EvaluationSetTests.swift` (planning) and
`Tests/RCUCoreTests/EvaluationSetTests.swift` (execution) run each scenario three times. Each fixture declares its
expected outcome. They run as part of the normal test suite. Set `RCU_EVAL_OUT` to also record what they measured:

```bash
rm -f bench/eval/eval.jsonl
```

```bash
RCU_EVAL_OUT=$PWD/bench/eval swift test --filter "/evaluation"
```

```bash
python3 -I bench/eval/report.py
```

`report.py` writes `evaluation-set.md` with these columns for each scenario and condition:

- samples that met their declared outcome;
- elapsed p50 and maximum;
- requests per sample;
- provider-reported cost, and the number of requests whose cost is unknown.

Scenarios:

| Scenario | Covers |
|---|---|
| Incomplete plan | Rejection with one re-ask. |
| Primary outage | HTTP 401, then the next round with the key held off. |
| Slow primary | Both routing policies. |
| Skill replay | Deterministic replay. |
| Visual uncertainty | Accepted, confirmed yes, confirmed no, rejected. |

Providers and the desktop are stubbed, so elapsed times compare policies and code paths, not live providers. The dogfood
tasks (`bench/dogfood`) are the live counterpart.

## Routing simulation (your model log)

`routing_sim.py` compares Mercury planning policies by resampling the request attempts recorded in your local model log
(`~/Library/Logs/ras-computer-use/models.jsonl`, or `$RCU_LOG_DIR/models.jsonl`). It changes one variable at a time:

- the number of parallel drafts;
- when the direct Inception route joins a round;
- which provider goes first.

```bash
python3 -I bench/eval/routing_sim.py --rounds 20000 --out bench/eval
```

```bash
python3 -I bench/eval/routing_sim.py --days 2026-10-13,2026-10-14
```

The second form limits the samples to the given days. The script writes `routing-comparison.md` and `.json`. It assumes
draft quality is equal across providers (the same model). It draws attempts independently, so it does not model bursts of
provider slowness.

The planner's defaults came from this simulation:

- three parallel drafts;
- the direct route joining at the first hedge (3.5 s).
