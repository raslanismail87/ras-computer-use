# Plan language

Plans are short line-based programs. The planner writes them, `act` takes them directly, and learned skills store them.
The parser (`Sources/RCUCore/PlanDSL.swift`) rejects a whole program when any step, check or handler line is malformed,
including anything written after a step's or expectation's arguments that the step would not do (a third drag point, a
modifier without `with`). It skips lines of prose. Lines starting with `#` or `//` are comments, and a step, handler or
`done:` line may end in one: a `#` or `//` outside quotes with a space before it and a space or the end of the line
after it (`1 key cmd+b // bold`). Text that holds ` # ` or ` // ` is therefore quoted.

```
template: Rename the current item to {name}
param name = Archive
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
| `param <name> = <value>` | A value for a placeholder. With or without quotes, `\n` and `\t` in it are a line break and a tab. It may build on another parameter or input: `param path = {folder}/report.pdf`. |
| `<n> <act> <args> [-> <expect>] [within <ms>ms]` | Step `n`. The executor waits for the expectation instead of sleeping, for at most the given time (`within 2500ms`, `within 2500 ms` or `within 2s`; at most 600000 ms). |
| `<n> if [!] <cond> [and\|or <cond> …] : <substep> [; <substep> …]` | Single-pass conditional step (at most 6 sub-steps, no nesting; spaces are required around `:` and `;`). Evaluates deterministic conditions once against the live snapshot and runs the branch only when true. Each sub-step may carry its own `-> <expect> [within <ms>ms]`. `!` is rejected on `check` and `changed`, and `keydown`/`keyup` are rejected inside `if` bodies. |
| `on <expect> : <act> <args> [; <act> <args> …]` | A handler: runs when the expectation becomes true during the run (for example, a dialog appears). |
| `done: <expect> [and\|or <expect> …]` | What proves the goal is achieved. |
| `next: <the work that remains>` | Ends a program that stops at a screen the planner has not seen yet. Instead of `done:`. |

Every step has its own number, from 1 to 9999; order and gaps do not matter, and a repeated number rejects the
program. A program the caller runs with `act` stops at the first step whose expectation fails, also when the app
reacted: the call ends `needs_help` with "step N failed: …". A scroll amount lies within ±1000 lines.

With `act`, plain steps are enough, and a step may be written without its number (`click e5`). When one step has
none, all steps are numbered in the order written, whatever numbers some of them carry; results name the steps by
those numbers. `template`, `param` and `done` are optional.

Quoted text takes four escapes: `\"`, `\\`, `\n` and `\t`. A real line break inside a quoted text continues the text,
unless the next line starts a statement (a step number, `on`, `done:`, `next:`, `template:` or `param`): then the quote
ends with its line. Rows of a table stay text inside a quote that is closed after them: a line that holds a tab, a
numbered line that names no act (`2 Alan 85`), a line starting with `on` that is no handler.

### Planning in rounds

The planner works like a person at the screen. It names only controls the observation shows; the standard macOS save
and open panels and Finder's Go to Folder sheet are the exception. When a step opens something it cannot see yet (a
dialog, a menu, a page, a new window), that step ends the program with `next:`:

```
template: Export the document as {format}
param format = PDF
1 menu "File › Export"
next: choose {format} in the export options and save the document
```

The executor waits for the app to settle, observes the new screen and asks for the next program, which is told what
already happened. The same happens when a step takes effect but the app reacts differently than its expectation said
and the next step's target is not there. These rounds are not failures. They are bounded by the run's time budget and
a round limit, and rounds that leave the screen unchanged count as being stuck. The goal's obligations (files, quoted
names, colours) are checked when the run completes, so a partial program does not have to cover them.

## Acts

| Act | Arguments | Notes |
|---|---|---|
| `press` | `T` | Accessibility press, with a click as fallback. A checkable button of a Qt app (a toolbox tool, a check box) is clicked instead: Qt's accessibility press only toggles it. |
| `click`, `dclick`, `rclick` | `T [with <mods>]` | Mouse click, double-click, right-click. In the background a click on a button may go as its accessibility press (never on a Qt checkable button); with `foreground` it is a real click. |
| `focus` | `T` | Gives `T` keyboard focus. |
| `hover` | `T [<ms>]` | Moves the real cursor onto `T` and dwells for `<ms>` ms (default 300 ms, 0–10000 ms; e.g. `hover e5 600` for tooltips or flyouts). |
| `type` | `[T] "text"` | Without a target, the keys go to the focused element. `\t` and `\n` inside the text are the real Tab and Return keys (next cell / commit and next row), so one `type` step can fill several cells. |
| `paste` | `[T] "text"` | One paste for any amount of text; tab-separated columns and line-separated rows fill a table from the selected cell. The pasteboard is put back afterwards. |
| `set` | `T "value"` | Writes the accessibility value. On a colour well, `set` works the Colors panel to the exact colour. |
| `select` | `[T] "text"` | Selects that text inside a text element. |
| `key` | `<combo>` | For example `cmd+s`, `shift+cmd+right`, `return`, `tab`. See [Keys](#keys). |
| `keydown`, `keyup` | `<key>` | Hold a key or modifier across steps, for example `keydown shift` … `keyup shift`, or `keydown space`. See [Held keys](#held-keys). |
| `menu` | `"A › B › C" [\| "A › D"]` | Menu path, with labels as shown in the app's language; `\|` outside quotes gives fallback menu paths tried in order when a path is absent. In a path without `›`, ` > ` (with spaces) divides the items; any other `>` belongs to an item's title. A path that names no command fails with the commands that share words with it, or with what the named menu holds. |
| `drag` | `T T [with <mods>]` | From one target to another (for example, move a file into a folder). |
| `draw` | `T "<data>" [key=value …] [with <mods>]` | Strokes inside target `T` (an element, or a window ref such as `w1`). One input batch, however many strokes. See [Drawing](#drawing). |
| `scroll` | `T <dy> [<dx>] [with <mods>]` | Continuous pixel scroll (`<dx>` is an optional horizontal amount; `with cmd` zooms around the cursor). |
| `scroll_to` | `T [in C] [within D]` | Reveals an off-screen target via accessibility `AXScrollToVisible` or bounded scrolling inside `C` (defaulting to the enclosing scroll area), with sticky-header occlusion protection. Pointer actions on an `out of view` element inside a scroll area also scroll it into view automatically. |
| `app` | `"Name"` | Switches the active target app inside one program (accepts app name, bundle id, or pid). Settles the previous app first, refuses denied apps, and rejects held keys across an app switch. |
| `read` | `T -> {var}` | Reads the target's live value/label into a tainted variable `{var}`. Refuses secure fields. `{var}` is substituted single-pass without re-expansion only into `type`, `paste`, `set` text and `value`/`contains` expectations — never into `key`, `menu`, `launch`, `app`, `call`, `{=…}` expressions, or file paths, and rejects `/` or `..` in save panels. |
| `wait` | `<ms>` | Discouraged: prefer an expectation. Steps pace themselves (a key waits for the app's reaction to input that may move the keyboard; a command follows an edit or another command no sooner than 250 ms). `500`, `500ms`, `500 ms` and `2s` are read; at most 600000 ms. |
| `launch` | `"app"` | |
| `activate` | | Brings the app to the front, and the person to the Space of its windows when none of them is on the one they see. |
| `escalate` | `"reason"` | Stops for confirmation (irreversible steps). |
| `call` | `"procedure"` | Replays a learned procedure with its placeholders filled in. |

`with <mods>` holds modifier keys during the act: `click e5 with shift`, `drag e3 e9 with option+cmd`. The modifiers
are `cmd`, `shift`, `option`, `ctrl` and `fn`, joined by `+`. An unknown modifier rejects the program.

Aliases are accepted, for example `doubleclick`, `write`, `shortcut`, `sleep`, `open`, `reveal` (`scroll_to`),
`stroke` and `sketch` (draw), `hold` (keydown) and `release` (keyup).

### Keys

A combo is the modifiers, then one key, joined by `+`. The key is a single character (`a`, `1`, `,`, `-`) or one of the
names `return`, `tab`, `space`, `escape`, `backspace`, `forward_delete`, `home`, `end`, `pageup`, `pagedown`, `left`,
`right`, `up`, `down`, `help`, `capslock` and `f1` to `f12`. `plus` and `minus` name the `+` and `-` keys (`cmd+plus`;
`cmd++` reads the same), and `equals`, `comma`, `period` and `slash` name theirs. Common other spellings (`enter`,
`esc`, `delete`, `arrowdown`, `page_down`) are read as the names above. A combo with an unknown modifier or key name
rejects the program before any step runs. `keydown` and `keyup` also take a modifier alone (`shift`, `option+cmd`).

The modifiers of a combo may be written in any order. They are stored in one (`cmd`, `shift`, `option`, `ctrl`, `fn`):
`shift+cmd+z` and `cmd+shift+z` are the same step, and a shortcut that needs confirmation needs it in every order.

A combo may come from a parameter or an input (`key {shortcut}`, `key cmd+{letter}`). It is read once the value is
filled in: one from a parameter when the program is parsed, one from an input when the step runs.

### Held keys

`keydown` holds a key over the steps that follow, until its `keyup`: Shift over several clicks, Space over a drag.

```
1 keydown shift
2 click e5
3 click e9
4 keyup shift
```

Three rules keep a held key from changing what another step sends. A program that breaks one is rejected:

- Every `keydown` has its `keyup` in the same program, also in one that ends with `next:`, and `keydown`/`keyup` may not appear inside an `if` branch.
- No `key`, `type`, `paste`, `set`, `menu`, `call`, `app`, or `launch` step runs while a modifier is held (and no held key crosses an `app` or `launch` step). A shortcut is one step: `key cmd+backspace`,
  not `keydown cmd`, `key backspace`. A held key that is no modifier (`space`) does not restrict steps other than `app` and `launch` under it.
- The handlers of a program that holds a modifier take no `key`, `type`, `paste`, `set`, `menu` or `call` step.

## Targets

| Form | Meaning |
|---|---|
| `e12` | An element ref from the latest observation. Refs stay stable for the life of the server; a plan anchors them to the element's fingerprint when it is accepted. |
| `m1` | A local Apple Vision perceptual mark from `look` (for example with `overlay: "marks"` or `"grid+marks"` on custom/GPU canvases). Anchored by window id, window size (±2 pt) and a 16×16 luminance patch check (NCC ≥ 0.85); its OCR text is screened by the safety gate. Needs no API key. |
| `w1` | A window ref: the window itself. `draw w1 …` draws inside the window, `click w1` clicks its centre. |
| `@AXButton"Save\|Sichern"` | Role plus label regex. Labels from the standard UI vocabulary (Save, Cancel, Untitled…) also match their translations. |
| `@"label"` | Any role with that label. |
| `@AXTextField"Name"#saveAsNameTextField` | Role, label and AppKit identifier. |
| `@AXTable` | A role alone (the only element of that role, or the one showing the text a step names). |
| `@AXButton"OK" in "Dialog"` | The element in the window whose title matches the regex. |
| `cursor`, `cursor+(dx,dy)`, `cursor-(dx,dy)` | Screen-point offset relative to the live pointer (or the previous pointer step when headless), clamped inside the focused window's frame (each axis within ±10000 pt). |
| `T inside C` | Restricts `T` to descendants inside container `C`. |
| `T near\|right_of\|left_of\|below\|above C` | Spatial scope relative to anchor `C` (nearest candidate wins only when its distance beats the runner-up by at least 1.5×; closer ties stay `ambiguous`). |
| `T #N`, `T #-1` | 1-based ordinal (`#1` first, `#-1` last) in reading order (top-to-bottom, left-to-right). |
| `T [B2]`, `T [row="North",col="Sales"]` | Spreadsheet/table cell scope by A1 coordinate or row/column headers. |
| `T1 \| T2` | Target fallback chain (pipe outside quotes, up to 4 alternatives; `\|` inside `"…"` remains a regex alternation). Advances only when a target is `notFound`; `ambiguous` and `blocked` stop immediately. |
| `text"visible text"` | Text drawn on screen (OCR), read in the window it is drawn in (a dialog's own window). An underscore may be read as a space and matches either way. |
| `mark"description"` | An unlabeled control, found visually through the remote visual judge. |
| `e42@(0.3,0.6)`, `w1@(0.5,0.5)` | A point inside an element or window, as fractions of its width and height. Coordinates follow the live container. |
| `@AXImage"Canvas"@(0.3,0.6)`, `text"Layer 1"@(0.9,0.5)`, `mark"knob"@(0.2,0.5)` | The same inside what a role and label, a drawn text or a mark finds. With a window: `@AXImage"Canvas"@(0.3,0.6) in "Doc"`. |
| `(x,y)` | A screen point in points. |

A label, a window title and the title after `in` are read both as a regex and as the plain text they are written as.
An element that shows exactly that text outranks one that matches only the regex reading: `@AXRow"Report (1).pdf"`
finds the row of that name, not `Report 1.pdf`. `@Role#identifier` without a label matches only an element with that
identifier. A label found in drawn text must hold the words whole (`OK` is not found in `Book`). A point's coordinates
`(x,y)` must be finite and within ±100000. A target that names a role resolves to the one candidate of exactly that
role when the others are only relatives of it (a row named like its cell).

A planned draft may use only refs its observation shows; one that does not is sent back to the planner.

A tie between equally good matches is never resolved by guessing. It is reported as `ambiguous` with its candidates:
equally named elements, the same text drawn twice, and the container of a point alike. A point outside 0…1 rejects the
program. The container a role and label name for a point is an element: a label that matches no element falls back to
drawn text for a plain target, never for a point (`text"…"@(x,y)` names a point in drawn text).

## Expectations

| Form | Holds when |
|---|---|
| `window "title regex"` / `gone window "…"` | A window with that title exists / is gone. `"^$"` names a window without a title (an alert). |
| `exists T` / `gone T` | The target (an element, or a window by its ref: `gone w2`) resolves / no longer resolves. A kind of window names windows: `@AXWindow"Resize"` a window by its title, `@AXDialog` the dialog in front (also one a toolkit shows without the dialog subrole, as long as it blocks the window behind it), `@AXSheet` a sheet, also where the app lists it as a window too (a save panel), `@AXWindow/Dialog` by its subrole. `exists @AXWindow` and `gone @AXWindow` without a title are refused: every open window matches. A target by role or label is looked for in the window in use, the main window, dialogs and panels; one named by its ref is found in any window. |
| `value T "text"` | The element's value equals the text. A number must equal the shown number, not appear inside a longer one; trailing unit suffixes (`"120 px"`, `"35%"`, `"24 pt"`) are accepted while multi-number strings (`"120 x 80"`) are not. A spreadsheet cell's value is what it shows. |
| `contains T "text"` | The target or anything inside it (a table's cells, a list's rows; for a window ref, anything in the window or its title) shows the text. Text still in an editor open in a cell is not yet the table's. |
| `focused T` | The target has keyboard focus (a window ref: it is the focused window). |
| `changed [T]` | Something changed (a reaction, never proof of an outcome): the pixels of T; without a target the pixels of the window in use, or what the app itself reports as changed (content, a window or sheet that came or went, a window that was resized). |
| `file "path"` | The file was written during this run. An older copy does not count, and the result says when one is there. |
| `file "path" contains "text"` | …and its text contains the string (text formats). What an older copy holds does not count either. |
| `front "app"` | The app is frontmost. |
| `style [T] "text" <traits>` | The text has the traits, comma-separated without spaces, for example `bold,!italic,centered,24pt`. Traits: `bold`, `italic`, `underline`, `strikethrough`, `regular`; the alignment `left`, `centered`, `right`, `justified`; a font size `<N>pt`; a font `font=<name>`; `!` for not. A size, an alignment or a font holds when the whole text has it and the app reports it. An alignment the app does not report is read from where it draws the paragraph's lines in their column, when that settles it; otherwise the check can be neither met nor missed, and the run ends unverified. A word that names no trait rejects the program. |
| `color T "#RRGGBB"` | The target shows the colour (sRGB capture, ±10 per channel). On a colour well, it compares the well's stated colour. |
| `ocr_contains [T] "text"` | Local Apple Vision OCR inside target `T` (or the focused window) contains the text (zero API key). |
| `region_color T "#RRGGBB"` | Local sRGB pixel colour check inside target `T` (zero API key). |
| `visual_match [T] "/abs/path.png" [min=0.80]` | Local on-device visual fidelity check (`128×128` 8×8 SSIM + Sobel edge F1 + `3×3` regional CIELAB ΔE2000; zero API key) against a reference image inside `T` (or the bound canvas / focused window), holding when composite score `>= min` (default `0.80`). Refuses credential files and tainted `read` variables in paths. |
| `check "question"` | The visual model answers yes (only for visual facts nothing else can read). |

Conditions combine with `and`, `or` (lower precedence than `and`), prefix `!` (`!exists`, `!ocr_contains`, `!value`, …),
and grouping parentheses (`(cond1 or cond2) and cond3`, `!(cond1 or cond2)`). `!` is rejected on `check` and `changed`
(including inside `!(…)`), and negated existence (`!exists`) requires a complete, uncut snapshot before reporting absence.

A window keeps its ref for as long as it is open, so `exists`, `gone`, `contains` and `focused` take a window ref as
they take an element (`press e9 -> gone w2`). A value or a style is read from an element: `value w1 …` and
`style w1 …` reject the program. A point in a window (`w1@(0.5,0.5)`) is a target of `changed`, `color`, `region_color`,
and `ocr_contains` only.

## Drawing

```
<n> draw T "<data>" [key=value …] [with <mods>]
```

`draw` makes strokes inside target `T` (an element, or a window ref such as `w1`): the pointer goes down at the start
of each stroke and up at its end. All strokes of one step are sent as one input batch.

The data is either

- SVG path data: `M L H V C S Q T A Z`, absolute and relative. Each subpath is one stroke; `Z` closes it back to its
  start; a subpath of one point is a dot.
- a point list: `"x,y x,y …; x,y …"`. `;` starts a new stroke, and an optional third number per point is pen pressure
  from 0 to 1.
- shape primitives (`rect`, `circle`, `ellipse`, `line`, `arrow`, `poly`, `star`, `grid`, `hatch`, `spline`) or zero-token-echo `StrokeBank` tokens from `decompose_image` (`$refN:ink[a..b]`, `$refN:layer_k[a..b]`, `$refN:layer_k:fill[a..b]`).

Coordinates live in a box (default `0 0 100 100`) that is mapped into `T`'s frame keeping proportions and centred.

| Option | Meaning |
|---|---|
| `box=minx,miny,width,height` | The coordinate box of the data. |
| `fit=stretch` | Map the box onto the whole frame instead of keeping proportions. |
| `fill=<diameter>` | Compiles closed shapes/subpaths (even-odd hole-preserving) into inset perimeter strokes, pressure-tapered acute-corner medial spines, and connected serpentine (boustrophedon) interior scanlines sized for a round brush of `<diameter>` screen points (zero outward bloat). `$refN:layer_k:fill` enables this automatically on a decomposed color layer. |
| `pressure=taper\|fade_in\|fade_out\|swell\|curve(p0,p1,…)\|<0..1>` | Draw as a pen (`taper` = light at both ends; `curve(...)` uses monotone Hermite interpolation). Default is plain pointer. Pressures written in a point list win. |
| `pressure_gamma=<0.15..4.0>` | Response-curve gamma applied to emitted pressure (`p -> p^gamma`, default `1.0`). Use `< 1.0` (e.g. `0.5`) to linearize apps whose brush engine applies a quadratic curve. |
| `quality=fast\|smooth` | `smooth` applies two-thirds power-law curvature pacing, smooth start/end ramps, endpoint dwell, and slight closed-path overlap for brush stabilizers. |
| `hand=steady\|natural\|sketch` | Optional deterministic organic wobble (zero at endpoints) plus subtle velocity-coupled pressure (`steady` = exact default). |
| `snap=none\|edge` | When `edge`, pulls open-stroke endpoints onto the strongest nearby image edge within 10 pt (clamped inside the target frame) using a fast local Sobel crop. |
| `speed=<points per second>` | Fastest pointer travel (default 2400). Points never go out faster than the app receives every one, so a 60 Hz display draws about half as fast as a 120 Hz one. |

Curves are followed within about a third of a point, with as few pointer events as that takes: more where a curve is
tight, none along a straight segment beyond what the speed needs. Corners are always points of the stroke. Unknown
options, malformed values and malformed data reject the program before any step runs.

A smooth curve in an image's own coordinates, drawn with a pen:

```
1 draw e7 "M 10 80 C 40 10 65 10 95 80 S 150 150 180 80" box=0,0,200,160 pressure=taper
```

Two straight strokes (a cross) over a whole window, with Shift held:

```
1 draw w1 "20,20 80,80; 80,20 20,80" with shift
```

## Bulk entry

A table is filled in one step, not one cell at a time. Columns are separated by tabs, rows by line breaks:

```
1 click @AXCell"A1"
2 paste "Name\tAge\nAda\t36\nAlan\t41" -> contains @AXTable "Alan"
```

`paste` puts the text on the pasteboard, pastes it into the focused element (or into `T`) and puts the previous
pasteboard content back. It takes any amount of text.

`type` does the same with keys: `\t` is the Tab key (next cell) and `\n` is the Return key (commit and next row).
A cell holds typed text only once it is committed, so typed cell content ends with `\n` or `\t` (or a Return or Tab
key step follows); a planned draft that leaves a cell uncommitted is sent back.

```
1 click @AXCell"A1"
2 type "Name\tAge\nAda\t36\nAlan\t41\n"
```

`contains T "text"` checks the result on the whole table or list at once.

## Named inputs

The caller of `do` or `act` may pass `inputs`, a set of named values (`{name: value}`): a table, a long text, path
data. A program uses an input as `{name}`, like a `param`, without repeating its value:

```
1 click @AXCell"A1"
2 paste "{rows}" -> contains @AXTable "{first}"
3 draw e7 "{signature}" box=0,0,300,120 pressure=taper
```

Planner prompts list the inputs under `<inputs>` with a short preview, and the plan must reference `{name}` instead of
copying the value. An input takes the place of a `param` of the same name. A value is inserted as it is: braces inside
it are neither placeholders nor computed values (`{=1+2}` in an input stays that text), also when a `param` passes the
input on.

## Computed values

`"{=expression}"` is computed exactly by the executor. It accepts numbers, `+ - * /` and parentheses, and nested
expressions resolve innermost first. Expected numbers never come from the model's own arithmetic:

```
1 type "1234*5678-91="
done: value e34 "{=1234*5678-91}"
```

Write numbers without thousands separators. A separator is read only where it can mean nothing else (`1,234,567`,
`1,234.5`, `1.234,5`, the decimal comma of `1,5`); `1,234` could be 1234 or 1.234 and is rejected.

A plan with any other kind of expression is rejected.

## Compound verbs

Four declarative compound verbs compile into the typed execution IR alongside primitive actions:

- **`ensure <condition> [within <ms>] : <step> [; <step> ...]`** — evaluates a deterministic condition with a 3-valued verdict: skips with zero mutations when `.true`, fails without mutating when `.unknown` (unreadable, unanswered, or truncated snapshot), and executes the flat branch then verifies when `.false`.
- **`fill <target> = "value", <target2> = "value2"`** — assigns up to 32 fields in order, using `press` (only when state differs) for toggles (`AXCheckBox`, `AXSwitch`, `AXRadioButton`) and `set` (with `select` fallback for popups) for value controls, then verifies readback. Supports `{var}` tainted sinks with file-panel traversal checks.
- **`scan <target> [limit N] -> {var}`** — read-only enumeration of up to `N` rows/items (default 50, max 500) written as compact JSON `{"complete":bool,"reason":str?,"total":int,"items":[...]}` into a **tainted** variable `{var}`. `complete` is `false` whenever the snapshot is unanswered/truncated, the container reports hidden virtualized rows, or `limit` was reached.
- **`adjust <target> to <number> [tolerance <eps>] [max <N>]`** — bounded local feedback loop (defaults: `tolerance 1`, `max 12`, cap `40`) that tries direct `set` first, then proportional/bisection updates with range and stall guards.
