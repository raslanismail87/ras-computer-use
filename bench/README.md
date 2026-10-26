# Benchmarks and evaluation tools

Tools for measuring the plugin. They are not needed to use it. Everything they produce stays out of git (see
`.gitignore`), including runs, logs, recorded trials, sandboxes and reference pictures.

| Folder | What it measures | Entry point |
|---|---|---|
| [`suite/`](suite/README.md) | Speed on seven short tasks (G1–G7), plugin against a host's built-in computer use, with verifiers and immutable trial records. | `rcu bench suite …`, `rcu bench compare` |
| [`dogfood/`](dogfood/README.md) | Generalisation: everyday tasks in apps the suite does not use, each with an independent outcome check. | `python3 -I bench/dogfood/dogfood.py` |
| [`eval/`](eval/README.md) | Planner and routing policies on declared fixtures with stubbed providers, plus a resampling of the local model log. | `swift test --filter /evaluation`, `bench/eval/*.py` |

## Drawing benchmark

`rcu paint` reproduces a reference picture in Krita with brush strokes on named layers. There are two benchmark commands:

| Command | What it does |
|---|---|
| `rcu bench krita --reference <picture>` | Runs the whole drawing and writes a report folder under `bench/runs/`. |
| `rcu bench score <document.kra> <picture>` | Scores a saved document: SSIM, mean ΔE, mask IoU, line F-score and layer count. |

Plan a picture offline first to see the predicted quality and duration:

```bash
rcu paint plan --reference ~/Pictures/picture.png
```

```bash
rcu paint run --plan bench/runs/paint-plan-<time> --new --save ~/Desktop/picture.kra
```

Rules for a fair drawing benchmark:

- Never import the reference into the target app.
- Never use app scripting.
- Never edit the app's config files.

The executor works only through the GUI. A reference picture is yours to provide; none is included in the repository.
