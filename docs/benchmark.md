# Pointer benchmark

`rcu-bench` measures what forms do not: following a shape, placing something exactly, and hitting a target that
moves. Each task opens its own window. The window counts what it received as a small game would, so the score does not
depend on what `rcu` reports.

```bash
swift build -c release
```

```bash
.build/release/rcu-bench run
```

```bash
.build/release/rcu-bench run --mode do --tasks chase --levels 1,2
```

## Tasks

| Task | Levels | Passes when |
|---|---|---|
| `trace` | 1 circle, 2 star (sharp corners), 3 open curve | F1 of coverage and precision is at least 0.9. Coverage is the share of the outline with ink within 3 pt; precision is the share of ink within 3 pt of the outline. |
| `drag` | handle of 48, 24 or 12 pt | The handle's centre ends within 3 pt of the ring's centre. The handle keeps the offset it was grabbed at. |
| `chase` | dot still, then 60, 180 and 400 pt/s | 5 hits. A click hits when it lands within the dot's 14 pt radius, judged where the dot was when the window handled the press. |
| `scene` | 1 geometric shapes + baseline, 2 diamond/circle/pentagon/links | F1 ≥ 0.85 across the full scene and per-shape outline coverage ≥ 0.80. |
| `regions` | 1–2 seeded regions including concave L-shape (bbox center outside) | Every target region clicked inside its polygon within ≤ 2× target clicks. |

Positions, sizes and directions come from the seed (`--seeds 1,2,3`), so a seed gives the same task on every machine.
`rcu-bench list` prints every task with its goal.

The canvas is the only accessible element (a group named "Canvas"), so what it shows has to be found in pixels. The
instruction and the chase's hit count ("Hits: 2 of 5") are labels.

## Modes

| Mode | Drives `rcu` with | Measures |
|---|---|---|
| `oracle` (default) | `act` programs written from the task's geometry: a `draw` of the outline, a `drag` from handle to ring, and for the chase one `click` per call at the dot's position when the program is written. | Input delivery and latency, with perfect perception. The chase reports the click lag: the time from writing a click to the window handling it. |
| `predictive-oracle` | Chase only. Aim at the exact bouncing trajectory one estimated click lag ahead. The estimate starts at 50 ms and updates after each observed down with an exponentially weighted moving average (35% new sample). | Compensated targeting with the same hit criteria. The final estimate and observed median use separate predictive metrics. |
| `do` | `rcu do` on the command line, with the goal in words. | The whole engine: perception, planning, input and verification. Uses model calls. |

Oracle calls go to one `rcu mcp` server for the whole run, as a host's calls do, so what the server keeps warm (a
window's capture stream, the app it keeps key) carries from one call to the next. The first click on each new window
pays for starting that window's capture stream, and so does a click after the stream stopped for being idle.

## Output

Run `rcu-bench run --mode predictive-oracle --tasks chase` to measure compensated targeting.
The header and each trial record include the inherited `RCU_BENCH` setting, foreground glide setting and requested
`RCU_KERNEL` mode. Background delivery never glides. The server log identifies the actual backend after any fallback.

Each run writes to `~/Library/Logs/ras-computer-use/bench/<time>/` (or `--out`):

- `results.jsonl`: one line per trial with the score, its metrics, every `rcu` call's status, wall time, engine
  time, model cost and delivery modes. A trial whose calls fell back to the real pointer says so in its score
  (`foregroundCalls`). In oracle mode it should be 0: oracle programs carry no expectations, so no call has evidence
  for real input. A nonzero count without `--foreground` is a regression, and the headline says so;
- `<task>-<mode>.events.jsonl`: every pointer event the window handled, in canvas points;
- `rcu-mcp.log` (oracle) or `<task>-do.rcu.log` (do): what `rcu` wrote to stderr.

`rcu-bench score <events file> --task <task> --level <n> --seed <n>` scores a saved events file again after the
scoring changes.

## Requirements

`rcu` needs the Accessibility and Screen Recording permissions of its host app, as for any run (`rcu doctor`). The task
window comes to the front without taking the person's app out of the front, and input reaches it in the background.

## Host-driven tasks

The pointer benchmark measures input. What a person waits for when a model drives an app is something else: how many
tool calls the model needs, and how much it has to read. That was measured by hand, when `act` began to report
changes, with a model (Claude Opus) as the host. It was given the server's instructions, tool descriptions and the plugin's skill and nothing else,
drove one `rcu mcp` server over MCP, and each outcome was checked on disk, not taken from what the model reported.
The apps ran in the background on a German system.

| Task | Before: calls, time | After: calls, time |
| --- | --- | --- |
| TextEdit: three lines, the first bold, centred and 24 pt, saved as RTF | 12 and 23 calls, 140 and 267 s | 4 calls, 23 s |
| Finder: new folder, rename a file, move two files into the folder | 6 and 12 calls, 61 and 136 s | 8 and 8 calls, 45 and 41 s |
| Preview: open a picture, rotate it, export it as JPEG | 24 and 10 calls, 204 and 113 s | 6 and 5 calls, 35 and 29 s |
| Numbers: new spreadsheet, a five-row table, export as CSV | 25 and 27 calls, 168 and 185 s | 7 and 12 calls, 36 and 103 s |

"Before" is the build before those changes in two runs, "after" two runs on two later builds; every run produced
the right files. TextEdit has one "after" run: the first one hung the app, which led to the rule under "End of an
event" in [architecture.md](architecture.md). In the second Numbers run the model also cut the table down to the
rows and columns it had filled, and two defects cost it four calls: a number typed with Return into an inspector
field showed there without being applied, and a check of the table by its ref failed once the table's name counted
other rows. Both are fixed; that run was not repeated.

Time is wall time from the first call to the last answer, most of it the model reading and writing: the server's own
share was 11 to 39 s per task before and 5 to 13 s after (26 s in the long Numbers run). The text returned per task
went from 23–76 thousand characters to 5–39 thousand (68 thousand in that run), and the pictures attached from 2–15
per task to at most one. Two runs per cell are a small sample, and a model takes a different path each time; the
direction held over four successive builds.

What moved the numbers, in the order it mattered: results that say what changed, so the model does not look again
after every call; refs that stay valid, so a program can use what an earlier result showed; file panels entered by
path in one step; a first look that lists the window in use instead of every open document; steps that pace
themselves, so programs carry no `wait` lines; and a menu path that names no command being answered with the
commands it could have meant, so a wrong guess costs one call.

### Across toolkits

The four tasks above are all Apple apps. `scripts/host-bench` runs the same kind of measurement across the kinds of
interface a general computer-use engine meets: Qt, Electron, Java Swing, a custom-drawn GPU interface, Apple's custom
document canvas, and web pages in WebKit and Chromium. A model (Claude Opus) drives each task through one `rcu mcp`
server, as a host does, and a script then checks on disk what the task produced.

| Task | App | Interface | What it exercises |
| --- | --- | --- | --- |
| `krita-transform` | Krita | Qt | menus, the image size and export dialogs |
| `krita-draw` | Krita | Qt | the new-image dialog, tools and colours, drawing on a canvas |
| `krita-animate` (optional) | Krita | Qt | a timeline docker, keyframes, the render dialog |
| `krita-layers` (optional) | Krita | Qt | a layer tree: drag and drop, a context menu, eye icons |
| `textedit-scripts` (optional) | TextEdit | AppKit | text in three scripts, a right-to-left line, the system Colours panel |
| `vscode-edit` | Visual Studio Code | Electron | editing lines in a web-based code editor, a new file, the save panel |
| `intellij-replace` (optional) | IntelliJ IDEA | Java Swing | a find-and-replace bar with toggles, Save As |
| `opentoonz-palette` (optional) | OpenToonz | Qt, custom-painted | the palette chip grid, style names, colour fields |
| `opentoonz-xsheet` (optional) | OpenToonz | Qt, custom-painted | its own file browser, the timesheet grid, an export |
| `pages-report` | Pages | AppKit with a custom canvas | the template chooser, the format inspector, a table, Word export |
| `web-safari`, `web-chrome` | Safari, Chrome | WebKit, Chromium | a local order form: select, radio buttons, a date, a two-line message |
| `web-advanced` (optional) | Chrome | Chromium | a 190-item list, a slider, a file upload through the system panel, drag to reorder, a button below the fold |
| `blender-scene` | Blender | custom GPU interface without accessibility | menus, the outliner, numeric fields |
| `blender-keys` (optional) | Blender | custom GPU interface | a timeline, keyframes, transform fields |

First measurement (Opus as the host, the German UI, the person's browser in front so that every app worked in the
background; VS Code and the browsers were left out because the computer-use grant allowed them no clicks or typing).
All tasks passed the verifiers both times. "Server" is the time the tool calls took; the rest is the host model's.

| Task | First run: calls, time, server | After the fixes it found: calls, time, server |
| --- | --- | --- |
| `krita-transform` | 10, 65 s, 22.4 s | 14, 85 s, 10.7 s |
| `krita-draw` | 25, 204 s, 34.6 s | 19, 198 s, 20.4 s |
| `blender-scene` | 25, 313 s, 64.0 s | 21, 335 s, 51.3 s |
| `pages-report` | 15, 91 s, 15.9 s | 14, 73 s, 8.8 s |

The first run found the problems the changelog lists for this release (keys read as Command shortcuts in Blender,
Qt tool buttons that only changed their look, `changed` that could not watch, focus refused in Qt sheets, window
targets, Pages' alignment, foreground refusals, drawn content called unchanged). In the second, Blender's window was
on another Space, which cost calls: bringing an app to the front did not switch to its Space (fixed since).

Each verifier reads the output itself: pixels through `sips`, Word files through their XML, text exactly, a form
submission as the local server received it, and a Blender file through Blender's own headless mode
(`--factory-startup --offline-mode`). A run, from the repository:

```bash
python3 -I scripts/host-bench/hostbench.py prepare            # --all adds the optional tasks
python3 -I scripts/host-bench/hostbench.py serve              # keep running in the background
python3 -I scripts/host-bench/hostbench.py preflight --launch
python3 -I scripts/host-bench/hostbench.py workflow-args      # the arguments for scripts/host-bench/workflow.js
python3 -I scripts/host-bench/hostbench.py verify
python3 -I scripts/host-bench/hostbench.py report
python3 -I scripts/host-bench/hostbench.py stop
```

`preflight --launch` starts each app as its task needs it and lists its windows, so that a splash screen, a welcome
page or a first-run dialog is found before a task meets it. The workflow script runs in Claude Code (`Workflow` with
`scriptPath` `scripts/host-bench/workflow.js` and the output of `workflow-args`); it drives the tasks one after
another, since they share one desktop, and its result is saved as the run's `host-results.json` for `report`. Each
host may approve only the confirmations its task names (a delete in its own table or scene, the submission of the
local form) and an overwrite inside the task's output folder. Runs live under `bench/host/`, which git ignores:
fixtures, outputs, the bridge's log of every call, and the documentation the hosts were given. `calls.jsonl` holds
sizes, timing and a status word; `calls-full.jsonl` and the pictures hold what the apps showed, the person's own
windows included, and are not for sharing.

A run leaves the person's apps as it found them where it can. Visual Studio Code runs with a profile of the run's
own, OpenToonz with a copy of its data folder (`-TOONZROOT`) without the person's own files, Blender as an instance
of its own with factory settings, and IntelliJ IDEA with the file alone (no project); `preflight` refuses to start
these while the person's own instance runs, and `workflow-args` leaves out a task whose app is not ready. The
outputs go into the run's folder. What the apps still keep (Krita's and Blender's last-used values and recent files,
IntelliJ's and Visual Studio Code's last folders) `prepare` backs up, and `restore-settings` puts back once the apps
are closed, replacing their preferences domains rather than merging into them. `prepare` refuses while an earlier
run's backup has not been put back. The browsers keep a tab and a history entry of the local page; Pages keeps the
untitled document it autosaved until it is closed.

`python3 -I scripts/host-bench/selftest.py` checks the verifiers without any app's window: for each task it writes
what a correct run leaves and what several wrong runs leave (a square for a circle, a table with spare rows, a
rotation keyed once), and expects one pass and the rest to fail. The Blender tasks need Blender installed, and the
TextEdit case uses the system's own RTF writer. The Word, OpenToonz and OpenRaster cases follow the formats' published
structure; they are not yet files exported by those apps, so a task's first real run is also a check of its verifier.

### Non-intrusion watcher (`arena_watch.py`)

To compare `ras-computer-use` head-to-head against other macOS computer-use drivers on non-intrusion as well as speed
and task fidelity, `scripts/host-bench/arena_watch.py` runs a read-only desktop monitor alongside any benchmark trial
without requiring macOS Input Monitoring permission:

- **`focus_steal_count` and `focus_steal_ms`:** polls the window server's true frontmost process (`_SLPSGetFrontProcess`
  and `GetProcessPID`) against a sentinel PID (defaults to the frontmost app when the watcher starts).
- **`cursor_hijack_pt` and `cursor_max_displacement_pt`:** reads pointer movement via read-only CoreGraphics
  (`CGEventGetLocation(CGEventCreate(NULL))`, no `CGEventTap`), filtering sub-point jitter.
- **`clipboard_clobber` and `clipboard_restored`:** compares `NSPasteboard.generalPasteboard.changeCount` and a
  start/end SHA-256 digest of the pasteboard without ever logging or returning clipboard content, distinguishing drivers
  that restore the user's clipboard after pasting from those that overwrite it.

```bash
python3 -I scripts/host-bench/arena_watch.py --selftest
python3 -I scripts/host-bench/arena_watch.py --duration 30 --out /tmp/arena-watch.json
```

### Multi-layer RCU 3.0 speed harness (L0 / L1 / L2)

To separate raw engine latency from host-LLM turn and token cost across iterative optimization cycles, `scripts/host-bench/` adds a three-layer benchmark suite over five stock-app + canvas archetypes (`--suite rcu3`: `preview-menu`, `form-grid`, `cross-transfer`, `textedit-files`, `canvas-scene`):

- **L0 micro-benchmark (`micro_bench.py`):** persistent MCP JSON-RPC harness measuring cold/warm `PrivateCopy` startup, `look()` latency and token counts (`default`, `menu:true`, `image:true`, `overlay:grid+marks`, `overlay:canvas`), and 1-step / 10-step `act()` timings.
- **L1 deterministic oracle (`hostbench.py oracle --version v2|v3 --arena-watch`):** replays fixed minimal v2 and v3 programs through `bridge.py` and disk verifiers with zero LLM variance, measuring the exact engine + API turn floor and verifying zero non-intrusion violations.
- **L2 live host-LLM (`workflow.js` + `costmodel.py` + `scoreboard.py`):** measures end-to-end wall time, turns, input/output tokens, and cold vs. warm (verified skill replay) speedups in separate columns; competitor baselines (Claude CU / Codex CU) are explicitly marked as model estimates `(E)` unless measured directly under the same disk verifiers and `arena_watch.py`.

```bash
python3 -I scripts/host-bench/micro_bench.py --selftest
python3 -I scripts/host-bench/scoreboard.py --selftest
python3 -I scripts/host-bench/hostbench.py oracle --suite rcu3 --version v3 --arena-watch
```
