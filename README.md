# ras-computer-use

Fast computer use for macOS, as a plugin for [Claude Code](https://claude.com/claude-code) and
[Codex](https://github.com/openai/codex). The host agent hands over a whole UI task in one tool call, for example "create a
document, type this, make the first line bold, save it as RTF to ~/Desktop/a.rtf". The plugin then:

1. plans the next steps from what the app shows, with a fast model;
2. acts through accessibility, keyboard and mouse;
3. waits on real UI events instead of sleeping, and looks again whenever a step opens something new;
4. verifies the result before it answers.

Nothing is scripted for particular apps. Every task is planned from what the app shows at that moment, so the same
plugin drives a word processor, a spreadsheet, a browser form, a file manager or a drawing app. The only steps it reuses
are the ones it learned from your own verified runs, and those are checked against the live UI before each step.

- **One call per task.** `do` plans, acts, waits and verifies internally. A task costs the host one turn instead of a
  screenshot-and-click loop. Repeated tasks replay from memory without any model call.
- **Background first.** Accessibility actions, keys and menu commands reach the target app while your frontmost app stays
  in front. When a background attempt shows no effect, the step is repeated as foreground input.
- **Checked results.** Files, values, text formatting and colours are verified directly. A visual model is asked only about
  what nothing structured can read. A run that cannot prove its outcome says so (`verification: unverified`) instead of
  claiming success.
- **Guarded.** Irreversible steps (delete, overwrite, send, purchase, quit…) stop and ask. The plugin never types into
  password fields.
- **Native.** A single Swift binary, macOS only.

> **Status:** early (0.1.0). It works well on AppKit apps (TextEdit, Finder, Preview, Numbers, Pages…). It also works on
> many Qt, Chromium and web apps, though less consistently. See [Limitations](#limitations).

## How it works

```
host agent ──(MCP: do / look / ask / act / job)──▶ rcu mcp
                                                           │
     observe (accessibility tree + menu index, ~20 ms) ────┤
     plan what is visible (Mercury 2.5, ranked drafts) ────┤
     act (AX actions, keys, mouse; background first) ──────┤
     wait (AX notifications, window/frame events) ─────────┤
     new screen? observe again and plan the next stretch ──┤
     verify (files, values, styles, pixels; Luna only for visual facts)
     learn (a verified run becomes a replayable skill)
```

Planning uses [Inception Mercury 2.5](https://openrouter.ai/inception/mercury-2.5), a fast diffusion language model, over a
compact text rendering of the app. Visual questions (an unlabeled control, "does the canvas show a red circle?") go to
OpenAI GPT-6 Luna Decisions, which returns typed answers with probabilities. Both run through
[OpenRouter](https://openrouter.ai). There is an optional direct route to Inception as a fallback for planning. See
[docs/architecture.md](docs/architecture.md) for the modules and the execution model.

## Requirements

- macOS 15.2 or later (Apple silicon or Intel).
- Xcode 26 / Swift 6.2 to build.
- An [OpenRouter API key](https://openrouter.ai/keys).
- Claude Code 2.1 or later, and/or Codex CLI 0.153 or later.

## Install

### 1. Build

```bash
git clone https://github.com/raslanismail87/ras-computer-use.git
```

```bash
cd ras-computer-use && make plugin
```

`make plugin` builds a universal release binary and copies it to `plugin/ras-computer-use/libexec/rcu`. The binary is not
checked in: if a host starts the plugin before it is built, the launcher prints how to build it.

### 2. Grant permissions

The app that launches the plugin needs two permissions in **System Settings › Privacy & Security**. That app is your
terminal, Claude or Codex.

- **Accessibility:** to read and operate apps.
- **Screen & System Audio Recording:** to capture windows for visual checks and pixel colours.

```bash
plugin/ras-computer-use/libexec/rcu doctor
```

`doctor` shows which permissions are missing, whether an API key was found and whether OpenRouter accepts it (a free
check, no model call). It also shows where skills and the model log are kept.

### 3. Store the API key

```bash
plugin/ras-computer-use/libexec/rcu setup --from /path/to/file-with-the-key.env
```

This copies `OPENROUTER_API_KEY` from that file into `~/.config/ras-computer-use/.env` with owner-only permissions. Codex
does not forward environment variables to plugins, so this step is needed for Codex. It is also the simplest option for
Claude Code. The plugin never prints or logs the key. Other ways to provide it are in
[docs/configuration.md](docs/configuration.md#api-keys).

### 4. Add the plugin to your host

**Claude Code** (from the repository folder):

```bash
claude plugin marketplace add "$PWD"
```

```bash
claude plugin install --scope user ras-computer-use@ras-computer-use
```

Use `--scope local` to enable the plugin only for the current project. Then check that the `computer` server is connected:

```bash
claude mcp list
```

**Codex:**

```bash
codex plugin marketplace add "$PWD"
```

```bash
codex plugin add ras-computer-use@ras-computer-use
```

Codex copies the plugin into `~/.codex/plugins/cache/`. After you rebuild, remove the plugin and add it again to refresh
that copy.

To uninstall, remove the plugin, then its marketplace:

| Host | Remove the plugin | Remove the marketplace |
|---|---|---|
| Claude Code | `claude plugin uninstall ras-computer-use@ras-computer-use` | `claude plugin marketplace remove ras-computer-use` |
| Codex | `codex plugin remove ras-computer-use@ras-computer-use` | `codex plugin marketplace remove ras-computer-use` |

## Tools

| Tool | What it does | Typical time |
|---|---|---|
| `do` | Carries out and verifies a whole task in an app. Returns `succeeded`, `needs_confirmation` (an irreversible step needs `allow`), `needs_help` or `failed`, with the steps taken and timing. | 4–6 s planned, 1–4 s replayed |
| `look` | The app's state as compact text, with no model call. `query` returns a short answer instead, and `image` adds a JPEG. | 0.1–0.3 s |
| `ask` | Yes/no, choice or score questions about what the window shows, all in one call. | about 1 s |
| `act` | Exact steps in the [plan language](docs/plan-language.md), without planning. | milliseconds plus app time |
| `job` | Waits for (up to 40 s per call), checks or cancels long work. | |

A call still running at 45 s continues as a job and returns its id, so no call outlives the host's tool timeout. The
plugin's skill (`plugin/ras-computer-use/skills/computer-use/SKILL.md`) teaches the host when to use each tool.

### Results you can trust

`do` derives a *goal contract* before it plans:

- files the goal saves must be written during the run;
- texts the goal quotes must appear in text outputs;
- raster outputs must have the size the goal asks for;
- a success criterion you pass must be checked as stated.

When nothing proves the outcome, the result is `needs_help` with `verification: unverified`. Only verified runs are learned
as skills.

### Safety

Irreversible steps stop with `needs_confirmation` until the caller passes the approved class in `allow`:

| Class | Covers |
|---|---|
| `delete` | deleting |
| `overwrite` | overwriting or replacing |
| `send` | sending |
| `purchase` | buying |
| `discard` | discarding changes |
| `quit` | quitting an app |
| `system` | System Settings |
| `settings` | an app's own preferences |

The gate classifies the resolved control and the plan's intent, not just the key or click that triggers it. The plugin
refuses to type into password fields, and it does not drive Keychain, password managers or terminals.

While someone is using the mouse or keyboard, foreground input waits for a pause of about one second (up to 20 s) so that
it does not fight the person.

## Privacy

- Accessibility text (window contents as text) goes to OpenRouter for planning.
- Screenshots leave the machine only for visual questions (`ask`, visual checks, grounding an unlabeled control). They go to
  OpenRouter.
- Set `RCU_NO_REMOTE_IMAGES=1` in the host's environment to disable remote image use completely.
- Model calls are logged locally to `~/Library/Logs/ras-computer-use/models.jsonl`. The log records latency, tokens and
  cost, never content.
- Learned skills are stored in `~/Library/Application Support/ras-computer-use/skills/`. Manage them with
  `rcu skills list|show|forget`.

## Command line

The same binary is a CLI, which helps when you try a goal or debug one:

```bash
rcu do --app TextEdit "Create a new document, type Hello and save it to ~/Desktop/hello.rtf" --json
```

```bash
rcu look --app Finder --menu
```

```bash
rcu act --app TextEdit --program '1 menu "File › New"\n2 type "Hello"'
```

Progress goes to stderr. `rcu --help` lists every command:

| Group | Commands |
|---|---|
| Inspection | `look`, `ask`, `menu`, `capture`, `ocr`, `events` |
| Memory | `skills` |
| Benchmarks | `bench capture` (capture latency); task suites in [bench/README.md](bench/README.md) |
| Developer checks | `dev`, `harness` |

## Troubleshooting

- **"permission missing" or nothing happens:** run `rcu doctor` and grant the missing permission to the host app it
  names, then restart the host.
- **"the planner is unavailable", or visual checks never run:** no key was found or OpenRouter rejects it (revoked,
  expired or out of credits). `rcu doctor` says which. Store a working key with `rcu setup --from <file>`. A rejected key
  is not retried for 60 s.
- **The host says the binary is missing:** run `make plugin` in the repository. For Codex, remove and add the plugin
  again afterwards.
- **A goal keeps failing:** run it in a terminal with `rcu do --app <App> "<goal>"` to see each step on stderr. Phrase the
  goal with the exact file names and values.
- **A replayed skill misbehaves after an app update:** run `rcu skills forget <id>`. A replay that fails invalidates
  itself and is learned again.

## Limitations

- macOS only. Apps that expose little accessibility (custom-drawn canvases, games, some Electron editors) depend on the
  visual model, or on `RCU_MARK_HINTS`, for unlabeled controls.
- Planning quality is the main source of failures. Unfamiliar apps can need several replans, or fail with `needs_help`.
- Without a working OpenRouter key, visual checks are unavailable. Runs whose outcome only a visual check can prove then
  end `unverified`.

## Development

See [CONTRIBUTING.md](CONTRIBUTING.md) for building, testing and the project rules. [AGENTS.md](AGENTS.md) holds the
instructions for coding agents, including the macOS behaviours the engine relies on. [docs/](docs/) has the architecture,
the plan language and the configuration reference.

## License

[MIT](LICENSE)
