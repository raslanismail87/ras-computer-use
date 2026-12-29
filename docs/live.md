# Why replace the engine?

## What went wrong

At `6b4af5b`, 1,582 passing tests covered a system with 180 Swift source files. A click
could succeed invisibly. A host had to decide among asking a planner, authoring a program,
resolving a visual target, using an accessibility reference and setting up a canvas. The
first attempt at simplifying it added a live front end. That left 75,472 source lines behind
it and preserved two incompatible answers to who owned the desktop.

| Observation in the previous source | Consequence for the person | Decision |
| --- | --- | --- |
| `TaskEngine` and `StepExecutor` shared 3,684 lines. The host skill taught a separate programming language. | The host spent turns constructing and repairing programs. An earlier creative trial spent 20.4 of 198 seconds inside the server. | The host makes decisions. Native code performs short physical actions and returns evidence. |
| `MacPointerDelivery` could deliver behind the front app. `GoalRequest.restoreFocus` could switch back after a batch. | A person watching could lose track of which window was in use. | Keep one real window in front. Stop if its owner changes. |
| `InterruptMonitor` tracked motion during a gesture. An old screenshot could still outlive a human edit. | The agent could resume after someone else had acted. | A passive tap guards the lifetime of the picture, including time between calls. |
| Window points, relative cursor offsets, canvas fractions and numbered marks all required different reasoning. | Small icons and custom canvases suffered from conversion errors. | Click in the returned image, including a magnified view. The server owns the transformation. |
| Several layers tried to infer application success from activity. | An uncertain action could be mistaken for a reason to repeat it. | Report processed actions, exact text readback, observed values and visual changes separately. Never replay automatically. |

## A frame carries permission to act

The most important object is the last picture shown to the caller. A control number has
meaning only in that picture. Zoom creates a new picture with its own local coordinates.
Selecting a menu makes the app’s actual commands available in its language. A human edit
invalidates all of it. One further observation is cheap compared with undoing an edit
sent to the wrong field.

The second choice concerns the cursor. Moving **toward** an object and moving **with**
an object are different motions. Free travel can bow and slow at the destination. Contact
must preserve the requested geometry, slow for a bend and reach a corner. A brush receives
the same ordinary drag as a slider. The host chooses how to produce the points,
including generating a path or tracing a reference.

## Measurements from development

The comparison uses the 0.3 live front end immediately before replacement and the first
release build of the new engine. The same external runner opened fresh AppKit windows for
three seeds at every level. Both completed 15 of 15. Times are medians in milliseconds,
including transport, capture and the result picture. A column median is computed separately.

| Work | 0.3 action | Rewrite action | 0.3 observe + act | Rewrite observe + act |
| --- | ---: | ---: | ---: | ---: |
| Nine drags | 566 | 510 | 882 | 938 |
| Three trials of three clicks | 411 | 355 | 746 | 775 |
| Three trials of five clicks | 642 | 570 | 992 | 1,018 |
| All trials | 566 | 510 | 882 | 938 |

Acquiring each new window took 337 ms versus 428 ms. That erased the gain during motion.
A first-frame trace showed synchronous observer registration and an activation fallback.
The follow-up build overlaps registration with capture and shortens that fallback.
The table predates those edits, the change-region receipt and additional mid-gesture
occlusion checks. There is no measured end-to-end speedup to claim for the final build.

Other development checks used scratch documents.

- A new document in German TextEdit received multilingual text, bold formatting and a name
  in the Save sheet. The saved RTF independently contained the expected text and bold font.
  The old front end stopped at the window change on the new-document and typing batch.
- In Affinity a single drag through 28 supplied points produced a continuous mark on an
  800 × 500 blank PNG. The saved file had 3,764 dark pixels and all 471 columns across
  the mark contained ink. That checks continuity in this sample. It cannot score aesthetics
  or prove high-quality control across brushes. The later bend interpolation has unit coverage.
- On a custom German toolbar, local fast recognition found the export area by “PNG” in 49 ms,
  with two errors in the verb. Accurate recognition stalled on this Mac. The fast path now
  offers approximate readings for visual inspection and marks the list partial.
- One second-process intervention during a drag measured 6.879 ms from observed foreign
  movement to the release. There were zero intervening engine events, one down, one up and
  no queued click. That is one sample of simulated takeover. It excludes device latency.

## Foreground reliability checks

On an Apple M4 Pro running macOS 27.2.1, the same external runner exercised the
unmodified foreground build and the first build with combined search and waits.
The runner used seeds 1, 2 and 3. It scored contacts in a separate AppKit process.
The search task supplied a name and withheld the coordinates. Both versions ran
against the same stricter checks for presses and releases.

| Trial | Before | First upgraded build |
| --- | ---: | ---: |
| Find and click a drawn label beside a similar native button | 0/3 | 3/3 |
| Drag to a known point | 9/9 | 9/9 |
| Click known regions | 6/6 | 6/6 |
| Median time to acquire a window in the 15 pointer trials | 419 ms | 475 ms |
| Median time for the action in those trials | 504 ms | 496 ms |
| Median total of acquisition and action per trial | 962 ms | 959 ms |

The earlier search returned no exact target and sent no clicks. All three new
presses and releases landed on their requested label. The timing sample shows
slower acquisition and little difference in total time. It cannot establish
a general speed gain or a comparison with another plugin.

The upgraded build also refused typing after an unrelated click despite the
old field retaining focus. The fixture verified multilingual text after a new
observation, a wait that expired without input, a click in a retained close-up
and one trigger for a sheet delayed by about 400 ms. A simulated takeover during
a drag released the button in 4.561 ms with no intervening engine input.

These live checks predate the final changes to focus, transition timing and
attached panel capture. A baseline spreadsheet run stopped on takeover before
export. It exposed an incorrect preview of a small attached editor. The panel
capture change has synthetic geometry coverage. The complete comparison across
apps and live confirmation of the panel remain outstanding.

## Limits and migration

At the initial rewrite, the engine had 6,105 lines in 34 Swift files under `Sources`, including the benchmark.
The local arm64 binary went from 22,159,840 bytes to 1,656,736 bytes. Most old tests
asserted behavior that no longer exists. The smaller suite covers the retained contracts
and new interaction model. It does not imply comparable test coverage of real applications.

Clients must replace `look`, `act`, `do` and the remaining classic calls with the
[frame protocol](../README.md). There is no compatibility mode. Planning, language
interpretation, task verification and correction live in the host. A host that needs
background delivery, persistent jobs or a private model router must keep its earlier version.
The next meaningful comparison is repeated, independently scored work across several
toolkits, including model time and physical takeovers. See [benchmarks](benchmark.md).

## Adaptive gesture development measurements

The offline `scripts/check-motion` survey used the working tree saved just before
adaptive tracking and the new motion planner on the same Apple silicon Mac. Four
fixed paths ran at 180, 500 and 950 ms and 60, 90 and 120 Hz. Both planners returned
samples for all 36 combinations.

| Planned movement | Before | With adaptive gestures |
| --- | ---: | ---: |
| Supplied interior bends visited exactly | 18/81 | 81/81 |
| Worst distance from a supplied bend to its nearest sample | 29.51 pt | 0.00 pt |
| Largest gap between consecutive samples | 84.72 pt | 9.98 pt |
| Median sample count per path | 46 | 80 |

The denser path costs more input events. These figures measure planned positions.
Application delivery, event coalescing and saved brush marks require live checks.

Two initial baseline drags reached the target with zero endpoint error. The third stopped
on external input before a press.

## Host recovery after external input

On macOS 27.2.1, the packaged arm64 build released the button 4.493 ms after the
handover probe observed its simulated interruption. The probe counted zero intervening
engine events. The session rejected the old frame and returned a new picture when the
harness requested another observation. The queued click never ran.

A separate run through the refreshed Codex installation passed the three level-one
drag trials on seeds 1, 2 and 3. The window received 57, 44 and 72 drag samples
respectively, with zero final position error in each trial. The runner supplied the
endpoints. These checks cover interruption and ordinary drags. A matched live
comparison with OpenAI Computer remains outstanding.
