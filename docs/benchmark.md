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

Positions, sizes and directions come from the seed (`--seeds 1,2,3`), so a seed gives the same task on every machine.
`rcu-bench list` prints every task with its goal.

The canvas is the only accessible element (a group named "Canvas"), so what it shows has to be found in pixels. The
instruction and the chase's hit count ("Hits: 2 of 5") are labels.

## Modes

| Mode | Drives `rcu` with | Measures |
|---|---|---|
| `oracle` (default) | `act` programs written from the task's geometry: a `draw` of the outline, a `drag` from handle to ring, and for the chase one `click` per call at the dot's position when the program is written. | Input delivery and latency, with perfect perception. The chase reports the click lag: the time from writing a click to the window handling it. |
| `do` | `rcu do` on the command line, with the goal in words. | The whole engine: perception, planning, input and verification. Uses model calls. |

Oracle calls go to one `rcu mcp` server for the whole run, as a host's calls do, so what the server keeps warm (a
window's capture stream, the app it keeps key) carries from one call to the next. The first click on each new window
pays for starting that window's capture stream, and so does a click after the stream stopped for being idle.

## Output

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
