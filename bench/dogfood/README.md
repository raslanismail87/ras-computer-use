# Dogfood tasks

These are everyday tasks in apps the benchmark suite does not use, or uses differently. Each task has an outcome check that
reads the file the task must leave, or the answer it must give. They exist to find general engine gaps. They are not
benchmark trials.

```bash
python3 -I bench/dogfood/dogfood.py list
```

```bash
python3 -I bench/dogfood/dogfood.py run D1 D4
```

```bash
python3 -I bench/dogfood/dogfood.py verify D3
```

| Command | What it does |
|---|---|
| `list` | Shows the goals. |
| `run <ids>` | Sets up `sandbox/<id>`, makes one `rcu do` call per task, verifies the outcome and appends a line to `results.jsonl`. |
| `verify <id>` | Re-checks the files only. |

`run` uses the plugin binary (`plugin/ras-computer-use/libexec/rcu`), so build it first with `make plugin`. Each line of
`results.jsonl` holds the engine's status and verification beside the independent outcome check. `logs/` keeps each run's
stderr progress and JSON result. Every output stays local (git-ignored).

| Task | App | Goal (short) |
|---|---|---|
| D1 | TextEdit | open notes.txt, replace every "fox" with "cat", save |
| D2 | Numbers | 12, 30, 7 in A1–A3, sum formula in A4, export CSV |
| D3 | Pages | heading "Quarterly Plan", bold, export PDF |
| D4 | Excalidraw (Chrome web app) | ellipse labelled "Idea", export SVG |
| D5 | Dictionary | look up "ephemeral", tell the first definition |
| D6 | TextEdit | plain text with lines apples, pears, plums, save .txt |
| D7 | System Information | tell the Mac's model name |
| D8 | Activity Monitor | find Finder and tell its PID |
| D9 | Visual Studio Code | change `DEBUG = False` to `DEBUG = True` in a file, save |
| D10 | Grapher | new 2D graph of y = sin(x), export PNG |
| D11 | Safari | fill a local form (product, quantity), submit, tell the confirmation |
| D12 | Font Book | tell how many styles "Avenir Next" has |
| D13 | TextEdit | make one word bold and exactly red (#FF0000) via the Colors panel, save |
| K1 | Krita | new 640×480 image, save .kra |
| K2 | Krita | new 500×500 image, add a paint layer named "Sketch", save .kra |
| K3 | Krita | open a PNG, rotate 90° clockwise, save .kra (checked: size and which half is on top) |
| K4 | Krita | new 400×300 image, 10 px brush, horizontal line across the middle, save .kra (checked from the merged image) |
| K5 | Krita | new 300×200 image, export PNG (checked: pixel size) |
| K6 | Krita | open a 123×77 PNG and tell its size |
| K7 | Krita | open a PNG, rename its layer to "Background art", save .kra |

## Setup notes

- **D4** needs Excalidraw installed as a Chrome app (open excalidraw.com in Chrome, then use *Install page as app*).
- **D9** needs VS Code's screen-reader mode. Its editor exposes no text through accessibility otherwise.
- **K tasks** check `.kra` files by reading `maindoc.xml` and `mergedimage.png` from the zip.
- **Sandbox reset:** setup empties each sandbox folder instead of recreating it. A file panel keeps a handle on the folder
  itself, and a new folder at the same path left Krita's Save panel pointing at the deleted one.
- **Helpers:** `pdftext.swift` and `fontstyles.swift` read a PDF's text and a font family's styles for the checks.

## What it found

These tasks found several classes of runs that reported *verified* although the outcome was wrong. Each class is now
caught by the engine, with a test:

- an export of the drawing without the new shape;
- typing into an older document after a new one opened;
- a spin-box value that Qt never applied;
- work on the wrong document.

The resulting rules are listed in [AGENTS.md](../../AGENTS.md) under the execution contracts.
