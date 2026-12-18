# Configuration

Configuration lives in environment variables, optional key files, and optional user config files
(`~/.config/ras-computer-use/config.toml` or `config.env`). For the MCP server, set environment variables in the
host's environment. Codex does not forward environment variables to plugins, so with Codex use the key and config files
under `~/.config/ras-computer-use/`. Environment variables always override config files.

## API keys

`look` (including local Apple Vision `m#` marks and `overlay`) and `act` (including `ocr_contains` and `region_color`)
work without any API key. Without a key, `look(query:)` returns the compact observation with a note for the host model
to answer directly, and `ask` returns the focused window screenshot with the formatted questions for the multimodal
host instead of failing.

### OpenRouter (optional, for `do`, `ask`, `mark"…"`, `check`)

`OPENROUTER_API_KEY` serves planning (Claude Haiku 5.5 unless `RCU_PLANNER_MODEL` says otherwise) and visual questions
(`ask`, `check` expectations, the grounding of `mark"…"` targets). It is searched in this order. The first source that
has it wins.

1. The `OPENROUTER_API_KEY` environment variable.
2. The file named by `RCU_ENV_FILE`.
3. `~/.config/ras-computer-use/.env`, or `$XDG_CONFIG_HOME/ras-computer-use/.env` when that is set. `rcu setup --from <file>`
   writes this file.
4. This plugin's data directory (`$PLUGIN_DATA` / `$CLAUDE_PLUGIN_DATA`). It is searched only when the path belongs to
   this plugin, because a session can export another plugin's directory.
5. `.env` in the host's project (`$CLAUDE_PROJECT_DIR`).
6. `.env` in the checkout the binary was built from (development).

A key file must meet three conditions. A file that fails any of them is skipped with a warning, which `rcu doctor` shows.

- It is a regular file, not a symlink.
- It is owned by you.
- Group and others can neither read nor write it (`chmod 600`).

The file holds a line `OPENROUTER_API_KEY=…`. The key is never printed or logged.

### Inception (optional, for a Mercury planner)

`INCEPTION_API_KEY` is used only when `RCU_PLANNER_MODEL` names a Mercury model (`mercury-3`). OpenRouter no longer
serves Mercury (as of November 2026 it lists no provider for it) and Inception does not serve every region, so a
Mercury planner goes to Inception's own API; with both keys it also asks OpenRouter, and a route that answers that the
model is unavailable is set aside. `rcu setup` stores only the OpenRouter key: create `.env.inception` yourself, with a
line `INCEPTION_API_KEY=…` and the same file rules. It is searched like the OpenRouter key:

1. the environment variable;
2. `RCU_INCEPTION_ENV_FILE`;
3. `~/.config/ras-computer-use/.env.inception`;
4. the plugin data directory;
5. the project's `.env.inception`;
6. the build checkout.

Requests go to `https://api.inceptionlabs.ai/v1/chat/completions` with the model without its prefix (`mercury-3`). Visual
judging runs through Gemini (`gemini-decision-2`) or OpenRouter.

### Gemini API (optional: `gemini-decision-2` judge & `gemini_4_live` pilot)

`GEMINI_API_KEY` (or `GOOGLE_API_KEY` if unset) powers both:

- **Native visual judging (`gemini-decision-2`)** via `POST https://generativelanguage.googleapis.com/v1beta/decisions`
  (`ask`, `check`, `mark"…"` grounding, and `ActionCritic`). It evaluates closed-ended `noul` (`[0, 1]`), `choice`, and
  `score` questions in a single prefill pass with 0 output tokens. The key is sent strictly in `x-goog-api-key`.
- **Opt-in `gemini_4_live` stateful visual pilot** over `v1beta` `BidiGenerateContent` WebSockets (`models/gemini-4-live`).

It follows the same `chmod 600` file rules and search order, checking `RCU_GEMINI_ENV_FILE` /
`~/.config/ras-computer-use/.env.gemini` (and `.env.gemini`) first, then falling back to `chmod 600` `.env`
(`RCU_ENV_FILE` / `~/.config/ras-computer-use/.env` / `.env`). The key is never printed, logged, or echoed
in errors. A persistent WebSocket connection does not guarantee server-side KV cache reuse (only server-reported
`cachedContentTokenCount` is recorded).

### Local OpenAI-compatible server (optional, zero API key)

Set `RCU_LOCAL_BASE_URL` or `RCU_PLANNER_BASE_URL` (for example `http://127.0.0.1:11434/v1` for Ollama, LM Studio, or
an MLX server) to route planning requests to a local OpenAI-compatible `/chat/completions` endpoint without an
OpenRouter key.

### User config files (`config.toml` / `config.env`)

For persistent settings—especially under Codex, which does not forward environment variables to plugins—place settings
in `~/.config/ras-computer-use/config.toml` or `~/.config/ras-computer-use/config.env` (or under `$XDG_CONFIG_HOME`).
Non-secret config files must be regular files (not symlinks) owned by you, accept `KEY = "value"` or `KEY=value` pairs
for the behaviour variables below, and ignore secret keys (`OPENROUTER_API_KEY` and `INCEPTION_API_KEY` stay
exclusively in `chmod 600` `.env` files).

Diagnostics:

```bash
rcu doctor
```

## Behaviour

| Variable | Default | Effect |
|---|---|---|
| `RCU_PLANNER_MODEL` | `anthropic/claude-haiku-5.5` | The model that writes plans: an OpenRouter model id, a local model id when `RCU_LOCAL_BASE_URL` / `RCU_PLANNER_BASE_URL` is set, or a Mercury model (`mercury-3`, the `inception/` prefix optional), which needs `INCEPTION_API_KEY`. Plans are asked for without reasoning, so a model that cannot turn it off is refused by its provider. |
| `RCU_LOCAL_BASE_URL` / `RCU_PLANNER_BASE_URL` | unset | OpenAI-compatible base URL (e.g. `http://127.0.0.1:11434/v1`) for local planning without an OpenRouter key. |
| `RCU_HANDOFF_MS` | `55000` | The longest the MCP server holds a call before it answers with a job id instead of the result. Keep it below the host's tool timeout. Values outside 5000–600000 are brought into that range. |
| `RCU_STRUCTURED` | on | `0` (or `rcu mcp --no-structured`) leaves `structuredContent` out of tool results (for a host that mishandles it). The text result is the same either way. |
| `RCU_NO_REMOTE_IMAGES` | unset | `1` disables every remote image use (`ask`, visual checks, grounding of `mark"…"` targets). Accessibility text still goes to the planner. Local Apple Vision (`m#`, `ocr_contains`, `region_color`) stays available. |
| `RCU_PRIVACY_CEILING` | `full` | Process-wide 2D privacy ceiling (`inference` × `disclosure`) applied before constructing any model client or warmup probe: `full`, `structural`, `local_engine` / `local_only` (loopback-only + `structural` disclosure, which disables planning/judges and remote warmup), `local_full` (loopback-only + `full` disclosure, permitting local loopback **planning** — `JudgeFactory` excludes local OpenAI-compatible clients from its remote judge, automatically falls back to an available local `FoundationModels` judge on macOS 27+ when no cloud client is configured, and treats `RCU_LOCAL_JUDGE=1` as a preference to use the local judge first or in hybrid mode alongside a cloud judge under `full`), or `<inference>:<disclosure>`. Unrecognized non-empty values fail closed to `local_engine`. |
| `RCU_LOCKS_DIR` | `~/Library/Application Support/ras-computer-use/locks` | Directory for cross-process `desktop.lock` and per-process assistive-flag locks (kept outside `Caches` so cache eviction cannot split lock inodes). |
| `RCU_CURSOR` | `auto` (`off` under `CI` / `RCU_BENCH=1`) | Visible `Stage` cursor overlay in `RCU.app`: `auto`, `on`, or `off`. |
| `RCU_HUMAN_GLIDE` | `on` (`off` under `CI` / `RCU_BENCH=1`) | `0` disables the asymmetric Fitts's-Law pointer glide (with optional subtle overshoot on long moves, eased scroll gliding, and tapered pen follow-through) before foreground clicks, drags, scrolls, moves, and between `draw` strokes (background delivery never glides). |
| `RCU_HUD` | `auto` (`off` under `CI` / `RCU_BENCH=1`) | Native `Opt+Space` floating command HUD in `RCU.app`: `auto`, `on`, or `off`. Microphone access stays off unless explicitly started with user consent. |
| `RCU_RECORD_FAILURES` | unset (`off`) | `1` opts in to redacted failure recording (still requires explicit per-session consent and tears down immediately on stop/quit; no automatic pixel DVR). |
| `RCU_ATTENTION` | `background_first` | Process-wide attention ceiling (`strict_background`, `background_first`, `foreground`). `strict_background` refuses focus activation, Space switches, physical cursor moves, and pasteboard writes. |
| `RCU_KERNEL` | `portable` | Backend selection for `rcu mcp`: `portable` (default) runs the full in-process backend; `app` or `auto` opts in to connecting to `RCU.app` via mutually authenticated Mach XPC (`de.raslan.rcu.xpc`, with fallback to `portable` when unreachable). `RCU.app` shares the full `look` pipeline (including `find`, `query`, `overlay`, `probe`, `topology`, `region`, `zoom`, `canvas_rect`, `under`, `focused_only`) and `act(image:)` / failure screenshots with `portable`; for host-scoped file exclusion, `look(compare:)`, `act` `visual_match`, `decompose_image`, and `program_file` remain restricted to `portable` (and `ask` currently runs on `portable`). |
| `RCU_ALLOW_ADHOC_IPC` | unset | `1` opts in to ad-hoc signed XPC IPC for local development builds (ignored when `RCU_REQUIRE_SIGNED_IPC=1`). Because ad-hoc signing identifiers are self-asserted, ad-hoc IPC **also** requires pinned CDHashes via `RCU_ADHOC_SERVER_CDHASH` (on the bridge) and `RCU_ADHOC_CLIENT_CDHASHES` (comma-separated, on `RCU.app`). Default is fail-closed for ad-hoc builds. |
| `RCU_REQUIRE_SIGNED_IPC` | unset | `1` unconditionally rejects ad-hoc signed XPC peers connecting to `RCU.app` (signed builds with a Team ID already enforce anchored team + signing identifier). |
| `RCU_PILOT_MODE` | `off` | Opt-in stateful visual pilot routing: `off` (default), `explicit` (enables the `rcu steer` closed-loop CLI command backed by `MicroSteerRunner` + `PilotFactory`), or `auto_cold_visual` (intended only after a passing 4-way ablation via `scripts/host-bench/ablation.py`). `ExecutionMachine`, `IRSimulator`, and `DualRunShadow` remain experimental library components; the live engine runs `IRAdmitter` then executes the admitted program. |
| `RCU_PILOT_PROVIDER` | `gemini_4_live` | Pilot backend: `gemini_4_live` (primary), `local_loopback` (MLX/vLLM/Ollama; note a loopback URL alone does not guarantee offline privacy), or `openrouter`. GPT-Live is excluded. |
| `RCU_PILOT_MODEL` | `google/gemini-2.5-flash` (OpenRouter) / `RCU_PLANNER_MODEL` (loopback) | Model ID used by `openrouter` or `local_loopback` pilot adapters. |
| `RCU_JUDGE_PROVIDER` | `auto` | Visual judge routing: `auto` (prefers native `GeminiDecisionJudge` when `GEMINI_API_KEY` is configured, else OpenRouter `DecisionJudge`), `gemini`, or `openrouter`. Also powers opt-in `act(critic: "<intent>")` (defaults to `fovea` and compares clean before/after crops. Only one measured draw stroke with no other mutations, uncertain delivery, user interruption or target change can trigger one `cmd+z`. A fresh crop must show restoration for `auto-undid (verified)`. Inspect the current state after `undo_unverified` or `undo_failed`) and `rcu steer` post-turn checks. |
| `RCU_GEMINI_DECISION_MODEL` | `gemini-decision-2` | Model ID for the native Gemini Decisions API judge (`POST /v1beta/decisions`, 0 output tokens). |
| `RCU_GEMINI_DECISION_RESOLUTION` | unset | Optional image resolution sent to `gemini-decision-2` (`low`, `medium`, `high`, or `ultra_high`; image-only). |
| `RCU_GEMINI_LIVE_MODEL` | `gemini-4-live` | Gemini Live model ID for the `gemini_4_live` pilot adapter. |
| `RCU_GEMINI_THINKING_LEVEL` | `minimal` | Thinking level for `gemini-4-live`: `minimal` (lowest latency) or `low` / `medium` / `high` (background reasoning; `thinking_budget` and `XHIGH` are unsupported). |
| `RCU_YIELD` | on | `0` stops foreground input from waiting while someone is using the mouse or keyboard. |
| `RCU_YIELD_WAIT` | `20` | Seconds that foreground input waits for the person to pause (one second of idle) before giving up. |
| `RCU_AX_WORKERS` | `4` | Parallel accessibility readers per snapshot (clamped to `1`–`12`). |
| `RCU_CAPTURE_WARM_MS` | `20000` | How long the window acted on last keeps its low-resolution capture stream after the last input, so the next call does not wait for a new one before its input (about 150 ms or more). macOS shows its screen-recording indicator while the stream runs. `0` stops it after 2.5 s like any other; at most 120000. |
| `RCU_SKILLS_DIR` | `~/Library/Application Support/ras-computer-use/skills` | Where learned skills are stored. |
| `RCU_LOG_DIR` | `~/Library/Logs/ras-computer-use` | Where the model log (`models.jsonl`: latency, tokens, cost; no content) is written. |

A call is normally answered when its run ends, at most about 3 s after its `time_budget_ms`. `RCU_HANDOFF_MS` only
matters for runs with a longer budget than the host waits for, and for calls that wait for another call to finish.

### Visual steering

Enable `rcu steer` with `RCU_PILOT_MODE=explicit`. For drawing, pass `--canvas-rect x,y,w,h` in normalized
window coordinates or let the pilot bind the observed window with `frame canvas = w1@(x,y,w,h)`.
Each turn allows eight steps, 240 points per relative cursor move, 24 waypoints per stroke and 40 native
mutations. Each draw subpath counts separately. Fills and stroke bank references are unavailable in steering.

Automatic rollback requires a single certain draw with no other mutations and a clean before/after comparison.
Only verified restorations count toward `undoCount`. A pilot-requested `key cmd+z` must run alone after a single
certain draw in the same window. Steering limits consecutive undos to three.

A judge checks the original visual goal against a fresh window image. A rejected finish returns feedback to
the pilot. Without a judge, including with `--no-critic`, a finish is labeled `unverified`. The JSON report
includes `verified`, and only verified completion exits with code 0.

## Diagnostics

Each of these prints extra detail to stderr when set. Stdout of `rcu mcp` carries only MCP messages.

| Variable | Prints |
|---|---|
| `RCU_DEBUG_SNAPSHOT=1` | Accessibility walk timing, batch fallbacks, extra reads and reasons for rejecting cached snapshots. |
| `RCU_DEBUG_PROBE=1` | What the background-effect probe measured. |
| `RCU_DEBUG_SELECTION=1` | Content-free plan candidate ids, admission reasons and score parts. |
| `RCU_DEBUG_DRAFTS=1` | Each planner draft as received. |
| `RCU_DEBUG_STEPTIME` | Per-step timing for barriers, actions and waits, plus snapshot cache decisions. |
| `RCU_DEBUG_MARKS` | How `mark"…"` targets were grounded. |
| `RCU_DEBUG_ROWS` | Row-highlight confirmations in item views. |

`RCU_DEBUG_DRAFTS` prints plan text, which can include text from your apps.

## Data locations

| What | Where |
|---|---|
| Learned skills | `~/Library/Application Support/ras-computer-use/skills/` (`rcu skills list\|show\|forget`; 2 matching verified runs required before automatic replay) |
| Cross-process locks | `~/Library/Application Support/ras-computer-use/locks/` (`desktop.lock`, `desktop.owner.json`, `assistive-*.admin\|.readers\|.json`) |
| Model log | `~/Library/Logs/ras-computer-use/models.jsonl` |
| User key & config files | `~/.config/ras-computer-use/.env`, `.env.inception`, `.env.gemini`, `config.toml`, `config.env` |

The plugin never writes into another plugin's data directory.
