# Short-task suite (G1–G7)

Each task has one prompt that every arm receives verbatim, a reset that restores the starting state, and a verifier
that decides from files and app state alone (`Sources/rcu/Suite.swift`). The suite compares the plugin (one call per task)
with a host's built-in computer use (a screenshot-and-click loop).

Commands run from the repository root. The suite keeps its sandbox, records and reports under `bench/suite/`, all
git-ignored: recorded trials are local evidence, not part of the repository.

```bash
rcu bench suite list                 # prompts as the arms receive them
rcu bench suite reset G1             # starting state (sandbox under bench/suite/sandbox)
rcu bench suite verify G1            # PASS / FAIL with reasons
rcu bench suite solve G1             # a known-correct end state (verifier self-check, file-based tasks)
rcu bench suite record G1 --arm plugin --trial 1 --started <epoch> --turns <n> \
    --host-model <exact host> --host-effort <effort> --build <plugin sha256> --protocol interleaved-ABAB
rcu bench suite rescore G7           # derived evidence: old G7 artifacts judged by the current verifier
rcu bench compare --out bench/suite/report
```

| Task | App | Toolkit | Work |
|---|---|---|---|
| G1 | TextEdit | AppKit | new document, two lines, bold first line, save RTF |
| G2 | Finder | AppKit | create a folder, rename a file, move it |
| G3 | Calculator | AppKit | compute 1234 × 5678 − 91 and report it |
| G4 | Preview | AppKit | rotate a PNG clockwise and export JPEG |
| G5 | Krita | Qt | new 800×600 document, layers Sky and Ground, exact colour fill, save `.kra` |
| G6 | Excalidraw (Chrome web app) | Chromium | draw a rectangle labelled "Plan", export PNG; the verifier reads the text and checks the outline around it |
| G7 | Krita | Qt | reproduce a filled circle with brush strokes only, save `.kra` |

## Trial protocol

- One host session drives both arms with the same model and effort, interleaved ABAB per task.
- A trial starts with a shell timestamp (`python3 -c 'import time; print(time.time())'`) taken in its own tool call
  right before the first action, and ends with `rcu bench suite record`, which verifies and stores the record.
  Host thinking between calls is part of the measured time for both arms.
- Plugin arm: the host makes one plugin call per trial (`do` for G1–G5, `paint` for G7; through `rcu do` /
  `rcu paint run` with the same backend as the MCP tools) and may retry on failure, each retry counting as a turn.
- Built-in arm: the host uses Claude Code's built-in computer use (screenshot, click, type, key) with no plugin help.
- A trial that fails verification, or is abandoned after the cap (600 s), counts at the cap.
- `rcu bench compare` reports medians, per-task speedups, the geometric mean (target ≥ 5×) and the slowest task
  (floor ≥ 3×) as a numeric diagnostic, and a separate acceptance verdict against the suite manifest (below).
- G6 runs in Excalidraw installed as a Chrome web app (Chromium web content, like Electron). Its reset clears the canvas
  through the app's own menu. Claude Code's built-in tools cannot finish it: computer use is read-only in Chrome
  windows, and the browser pane drops Excalidraw's PNG export. G6 is therefore reported apart from the speedup (a tooling
  restriction, not a speed difference). Its reset needs Excalidraw installed as a Chrome app.

## Recording: immutable attempts and provenance

`rcu bench suite record` verifies the sandbox and stores **one new attempt** (schema 2):

- The attempt id (`--attempt-id`, default `<task>-<arm>-<UTC start>-<random>`) is the identity and the file name:
  `results/<arm>/<attempt id>.json`. `--trial` is only the operator's ordinal label. A record is written to a temporary
  file and hard-linked into place, so an existing record is never replaced; an id already used under `results/` or
  `history/` is refused and a retry needs a new id.
- Every requested recording is stored. Verifier issues give a failed attempt; a verifier that throws gives a failed
  attempt with `verifierError` and the measured `seconds`. Failures score at the cap.
- If the record cannot be written, the command prints `record NOT stored: …` with the measured result on stderr and
  exits 3. Nothing is reported as recorded unless the file exists.
- `provenance` holds `hostModel` (`--host-model` or `RCU_HOST_MODEL`), `hostEffort` (`--host-effort` or
  `RCU_HOST_EFFORT`), `build` (`--build` or `RCU_BUILD_ID`: the build under test, e.g. the installed plugin binary's
  SHA-256), `protocol` (`--protocol` or `RCU_PROTOCOL`), `recorderBuild` (SHA-256 of the recording binary),
  `promptHash` (SHA-256 of the exact prompt), `verifierVersion` (from the manifest), `resetAt` (the task's last
  `rcu bench suite reset`, from `sandbox/.resets/<task>.json`) and `artifacts` (path, SHA-256, size and the copy kept in
  `artifacts/<attempt id>/`). A fact that is not supplied is written as `null` and listed in `unknown`; there are no
  defaults.

### Older records

Schema 1 records (`<task>-<trial>.json`, with the host model inside `environment`) are read unchanged and never
rewritten. They load with every provenance fact unknown, so they can appear in numeric diagnostics but can never establish
an eligible acceptance.

## Suite manifest and acceptance

`SuiteManifest.shortTasks` (`Sources/RCUCore/Bench/SuiteManifest.swift`) declares the comparison: tasks G1–G7, arms
`plugin` and `builtin`, at least 3 trials per arm and task, a 600 s cap per task (failures and verified overruns score at
the cap whatever cap a record declared), a geometric mean ≥ 5× with every task ≥ 3×, protocol `interleaved-ABAB` (arms
alternate in start order) with one host model, one effort and one plugin build, and the current verifier version of
each task (`G7-v2`, all others `v1`). G6 is declared separately reported (the built-in tools cannot export it); it never
enters the speedup and its outcomes are listed on their own.

`rcu bench compare` prints and writes (`comparison.json`, `comparison.md`):

- **Acceptance** — `eligible-pass`, `eligible-fail` or `ineligible`, with explicit reasons: `missing-task`,
  `insufficient-trials`, `legacy-provenance`, `unknown-host`, `mixed-host`, `unknown-effort`, `mixed-effort`,
  `unknown-build`, `mixed-build`, `unknown-protocol`, `protocol-mismatch`, `not-interleaved`, `verifier-version`. Only
  an eligible result is an acceptance result.
- **Numeric diagnostic** — the generic arithmetic over all active speedup-task records (rescored verdicts applied),
  and the same numbers as recorded when rescoring changed any verdict.
- **Host-label cohorts** — the arithmetic repeated per host label (numeric only).
- G6 reported separately, verifier coverage per task, rescoring changes, disclosures (cap overrides, uneven
  rescoring), records outside the manifest, and every folder under `history/` (retired attempts kept as evidence) with
  its reason from `history-index.json` (a folder missing from the index is listed as undocumented).

## Rescoring and derived evidence

A verifier change bumps its version in the manifest; records judged by an older or unrecorded version count as stale
for acceptance until rescored. `rcu bench suite rescore G7` reads every G7 record under `results/` and `history/`,
finds artifacts (a schema 2 attempt's retained copy, or a sandbox file whose modification time falls inside exactly one
attempt's window), judges them with the current verifier and writes `derived/g7-rescore-v2/rescore.json` and
`rescore.md` (refusing to overwrite). Every original attempt gets an entry: `rescored`, `unavailable` (no attributable
artifact) or `unverifiable` (unreadable). Records are never modified; `rcu bench compare` applies rescored verdicts and
shows the as-recorded numbers beside them.

G7-v2 keeps the blue-mask IoU (≥ 0.95) and exact-colour (≥ 90%) checks and adds two independent ones on the flattened
image: background transparency (pixels more than 2 px from the target circle with alpha ≥ 26 may cover at most 2% of
the background) and stray paint (opaque pixels in other colours may total at most 1% of the circle's area). A blue
circle on an opaque white background now fails although its IoU is 1. `rcu bench suite solve G7` checks both the
correct document and that rejection.
