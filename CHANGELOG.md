# Changelog

## Unreleased

### Added

- **Wave 4.5 Studio-Grade Polish & Cross-Toolkit Reliability:**
  - **High-recall ANE OCR, Swing/Electron `>256`-char paste readback & drop-shadow-safe small-canvas detection:** Lowers `OCR.makeTextRequest` `minimumTextHeight` to `0.0035` and defaults `OCR.recognize` (and `MacDesktop.ocr` / `locatePopupItem`) to Apple Neural Engine `.accurate` mode for tight `11–12 pt` UI button and layer-row boxes; falls back to `kAXValueAttribute` UTF-16 length when `kAXNumberOfCharactersAttribute` is absent and retains a 512-char prefix in `MacDesktop.textReading` so `>256`-char pastes on Swing/Electron never trigger false `.notDelivered` duplicate pastes; skips a 3 px drop-shadow margin around candidate sheets in `VisionPerception.detectSheetViaBorderProjection`.
  - **Parenthesized `PlanDSL` conditions, opaque-popup `act` `cmd+a` & session-verified `done: file` idempotence:** Supports balanced grouping parentheses `(cond1 or cond2) and cond3` and `!(…)` in `PlanDSL` conditions (preserving `!check`/`!changed` rejection, taint checks, and serialization round-trips); permits explicit `act` `cmd+a` inside opaque zero-textfield floating popups and coordinate/mark-clicked non-AX controls while keeping normal unfocused AX form windows protected; tracks verified same-session writes on `TaskEngine` so follow-up `act` `done: file` checks accept unchanged non-empty no-op re-saves while keeping pre-existing files and `do` mode strictly verified.
  - **Peripheral docker exclusion in `look` canvas auto-framing:** Includes non-interactive docked chrome (`AXToolbar`, `AXTabGroup`, `AXTable`, `AXOutline`) and edge-hugging peripheral `AXScrollArea`/`AXGroup` panels that do not cover the window center (tiled for `detectCanvasFrame`'s compact-AX filter) in `look`'s exclusion frames so bright docker previews cannot distract `canvas_rect: "auto"`.
- **Wave 4.4 Cross-Toolkit Burn-Down & `AppAtlas` Macro Execution:**
  - **Live daemon app discovery, cold-window draw settle & popup compositing:** Pumps `CFRunLoopRunInMode` and merges live `CGWindowListCopyWindowInfo` PIDs + `CFBundleExecutable` names in `Apps.running` so externally launched apps resolve in daemon mode; adds a bounded first-stroke `leftMouseDown` settle in `EventPoster.draw` to prevent dropped initial drag points on freshly background-activated surfaces; composites compact on-screen same-PID sibling popups onto single-window captures and lowers paper-rect detection down to `0.6%` area with viewport-fallback border stability.
  - **Popup/slider `set`, save-panel key isolation & browser tab/launch idempotence:** Routes `set` on `AXPopUpButton`/`AXMenuButton` through `choosePopupItem` (including web `<select>` `AXMenuListPopup`/`AXMenuListOption` and keyboard prefix fallback) and adds proportional track click + bounded arrow-key adjustment for `AXSlider`; raises and focuses the save/open panel before sending `Cmd+Shift+G`; satisfies `launch`/`activate -> window "..."` immediately on pre-existing matching windows and adds bounded `cmd+t`/`cmd+n` settle + URL address-bar focus retry.
  - **`AppAtlas` macro injection in `act` & concise `scroll`/`set` guidance:** Automatically injects referenced per-app `AppAtlas` macros (`use <name>`) during `act` parsing in MCP and CLI without overriding caller `def`/`export def` blocks or shifting caller line numbers, and documents `scroll` sign (`dy < 0` down, `dy > 0` up) and `set` popup/slider usage in `Tools.swift` and `SKILL.md`.
- **Wave 4.3 Hybrid Vision Grounding, Smooth Pointer Physics & Clean Color Decomposition:**
  - **Hybrid `[e#]`+`[m#]` Set-of-Marks & chromatic swatch perception:** Projects compact unlabeled interactive AX controls from `seen.refs` onto `look(overlay: "marks"|"grid+marks")` screenshots as high-contrast amber `[e#]` pill badges alongside red `[m#]` visual marks (with overlap nudging across full-window, region, and zoom captures), limits `m#` suppression to labeled or badged AX controls, and adds a fast RGB-chrominance/color-step detector in `VisionPerception.perceive` so flat mid-luma color swatches and borderless toolbar icons reliably emit `m#` candidates.
  - **Continuous pixel scroll, drag drop-dwell & `hover` dwell physics:** Marks pixel wheel `CGEvent`s continuous (`scrollWheelEventIsContinuous = 1`) with bounded multi-tick pacing and pre-scroll hover settling for smooth trackpad scrolling and cursor-anchored zoom, adds a 1 px arrival micro-move and ~160 ms reaction-aware drop-target hover dwell to foreground non-CoreDrag drags, and extends PlanDSL `hover` with optional dwell milliseconds (`hover T [ms]`).
  - **Zero-speckle `ReferenceDecomposer` ink-fringe filtering & 1 px under-ink seam overlap:** Strips tiny low-clearance (`clearancePx < 1.85`) anti-aliased transition speckles from color layer masks before seed emission and contour tracing while preserving genuine compact round features (such as eye pupils/buttons) and standalone minority accents, and dilates non-dark color masks (`luma >= 75`) by 1 px strictly into bordering dark-ink pixels (`workLuma < 60`) so painted fills tuck cleanly under ink strokes without bleeding across adjacent bright colors.
- **Wave 4.2 Accuracy-First & Speed Architecture:**
  - **Inset closed-shape area-fill compiler (`fill=<diameter>` & `$refN:layer_k:fill`):** Compiles closed shapes and decomposed color layers (raised from 8 to 48 contour loops per layer in `ReferenceDecomposer`) with even-odd hole preservation into zero-bloat inset perimeter strokes, clearance-sized pressure-tapered acute-corner medial spines, and slope-adjusted serpentine (boustrophedon) interior scanlines, plus dab-safe straight-line pacing (`maxFastStraightStepPt = 18.0` pt) on standalone 2-point lines and fills.
  - **Polarity-safe `CanvasFrame` border guard & on-device `VisualComparison`:** Masks interior canvas pixels in `VisionPerception.extractBorderHash` and refreshes border fingerprints (`refreshCanvasBorder`) after canvas draw/click/drag steps so painting dark colors edge-to-edge never trips false `canvas frame changed` aborts while pan/zoom still invalidates immediately. Adds zero-key Apple Silicon visual fidelity comparison (`128×128` 8×8 SSIM + `±1 px` Sobel edge F1 + `3×3` regional CIELAB ΔE2000) exposed via `look(compare: "/abs/path.png")`, CLI `rcu look --compare`, and PlanDSL `visual_match [T] "/abs/path.png" [min=0.80]`.
  - **Vision-OCR-first sibling popup targeting & cold-Electron AX grace:** Locates sibling popup dialog rows (such as Qt `AXComboBox` popups) via on-device Vision OCR (`locatePopupItem`) before inset visible-sibling fallback, replaces fixed sleeps in `choosePopupItem` with bounded event-driven waits (`waitPopupClosed`), strictly routes non-editable `AXComboBox` `set` actions through popup selection with mismatch failure, and extends cold-Electron `AXManualAccessibility` grace to `1.2 s` (`2.0 s` initial deadline, 18 attempts) before `AXEnhancedUserInterface` escalation.
  - **Tier-0 deterministic safe selector healing & local judge parity:** Adds `<0.1 ms` zero-token `HealPolicy.deterministicMatch` (strictly unique compound-word whitespace folding and German/Nordic ASCII transliteration) ahead of `CandidateHealer` under `act(heal: "safe")`, introduces a `2.8 s` first-call cold deadline in `LocalFoundationJudge`, and aligns CLI `rcu ask` with `JudgeFactory.makeJudge` offline local-judge routing.

## 0.2.0

### Added

- **RCU 4.1 Surgical Hardening:**
  - Explicit `canvas_rect` persistence across subsequent `look(overlay: "canvas")` / `topology` calls + `canvas_rect: "auto"` reset, plus 2-opposing-edge flush-sheet detection and full-span chrome-bar pasteboard filtering in `VisionPerception.detectCanvasFrame`.
  - Sibling popup `dialog` window discovery (`findPopupWindows()`) and `title` readback fallback for Qt `AXComboBox` / `AXPopUpButton` `set` actions.
  - `DrawFeedback` start-dot vs dragged-tail canary (`>= 24 pt` from `p0`) to fail fast when canvases stamp `leftMouseDown` and drop `leftMouseDragged`.
  - `ReferenceDecomposer` wide dark-fill hollowing in `mode: "lineart"` plus `foreach {seed}` and `foreach {x, y}` over `$refN:layer_k:seeds` in `PlanDSL`.
- **RCU 4.0 Battle-Scar Hardening & Live MCP Hot-Reload:**
  - Background `draw` Stroke-1 fine-tile pixel + AX canary (`DrawFeedback`) fails fast in ~250 ms instead of streaming dropped Qt/OpenGL drags, plus fixed `CGEvent` tablet button/tilt/rotation/delta fields and `.regionChanged` draw promotion.
  - Locale-aware plain-decimal `AXIncrementor` coercion + `CFNumber` writes, bounded `kAXValueAttribute` readback + 250 ms async settle, non-editable `AXComboBox` popup `set` routing, Qt `needsPointerClick` pointer routing, zero-IPC `WindowServer.windowExists` modal-close fast path, Finder `.elementDestroyed` WaitHub split, `AXManualAccessibility`-first Electron handling with VoiceOver-safe cleanup, and narrow non-ASCII / ≥120-char auto-paste.
  - Universal zero-focus-steal `open "/abs/path"` verb (`NSWorkspace.shared.open(..., activates: false)` enforcing `GoalContract` & `SafetyGate`) + Powerbox Save XPC-PID observer, 1 ms `pathFieldClosed` probe, and same-folder `Cmd+Shift+G` skip.
  - Zero-restart `replayd`-safe live MCP hot-reload (`PrivateCopy` slot rotation, `poll()` lossless `StdioTransport.pauseIfEmpty()`, `ShownStates` + `RefTable` next-ID unlinked-FD handoff, `notifications/tools/list_changed`, `RCU_HOT_RELOAD=0` kill switch).
- **RCU 4.0 Token-Smart Visual Loop & Spatial Canvas Engine:**
  - `act(image: "none"|"full"|"diff"|"canvas"|"roi")` (`vImage` before/after diff, 0-token omit on unchanged pixels, native Retina cropped diff ROI), `look(region: "canvas:...", zoom: 2|4)`, GPU-cropped `CIELAB ΔE2000` color checks (`tol=`), zero-token `look(probe: [...])`, and tainted `read color T -> {hex}`.
  - First-class live-guarded `CanvasFrame` persisted in `ShownStates` (`VNDetectDocumentSegmentationRequest` + border-projection sheet detector, `canvas@(x,y)`, `draw canvas`, `r#@seed`, `frame canvas = ...`, `overlay: "canvas+grid"`), ~50 ms `CanvasTopology` gap/leak analyzer + Felzenszwalb-Huttenlocher Euclidean DT fill seeds (`preview_fill`), and centripetal Catmull-Rom `spline` + `quality=smooth` stabilizer dwell/overlap/curvature pacing.
- **RCU 4.0 Creative Decomposition, macOS 27 Local ML & `AppAtlas`:**
  - Deferred (`alwaysLoad: false`) read-only `decompose_image` tool (Metal `CIFilter.kMeans`/`palettize` + Guo-Hall/Zhang-Suen 1 px centerline skeletonization + Philip Schneider cubic Bezier `CurveFitter`) backed by zero-token-echo `StrokeBank` (`draw canvas $ref1:ink[0..15]`).
  - Weak-linked macOS 27 `FoundationModels` zero-key local judge (`LocalFoundationJudge`, `.vision` + `@Generable`, offline fallback + `RCU_LOCAL_JUDGE=1`) and strictly opt-in `act(heal: "safe")` `SafetyGate`-filtered single-step candidate rebinding.
  - Privacy-safe per-app `AppAtlas` (`~/Library/Application Support/ras-computer-use/atlas/`, zero user text/paths), verified `export def` and `EpisodeBuffer` dialog-envelope micro-skill mining advertised in `look`, and compact `BehaviorNarrative` summaries in `act` results.
- **PlanDSL 2.0:** single-pass guarded conditionals (`if [!] <cond> [and|or ...] : <step> [; ...]`), target fallback
  chains (`T1 | T2`, advancing only on `notFound`), menu fallbacks (`menu "A › B" | "A › C"`), target scopes (`inside`,
  `near`/`right_of`/`left_of`/`below`/`above`, `#N`/`#-1`, `[B2]`/`[row=...,col=...]`), `scroll_to` (plus automatic
  scroll-into-view inside scroll areas with sticky-header occlusion checks), multi-app switching (`app "Name"`, settling
  every touched app and partitioning `ShownStates` per app), tainted `read T -> {var}` variables (single-pass literal
  substitution into text/check fields only, refusing secure fields and save-panel path traversal), and zero-key visual
  expectations (`ocr_contains`, `region_color`, `or`, `!`).
- **Zero-key local Apple Vision perception (`m#`):** `look` adds `region` (normalized crop), `overlay` (`none`, `grid`,
  `marks`, `grid+marks`), and `under` (`e#` subtree expansion). On-device Vision OCR and dark-mode-safe contour mark
  detection synthesize `m1..mK` visual refs anchored by window ID, size (±2 pt), and 16×16 luminance patch NCC ≥ 0.85,
  with OCR text screened by `SafetyGate`.
- **Multi-window capture pool & fast click path:** `WindowStreamPool` pools up to six low-resolution capture streams
  per app (eight global, `configEpoch`-fenced with host-clock freshness and isolated from full-resolution captures), and
  fast-path refresh plus `WindowPulse` 2-frame motion filtering reduce warm pointer latency without false effects on
  animated canvases.
- **Persistent config & local model URLs:** `~/.config/ras-computer-use/config.toml` and `config.env` for hosts that do
  not forward environment variables (such as Codex), `RCU_LOCAL_BASE_URL` / `RCU_PLANNER_BASE_URL` for zero-key local
  OpenAI-compatible planning servers, and `rcu mcp --no-structured`.
- **`scripts/host-bench/arena_watch.py`:** read-only macOS non-intrusion watcher (zero Input Monitoring required)
  measuring `focus_steal_count`, `focus_steal_ms`, `cursor_hijack_pt`, and `clipboard_clobber` alongside any computer-use
  driver, with `--selftest`.
- The host drives the app without looking between calls. An `act` result now says what changed in the app since the
  caller last saw it: `~` an element that reads differently (with what it showed before), `+` a new one, `-` one that
  is gone; a new window or dialog is shown whole. `observe: "full"` returns the whole observation, `"none"` nothing.
  Measured with a model driving four tasks (a formatted document saved as RTF, a Finder reorganisation, an image
  rotated and exported, a spreadsheet filled and exported), see "Host-driven tasks" in docs/benchmark.md.
- Refs keep naming the same element and window for the life of the server, instead of being renumbered by every
  `look`. A caller's refs are bound to what the caller was last shown: a ref whose element is gone, or is no longer
  that element, fails its step instead of acting on whatever carries the number. A program that names a ref before
  the server has shown the app is refused, and the refusal shows the app.
- A step may be written without its number (`click e5`).
- `scripts/host-bench`: a model drives tasks in apps of different toolkits (Qt, Electron, Java Swing, a custom GPU
  interface, Apple's document canvas, WebKit and Chromium pages) through one `rcu mcp` server, and scripts check on
  disk what each task produced. It backs up and restores the apps' settings it touches. See "Across toolkits" in
  docs/benchmark.md.
- An `act` result says why a step failed once, on its status line; the step's own line no longer repeats it.
- A `menu` step whose path names no command fails with the commands it most likely meant (those that share words
  with it, with their shortcuts), or with what the named menu holds: the next call can name one without reading the
  menus first.
- `look` takes `find: "text"`: only the lines that show the text (a label, a value, a role), each under the lines that
  say where it is, and the menu commands that show it. A control in a crowded window, which the size limit would
  cut, is found by what it is called, without a model call.
- `look` lists the window in use, dialogs and panels with their controls and the app's other documents by their
  titles; `all_windows: true` (`rcu look --all-windows`) lists every window's controls. A first look at an app with
  several documents open is a fraction of what it was.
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

- **Compact deferred tool loading:** `look` and `act` stay `alwaysLoad: true` (under 7,500 chars total schema + compact
  BNF description), while `do`, `ask`, and `job` load on demand (`alwaysLoad: false`). Zero-key calls to `look(query:)`
  return the compact observation for the host to answer directly, and `ask` without a key returns the focused window
  screenshot alongside the formatted questions.
- **Uncut salience folding & culled-container safety:** `ObservationRenderer` folds long sibling runs (≥ 8 items) to
  head, focus, and tail without marking the snapshot cut (withholding folded refs from `ShownStates`), and
  `ObservationDiff` never reports removals inside containers with `hiddenRows > 0`.
- **TaskEngine modularization & verified-only skill promotion:** `TaskEngine` is split across focused files, `RCU_AX_WORKERS`
  defaults to 4 (clamped 1–12), and `act` programs only promote learned skills when `done:` proves a verifiable outcome.
- The tool descriptions, the server instructions and the plugin's skill lead with `look` and `act`: the host model
  plans better than the server's small planner, sees every result and knows what the user wants. `do`, `ask`,
  `look` with `query`, and `mark` / `check` in programs say that they need a model key; `look` and `act` need none.
- An `act` result says each thing once (status with its meaning, the steps, the time, the changes) and attaches a
  picture only when asked with `image: true`; it used to attach one to every run that stopped short.
- The change report reads like a diff of the observation: what is new is written as `look` writes it (a table's new
  rows as rows) under the lines that say where it is, the focused window comes first and another window's changes
  follow its header, controls that all became enabled or disabled are one line, and a window of which too much
  changed is shown as it is now instead of the whole app. Windows the caller was not shown with their elements are
  compared by their titles only.
- Observations no longer list the icon beside a row's text or the arrow and page parts of a scroll bar, and a text
  labels a control beside it only within the same row or list (a file list's rows were named after the sidebar
  entries left of them).
- A key that follows input which may move the keyboard (a shortcut, Return, Escape, a click) waits until the app has
  shown its reaction to that input, so programs need no `wait` lines between a shortcut and the keys for what it
  opens.
- An expectation that names an element by role or label is looked for in the window in use, its dialogs and panels.
  A table of the same name in another open document no longer satisfies `exists`; an element or window named by its
  ref is still found wherever it is.
- The app is read for a result only after it was handed back (told it is inactive again) and has taken that in, so a
  result and the next `look` show the same title bar.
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

- `GoalContract` no longer emits contradictory `unformatted` obligations when a goal applies separate formatting clauses
  to distinct phrases, narrows `"from"` source-vs-output path extraction, and excludes replace-from / UI-cue strings
  from required `contentTexts`.
- `WaitHub.shows` accepts trailing unit suffixes on numeric values (`"120 px"`, `"35%"`, `"24 pt"`) while rejecting
  multi-number strings (`"120 x 80"`), and negated conditions (`!exists`) require a complete, uncut snapshot.
- `Resolver` adds an enabled-control preference (+0.6) and avoids dropping candidates listed under both a sheet and its
  parent window.
- `MarkOverlay` contour detection uses adaptive dark-mode-safe contrast thresholding so subtle dark-theme controls
  (such as `#303030` on `#1d1d1d`) are detected.
- Bringing an app forward did not take the person to the Space its window is on: an app activated by a program keeps
  its window on a Space nobody sees (also when it is already the front app), so `activate` reported ok and the next
  click failed with "not on screen". When the window input needs, or every window of the app, is on another Space,
  the app is now chosen in the Dock as a person chooses it, which switches to that Space, and the window is waited
  for (bounded). The end of a call goes back the same way to the Space of the person's own app. Where Mission
  Control's setting to switch to a Space with the app's windows is off, the step says so.
- Keys sent to a background app that reads the modifier keys from every event it gets (Blender) arrived as Command
  shortcuts: the window is made key by a click with Command held, and such an app kept Command as held afterwards,
  so an N opened its New File menu and typed letters became Cmd+A. The modifier keys are now stated again right
  behind that click. Found with the cross-toolkit benchmark (scripts/host-bench).
- A press or click on a checkable button of a Qt app (a toolbox tool, a check box) only toggled how it looks: Qt's
  accessibility press of such a button is its toggle action, which runs nothing a click runs. It is now clicked as a
  person clicks it, in the background too, on its box when it is stretched across a row (at the right end for a
  label in a right-to-left script). Tabs, which Qt also reports as radio buttons, and the controls of a file panel
  keep their accessibility press. A `click` with `foreground`
  is a pointer click on every control, and an accessibility press that stands in for a background click now waits for
  the input before it to be handled.
- `-> changed` often could not watch the app ("no pixel watch could be started"): the watch was started on the app's
  smallest window at the point, also on one it no longer shows (a closed dialog), whose stream never delivers a frame.
  It now watches the window the step acts in, only windows on screen, on a finer grid (one digit changed in a large
  window counts). An app without a window gets the whole timeout for the window its input opens, and a failure says
  why the pixels were not watched.
- `set`, `type` and `paste` on a field in a Qt dialog shown as a sheet were refused ("keyboard focus is in another
  window"): Qt names the main window for the dialog's controls. The check now places the focused element by the sheet
  and window it sits in, and refuses keys an app-modal window elsewhere would take.
- A menu command of a Qt app could be pressed on a menu item the app had replaced (Qt builds its menus anew when a
  document opens): the press was taken and did nothing. A cached item that no longer hangs in the menu bar is read
  again before it is pressed.
- `-> exists @AXWindow` and `@AXDialog` never matched a window: windows were looked for among elements only, and a
  button named like the window could pass for it. Window kinds (`@AXWindow"Title"`, `@AXDialog`, `@AXSheet`,
  `@AXWindow/Dialog`) now name windows, a kind alone the window in front; `exists @AXWindow` and `gone @AXWindow`
  without a title are refused, since every open window would match.
- A foreground click on an app that another app covered was refused ("a window of … is in front"): the window server
  names an app front before the app has ordered its windows forward. Real pointer input now waits (bounded) until the
  app reports itself active, owns the top window at the target and has repainted (not when it was in front already),
  and asks the window server for the window itself.
- An app that draws its own interface (Blender exposes only its title bar) was reported as showing "no change" after
  every step. Such a window is flagged in `look` as a canvas drawn by the app, and a result says that its content was
  not compared ("no change in what the app exposes to accessibility") instead of claiming that nothing changed. An
  explicit `key cmd+a` before typing is no longer refused there, as typing was not.
- A style check for an alignment the app does not report (Pages) failed although the text was aligned. The alignment
  is now read from where the app draws the paragraph's lines in its column when that settles it (equal room on both
  sides, a common edge, lines flush on both sides); when it does not, the check says the alignment cannot be read and
  the run ends unverified instead of failed. Any outcome that could not be read now ends that way.

- A save that followed text typed through accessibility (or any other change made that way) could hang the app for
  good. AppKit takes a change into the document at the end of an event; an accessibility action runs outside any
  event, so the edit waited for the app's next one, which was the Cmd+S itself, and the save then waited on the main
  thread for bookkeeping that needs the main thread. "New document, type, Cmd+S" hung TextEdit in 17 of 56 runs; a
  pause before the save made it rarer, not impossible (3 of 100 runs with 250 ms). After an accessibility action the
  app is now sent an event that changes nothing, so it takes the edit in at once, and a command on the document (the
  application's menu and the File menu, in any language, and shortcuts no menu lists) follows the step before it no
  sooner than 250 ms. 130 runs of that sequence have not hung since.
- A number typed with Return or Tab into a field that did not have the keyboard (`type T "5\n"` on a count in an
  inspector) was written into the field and never applied, the key went to the document behind it, and the step
  reported success. The field takes the keyboard first, and the step fails when it does not.
- A step or check that names a table, outline or list by its ref failed once the collection's name or size had
  changed (a table whose name counts its rows and columns, resized by the run itself). Under its ref it stays that
  collection; rows and cells, whose views an app reuses, are still told apart by what they show.
- Typing a file's new name in Finder brought Finder to the front for a moment: Finder names no focused window while a
  name is being edited, so the keys had no background window to go to. The window that holds the focused field takes
  them, in the background.
- A save panel that asked whether to replace an existing file was left open: the run went on to wait for a file
  that never came and timed out, with or without `allow`. The question is now answered where it comes up: a call
  that allows `overwrite` (or a file the same run wrote) replaces the file, and any other stops with
  `needs_confirmation`.
- `-> changed` failed with "the UI settled with no visible change" when the step opened a new window or changed
  the window's size (a rotated picture): only the pixels of the frame the window had were watched. A window or
  sheet that came or went, and a window that was resized, now count.
- `-> changed` without a target failed although the step had worked when the watched pixels did not show it (a
  window that another app covers, a picture that was rotated). It asks for a reaction and proves no outcome, so
  what the app itself reports as changed content now counts too; `changed T` still asks for the pixels of T.
- A change report could tell what a cut snapshot does not show. Read after an app that did not finish answering, it
  listed what was not read as gone and windows as closed; against a first snapshot that was cut it called everything
  else new. Nothing is reported gone or closed from a cut read now, and the whole observation is shown instead of
  changes against a cut one.
- A change report missed a text that was cleared (it has no line of its own any more), a text inside a table cell
  that changed, and told an existing row with a rebuilt cell as a new row. It also reported elements gone that no
  observation had ever listed (the rows of a file panel's hidden file list), and called a new control the
  replacement of a gone one while others of the same name were still there.
- A ref no observation had shown the caller was taken on trust: after a server restart, or after a `look` with
  `find` or one cut to its size limit, an old ref named whatever carried that number now. Such a ref is refused, and
  the refusal shows the app.
- After `look` with `focused_only`, the next `act` reported every other window of the app as newly opened. The app
  is read again the way the caller's last observation was read.
- The state after a run was read before the person's own app was back in front: a panel that hides with its app
  was reported and then gone. It is read afterwards.
- An `act` result said "the program names no outcome (no `done:`)" of a program whose `done:` line was checked and
  held but proves nothing (`changed`), and "the outcome was verified" of an answer read off the screen after the
  program's own check had failed. Both now say what was checked. A run with `observe: "none"`, or one that ran out
  of time, came back in the long form with a picture nobody asked for; every `act` result is the brief one.
- A quote left open in a program written without step numbers took the steps after it for text, and a quote mark
  in a trailing comment (`# the 15" option`) opened one. A line that reads as a step by itself starts a step, and a
  comment opens nothing. A problem with a line names the line as the caller wrote it (a code fence or a quoted
  line break used to shift the numbers).
- `gone w2` failed as "could not be observed" when the app's tree was too large to read whole; a window named by
  its ref is now looked up in the window list. An expectation of a step that acted in another document is looked
  for there too. A path typed while the Go-to-folder field already has the keyboard is entered as written. A
  Return typed after a number (`type e5 "640\n"`) counts as queued input for the step after it. A press written
  after a file was opened through an open panel is carried out when its button is there (an import dialog).
- What `look` records is kept when the server makes a new engine (once a model key is available), and it is
  recorded in the form a run reads the app in, so the next report shows no spurious changes.
- Text typed right after a command that opens its field (New Folder, Return on a file's name, a find bar) lost its
  first letters to whatever had the keyboard before. Text without a target now waits, for at most 700 ms, until
  a text input has the keyboard when the step before it was a command, Return or Escape.
- `select` on a pop-up or slider failed with a note about accessibility; it now says to use `set`, which chooses
  the item. A background drag whose expectation did not hold says that dropping one item onto another needs
  `foreground: true`.
- `type "5\n"` into a field that shows a number wrote the line break into the value instead of pressing Return. The
  number replaces the old one and the keys written after it are sent as keys.
- After `type "/path/file"` had opened a file through an open panel, a following press of the panel's Open button
  failed with "no element matches". It is skipped like a following Return, and its expectation is still checked.

- `exists @AXSheet` after a Save or Export command could never hold: the app lists a save panel as a sheet of the
  document's window and as a window of its own, and the sheet counted as lying behind that window. Hosts then waited
  out the timeout and went looking for the panel. The sheet is now the dialog it is, and what both listings hold is
  listed once instead of twice.
- A save or open panel is shown without its places and file list and says that a full path can be typed. A model
  driving the baseline build spent up to 17 calls per save on the panel (the Go-to-folder shortcut in the background,
  the column browser); typing the path and pressing the default button is one call.
- A path typed while the Go-to-folder sheet was already open failed with "the Go-to-folder sheet did not open": the
  sheet is filled instead of opened again, and a path aimed at its own field is entered as written.
- `file "path" contains "text"` held for an older copy of the file, so an export stopped by a "replace?" dialog was
  reported `succeeded`. The file must have been written by the call, as for `file "path"`, and a check that fails
  on an older copy says so.
- `exists`, `gone`, `contains` and `focused` take a window ref (`gone w2`); they used to reject the program.
- `look` with `image: true` returns what it read when the app has no window to picture, instead of failing.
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
