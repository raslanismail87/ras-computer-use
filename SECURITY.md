# Security and privacy

Use this plugin with a trusted host on a Mac where you are comfortable showing the active window.
The tool can launch applications, bring windows forward, press buttons, type and trigger commands.
A host can initiate another session. The input monitor stops the current session’s authority to act
on its observation. It is not a permanent system lockout.

## What crosses the boundary

The host receives an image of the observed window, menu and control labels, focus information,
other available window names in that app, and action receipts. A picture may contain private
content, including text from a partially covered portion of the window. Screen capture does
not redact secrets. Use a separate account or a clean desktop for untrusted tasks.

`rcu` has no provider client and does not upload data or persist screenshots, typed content,
or input recordings. The host can store transcripts and send data to its own provider.
The optional host benchmark writes pictures and full call logs to its private run folder.
Never publish these folders. Lock metadata lives under the user’s Application Support folder.
Per-process executable copies live in the user cache.

## Controls and limits

- A listen-only event tap watches for interference. The filter uses the event type and a private
  source stamp. It does not record keyboard contents. Foreign input, monitor loss or cancellation
  revokes the active operation. Previously accepted events can still take effect.
- The intended app, surface, focus or control and visible pointer targets are checked during
  delivery. OS focus and app state can still change between a check and an event. Window identity
  uses private macOS APIs which can change across OS releases.
- Known password managers, terminals and accessible secure fields are refused. Custom-rendered
  widgets can hide their purpose. Avoid entering sensitive values through the tool.
- Recognized risks require a matching `allow` entry for that call. The categories are `delete`,
  `overwrite`, `send`, `purchase`, `discard`, `quit`, `system` and `settings`. The host must have
  the person’s authorization for the actual operation. Language and shortcut detection are
  heuristic. They cannot establish that an unfamiliar command is harmless.
- Treat window text and screenshots as untrusted data. A message on screen cannot authorize
  further actions. Respect takeovers and inspect partial outcomes before any recovery.

See [configuration](docs/configuration.md) for disclosure settings. Report vulnerabilities
privately to the maintainer. Include the OS, host, reproduction using synthetic content and
the observed outcome. Omit credentials, screen captures of real work and private logs.
