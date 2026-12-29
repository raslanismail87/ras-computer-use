# Architecture

One Swift process serves one host. The host supplies intent and judges the task result.
The server owns a single observed window and the mechanics of acting on it.

```text
MCP use / JSON session
    → parse → desktop lease → validate against the shown picture
    → resolve against the live window → move → recheck → contact
    → observe the result → replace the frame
          ↑
    passive input tap revokes the frame and the current operation
```

## Ownership and cancellation

`RCUServer` validates the complete shape of a turn before scheduling it. The CLI keeps
standard output exclusively for replies. Each capture process runs through `PrivateCopy`
so concurrent instances use different executable paths. The system lock uses `flock`.
`DesktopLease` admits one operation at a time and waits for native mutations to finish.
Each operation has its own signal and a 20-second deadline. Host cancellation, a disconnected
MCP client or shutdown revokes it. A native call already accepted by macOS can still complete.

`TaskEngine` retains the last observation and a second signal spanning successive turns.
The first observation arms a listen-only HID tap before activating an app. A foreign event,
a disabled tap or an unexpected monitor exit revokes that signal and any current operation.
Own events carry a process-specific stamp. The tap inspects event kind and stamp, never
the typed characters. The session expires after 120 seconds without a new frame.

The first revocation records its cause. The server forwards `external_input` or
`monitor_lost` to the host, including when input arrives between calls and the host
next presents that frame. No application text is used to classify the interruption.
The model and harness own recovery. A new observation starts a new frame lifetime
under the usual idle and monitoring checks. No outstanding actions carry over.

The input path registers releases at the moment it posts each press. Revocation drains the
outstanding releases in reverse order, even while a gesture is asleep or a focus check is
waiting. A normal release and an interruption compete for the same entry. A revoked operation
cannot start another press. The engine never returns the pointer to a previous location.

## Observation

`Scene` resolves the front process through the window server, an Accessibility window,
its modal children and the visible window stack. A sheet or floating menu takes precedence.
`Camera` captures that surface with ScreenCaptureKit, keeps the latest complete sample,
and falls back to a bounded still capture if the stream cannot supply a recent sample.
An immutable picture provides evidence for the next turn. No whole-desktop image is sent.

The ordinary view has a 1,600-pixel long-edge ceiling. A close-up covers at most 480 × 360
screen points at the backing scale. The full view caps its source at 2,560 pixels on the long
edge. A detail request instead crops the native window sample before copying it. The limit
is 8,192 pixels per axis and 24 × 1,024² pixels overall. A retained close-up keeps only its
bounds on the same surface. A fresh capture supplies the picture, evidence and search area.
An attached panel inside a larger window can use a filter restricted to that one panel and
its display-relative bounds. `LiveView` is the only mapping between picture
pixels and global screen points. Screen origins can be negative. A low-resolution color
comparison reports approximate change bounds for two views of the same surface. Cursor
previews and animations can produce these changes. Silence proves nothing.

`Catalog` scans a bounded portion of the current accessibility tree alongside capture.
An explicit search also asks Apple Vision for visible words, even if a native control
already matches. An exact match within a longer line needs its own bounds. Overlapping
results for the same control merge. Separate matches stay ambiguous. Approximate readings
and unreliable bounds produce unnumbered hints. The list is filtered before numbering.
The next gesture rechecks the owner, visibility and evidence. A new picture replaces all
previous references.

## Transitions

`Watch` distinguishes changes to windows, sheets and menus from ordinary notifications.
After input the engine waits briefly for ongoing changes. It requests a fresh image when
rechecking an unstable observation. A recent repaint can serve an ordinary action directly.

An optional `ObservationWait` in the turn describes a change relative to the shown frame.
`Transition` uses events and bounded probes. It remembers an in-time match and requires
the same window or editor in the final observation. A wait cannot authorize more input.
The turn deadline includes acquiring the desktop, input and capture. Expiring a shorter
wait can return a safe picture. Cancellation, takeover and turn expiry revoke authority.

## Input and evidence

`Gesture` validates the visible path before moving. For pixel targets it compares patches
while the pointer travels. Before contact it checks the surface again and hit-tests the
target. During a drag it samples window order and coverage. `Hand` checks front-process
identity and monitor health on each emission. Modifier and button lifetimes are scoped to
one action. Free travel follows a smooth velocity profile. A drag uses acceleration limits,
corner speeds and monotone interpolation to avoid overshooting either axis.

`Hand` tracks dispatch within one action. `TaskEngine` reports completed actions separately
from a stopped action. It preserves evidence if the result cannot be captured. A successful
dispatch says nothing about whether the app accepted a change.

A non-editor click invalidates the old typing destination. Tab followed by typing,
select all or paste needs a distinct focused editor. A sheet requires an editor within
its own accessibility hierarchy. `Editor` checks live focus and editor ownership, verifies replacement selection and reads
the exact value back when possible. A missing readback stops the batch. The guarded
new-document transition only follows a unique new, blank, focused editor with matching
accessibility and visible geometry. Other surface changes require a fresh frame.
A menu command is re-indexed before invoking its unique enabled path. Document commands
and dialog confirmations preserve the input pacing rules. Accessibility dispatch is
followed by an event boundary.

`SafetyGate` checks resolved labels, paths, shortcuts and dialog context. The caller must
verify intent and consequences. The server has no retry planner, provider client, learned
procedure store, background injection or internal success judge.

## Module boundaries

- `RCUCore` contains Foundation-only values, motion, admission, lifetime and lease logic.
- `RCUMac` provides app discovery, windows, capture, input, editor and accessibility adapters.
- `RCUModels.Secrets` retains the two local policy settings for existing installations.
- `RCUServer` contains wire decoding, schema, process isolation and locking.
- `rcu` composes the executable. `RCUBench` and `rcu-bench` exercise it from outside.

## Steering during contact

The parser keeps ordinary targets separate from a search condition. `Observation.validate`
checks all coordinates and regions against the picture the host saw before admitting the
batch. A `drop_on` region describes where an exact label might appear. It never grants
access to a different window, an old reference or an unobserved menu.

`Gesture` builds the live path at the active display rate and passes those samples to
`Hand` after checking their coverage. `Motion` inserts exact bend samples, bounds adjacent
points to ten screen points and rejects timing that cannot fit. Rounding absolute
positions before differencing keeps integer deltas from drifting on fine movement.
The ordinary brush path stays literal. For a tracked drag, a checkpoint partway through
the final segment lets the plugin replace only the remaining approach.

`DragGuide` resolves the original control or checks a distinct local feature against a
fresh picture. A text destination also needs its label and context. A revealed destination
needs two consistent observations. Recheck ownership, visibility, enabled state and risk
before approaching a new point. The original visual template stays fixed to limit drift.
The search covers at most 264 × 264 screen points around the original feature. It can
reject legitimate movement when a drag preview covers the feature, the app redraws it
or a neighboring feature looks the same.

Each observation has at most two seconds. A drag permits up to three corrected approaches
within ten seconds and the remaining operation budget. A timeout ends contact. Only
`Hand` posts input. The original release handler remains armed during capture and
recognition, so a late observation cannot restart a revoked gesture. A stopped action
can have a partial effect when the app handles the release.

`WheelPlan` apportions both signed deltas across the same eased increments.
`ScrollObservation` checks accessible scroll bar ownership, limits and outer offsets.
Where the app lacks native scroll state, it can estimate local movement by comparing
fresh pixel regions. A conditional scroll can also detect movement outside the requested
pane. A quiet or low-detail picture is inconclusive. The receipt separates input sent
from displacement evidence.

For `region_change`, `Transition` compares updates from the camera with the original
crop and requires a change in the final capture of the same surface. `menu` still means
a new native floating menu. A `move` with `via` uses two straight approaches to avoid
cutting across adjacent items.
