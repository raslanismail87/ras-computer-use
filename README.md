# ras-computer-use

Drive the Mac with the same pointer you can see and take back. The host sees a window, sends a few
ordinary gestures and gets the next picture. Moving the mouse, clicking, scrolling or using the
keyboard revokes the frame, including while the host thinks.

**1.0 is a breaking rewrite.** The server has one tool, `use`. It runs locally on Apple silicon
with macOS 15.2 or later. The host chooses what to do. Background input, the program language,
the separate planning service and the accessory app have been retired. See the [audit](docs/live.md)
for measurements, limitations and the migration.

## Try it

Build with Swift 6.2 or later and the macOS SDK.

```sh
make plugin
plugin/ras-computer-use/libexec/rcu doctor
```

Grant the app launching the server Accessibility, Screen & System Audio Recording and Input
Monitoring under System Settings › Privacy & Security. Restart it after changing permissions.

Point a stdio MCP host at `plugin/ras-computer-use/bin/rcu-mcp` in this checkout, or install the
local marketplace in your host. For Codex, from the checkout, run

```sh
codex plugin marketplace add "$PWD"
codex plugin add ras-computer-use@ras-computer-use
```

For Claude Code, run

```sh
claude plugin marketplace add "$PWD"
claude plugin install --scope user ras-computer-use@ras-computer-use
```

Refresh any cached plugin copy after a rebuild. Restart the host session. Seeing only `use` in the
tool list confirms the new interface. You can also use `rcu session` directly with newline-delimited
JSON. Keep the process open, send one object per turn and read one reply containing `text`,
`stopped` and an optional base64 `jpeg`.

## One window at a time

Start with `{}` for the front app or `{"app":"TextEdit"}` to launch or activate an app by
name, bundle ID or PID. Opening an app may produce a windowless frame. Each reply shows the
current frame ID, local menu headings, a picture when a window is available and a short list of
controls. An asterisk marks the focused control.

Use the actual ID in the reply. For example, in a frame showing a text field `@3` and a button
labelled **Sichern**, a batch could be

```json
{"frame":"7ac4b2-1","actions":[{"fill":"@3","with":"Entwurf"},{"click":"Sichern"}]}
```

Targets are a shown `@number`, a unique shown name, or `[x,y]` in pixels measured from the
top left of the **last picture**. Choose a new frame at a decision point. A batch can have
up to 12 actions. Verify the actual result even when every action was processed.

| Action | Meaning |
| --- | --- |
| `{"move":[340,51]}` | Hover over a control or move a brush preview aside. |
| `{"click":"@4","count":2}` | Click once, twice or three times. |
| `{"drag":[[152,281],[206,249],[270,248],[332,279]]}` | Hold one button through 2–128 targets. The same gesture handles a slider, object, selection or brush. |
| `{"scroll":[260,190],"dy":240}` | Scroll down in pixels. Negative values go up. Use `dx` for horizontal motion. |
| `{"key":"cmd+shift+s"}` | Send a key or shortcut on the current keyboard layout. |
| `{"type":"Résumé"}` | Type in the confirmed focused editor. Use a separate key for Tab or single-line Return. |
| `{"fill":"@3","with":"Résumé"}` | Focus a text field, verify selection, replace its contents and check the value. |
| `{"choose":3}` | Invoke a verified command from the menu just shown. |

Click and drag accept `button` with `left`, `middle` or `right`. Click, drag and scroll accept
`modifiers` with `shift`, `option`, `command` or `control`. An optional `duration_ms` sets the
planned drag time from 50 through 10,000 ms. Live checks and corrections take additional
time within the gesture and turn limits. If the requested timing cannot preserve the
path, the engine refuses it before pressing.

## Following a moving target

For a drag ending at a shown name or number, the engine checks the original destination
during the final approach and before release. If a folder moves down a row, the pointer
can follow it. The earlier waypoints stay fixed. A plain pixel path always follows the
supplied geometry, including when you draw over a control.

| Action | Use |
| --- | --- |
| `{"drag":["@1","@2"]}` | Follow the same identified destination if its position changes. |
| `{"drag":[[83,160],[410,240]],"track_visual":true}` | Track a distinctive, already visible feature near the last point. |
| `{"drag":["@1",[180,355]],"drop_on":{"text":"Shadows","within":[40,80,170,290]}}` | Hold at a visible list edge while the app scrolls. Look for an exact, stable label in the specified area. |
| `{"scroll":[150,200],"dy":480,"until_visible":{"text":"Shadows","within":[40,80,170,290]}}` | Spend at most the requested wheel movement. Stop early when the label appears. |
| `{"move":[340,170],"via":[260,118]}` | Route the pointer through a visible waypoint, for example along a parent menu row. |

Use `[left,top,width,height]` in the latest picture for every region. End a batch with
`drop_on` or `until_visible`. The edge or scroll point must lie in the region. Use one
tracking method at a time. A search cannot give an unseen object a control number.

Tracking stays in one visible window and may adjust the approach up to three times.
A missing or ambiguous target stops the drag and releases the button where it is.
**The app can still accept that drop.** Inspect the result before continuing. Visual
tracking needs a locally unique feature that stays near its original position. A moving
preview, a duplicate icon or a large jump can prevent a match.

Scrolling reports sent deltas separately from observed movement. Panes may consume
different distances or pass input to an ancestor. Check the returned picture even
when the requested deltas were sent.

## Seeing more

Send the latest `frame` alone for a fresh view, or pair it with **one** of these fields in place
of actions. The reply replaces the previous frame.

| Field | Result |
| --- | --- |
| `"find":"Export"` | Search both accessible controls and locally recognized words. Only numbered results are targets. Check unnumbered hints visually. |
| `"zoom":[340,51]` | Inspect a native-resolution close-up and use its own pixel coordinates. The next reply normally returns to the full window. |
| `"menu":2` | List commands in the second menu in the app’s language. Use the returned number with `choose`. |
| `"window":123` | Raise a window offered as `w123` in the current app. |

To make several edits in one close-up, include `"keep_zoom":true` on each subsequent action,
search or refresh. Each reply still has new pixels, control numbers and a new frame ID.
A changed window, menu, dialog or geometry resets the crop. A close-up can fall back to the
full view if the native image would exceed the capture limits.

## Waiting for a result

The tool listens for transitions and briefly waits for the UI to settle. If the next step
depends on a particular change, end the batch with its trigger and add `wait_for`.

```json
{"frame":"7ac4b2-1","actions":[{"key":"cmd+s"}],"wait_for":"dialog","timeout_ms":2000}
```

| Condition | What the final observation must show |
| --- | --- |
| `dialog` | A new dialog or sheet. |
| `menu` | A newly visible floating menu. |
| `window` | A different ordinary window or the first window of an app. |
| `text_focus` | A different editable field with keyboard focus. |
| `region_change` | A change inside the required `region` in the same window, still visible in the final picture. |

For a submenu drawn inside the window, try
`{"frame":"…","actions":[{"move":[205,120]}],"wait_for":"region_change","region":[220,80,180,210]}`.
Check the next picture for the actual item. An animation can also change the area.

A refresh with `frame` and `wait_for` watches without sending input. The optional
`timeout_ms` is 1–5000 ms, default 1600. It bounds observation of the requested change.
Capturing the reply takes additional time within the 20-second turn. An unexpected dialog
or menu can end the wait early. “Not observed” leaves the action's effect uncertain.
For example, saving an existing file can succeed without opening a dialog.

A stopped turn distinguishes a refusal before input, pointer movement without a press,
partial input and a sent action whose effect is uncertain. Check the latest picture or the
requested output before continuing.

## After an interruption

External input ends the current turn, releases held input and invalidates the frame.
The model and harness choose whether and when to continue. Once the desktop is idle,
they can request a new observation with `{}` or `{"app":"…"}` in the same session.
Use the new frame to inspect any partial effects and choose the next action.
The plugin neither replays the interrupted batch nor requires a separate resume message.

The JSON session reports `"interruption":"external_input"` for input from another source
and `"interruption":"monitor_lost"` if monitoring fails. MCP exposes the same value at
`result.structuredContent.interruption`. The usual `stopped` or `isError` flag and action
receipts remain available. A new observation requires a working input monitor.

## Boundaries

The host receives window images, control names and menu text. Its privacy policy matters. The
server stores the active frame in memory and closes an idle view after two minutes. It does
not call a model service, read the clipboard or write screenshots to disk. The optional host
benchmark saves results separately. See [security](SECURITY.md) and [configuration](docs/configuration.md).

[Architecture](docs/architecture.md) · [Contributing](CONTRIBUTING.md) · [Benchmarks](docs/benchmark.md)
