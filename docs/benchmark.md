# Testing computer use

## Does the window receive the right input?

The live benchmark moves the system pointer and brings its own windows forward. Use an idle
test desktop. Stop by taking over. Build the release products and check permissions first.

```sh
swift build -c release
.build/release/rcu doctor
.build/release/rcu-bench run --mode live --seeds 1,2,3
```

The default run supplies known coordinates to the `use` tool. A separate AppKit window
records the pointer events it receives. A drag must pick up the handle and release it
within tolerance. Each region needs exactly one press and release inside it. Missing
releases, extra clicks and wrong buttons fail the trial. A refused call is recorded
before the run stops. The runner also checks for input between trials.

## Can it find the right control?

```sh
.build/release/rcu-bench run --tasks find --seeds 1,2,3
```

The window draws three toolbar labels beside a native button with a similar name.
The runner asks `find` for one label and clicks it by name only if there is exactly
one numbered match. It supplies no coordinates. A missing or ambiguous match fails
without a click. Both the press and release must land on the requested item. This
measures discovery through the tool’s control list, without a model choosing a target.

Results default to `~/Library/Logs/ras-computer-use/bench/` under a timestamp. Use `--out`
for a fresh directory, `--rcu` for another executable, `--tasks drag` or `--levels 1`
to narrow a run. Each line in `results.jsonl` includes the event-log path and timings for
completed calls. Add `metrics.acquireMs`, `metrics.findMs` for search trials and
`metrics.actionMs` within each trial before taking the median. Keep failures in the
results and report `metrics.matches` separately from actual hits. `wallMs` also includes
the harness’s quiet period. An existing results file is never overwritten.
`list`, `surface`, `dump` and `score` support manual investigation including the moving-dot
fixture. The live runner supports drag, regions and find.

## Can it follow a delayed sheet?

```sh
scripts/check-transitions --rcu .build/release/rcu
```

This live check creates a disposable AppKit window. It checks refusal after a click
that leaves an old field focused, verified multilingual typing, a wait that expires,
a click within a retained close-up and a sheet that appears about 400 ms after its
trigger. The window independently tracks contents and click counts.

## Does it let go?

```sh
scripts/check-handover
```

This opt-in check uses a Swift helper and a fresh task window. When the monitored engine
process sends its first drag event, the helper posts a movement three points away from
a different source. It times observed movement to engine button release, checks that the
previous frame is unusable, asks for a fresh observation in the same session, and counts
contacts received by the window. It fails on an
intervening engine movement, an extra click, a missing release or more than 16.7 ms.
That threshold is one 60 Hz frame. Real devices, system load and tap scheduling can add latency.

## Across toolkits

The host-driven suite measures how a model works on actual apps. Tasks use synthetic inputs,
local files and a local test form. Use an idle test account. The run can open apps and change
their preferences temporarily. Full calls and pictures stay in the private run directory.
Keep them out of source control and reports.

### Prepare one attempt per task

Before changing the engine, keep the current release executable with the computer-use skill
shipped with it. For each comparison, use the same test data, seed, language, host model,
call limit and preflight steps. Alternate the order of the builds across pairs. Create a fresh
directory for each build and repetition. Each task can run once in that directory.

```sh
cd scripts/host-bench
python3 -I hostbench.py tasks
RUN=../../bench/host/before-01
python3 -I hostbench.py prepare --run "$RUN" --suite rcu3 --seed 1
python3 -I hostbench.py serve --run "$RUN" --rcu "$BASELINE_RCU" --skill "$BASELINE_SKILL"
```

Set `BASELINE_RCU` and `BASELINE_SKILL` to the saved executable and matching skill file.
For the current checkout, build the release version and omit both flags. The run records
both file identities. Use `--tasks` with comma-separated IDs from `tasks` to select other
workloads. The bridge keeps one server open per run. Use `numbers-formulas` for a
native spreadsheet trial. Its verifier reads the exported XLSX formulas and cached
values after a quantity change. For creative work, `krita-layers`, `krita-draw` and
`blender-keys` check artwork, stroke continuity and saved editable keyframes.
The local form accepts submissions only while its attempt is active.

### Drive one task

Leave the bridge running. Use a second shell in the same directory. Check readiness before
issuing the first task. Use `preflight --launch` for tasks that need an isolated app profile.
Skip a task if the profile is unavailable. Leave unrelated user windows alone.

```sh
RUN=../../bench/host/before-01
python3 -I hostbench.py preflight --run "$RUN" --launch
python3 -I hostbench.py workflow-args --run "$RUN" --skip-unready
```

Each `workflow-args` call issues one task. Optionally select it with `--task ID`. Save the
returned JSON in the private run directory and pass it once to `workflow.js` in a compatible
workflow runner. Save the returned array to the path in `results`. The bridge checks the
issued tag and call limit. A repeated workflow must use a fresh run.

Without a workflow runner, give a fresh host session the same instructions and task from
`workflow.js` and the generated JSON. The host reads `doc`, follows the task goal and
allowances, and calls only the bridge, one call at a time. Set `TAG` to `tasks[0].tag`,
`SOCK` to `sock` and `APP` to the intended app name in the issued task. When the goal specifies a
process ID, use that ID as `APP` on every acquisition. The bridge checks that the
isolated profile still belongs to that process.

```sh
CU_TAG="$TAG" python3 -I cu.py "$SOCK" use "{\"app\":\"$APP\"}"
```

Read the returned picture. Continue with the current frame and ordinary `use` arguments.
Keep the same tag throughout. Save a JSON array with one record containing `task`, `tag`,
`model`, the measured `agent_ms` if available, and `result` following the workflow schema.
Use this same host route for both versions.

### Verify and report

Run verification immediately after the host finishes. The first verification closes the
attempt and preserves its verdict. Request the next task only after verification and only
while the desktop remains available. The benchmark harness closes an interrupted run
to keep its results separate. The bridge rejects further input in that run after
takeover or monitor loss. Stop the bridge and retain the evidence. The model and
harness can start a fresh run when the desktop is idle and the monitor is healthy.

```sh
python3 -I hostbench.py verify --run "$RUN"
python3 -I hostbench.py report --run "$RUN"
```

The report separates tool round trips (`RPC s`), time in the host session (`Agent s`) and
elapsed time from task issuance through verification, including any operator delay. It keeps
the host's claim, independent output verdict and outcome separate. Retain refusals, incorrect
claims, blocked tasks and unavailable apps. Compare times for matched, successful attempts.

At the end, stop the bridge and restore any settings on the dedicated test account.
Close test apps before restoring their settings.

```sh
python3 -I hostbench.py stop --run "$RUN"
python3 -I hostbench.py restore-settings --run "$RUN"
```

From the repository root, run `python3 -I scripts/host-bench/runner_selftest.py` for the
synthetic bridge and run lifecycle. Run `python3 -I scripts/host-bench/selftest.py` after
editing any verifier. Neither test establishes that a model can complete a live task.
See [measurements](live.md) for the development results.

## Offline motion survey

Run `scripts/check-motion` on the current checkout or pass another checkout as its
argument. It compiles the corresponding motion planner in a temporary directory.
Four fixed paths, three durations and three display rates give 36 cases. The survey
reports the nearest planned sample for each supplied bend, the largest adjacent gap
per path and sample counts. It posts no events and makes no claim about delivered ink.

## Pointer Lab

After `swift build -c release`, use a fresh log and an idle test Mac. The wrapper
packages the receiver in a temporary local app that a driver can address by the printed
path or by `dev.ras-computer-use.pointer-lab`. The app and its scoring model have no
dependency on the Mac input engine.

```sh
scripts/pointer-lab --seed 41 --record "$RUN/trial.jsonl"
.build/release/rcu-bench summary "$RUN/trial.jsonl"
```

Set `RUN` to a private, existing directory. Leave the first command running while
the assigned driver works in the window. Close the window after the attempt and run
the second command. It recomputes results from the recorded inputs without posting them.
Use `--preview "$RUN/board.png"` in place of `--record` for an offscreen layout check.
Add `--expanded` to preview changed state. Preview outcomes are illustrative.

The receiver checks these interactions.

- Drag to the named button and to the green cross. Each destination shifts only after
  pickup. A decoy stays behind. The receiver checks the last real drag and release.
- Hold near the bottom of the inner list until the requested row appears, then drop on it.
- Scroll the other list and select the requested row. Movement in the surrounding pane fails.
- Visit the numbered points in order in one contact. Gaps above 18 points fail this trial.
- Hover until the submenu opens and enter it without activating a neighboring row.
- Press and release on a 10-point square beside distractors.

Use `--hazard` in a separate trial for a disappearing button, duplicate symbols and
duplicate text. Inspect the stopped receipt and event log together. A stop alone cannot
prove where the object landed. Do not mix these trials into positive completion rates.
Unfinished panels and missed releases must stay in the report.

For a matched comparison, save the baseline executable and skill before editing the engine.
Use a pilot seed, then three unseen seeds for all three entries. Rotate the baseline, candidate
and OpenAI Computer order. Start a fresh board for each trial, match the host model, time
budget, window, display and language, and give the driver only the visible goal.
Withhold future positions and event logs. Require the physical gesture for these trials.
Use ordinary native UI shortcuts where helpful in the separate file-based tasks.
Report agent time and calls separately from the receiver's contact duration. Only compare
elapsed times on matched successes. Record a takeover as an interrupted trial.
Leave scheduling a fresh trial to the harness. Keep the hidden layout private.

## OpenAI Computer as the host benchmark driver

Use a separate run. The native Computer interface in Codex is independent of the project's
MCP server named `computer`. Never point both entries at that server.

```sh
cd scripts/host-bench
python3 -I hostbench.py prepare --driver computer-use@openai-bundled --run "$RUN" \
  --tasks krita-draw,krita-layers,blender-keys,web-advanced,preview-menu --seed 1
python3 -I hostbench.py external --run "$RUN" --task web-advanced
```

Use a new empty run directory. The second command issues one tagged goal. It serves the
local form until verification for a web task. For tasks requiring a dedicated app profile,
use `--launch` and confirm that the matching instance remains available. Leave other
documents and windows alone. Run each attempt using only the assigned plugin's native
Mac controls. Start from the same data and clean task context as the other entries.
The OpenAI entry does not run an RCU bridge.

Save the host's result array to `$RUN/results/<task>.json` using the existing workflow
fields. Add a `trace` object to the item alongside `result`, with the issued `tag`,
`driver` set to `computer-use@openai-bundled`, a Boolean `takeover`, and `events` from
the host's actual activity record. Each event contains only `method`, `start_ms`,
`end_ms` (Unix milliseconds) and Boolean `ok`. Include observation calls. Never invent
events or reconstruct timings from an outcome. This metadata establishes the recorded
route and timing, but cannot independently attest which tool the host ran. A successful
input record and the same fresh output checks as RCU are both required.

Verify the issued task immediately and report as in the other runs. Keep incomplete
traces, missing capabilities and blocked applications separate. One pass on each of
the five tasks per driver gives 15 attempts. Repeat matched attempts before claiming
a consistent advantage. Stop on any takeover, restore temporary settings and keep
all evidence in the private run directory.
