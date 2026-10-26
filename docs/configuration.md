# Configuration

Configuration lives in environment variables and two optional key files. For the MCP server, set environment variables in
the host's environment. Codex does not forward environment variables to plugins, so with Codex use the key files.

## API keys

### OpenRouter (required)

`OPENROUTER_API_KEY` is searched in this order. The first source that has it wins.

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

### Inception (optional fallback for planning)

`INCEPTION_API_KEY` adds a direct route to Inception's API for Mercury. It is used when OpenRouter fails or is slow (it
joins a planning round at its first hedge). It is searched like the OpenRouter key:

1. the environment variable;
2. `RCU_INCEPTION_ENV_FILE`;
3. `~/.config/ras-computer-use/.env.inception`;
4. the plugin data directory;
5. the project's `.env.inception`;
6. the build checkout.

Requests go to `https://api.inceptionlabs.ai/v1/chat/completions` with model `mercury-2.5`. Luna (visual questions) is
only available through OpenRouter.

Diagnostics:

```bash
rcu doctor
```

```bash
rcu dev models --mercury-only --mercury-route inception
```

```bash
rcu dev plan --mercury-route inception --app TextEdit "Create a new document"
```

`--mercury-route` accepts `auto`, `openrouter` or `inception`. It applies to that diagnostic command only.

## Behaviour

| Variable | Default | Effect |
|---|---|---|
| `RCU_NO_REMOTE_IMAGES` | unset | `1` disables every remote image use (`ask`, visual checks, grounding of `mark"…"` targets). Accessibility text still goes to the planner. |
| `RCU_YIELD` | on | `0` stops foreground input from waiting while someone is using the mouse or keyboard. |
| `RCU_YIELD_WAIT` | `20` | Seconds that foreground input waits for the person to pause (one second of idle) before giving up. |
| `RCU_MARK_HINTS` | unset | A JSON file that maps words of a `mark"…"` description to a screen rectangle in points, for example `{"foreground colour swatch": [246, 70, 14, 14]}`. Useful for unlabeled controls when the visual model is unavailable. |
| `RCU_AX_WORKERS` | `2` | Parallel accessibility readers per snapshot. |
| `RCU_SKILLS_DIR` | `~/Library/Application Support/ras-computer-use/skills` | Where learned skills are stored. |
| `RCU_LOG_DIR` | `~/Library/Logs/ras-computer-use` | Where the model log (`models.jsonl`: latency, tokens, cost; no content) is written. |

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
| `RCU_DEBUG_RECIPES`, `RCU_DEBUG_SIZE` | Painting: GUI recipes and brush-size entry. |
| `RCU_DEBUG_STROKES=<dir>` | Painting: writes the captures of the probe strokes into the folder. |

`RCU_DEBUG_DRAFTS` prints plan text, which can include text from your apps.

## Benchmark provenance

`rcu bench suite record` reads these variables when the matching option is not given. See
[bench/suite/README.md](../bench/suite/README.md).

| Variable | Recorded as |
|---|---|
| `RCU_HOST_MODEL` | the exact host model |
| `RCU_HOST_EFFORT` | the host's reasoning effort |
| `RCU_BUILD_ID` | the build under test, for example the plugin binary's SHA-256 |
| `RCU_PROTOCOL` | the comparison protocol, for example `interleaved-ABAB` |

## Data locations

| What | Where |
|---|---|
| Learned skills | `~/Library/Application Support/ras-computer-use/skills/` (`rcu skills list\|show\|forget`) |
| Model log | `~/Library/Logs/ras-computer-use/models.jsonl` |
| User key files | `~/.config/ras-computer-use/.env`, `.env.inception` |

The plugin never writes into another plugin's data directory.
