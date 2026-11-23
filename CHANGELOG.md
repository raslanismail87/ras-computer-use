# Changelog

## Unreleased

### Added

- `act` is a first-class tool, always loaded with the plan-language grammar in its description. It takes a program
  inline or from a file (`program_file`), named `inputs`, a time budget, a step limit and an optional screenshot. A
  program file must be a regular file owned by the user; environment and key files are refused.
- Plan language: `draw` (SVG path data or point lists, optional pen pressure, one input batch), `paste` (bulk text and
  tab-separated tables, pasteboard restored), `keydown` / `keyup`, `with <mods>` on pointer actions, horizontal
  `scroll`, window refs as targets, the `contains` check, Tab and Return in typed text (`\t`, `\n`), and computed
  values from numeric inputs (`{=n*2}`).
- `style` checks read alignment, font size and font besides bold, italic, underline and strikethrough, and say what
  the text shows when they are not met.
- `do` takes named `inputs` and `max_steps`. The CLI mirrors both tools: `--input name=value`, `--input name=@file`,
  `--max-steps`, `--budget-ms`.
- Result status `completed` for a caller-written program that names no outcome to verify, and `structuredContent` on
  results without a picture.
- Apps are found by their localized names, through Launch Services as well as the running app.
- Warm start: after the MCP handshake the server resolves keys and opens the model connection in the background.
- `RCU_HANDOFF_MS`, `RCU_STRUCTURED` and `RCU_PLANNER_MODEL`.

### Changed

- The default planner is Claude Haiku 5.5 through OpenRouter, so one OpenRouter key serves planning and visual
  questions. Mercury remains available with `RCU_PLANNER_MODEL=mercury-3` and an Inception key (OpenRouter no longer
  serves it). `rcu doctor` shows the planner model and the key it uses.
- Visual questions go to Nace Drex Max, which answered a comparison of checks and control choices without a
  confidently wrong answer, at Luna's latency and lower cost. Requests with more than four images go to GPT-6 Luna
  Decisions, which also answers when Drex Max fails or is held back.
- Background input: pointer and keyboard input go to the observed window. They reach background and covered windows
  without moving the cursor, taking focus or touching the person's frontmost app.
- Verification proves the result itself: formatting is read from the text, values must match whole, saved files must
  be written after the last change, text a goal replaces must end up exactly as asked, and formatting a goal gives one
  line must not spread to the other lines it enters. An answer read from the screen is marked as such.
- Planning: a draft is sent back when it uses refs the observation does not show, guesses a window title, leaves a
  table cell uncommitted, mistypes text the goal quotes, writes into an open document when the goal asks for a new one,
  or only inserts text the goal asks to replace. Later rounds see earlier steps by role and name and do not repeat
  work already done.
- Safety: a run never chooses a document the goal does not name. Keyboard shortcuts are judged as the commands they
  run, input aimed at a control that takes no text is judged as a click on it, password fields are refused before
  anything is written, and denied apps are refused before launch and in `look` and `ask`. Replacing a file the run
  itself created needs no confirmation.
- `act` reads programs strictly: a line that is no step, handler, `done:`, `param`, `template:` or comment rejects the
  program, as do repeated step numbers and out-of-range amounts.
- Labels and window titles match as a regex and as the literal text; `@Role#identifier` matches only that identifier.
- Absence is concluded only from complete reads: an app that does not answer in time, or a snapshot cut at a limit,
  proves nothing gone.
- Calls are answered when their run ends and become jobs only when they would outlive the hand-off ceiling. `job`
  rejects unknown actions, `cancel` returns where the work ended, and finished jobs are released once read.
- Skills: values a run checks or enters for a parameter are learned as that parameter, a calculation fills no
  parameter, and the store is safe to share between processes.
- Models: rate limits are waited out within the run's budget, a refused request no longer closes the whole route, and
  the server picks up a key added after it started.

### Fixed

- Signals and a closed stdin stop input cleanly before the process exits; a host that has gone away no longer stops
  the server.
- Screen capture no longer stops working for every session at once. macOS's capture service takes all processes of
  one executable path for one client: when one of them ended while another held a capture connection, it refused that
  path, the survivor retried its connection nonstop, and every capture from that binary timed out until the survivor
  ended. `rcu mcp` now runs from a private clone of its binary (`~/Library/Caches/ras-computer-use/servers`, an APFS
  clone that takes no space), removed when the server exits; clones of killed servers are removed by the next server.
  An idle server also no longer connects to the capture service at startup.
- `make plugin` swaps the new binary into place, so servers that are already running keep theirs.
- Typing is checked against the field it was meant for: the first character goes alone and must arrive before the rest
  is sent, and typing or pasting that leaves a readable field unchanged fails instead of reporting `ok`.
- Text and plain keys for an app in the background are refused while its keyboard focus is in a window that is not
  shown (a Qt tool panel hides while its app is inactive); they used to reach the main window, where letters are
  shortcuts. Such a panel is no longer re-activated before keys, which hid it.
- Observations list windows on another Space (accessibility lists none there) from the window server and say so, and
  mark windows that accessibility lists but that are hidden. `look` reads once more when the app did not answer.
- `text"…"` targets read the window the text is drawn in (a dialog of its own, not the main window behind it), and
  match an underscore that text recognition read as a space. When nothing matches, the error points to `mark"…"`.
- A menu command that a blocking dialog disables, or that showed nothing while one is open, names the dialog instead of
  a missing selection.
- Goals that only ask what the app shows are answered from the observation first, without menu commands or bringing
  the app to the front; the answer says which window shows it and where.
- Formatting commands take effect in background AppKit apps, keys reach file panels of Qt apps, and shortcuts work on
  non-Latin keyboard layouts.
- Actions are faster: a step whose check proves its effect skips the effect probe, waits give up once the app has gone
  quiet, and effect probes read a low-resolution window stream instead of screenshots.
- Table cells keep their identity while they are edited, and an edit still open in a cell does not count as content.
- Sheets and alerts that an app also lists as windows no longer block their own controls, and `window "^$"` names a
  window without a title.
- Menus are read with bounded requests, and `look` and `act` number elements the same way in apps with several
  windows and in-place editors.
- Held keys and buttons are always released, strokes never go out faster than the display, and extreme scroll
  amounts are refused.

## 0.1.0

- Native macOS MCP server and CLI with `do`, `look`, `ask`, `act` and `job` tools.
- General-purpose planning from live accessibility observations, with continuation rounds for newly opened UI.
- Background-first accessibility, keyboard and mouse input with event-driven waits and bounded cancellation.
- Outcome verification for saved files, text, values, formatting and colors.
- Reusable skills learned from verified runs and checked against the current UI before replay.
- Safety checks for irreversible actions, secure fields and restricted apps.
- Localized control matching, OCR and visual grounding for unlabeled controls.
- Inception Mercury planning and OpenAI Luna visual judgments through OpenRouter, with an optional direct Inception
  fallback for planning.
- Plugins for Claude Code and Codex, API-key setup and diagnostic commands.
