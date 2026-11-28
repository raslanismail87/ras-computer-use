# Architecture

One Swift binary, `rcu`, serves as both the MCP stdio server (`rcu mcp`, launched by the host through
`plugin/ras-computer-use/bin/rcu-mcp`) and a CLI. The code is split so that the task engine has no platform dependencies
and can be tested with fakes.

## Modules

| Module | Role | May import |
|---|---|---|
| `Sources/RCUCore` | Platform-free types and the task engine: plan language, stroke geometry, resolver, waits, safety gate, goal contracts, skills, jobs. | Foundation only |
| `Sources/RCUMac` | The macOS implementation of `DesktopIO`: accessibility snapshots and actions, AX notifications, capture (ScreenCaptureKit), OCR (Vision), input events (window-addressed pointer events, strokes, paste), background delivery, menus, apps. | RCUCore, Apple frameworks |
| `Sources/RCUModels` | Model clients: the planner (OpenRouter, or Inception's own API for a Mercury model), the decision judge (OpenRouter), route health, secrets, telemetry. | RCUCore, Foundation, CoreGraphics/ImageIO (image encoding, mark overlays) |
| `Sources/RCUServer` | MCP JSON-RPC over stdio, tool catalogue and argument validation, the mapping from tool arguments to engine requests, result presentation, the hand-off policy and job semantics, the registry of running operations. | RCUCore |
| `Sources/rcu` | CLI wiring and process lifecycle (signals, warm start); the only place that combines the concrete implementations. | everything |

The engine reaches the outside world only through three protocols:

- `DesktopIO`: observe, act, capture, wait;
- `Planner`: goal + observation → plan;
- `Judge`: typed visual questions.

## A `do` call

1. **Contract.** `GoalContract` reads the goal before any planning. It records which files must be written, which quoted
   texts must appear in text outputs, the caller's success criterion, and whether the goal is a question to
   answer.
2. **Skill lookup.** `SkillMemory` matches the goal against learned templates. Before matching, it canonicalizes quotes,
   spacing and a leading app phrase. A match replays its steps without any model call. Each replayed step is guarded: a
   recorded element that is gone fails the step, and the engine plans afresh.
3. **Observe.** `AXSnapshotter` walks the app's accessibility tree.
   `MenuIndexer` lists the menu commands. `ObservationRenderer` turns both into compact text with element refs (`e12`),
   within a token budget.
4. **Plan.** The planner writes steps only for what the observation shows (and the standard macOS panels). Where a step
   opens something it has not seen, the program ends with `next:` and the rest is planned in a later round, from the
   screen that step produced. `ModelPlanner` asks for three drafts in parallel. If no draft has arrived by 3.5 s, it starts a hedge
   request. A Mercury planner with both keys sends its drafts to the route with the better recent latency and hedges
   on the other; a route that answered that asking again would not help (an unavailable model, a refused key) is set aside. `PlanScore.select` first *admits*
   drafts: output paths, quoted names, hex colours and W×H sizes from the goal must appear in executed steps (a program
   ending in `next:` defers them). It then ranks the admitted drafts; a control named by a label that neither the
   screen, the goal nor the standard UI vocabulary shows counts as a guess and costs extra. A single rejected draft is
   asked again once, with what it missed.
5. **Resolve.** `Resolver` turns each target (`@AXButton"Save"`, `text"…"`, `mark"…"`, `e42@(0.3,0.6)`) into a live element
   or point. A tie between equally good matches stays unresolved unless a visual choice passes `GroundingPolicy`.
6. **Act.** `MacDesktop.perform` prefers accessibility actions and background events addressed to the observed window.
   Input that shows no effect within the probe interval returns `receipt: .uncertain`. The engine repeats a step as real
   input only after at least 2 s of silence and an unchanged accessibility digest.
7. **Wait.** Each step's expectation (`-> window "Save"`, `-> value e5 "42"`) is awaited through `WaitHub`. It listens to
   AX notifications and frame changes instead of using fixed sleeps. Every wait is bounded.
8. **Verify.** `done:` checks and the contract are evaluated: `file`, `value`, `style`, `color` (pixels), and `check`
   (the decision judge) only for visual facts. A run without proof ends `needs_help` with `verification: unverified`.
   A planner cannot certify its own work. When its checks show only where the run got, the screen is asked whether it
   shows the goal's result: a window, element or focus that exists, its own visual question, an element showing its
   own name, or text the run typed itself (unless the goal asks for that text). A "no" leads to a replan and, at the
   end, to `needs_help`. A judge that cannot answer leaves the run unverified. A caller's `act` program is judged by
   its own checks.
9. **Look again, replan or learn.** A program that ended with `next:`, or a step the app reacted to differently than
   expected, leads to a new round planned from the current screen: progress, not failure. A failed step leads to a
   replan from the new state, within a budget that grows only while each replan starts from new progress. Rounds and
   replans that leave the screen as an earlier plan saw it count as being stuck, and so do rounds after a click or
   press done three times in the run, whatever else changed on screen. A verified run is stored as a skill that holds
   the steps of every round.

## An `act` call

A host that already knows the steps writes the program itself and skips planning. `act` takes the program inline
(`program`) or from a file (`program_file`: a regular file owned by the user, at most 8 MB, never an environment
file or a file model keys are kept in, under whatever name), together with named `inputs`, a time budget (default
45 s, at most 600 s) and a step limit (default 200).

1. **Parse.** `GoalArguments.act` takes a caller's program strictly. `PlanDSL.parse` skips lines it does not know as
   prose around a planner's answer; a host writes no prose, so a line that is no statement, comment or continued
   quote (a step without its number, an expectation on a line of its own) rejects the program, as does any statement
   the parser cannot read, a second `done:` line, and a step or handler the parser did not take. Stray lines are
   named by number and never quoted, because the text may come from a file. The program gets its inputs as `{name}`
   values; an input wins over a `param` line of the same name, and a numeric input is declared to the parser so that
   `{=…}` can compute with it. A value reaches the program as given or the call is refused. A program's own `param`
   values are part of the program (`Program.substitute` computes a `{=…}` inside one and fills in another value's
   `{name}`), and inputs are inserted the same way, so an input holding such text would be typed or pasted altered:
   `GoalArguments` refuses it, for `do` as well.
2. **Observe.** One accessibility snapshot, for targets: no OCR, no menu index, no rendering.
3. **Execute.** The steps run as written. Each is resolved against the live UI, passes the safety gate and is awaited
   through its expectation. There is no planner, no skill lookup and no replan: a reaction the program did not foresee
   fails the step.
4. **Report.** A program whose `done:` line proves an outcome ends `succeeded` once that check holds. A program that
   names no outcome ends `completed`: every step ran and its own checks held, and nothing else was checked. `completed`
   is not an error and carries no picture.

The `do` tool takes `inputs` and a step limit too; the planner is shown the input names with a short preview and
refers to them as `{name}` instead of copying the values.

## Tool results

`GoalPresentation` turns a `GoalResult` into what the host receives:

- the compact text (status, summary, steps, timing; a `note:` line for `completed`);
- the same facts as `structuredContent` (`status`, `summary`, `verification`, `steps` with description, mode, ms and
  outcome, `timing`). Hosts that read structured content show it instead of the text, and some then drop every other
  block, so it is complete on its own and is left out of any result that carries a picture;
- for `failed` and `needs_help`, a JPEG of the app's focused window (the sheet or panel in front, not the largest
  window). `act` attaches the same picture after any run when asked with `image: true`. The picture shows the app
  the caller named (a pid or bundle id is kept as given) and is taken in the time the call has left before its
  hand-off, at most 4 s: a run that ended at its hard stop is answered without a picture rather than turned into a
  job for it.

## Calls, deadlines and jobs

`MCPServer` answers a call when its work ends. A run ends by itself at most 3 s after its time budget, so the call is
held until then plus one second, in which the result's picture is taken: a run that uses its whole budget is answered
with its result. The budget counts from
the moment the call has the desktop, not from its arrival. No call is held longer than the hand-off ceiling (55 s,
`RCU_HANDOFF_MS`), which has to stay below the host's tool timeout; work that is still running then continues as a
job and the call returns the job id with the latest progress text.

- Progress notifications belong to an open request. None is sent after the request was answered or cancelled, also
  while its work continues as a job.
- `job` waits on the job's end (no polling), reports its state or cancels it; an action other than `status`, `wait`
  or `cancel` is an error. A finished job returns the call's complete result.
- A result that was delivered is kept for the next four deliveries, for a late reader; undelivered results are kept
  up to 32. Running jobs are never evicted.

## Process lifecycle

- **A path of its own.** macOS's capture service (replayd) takes all processes of one executable path for one
  client. When one of them ends while another holds a capture connection, it refuses that path: the survivor's
  framework retries its connection nonstop, and every capture from that binary times out until the survivor ends. So
  `rcu mcp` first re-executes itself (same pid, arguments and standard streams) from an APFS clone of its binary in
  `~/Library/Caches/ras-computer-use/servers/rcu-<pid>`. The clone stays while the server runs, since macOS checks it
  on disk before allowing capture, and is removed at exit; the next server removes the clones of killed ones. The
  warm start leaves ScreenCaptureKit alone, so a server that never captures holds no connection at all.
- **Warm start.** After the handshake (`notifications/initialized`; `server/discover` or `tools/list` in the stateless
  lifecycle) the server prepares in the background what the first call needs: keys are resolved through `Secrets`, the
  model client is created and its connection opened, the accessibility services of the first observation are loaded, and the
  names of the installed apps are read. Nothing of this writes to stdout, and its failure affects no request. Between
  calls the connection is opened again when it has been idle for 25 s.
- **Shutdown.** SIGINT, SIGTERM and the host closing stdin revoke every operation in the `OperationRegistry` and
  cancel the calls in flight and the jobs. The process exits once those operations have ended, each having sent its
  key and button releases, at the latest after 3 s. A command-line run then prints where it stopped; a second signal
  ends the process at once. A write to a reader that has gone away fails quietly: SIGPIPE is ignored, and protocol
  messages, logs and progress lines are written with the call that reports a failed write instead of raising it.

## Execution contracts

Every UI-driving tool call runs as one `OperationContext` under the process-wide `DesktopLease`; a command-line run is
one operation too. Cancellation, an expired budget, SIGINT/SIGTERM or the host closing stdin revokes the operation's
signal:

- queued input batches never start, and a drag or a stroke stops within one event;
- after revocation, only key and button releases are sent;
- menus left open are reported, never closed with more input;
- the lease passes to the next call only after the cancelled operation's mutations have stopped.

Input and verification must also preserve these contracts:

- **Window ownership:** keys and pointer events target the observed window. Changed focus and off-screen windows
  prevent delivery, and so does occlusion for input sent through the foreground. Sheets block the rest of their parent
  window; floating panels use their own window IDs. A toolkit can keep naming a window focused that is not shown (a
  tool panel hides while its app is inactive): text and plain keys for a background app whose keyboard focus is in
  such a window are refused before anything is sent, since they would reach another window. Observations mark such
  windows, and windows on another Space, which accessibility does not list at all, come from the window server.
- **Typed text:** a text field that can be read is read before and after typing. Its first character goes alone and
  must show in the field before the rest is sent; typing that leaves the field as it was fails the step, so keys that
  went to another window (where letters can be shortcuts) cost one character and are never reported as success. A
  paste into readable text that still reads the same after it fails the same way.
- **Pointer input:** a pointer event is addressed to the observed window by its window ID, with the point in the
  window's own coordinates. It reaches the window while it is covered or its app is in the background; the cursor does
  not move and the person's app keeps the keyboard. A click goes to a window its app takes for key (see background
  focus); a stroke goes to the window as it is. A stroke's first press follows a short glide of pointer moves, as a
  hand arrives, and a sample where the path turns sharply is sent twice, so a canvas that merges samples under load
  keeps its corners. A hover uses the real cursor, and a window on another Space or a minimized one is brought forward
  first.
- **Background focus:** an inactive AppKit app has no key window, so a control whose action travels the responder
  chain (bold, a font size, most menu commands) changes its own state and nothing else. Before a click, keys, a menu
  command or an accessibility press or value write, the app in the background is told that it is active with the
  observed window key. Only that app is told: the window server's front app does not change, the person's app is not
  deactivated, and their keyboard stays where it is. When the run ends the app is told that it is inactive again,
  unless the person brought it to the front meanwhile, or it shows a menu or popover (a window of its own that its
  accessibility window list does not name), which would close with it; the next run settles it.
- **Order of input:** accessibility actions and queued events reach an app by different routes, and an app in the
  background may answer an accessibility request before it has read its event queue. A press that follows keys or
  clicks the app has not shown handled is therefore delivered as a click in the same queue when its control can take
  one (not while a key is held: that would be a modified click, and not into a save or open panel, which another
  process draws). Other accessibility actions wait for the app to go
  quiet first, and the last queued input before one is sent only after the input before it has settled.
- **Confirmation pacing:** a step that confirms or closes a dialog (a button in a dialog or sheet, Return or Escape
  with one in front, an expectation that a window goes) is sent no sooner than 250 ms after the action before it.
  Apps apply what was just entered after a short delay of their own; a confirmation that beats it closes the dialog
  on the old value. This is pacing, like the gap between keys.
- **Physical modifiers:** apps read the real keyboard during a drag (Shift resizes a brush, Command samples a
  colour). A background gesture waits, bounded, while the person holds a modifier.
- **Real input:** input goes to the app's window in the background however often it showed nothing. Real input (the
  app brought to the front, the pointer moved, HID keys) is used only when the caller asks for it (`foreground: true`),
  for a hover (what it reveals follows the real cursor), where window addressing is unavailable (SkyLight symbols
  missing, or the window server's event record failing rcu's layout self-test), for a window on another Space or
  minimized, and for keys to an app that is already frontmost. Frontmost means the window server's front process,
  which gets the keys: Launch Services and NSWorkspace also name an app only marked active through accessibility, and
  NSWorkspace goes stale in a process without a main run loop. An app is brought forward by asking it to activate, then
  the window server, and marking it `AXFrontmost` only last, and it counts as in front once the window server says so.
  A control wholly outside its window (scrolled out of view) is marked `out of view`. A click on it is a press where
  it takes one; other pointer input at it fails and asks for scrolling. The desktop keeps no record of earlier deliveries and
  never changes delivery because of what its effect probe saw; beyond these cases only the engine sends real input,
  on evidence (see Uncertain actions). Real pointer input is refused when another app's window covers the target
  point.
- **Strokes:** a `draw` step is one input batch. `StrokeGeometry` maps the path data into the target's frame; every
  point is delivered as given, without the holds of a drag-and-drop, and with pen pressure when the step asks for it
  (the pen is announced before the first stroke and withdrawn after the last). Points go out no faster than an app
  receives every one on the main display (about 12 ms apart at 120 Hz, 24 ms at 60 Hz), whatever `speed` asks for.
  A point inside a container that was found by drawn text or a visual mark draws into that container.
- **Paste:** `paste` lends the text to the general pasteboard, marked as transient, sends one paste to the focused
  element and puts the earlier content back once the app has read it, unless the person copied something else in the
  meantime. Secure fields are refused.
- **Uncertain actions:** an accessibility error may follow a successful action. Fall back only for errors proving
  nothing ran. A background action without an observed effect returns an uncertain receipt. It is a report: it never
  causes input to be sent again or changes how later input is sent. The engine sends a step once more as real input
  only on evidence that its background input was not applied: its expectation failed, the app posted no content
  notification for 2 s, and complete snapshots from before and after (answered, not cut at a limit) digest alike; in
  a planned run, a double or right click without an expectation that met the same silence and look; or typed or
  pasted text whose single key left a readable field as it was (`notDelivered`), with the same silence and look, unless
  it was to replace text a select-all selected (that select-all went the same way). When that repeat proves its
  effect (an expectation that only the effect makes true and did not hold before, other than `changed`, `focused`,
  `front`, `color` or a visual check; or typed text read back) outside a file panel, later input of the same kind (a
  click by button and count, a drag, a stroke, a scroll, keys) to that app goes as real input for the rest of the
  call. Nothing carries over to the next call; menu commands are never switched. A step whose expectation proves its effect is judged
  by that expectation: the desktop sends its input without watching for a sign of it (`DeliveryHints.effectEvidence`),
  which saves a capture stream and up to a few hundred milliseconds per action. The stream that watches for a sign
  of input is kept per window and stops 2.5 s after its last use; the window acted on last keeps its stream for
  `RCU_CAPTURE_WARM_MS` (20 s), so a host that thinks between calls finds it running.
- **Waiting:** a step waits for its expectation and gives up early once the app has gone quiet for 1.2 s after
  reacting. A window expectation gets its whole timeout, since a heavy dialog can open late, unless another window
  opened and the app then went quiet. The completion check gives up after 1.5 s of quiet as well.
- **Target identity:** snapshots renumber refs. Accepted plans anchor them to element fingerprints or window IDs.
  Tied matches stay unresolved without sufficient visual evidence; list-item fingerprints include the shown name. A
  text that keeps its row and the edge it is aligned to as it grows (a calculator's readout) outranks one that does
  not. A spreadsheet cell (one that shows its own text, or nothing) is identified by its row and column instead, since what
  it shows changes as it is edited; a later round names it by its ref in the snapshot it plans on. A sheet that an
  app also lists as a window of its own does not block the controls inside it, and neither does an alert window that
  lists itself as a sheet beside its own buttons. A window title pattern that matches no text names an untitled
  window, so such a window is not taken for gone.
- **Text focus:** reverify the intended editor before typing. A value write that a toolkit echoes without applying
  needs a committed value check. Search fields, secure fields and select-all have additional guards. Text is typed,
  not written, where a written value is no edit: outside AppKit, in a save panel's name field and in a combo box. A
  combo box and a spin box apply what was typed when the edit is committed (Return, or Tab inside a dialog). Keys
  after a click into a text field wait until that field has the keyboard, and keys go to a modal panel's window even
  when the toolkit still reports the main window as focused.
- **Verification:** output files must be written during the run and after the final document change. Text outputs must
  contain requested text, and numeric values must match the whole value. Formatting a goal names (bold, italic,
  underline, strikethrough, centred, a font size) is proven on the text itself: a plan is admitted only with a `style`
  check that has those traits (or, for an app that reports no text styles, a visual question that names them), and
  a remembered procedure without one is planned afresh. A control showing "on" proves nothing. An unmet style check
  reports what the text shows instead. A spreadsheet cell's title is what it shows. A table does not hold text that
  is still in an editor open in one of its cells: a `value` or `contains` check on the cell, its table or its window
  is met only once the edit is committed (a check on the editor itself reads the editor). A goal that replaces a
  text's content with quoted lines is done only when a text shows exactly those lines. When every clause that
  formats names one entered line ("make the first line bold", or the line quoted), the other lines the goal quotes
  must not show the bold, italic, underline, strikethrough or centring it was given, unless the text already had it
  before the run; this is read where the plan's own style check reads, so a plan that checks by eye is not held to
  it. A failed check of either kind tells the next round how to put it right. A question whose plan guessed
  the answer is answered from the element it reads, but not with what that element showed before the run entered
  anything (a display cleared again).
- **Planning:** admit requirements before ranking drafts, and reject an entire malformed program. A draft is sent back
  when it uses a ref the observation does not show, or expects a window by a guessed title after a menu command whose
  title ends in an ellipsis (it opens a window that asks for more: the program ends there with `next:`), or when it
  types into a table cell and leaves the text uncommitted (no `\n` or `\t` at its end and no Return or Tab after
  it). Text the goal quotes, in double or single quotes (an apostrophe is none), must be entered as written. A goal
  that asks for a new document needs a step that makes one (a New command, cmd+n, a New or Blank button), and one
  that replaces a text's content may not only type beside it. A later
  round is shown the previous program with its refs replaced by the role and name of what they named, and its steps count
  as repeats of earlier ones by what they act on, whether written by ref or by label. Continuations keep
  the original contract. Repeated states consume the stuck budget; progress does not permit unbounded work.
- **Replay:** verify every recorded target against live UI. Only verified outcomes may teach or promote a skill, and
  a failed replay returns to planning without offering the failed procedure again during that run. A skill learns a
  typed, set or checked value that equals one of its parameters as that parameter, so a replay checks the value of
  its own goal. An unquoted value that is a calculation ("5678 minus 91") fills no parameter.
- **Risk:** classify the resolved control and intended operation, including points and Return in dialogs. Denied apps
  and secure fields remain refused regardless of `allow`: a secure field is refused before the first write on every
  path that writes into an element, and `look`, `ask` and result pictures refuse a denied app. A "replace?" dialog
  about a file the goal saves to needs no confirmation when the dialog names that file and its folder and the file
  did not exist when the run began: the run wrote it itself.
- **Document choice:** a planned run does not choose an existing document. A recent-documents item or a path typed
  into an Open panel that the goal does not name is refused whatever is allowed, and the run ends asking for help.
  A program the caller wrote is not judged.
- **Absence:** a snapshot the app did not finish answering (`Snapshot.unanswered`) or one cut at a limit proves
  nothing gone. `gone` checks read once more, wider; without a complete read the wait ends as not observable.

Toolkit differences are handled at the capability level. For example, item views without accessible selection need
row-highlight confirmation, color wells use the shared macOS Colors panel, and browser page controls must be separated
from browser chrome. These mechanisms must remain reusable across apps.

## Models

| Purpose | Model | Route |
|---|---|---|
| Planning, short answers | `anthropic/claude-haiku-5.5` (text, without reasoning; `RCU_PLANNER_MODEL` selects another) | OpenRouter; a Mercury model goes to Inception's own API (`mercury-3`) |
| Visual questions, grounding unlabeled controls | `nace-ai/drex-max` (typed choice / yes-no / score over text and up to four images); `openai/gpt-6-luna-decisions` for requests with more images, and when Drex Max fails or is held back | OpenRouter |

When OpenRouter rejects the key (HTTP 401/402/403), it is not asked again for 60 s. During that time only a Mercury
planner can plan (through Inception's own API), and the judge fails at once. Rate limits (HTTP 429) are waited out as `Retry-After` asks when that fits
the call's deadline. When the visual judge is unavailable, plans that need it (`mark`, `check`) are not admitted.

A judge request goes to Drex Max when it carries at most four images (its provider refuses more): a visual check, a
confirming question about one control, a choice among up to three candidates, a split into quarters. Choices among more
candidates go to Luna. Drex Max is given the call's deadline less one second, which is kept for Luna: a refused,
unreadable or late answer is asked again of Luna within the same deadline. A refused key is not. While OpenRouter
holds Drex Max back (no endpoint, repeated rejections, a rate limit), its requests go to Luna directly. On the same
requests, Drex Max gave no confidently wrong answer where Luna gave three, at the same latency and lower cost.
