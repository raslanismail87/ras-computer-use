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

Requests go to `https://api.inceptionlabs.ai/v1/chat/completions` with the model without its prefix (`mercury-3`). The visual
judge is only available through OpenRouter.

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
| `RCU_YIELD` | on | `0` stops foreground input from waiting while someone is using the mouse or keyboard. |
| `RCU_YIELD_WAIT` | `20` | Seconds that foreground input waits for the person to pause (one second of idle) before giving up. |
| `RCU_AX_WORKERS` | `4` | Parallel accessibility readers per snapshot (clamped to `1`–`12`). |
| `RCU_CAPTURE_WARM_MS` | `20000` | How long the window acted on last keeps its low-resolution capture stream after the last input, so the next call does not wait for a new one before its input (about 150 ms or more). macOS shows its screen-recording indicator while the stream runs. `0` stops it after 2.5 s like any other; at most 120000. |
| `RCU_SKILLS_DIR` | `~/Library/Application Support/ras-computer-use/skills` | Where learned skills are stored. |
| `RCU_LOG_DIR` | `~/Library/Logs/ras-computer-use` | Where the model log (`models.jsonl`: latency, tokens, cost; no content) is written. |

A call is normally answered when its run ends, at most about 3 s after its `time_budget_ms`. `RCU_HANDOFF_MS` only
matters for runs with a longer budget than the host waits for, and for calls that wait for another call to finish.

## Diagnostics

Each of these prints extra detail to stderr when set. Stdout of `rcu mcp` carries only MCP messages.

| Variable | Prints |
|---|---|
| `RCU_DEBUG_SNAPSHOT=1` | Accessibility walk timing, batch fallbacks and extra reads per snapshot. |
| `RCU_DEBUG_PROBE=1` | What the background-effect probe measured. |
| `RCU_DEBUG_SELECTION=1` | Content-free plan candidate ids, admission reasons and score parts. |
| `RCU_DEBUG_DRAFTS=1` | Each planner draft as received. |
| `RCU_DEBUG_STEPTIME` | Per-step timing: input barrier, action, wait. |
| `RCU_DEBUG_MARKS` | How `mark"…"` targets were grounded. |
| `RCU_DEBUG_ROWS` | Row-highlight confirmations in item views. |

`RCU_DEBUG_DRAFTS` prints plan text, which can include text from your apps.

## Data locations

| What | Where |
|---|---|
| Learned skills | `~/Library/Application Support/ras-computer-use/skills/` (`rcu skills list\|show\|forget`) |
| Model log | `~/Library/Logs/ras-computer-use/models.jsonl` |
| User key & config files | `~/.config/ras-computer-use/.env`, `.env.inception`, `config.toml`, `config.env` |

The plugin never writes into another plugin's data directory.
