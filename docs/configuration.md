# Configuration

`rcu` runs locally without a provider, API key, account or auxiliary service. The host can still send
the content it receives to a remote model. Set policy in the environment inherited by the server.
The same two uppercase assignments can be placed in `~/.config/ras-computer-use/config.env` or
`config.toml`, relative to `XDG_CONFIG_HOME` when set. The reader accepts simple `NAME=value`
lines, optional quotes and comments. The TOML file takes precedence over the env file, then the
process environment wins. Use a user-owned regular file with no group or world write access.

| Setting | Meaning |
| --- | --- |
| `RCU_PRIVACY_CEILING` | Defaults to `full`. `local_full`, `local-full`, `configured:full` and `local_only:full` also permit window images to the host. Structural, unknown and other values block live tools. |
| `RCU_ATTENTION` | Defaults to `foreground`. `fg`, `auto` and the legacy fallback preferences `background_first` and `background-first` permit foreground control. `background`, `strict_background` and unknown values prevent a session. |

A value permitting live control always means visible, foreground input. An old configuration that
requires background operation or forbids pictures cannot be used with this engine. The server
does not send content directly to a model even when `full` is set.

## Transport

`rcu mcp` serves JSON-RPC on standard input and output. `rcu session` uses the same engine and
accepts one JSON object per line. `rcu doctor` checks system grants without sending input.
The optional `RCU_PRIVATE_COPY_POOL=0` environment setting gives each server a fresh executable
copy instead of a reusable, exclusively locked slot in the user cache. Keep the default lock
directory shared across all instances.

There are no settings for speed profiles, fallback delivery, learned skills or background jobs.
Use `duration_ms` only when a specific drag duration matters.
