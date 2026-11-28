# ras-computer-use

A native macOS computer-use plugin for Claude Code and Codex. Give it a task in one call: it observes the app,
plans the next steps, operates the UI, and verifies the result. A host that already knows the steps can run them
itself as one program.

The engine uses accessibility, keyboard and mouse input, OCR, and window capture. Pointer and keyboard input are
addressed to the app's window, so they reach apps in the background without moving the cursor or taking focus;
screenshots also work on windows that are covered or in the background. The engine waits for UI events and checks the
current screen before continuing. Verified tasks can be learned and replayed with live guards.

Planning uses Claude Haiku 5.5 and visual questions use the decision models Nace Drex Max and OpenAI GPT-6 Luna
Decisions, all through OpenRouter, so one OpenRouter key is all it needs. `RCU_PLANNER_MODEL` selects another planner. See [configuration](docs/configuration.md).

## Requirements

- macOS 15.2 or later, on Apple silicon or Intel.
- Xcode 26 / Swift 6.2 to build.
- An [OpenRouter API key](https://openrouter.ai/keys).
- Claude Code or Codex with plugin support.

## Setup

Build the universal plugin binary:

```bash
git clone https://github.com/raslanismail87/ras-computer-use.git
cd ras-computer-use
make plugin
```

Grant **Accessibility** and **Screen & System Audio Recording** to the app that launches the plugin, such as your
terminal, Claude Code, or Codex, in **System Settings › Privacy & Security**.

Store your API key from an existing environment file, then check setup:

```bash
plugin/ras-computer-use/libexec/rcu setup --from /path/to/key.env
plugin/ras-computer-use/libexec/rcu doctor
```

The file must contain `OPENROUTER_API_KEY`. Setup stores it in `~/.config/ras-computer-use/.env` with owner-only
permissions. `doctor` shows where the key was found and which planner model is used. The key is never printed or
logged.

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
| `do` | Plan, execute, and verify a task described in words. Takes named `inputs` for bulk data. |
| `look` | Read the app's state as text with element refs, optionally with a screenshot or a short answer. |
| `ask` | Answer typed visual questions about the app's focused window. |
| `act` | Run a program of [plan-language](docs/plan-language.md) steps written by the caller, without planning. Takes the program inline or from a file, named `inputs`, a time budget and a step limit, and can attach a screenshot. |
| `job` | Wait for, inspect, or cancel long-running work. |

A task returns `succeeded`, `completed`, `needs_confirmation`, `needs_help`, or `failed`. Its verification field
distinguishes a proven outcome from an answer read from the screen or an unverified result. `completed` is the result of
an `act` program that ran to its end without naming an outcome to verify. A run that stopped short returns a screenshot
of the app's focused window, unless it used up its time and the screenshot could not be taken before the call had to be
answered; every result without a screenshot also carries its status, steps and timing as structured content. A call
is answered when its run ends; one still working about 55 seconds after it arrived returns a job ID.

### Working from the host's own plan

A host that can read the screen itself looks once and then runs a whole program:

```
look(app: "Numbers")
act(app: "Numbers", program: "1 click e31\n2 paste \"{rows}\"\ndone: contains @AXTable \"Pears\"",
    inputs: {"rows": "Item\tQty\nApples\t3\nPears\t5"})
```

- **Drawing.** Choose the tool and colour through the app's controls, then `draw T "<data>"` on the canvas element or
  window. The data is SVG path data or a point list; all strokes of a step go out as one input batch, optionally with
  pen pressure.
- **Tables.** Select the first cell and `paste` tab-separated rows; the pasteboard is put back afterwards. In typed
  text, `\t` and `\n` are the Tab and Return keys.
- **Modifiers and held keys.** `click e5 with shift`, `drag e3 e9 with option+cmd`, `keydown` / `keyup`.
- **Large programs.** `program_file` names a text file holding the program.
- **Strict programs.** Every line is a step, an `on …` handler, the `done:` line or a `#` comment. Anything else
  rejects the program before a step runs, so a step is never dropped silently.

The `act` tool description and the plugin's skill carry the grammar a host needs.

## Command line

The same binary provides a CLI:

```bash
.build/release/rcu do --app TextEdit "Create a document, type Hello and save it to ~/Desktop/hello.rtf" --json
.build/release/rcu look --app Finder --menu
.build/release/rcu act --app Numbers --file fill.plan --input rows=@rows.tsv --budget-ms 120000 --max-steps 50
.build/release/rcu --help
```

`--input name=value` passes a named value to `do` or `act`; `name=@/path/to/file` takes it from a file. Progress goes
to stderr. Use `doctor` for permission and API-key problems, and `skills list`, `skills show`, or `skills forget` to
manage learned tasks. Ctrl-C stops a run: input in progress ends with its key and button releases before the process
exits.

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
