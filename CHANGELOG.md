# Changelog

## Unreleased

### Added

- `rcu-bench`, a pointer benchmark with seeded, graded tasks: trace an outline, drag a handle onto a ring, click a
  moving dot. Its own window scores what it received. `oracle` mode sends `act` programs written from the task's
  geometry to one `rcu mcp` server, as a host does (input delivery and latency); `do` mode gives `rcu do` the goal
  in words (the whole engine).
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
- Results say which kinds of input a call switched to real input and, for `act`, which steps showed no effect in the
  background and were not sent again.

### Changed

- The window acted on last keeps its low-resolution capture stream for 20 s after its last input
  (`RCU_CAPTURE_WARM_MS`), instead of 2.5 s. A host that thinks between calls no longer waits about 150 ms or more
  for a new stream before each input: with 4 s between calls, a click reached the app in 24–46 ms instead of
  151–161 ms. A window's stream is also no longer restarted on its second use when ScreenCaptureKit placed the window
  a point or two off the window server's bounds.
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
- In `act`, a double or right click without an expectation is no longer sent again as real input when it shows
  nothing; `dclick e5 -> exists @AXTextField` keeps that. Planned runs keep it.
- Typing or pasting whose readable field shows nothing of the first key, while the app stays silent and unchanged, is
  typed once more as real input instead of failing, except typing meant to replace text selected by `key cmd+a`.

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
- Background input that showed no visible effect (a click that missed a moving target, a click on an empty or
  already-painted canvas, a shortcut with nothing to do) no longer switches the app to the real pointer and keyboard.
  After three such deliveries in a row the server brought the app to the front for every later input of that kind
  until it quit. Input now stays in the background unless a step's own evidence shows it was dropped, and a repeat as
  real input that proves its effect switches that kind of input for the rest of that call only.
- A step goes again as real input only when complete snapshots show no change: an app that did not answer in time, or
  a tree cut at its element limit, no longer counts as unchanged.
- A planned run no longer reports `succeeded, verified` when its own checks show only a step on the way. In
  macOSWorld tasks, 4 of 10 runs did that: a search field holding "System Report" passed for the System Report page,
  and an opened Focus pane passed for blocking distractions. When the planner's checks show only a window, element or
  focus, or text the run typed itself (unless the goal asks for that text), the screen is now asked whether it shows
  the goal's result. A "no" leads to a replan and then to `needs_help`. If the judge cannot answer, the run is
  unverified. A control's value, text the goal names, files, formatting and colours still prove the result without a
  look, and `act` programs are still judged by their own checks.
- Real input (`foreground`, and every hand-back to the person's app) reaches the app it is meant for. rcu asked an app
  to come forward by marking it `AXFrontmost`, which on recent macOS only marks it frontmost for Launch Services: the
  keys stayed with the app before it, and rcu, reading the front app from NSWorkspace, took it as done. Typed text and
  shortcuts then went to that other app (Finder, in macOSWorld tasks). The front app is now the window server's front
  process, and an app is brought forward by asking it to activate, then the window server, with `AXFrontmost` last.
- Controls scrolled out of their window (the lower rows of a settings pane taller than its window) are marked
  `out of view`, and a click on one is a press, where the pointer would have missed the window.
- A run that clicks or presses the same control in three rounds counts as stuck, even when something else on screen
  changed each time; the planner is told to reach the goal another way. System Settings runs clicked the same row up
  to ten times.
- Window-addressed pointer input is self-tested: when the window server's event record no longer has the layout rcu
  writes, input goes to the front instead of to the process alone, where apps drop presses.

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
