# Contributor instructions

`ras-computer-use` is a native macOS automation plugin. One Swift executable (`rcu`) provides an MCP server and a CLI.
Read [CONTRIBUTING.md](CONTRIBUTING.md) for setup and [docs/architecture.md](docs/architecture.md) for execution contracts.

## Build and check

```bash
swift build -c release
swift test
make plugin
claude plugin validate plugin/ras-computer-use
```

`make plugin` builds the Apple silicon (`arm64`) binary in `plugin/ras-computer-use/libexec/rcu`.
Pass `APP_SIGN_ID=...` from the shell for Apple Development or Developer ID signing.
Never commit signing identities, hashes or build products.
Hosts that cache plugin files need their installed copy refreshed after rebuilding.

`scripts/host-bench` measures the engine across apps of different toolkits with a model as the host
([docs/benchmark.md](docs/benchmark.md), "Across toolkits"). Its tasks must stay general: each picks a kind of
interface, ends in files a script checks, and never needs an account, the network or a lasting change to the person's
settings. After changing a verifier, run `python3 -I scripts/host-bench/selftest.py`.

## Module boundaries

- `RCUCore`: platform-free types and task execution. Foundation only; no AppKit, ScreenCaptureKit or networking.
  The host decides the next turn. Desktop operations go through `DesktopIO`.
- `RCUMac`: macOS accessibility, capture, OCR, apps and input.
- `RCUModels`: existing policy configuration through `Secrets`.
- `RCUServer`: MCP transport, tool schemas and handlers.
- `rcu`: CLI and composition of concrete implementations.
- `RCUBench` and `rcu-bench`: the pointer benchmark ([docs/benchmark.md](docs/benchmark.md)). Seeded tasks and scoring
  are platform-free; the executable drives the `rcu` binary from outside and never links the engine's concrete parts.

## Creative freedom

- Choose the approach that best achieves the user's goal. Experiment with new tools, interaction models and
  architectures. Treat the current implementation as a starting point.
- Use generated drawing paths, reference tracing, custom gestures, app-specific workflows and scripted sequences
  when they help. Reuse useful steps and adapt them to the live interface.
- Keep benchmark answers and hidden fixture data out of the engine. Judge creative work by the requested result.

## Development rules

- Use Swift 6 strict concurrency. Confine C-callback state to dedicated `@unchecked Sendable` classes.
- Use event-driven, explicitly bounded waits. Do not add fixed sleeps to engine code; input pacing is the exception.
- Keep comments focused on non-obvious constraints. Use Swift Testing and synthetic data for regression tests.
- Keep stdout of `rcu mcp` exclusively for JSON-RPC. Diagnostics go to stderr.
- Never read, print or log credential files or API keys. Resolve keys through `RCUModels.Secrets`.
- Do not commit credentials, personal paths, captured app content, chat transcripts, logs or generated outputs.
- Store learned skills under `~/Library/Application Support/ras-computer-use` and model telemetry under
  `~/Library/Logs/ras-computer-use`. Do not write into `PLUGIN_DATA` or `CLAUDE_PLUGIN_DATA`.
- `rcu mcp` runs from a private clone of its binary (`PrivateCopy`): replayd refuses every process of an executable
  path once one of them ends beside another that captures. Keep long-lived processes that capture on their own path.
- Read the frontmost app through `Apps.frontmostPid` (the window server's front process), never NSWorkspace or
  `AXFrontmost`: those also name an app that only believes it is active, and NSWorkspace goes stale without a run loop.
- Update user documentation when behavior changes. Keep agent instructions in this file, not `CLAUDE.md`.
- Do not create or switch Git branches unless explicitly requested.

## Preserve these guarantees

The current engine has one foreground tool. Keep the rules below for retired features such as planning,
background delivery and skill replay if those features return. See [docs/live.md](docs/live.md) for the migration.

- Arm the takeover monitor before activation and keep it through the last valid frame. A foreign event
  invalidates the frame, cancels remaining actions and releases held buttons and modifiers.
  Once the desktop is idle, an authorized task may continue automatically from a fresh observation.
  Check what took effect first and respect any explicit pause or stop.
- Use the real pointer and the current picture's coordinates. Never replay uncertain input automatically.
- Every UI-driving tool call holds the `DesktopLease` and runs under an `OperationContext`. Cancellation or deadline
  expiry revokes its signal; only key/button releases and the hand-back of a background app (`settle`) may follow.
  Release the lease only after mutations stop.
- Input belongs to the observed app and window. Recheck focus, visibility and occlusion before delivery. Dialogs and
  sheets block their parent window; off-screen windows must be activated before input.
- Background input leaves the person's frontmost app alone: it is never deactivated, re-keyed or sent events. An app
  told it is active for a run (`BackgroundFocus`) is told otherwise when the run ends, except while it is in front
  for real or shows a menu or popover that would close.
  The Command-click that makes its window key is followed by the modifier keys as rcu holds them: a toolkit that
  reads modifiers from every event keeps Command held otherwise.
- Accessibility actions must not overtake queued input: send a press through the same queue as a click where the
  control takes one, wait for quiet otherwise, and confirm a dialog no sooner than `TaskEngine.confirmPacingMs` after
  the action before it. An accessibility action on an AppKit app is followed by an event that changes nothing
  (`MacDesktop.endEvent`): AppKit takes a change into the document at the end of an event, and an edit left waiting
  for the app's next event is taken in during the command that follows, where a save locks the app for good. A
  command on the document (`TaskEngine.isDocumentCommand`: Save, Close, Print and their like) also follows the step
  before it no sooner than `TaskEngine.commandPacingMs`.
- A planned run never chooses an existing document the goal does not name; that refusal is not lifted by `allow`.
- Accessibility success does not prove an effect. Retry only when there is evidence the first action was not applied;
  an uncertain receipt must never cause immediate duplicate input.
- An uncertain receipt or a probe that saw nothing never changes how later input is sent, and the desktop keeps no
  record of earlier deliveries. Real input after background input needs the engine's evidence (an unmet expectation, a
  planned dclick/rclick, or unread typed text, with 2 s of silence and complete snapshots that digest alike), is one
  repeat per step, and switches a kind of input for the rest of the call only after the repeat proved its effect.
- A snapshot the app did not finish answering, or one cut at a limit, proves nothing absent, and content the app draws
  itself (a window that exposes only its title bar, a canvas) proves nothing unchanged.
- Resolve targets against live UI. Ambiguous matches stay ambiguous unless visual grounding meets `GroundingPolicy`.
  Anchor refs to fingerprints or window IDs; refs alone are not identities across snapshots, although `RefTable`
  keeps them from one snapshot to the next and never gives a number twice.
- A caller's refs name what the caller was last shown (`TaskEngine.ShownStates`): bind them there, never to whatever
  carries the ref now, and refuse a ref no observation showed the caller (one cut by a size limit or left out by
  `find` showed it nothing). What an `act` result reports of the app becomes what the caller was shown; report it
  only after the app was handed back and the person's own app is in front again, read as the caller's last
  observation was read, and never claim a change or its absence from a snapshot that was cut: nothing is gone, and
  nothing is new against a first snapshot that was cut.
- Reverify text focus immediately before typing. Do not send text or select-all to an unrelated field or non-text surface.
  Secure fields and denied apps remain refused. Classify risk from the resolved action, not its input transport.
- Derive the `GoalContract` before planning and preserve it across rounds and replans. Completion needs evidence of
  the requested result: fresh files, exact values, formatting, colors or the caller's criterion.
  A changed screen or an existing file alone does not prove success, and neither does the state of the control that
  was pressed: formatting is read from the text. Text in an editor still open in a table cell is not yet the table's.
  The planner cannot certify its own work: a planned check that shows only a window, element or focus, or text the
  run typed itself, needs the screen to show the goal's result, and a judge that cannot answer leaves it unverified.
- Reject malformed programs, unsupported expressions and unmet goal requirements. Plans may anticipate
  controls that appear later. Verify each target against the live interface before acting.
- Learn from experiments and failures. Verify a procedure before promoting it as a reusable skill.
- Bound provider calls and honor rate-limit delays within the operation deadline. Provider failure is not visual
  evidence. Preserve tool schemas and complete results when work continues as a background job.
