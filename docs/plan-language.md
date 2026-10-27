# Plan language

Plans are short line-based programs. The planner writes them, `act` takes them directly, and learned skills store them.
The parser (`Sources/RCUCore/PlanDSL.swift`) rejects a whole program when any step, check or handler line is malformed.
It skips lines of prose, and lines starting with `#` or `//` are comments.

```
template: Rename the current layer to {name}
param name = Sky
1 dclick e139 -> exists @AXTextField
2 key cmd+a
3 type "{name}" -> value @AXTextField "{name}"
4 key return -> exists @AXGroup"{name}"
done: exists @AXGroup"{name}"
```

## Lines

| Line | Meaning |
|---|---|
| `template: <goal with {name} placeholders>` | The goal as a reusable template (for skills). |
| `param <name> = <value>` | A value for a placeholder. |
| `<n> <act> <args> [-> <expect>]` | Step `n`. The executor waits for the expectation instead of sleeping. |
| `on <expect> : <act> <args>` | A handler: runs when the expectation becomes true during the run (for example, a dialog appears). |
| `done: <expect> [and <expect> …]` | What proves the goal is achieved. |
| `next: <the work that remains>` | Ends a program that stops at a screen the planner has not seen yet. Instead of `done:`. |

With `act`, plain numbered steps are enough. `template`, `param` and `done` are optional.

### Planning in rounds

The planner works like a person at the screen. It names only controls the observation shows; the standard macOS save
and open panels and Finder's Go to Folder sheet are the exception. When a step opens something it cannot see yet (a
dialog, a menu, a page, a new window), that step ends the program with `next:`:

```
template: Set the fill colour to {hex}
param hex = #3366CC
1 click mark"fill colour swatch in the toolbar"
next: set {hex} in the colour dialog that opens and confirm it
```

The executor waits for the app to settle, observes the new screen and asks for the next program, which is told what
already happened. The same happens when a step takes effect but the app reacts differently than its expectation said
and the next step's target is not there. These rounds are not failures. They are bounded by the run's time budget and
a round limit, and rounds that leave the screen unchanged count as being stuck. The goal's obligations (files, quoted
names, colours) are checked when the run completes, so a partial program does not have to cover them.

## Acts

| Act | Arguments | Notes |
|---|---|---|
| `press` | `T` | Accessibility press, with a click as fallback. |
| `click`, `dclick`, `rclick` | `T` | Real mouse click, double-click, right-click. |
| `focus`, `hover` | `T` | |
| `type` | `[T] "text"` | Without a target, the keys go to the focused element. `\n` types a newline. |
| `set` | `T "value"` | Writes the accessibility value. On a colour well, `set` works the Colors panel to the exact colour. |
| `select` | `[T] "text"` | Selects that text inside a text element. |
| `key` | `<combo>` | For example `cmd+s`, `shift+cmd+right`, `return`, `tab`. |
| `menu` | `"A › B › C"` | Menu path, with labels as shown in the app's language. |
| `drag` | `T T` | From one target to another (for example, draw a shape on a canvas). |
| `scroll` | `T <dy>` | |
| `wait` | `<ms>` | Discouraged: prefer an expectation. |
| `launch` | `"app"` | |
| `activate` | | Brings the app to the front. |
| `escalate` | `"reason"` | Stops for confirmation (irreversible steps). |
| `call` | `"procedure"` | Replays a learned procedure with its placeholders filled in. |

Aliases are accepted, for example `doubleclick`, `write`, `shortcut`, `sleep` and `open`.

## Targets

| Form | Meaning |
|---|---|
| `e12` | An element ref from the latest observation. Refs are numbered afresh in every snapshot; a plan anchors them to the element's fingerprint when it is accepted. |
| `@AXButton"Save\|Sichern"` | Role plus label regex. Labels from the standard UI vocabulary (Save, Cancel, Untitled…) also match their translations. |
| `@"label"` | Any role with that label. |
| `@AXTextField"Name"#saveAsNameTextField` | Role, label and AppKit identifier. |
| `@AXTable` | A role alone (the only element of that role, or the one showing the text a step names). |
| `text"visible text"` | Text drawn on screen (OCR). |
| `mark"description"` | An unlabeled control, found visually or through `RCU_MARK_HINTS`. |
| `e42@(0.3,0.6)`, `w1@(0.5,0.5)` | A point inside an element or window, as fractions of its width and height. Used for canvases and drawing areas. |
| `(x,y)` | A screen point in points. |

A tie between equally good matches is never resolved by guessing. It is reported as `ambiguous` with its candidates.

## Expectations

| Form | Holds when |
|---|---|
| `window "title regex"` / `gone window "…"` | A window with that title exists / is gone. |
| `exists T` / `gone T` | The target resolves / no longer resolves. |
| `value T "text"` | The element's value equals the text. A number must equal the shown number, not appear inside a longer one. |
| `focused T` | The target has keyboard focus. |
| `changed [T]` | Something changed (a reaction, never proof of an outcome). |
| `file "path"` | The file was written during this run. |
| `file "path" contains "text"` | …and its text contains the string (text formats). |
| `front "app"` | The app is frontmost. |
| `style [T] "text" <traits>` | The text has the traits, for example `bold,!italic`. Traits: `bold`, `italic`, `underline`, `strikethrough`, `regular`, `!` for not. |
| `color T "#RRGGBB"` | The target shows the colour (sRGB capture, ±10 per channel). On a colour well, it compares the well's stated colour. |
| `check "question"` | The visual model answers yes (only for visual facts nothing else can read). |

## Computed values

`"{=expression}"` is computed exactly by the executor. It accepts numbers, `+ - * /` and parentheses, and nested
expressions resolve innermost first. Expected numbers never come from the model's own arithmetic:

```
1 type "1234*5678-91="
done: value e34 "{=1234*5678-91}"
```

A plan with any other kind of expression is rejected.
