# ras-computer-use

A native macOS computer-use plugin for Claude Code and Codex. The host model drives the app: it looks once, then
sends the steps it can foresee in one call, and every result says what changed in the app, so it acts again without
looking. No model sits between the host and the app, and `look` and `act` need no API key.

The engine uses accessibility, keyboard and mouse input, on-device Apple Vision OCR and contour mark detection, and
window capture. Pointer and keyboard input are addressed to the app's window, so they reach apps in the background
without moving the cursor or taking focus; screenshots also work on windows that are covered or in the background.
Every step is resolved against the live UI and waits for the app through its events, not through fixed pauses.

A task can also be handed over whole (`do`): a small planning model inside the server then observes, plans, acts and
checks. That path needs a model key and is slower and less sure than a host that drives the app itself. Planning uses
Claude Haiku 5.5 and visual questions use the decision models Nace Drex Max and OpenAI GPT-6 Luna Decisions, all
through OpenRouter. `RCU_PLANNER_MODEL` selects another planner. See [configuration](docs/configuration.md).

## Requirements

- macOS 15.2 or later, on Apple silicon.
- Xcode 26 / Swift 6.2 to build.
- An [OpenRouter API key](https://openrouter.ai/keys) or local OpenAI-compatible server (`RCU_LOCAL_BASE_URL` / `RCU_PLANNER_BASE_URL`), only for `do`, remote `mark` / `check` in programs, or server-side model answers in `ask` and `look(query:)`. `look` (including `overlay` visual marks `m#`) and `act` need no API key, and without one `look(query:)` returns the compact observation and `ask` returns the focused window screenshot for the host model to answer directly.
- Claude Code or Codex with plugin support.

## Setup

Build the Apple silicon plugin binary:

```bash
git clone https://github.com/raslanismail87/ras-computer-use.git
cd ras-computer-use
make plugin
```

Grant **Accessibility** and **Screen & System Audio Recording** to the app that launches the plugin, such as your
terminal, Claude Code, or Codex, in **System Settings › Privacy & Security**.

`look` and `act` work from here on. For the tools that use a model, store your API key from an existing environment
file, then check setup:

```bash
plugin/ras-computer-use/libexec/rcu setup --from /path/to/key.env
plugin/ras-computer-use/libexec/rcu doctor
```

The file must contain `OPENROUTER_API_KEY`. Setup stores it in `~/.config/ras-computer-use/.env` with owner-only
permissions. Persistent settings for hosts that do not forward environment variables (such as Codex) can also live in
`~/.config/ras-computer-use/config.toml` or `config.env`. `doctor` shows where the key was found and which planner
model is used. The key is never printed or logged.

Install from the repository directory with either host:

**Claude Code**

```bash
claude plugin marketplace add "$PWD"
claude plugin install --scope user ras-computer-use@ras-computer-use
```

Claude Code runs the plugin from this checkout, so `make plugin` updates it for new sessions; open sessions keep the
build they started with.

**Codex**

```bash
codex plugin marketplace add "$PWD"
codex plugin add ras-computer-use@ras-computer-use
```

Codex caches plugin files. After rebuilding, remove and add the plugin again to refresh its installed binary.

## Tools

| Tool | Purpose |
|---|---|
| `look` | Always loaded. Read the app's windows and controls as text with element refs (`e#`, `w#`), in milliseconds; optionally with menu commands, a screenshot, a normalized `region`, an `overlay` (`none`, `grid`, `marks`, `grid+marks` returning hybrid `[e#]` + zero-key `[m#]` perceptual marks, `canvas`, `canvas_and_grid`), `topology` (enclosed regions, open gaps, seed points), `compare` (pixel & perceptual comparison against a reference image), or an expanded subtree (`under: "e#"`). `find` returns only matching lines and menus; `all_windows` also lists inactive documents. |
| `act` | Always loaded. Run the [plan-language](docs/plan-language.md) steps the host writes, one or many per call, and report each step's outcome and what changed in the app. Takes the program inline or from a file, named `inputs`, a time budget and a step limit, and can attach a screenshot. |
| `do` | On-demand. Hand a whole task, described in words, to the server's planning model. Takes named `inputs` for bulk data. |
| `ask` | On-demand. Answer typed visual questions about the app's focused window using a vision model when configured, or return the window JPEG with the questions so the multimodal host can answer directly with no API key. |
| `decompose_image` | On-demand. Deterministically decompose a local reference image into `$ref` SVG/polyline strokes and perceptual color layers with interior fill seeds (`lineart`, `contours`) via Apple Vision with no API key. |
| `job` | On-demand. Wait for, inspect, or cancel long-running work. |

On the portable backend, `look(compare: "/absolute/reference.png")` returns scores and one JPEG with the reference
on the left and the live canvas on the right. A `canvas:` region crops both images to the same fractions.
`flip_h` mirrors each view for display. Scores and coordinates stay unflipped.

After a single stroke, `act(image: "diff")` or a critic with a clean image pair can report a `mark:` line.
The signed endpoint offset points from the nearest deposited pixel toward the intended endpoint, in screen points.
Coverage and spill use a 6 pt corridor. These measurements never trigger undo. Text-only results also expose
`stroke_residual` in structured content. Stage shows the posted stroke as it grows and fades it after lift.

### The host's loop

```
look(app: "TextEdit")
act(app: "TextEdit", program: "menu \"File › New\"\ntype \"Agenda\\nBudget review\"\nselect \"Agenda\"\nkey cmd+b\ndone: style \"Agenda\" bold")
```

The `act` result lists each step with its outcome and then the changes since the host last saw the app: `~` for an
element that reads differently (with what it showed before), `+` for what is new, written as `look` writes it under
the lines that say where it is, `-` for what is gone; a new window or dialog is shown whole. The host acts again from
that result. Refs (`e12`, `w1`) keep naming the same element for
the life of the server, and a ref whose element is gone or is no longer what the host was shown fails its step instead
of acting on something else. `observe: "full"` returns the whole observation, `"none"` nothing.

A run returns `succeeded`, `completed`, `needs_confirmation`, `needs_help`, or `failed`. `completed` is the result of
a program that ran to its end without naming an outcome to verify (`done:`); `succeeded` means that outcome was
checked. A `do` run that stopped short returns a screenshot of the app's focused window; an `act` run says in words
what the app shows and attaches the screenshot when asked (`image: true`). A call is answered when its run ends; one
still working about 55 seconds after it arrived returns a job ID.

### What a program can do

- **Conditionals, fallbacks, and scopes.** Single-pass `if [!] <cond> : <steps>` guards, target fallbacks
  (`T1 | T2`), menu fallbacks (`menu "A › B" | "A › C"`), and spatial, ordinal, or cell scopes (`inside`, `near`,
  `right_of`, `left_of`, `below`, `above`, `#N`, `[B2]`).
- **Scrolling, reading, and multi-app.** `scroll_to` reveals off-screen elements (and pointer actions auto-scroll
  within scroll areas), `read T -> {var}` captures live text as a tainted literal, and `app "Name"` switches apps
  within one program while settling each app cleanly.
- **Zero-key visual perception.** `m#` perceptual marks from `look` (with `overlay: "marks"` or `"grid+marks"`),
  `ocr_contains`, and `region_color` work locally on custom/GPU canvases via Apple Vision without an API key.
- **Drawing.** Choose the tool and colour through the app's controls, then `draw T "<data>"` on the canvas element or
  window. The data is SVG path data or a point list; all strokes of a step go out as one input batch, optionally with
  pen pressure.
- **Tables.** Select the first cell and `paste` tab-separated rows; the pasteboard is put back afterwards. In typed
  text, `\t` and `\n` are the Tab and Return keys.
- **Modifiers and held keys.** `click e5 with shift`, `drag e3 e9 with option+cmd`, `keydown` / `keyup`.
- **Large programs.** `program_file` names a text file holding the program.
- **Strict programs.** Every line is a step (its number is optional), an `on …` handler, the `done:` line or a `#`
  comment. Anything else rejects the program before a step runs, so a step is never dropped silently.

The `act` tool description and the plugin's skill carry the grammar a host needs.

## Command line

The same binary provides a CLI:

```bash
.build/release/rcu do --app TextEdit "Create a document, type Hello and save it to ~/Desktop/hello.rtf" --json
.build/release/rcu look --app Finder --menu
.build/release/rcu act --app Numbers --file fill.plan --input rows=@rows.tsv --budget-ms 120000 --max-steps 50
.build/release/rcu --help
```

`--input name=value` passes a named value to `do` or `act`; `name=@/path/to/file` takes it from a file. `rcu mcp
--no-structured` omits `structuredContent` for hosts that prefer plain text blocks. Progress goes to stderr. Use
`doctor` for permission and API-key problems, and `skills list`, `skills show`, or `skills forget` to manage learned
tasks. Ctrl-C stops a run: input in progress ends with its key and button releases before the process exits.

## Safety and privacy

- Irreversible actions require explicit authorization through `allow`. Password fields and restricted apps are refused.
- Saved files must be written during the task. Requested text, values, and formatting are checked before success.
- Accessibility text is sent to the planning provider. Screenshots are sent only for visual questions and grounding.
  `RCU_NO_REMOTE_IMAGES=1` disables remote images. An `act` program is not sent to the planning model.
- `paste` uses the pasteboard for a moment and then puts back what was there, unless you copied something else
  meanwhile. A `program_file` must be a regular file you own; environment files are not read.
- Stopping the process (Ctrl-C, SIGTERM, or the host closing the connection) ends input in progress with its key and
  button releases before it exits.
- Learned skills are stored in `~/Library/Application Support/ras-computer-use/skills`.
- Local model telemetry in `~/Library/Logs/ras-computer-use` records timing, tokens, and cost, without request content.

Support depends on the app's accessibility implementation. Custom controls may require visual grounding; tasks can
return `needs_help` when controls or outcomes cannot be verified. Read [SECURITY.md](SECURITY.md) for the security model.

## Development

See [CONTRIBUTING.md](CONTRIBUTING.md), [architecture](docs/architecture.md), [configuration](docs/configuration.md),
the [plan language](docs/plan-language.md) and the [pointer benchmark](docs/benchmark.md).

## License

[MIT](LICENSE)
