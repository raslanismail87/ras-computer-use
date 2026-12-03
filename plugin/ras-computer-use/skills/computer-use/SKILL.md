---
name: computer-use
description: Use when a task needs a macOS app's UI (documents, spreadsheets, drawing and editing apps, Finder, Mail, forms in a browser window, any app without its own tool): typing, menus, dialogs, forms, saving files, drawing on a canvas, filling tables, reading what an app shows. `look` at the app once, then drive it with `act`: several steps per call, each result reports what changed.
---

# Computer use on macOS

The `computer` MCP server drives Mac apps through accessibility, keyboard and mouse. You decide what to do; the server carries it out and tells you what happened. Pointer and keyboard input reach an app's window while it is in the background: the cursor does not move, the user's frontmost app stays in front and keeps keyboard focus. Screenshots (`look` or `act` with `image: true`) also work on windows that are covered or in the background.

## The loop

1. `look(app)` once. It returns the app's windows and controls as text, one line per control: `e12 AXButton "Save" @x,y w×h [press]`. Windows are `w1`, `w2`. The window in use, dialogs and panels are listed with their controls; the app's other documents by their titles (`all_windows: true` lists those too).
2. `act(app, program)` with every step you can foresee. The result lists each step's outcome and then **what changed in the app since your last observation**:

```
status: completed: all 2 step(s) ran and their checks held; the program names no outcome that proves a result
  1. menu "Ablage › Neu" → ok [background] 41 ms
  2. type "Agenda\nBudget review" → ok [accessibility] 9 ms
time: 310 ms
changes since your last observation of TextEdit:
+ window w3 "Ohne Titel" focused main @200,120 600×400 (new)
  e41 AXTextArea value="Agenda Budget review" @200,150 600×370 [focused]
~ window w1 "notes.txt" (no longer focused)
```

3. Act again straight from that result. Do not `look` between calls: `~` lines are elements that read differently now (with what they showed before), `+` lines are new, written as `look` writes them under unmarked lines that say where they are (a table's new rows under the table), `-` lines are gone. A new window or dialog is shown whole, and so is a window of which too much changed to list. Changes in another window follow an `in window w2 "…":` line. `no change in what the app shows` means exactly that: your step did nothing visible. Where the app draws its own content (a window `look` flags as a canvas drawn by the app, an element marked `[canvas]`), the result says that content was not compared: look at it with `image: true`.

In a crowded window, `look(app, find: "Rows")` returns only the lines that show that text (a label, a value, a role), each under the lines that say where it is, and the menu commands that show it. It costs no model call and gives you the refs.

Refs keep naming the same element for the whole session, so a ref from the first `look` still works ten calls later, as long as the element exists. A ref whose element is gone, or is no longer what you were shown, fails the step instead of acting on something else. `(replaces e35)` on a `~` line means the app rebuilt that control: use the new ref.

Put several steps into one call whenever the later steps do not depend on something you have to read first. A run stops at the first step that fails, and the result shows the app as it is then, so nothing is lost by trying a longer program. One step per call is the slow way to work.

Steps pace themselves: a key or text waits until the app has reacted to the input before it (the sheet a shortcut opens has the keyboard before the next key goes out), and a Save, Close or Print command goes out a quarter of a second after the step before it, as a person's would. Do not pad a program with `wait` lines. Where a step needs something the step before it opens, say so with an expectation; `wait <ms>` is for what the app does in its own time and no expectation can name.

## Writing steps

One step per line, `<act> <args> [-> <expectation>]`; a number in front is optional. Lines starting with `#` are comments. The `act` tool description lists every act, target and expectation.

```
menu "Format › Schrift › Fett"
click e12
type "Hello"
key cmd+s -> exists @AXSheet
type "/Users/me/Desktop/report.rtf"
press @AXButton"Save" -> gone @AXSheet within 10s
done: file "/Users/me/Desktop/report.rtf"
```

- **Targets.** A ref (`e12`, `w1`) when you have seen the element; `@AXButton"Save"` (role and label, the label is a regex or the literal text) when you have not, for example a button of a dialog your own step opens; `text"visible text"` for text drawn without an element; `e42@(0.3,0.6)` or `w1@(0.5,0.5)` for a point inside an element or window (fractions of its frame); `(x,y)` for screen points.
- **Menus.** `menu "File › Save As…"` uses the names the app shows, in its language. A path that names no command fails with the closest commands the app has, so a guess costs one call at most. `look(app, find: "export")` returns the commands that show a word, `look(app, menu: true)` all of them with their shortcuts; a shortcut you know (`key cmd+s`) needs no lookup.
- **Text.** `type "text"` goes to the element that has the keyboard; `type T "text"` gives T the keyboard first. `\n` and `\t` inside the text are the Return and Tab keys. `set T "value"` replaces a field's content, chooses a pop-up's item (`set e9 "JPEG"`) and moves a slider; a field that applies its value only when the edit ends (a size or count in an inspector) wants the key too: `type T "5\n"`. `select "words"` selects that text in a text element, for formatting it. `paste "text"` inserts any amount of text at once.
- **Expectations** make a step wait: `press e7 -> window "Export"` goes on only once that window is there, and fails if it does not come (default 3 s; `within 10s` for slow things). Use one where the next step needs what this one opens: `-> exists @AXSheet` for a sheet, `-> gone w3` for a window that must close, `-> exists @AXButton"Replace"` for a control, `-> changed` for anything visible (a new window counts). A target by role or label is looked for in the window in use, its dialogs and panels; to check something in another document, name it by its ref (`contains w2 "text"`, `exists e40`).
- **`done:`** as the last line names the outcome to verify: `done: file "/path/out.rtf"`, `done: value e5 "42"`, `done: style "Agenda" bold,24pt` and `!bold` for what must not be. Formatting is read from the text, not from the button that sets it (traits: `bold`, `italic`, `underline`, `strikethrough`, `regular`, `left`, `centered`, `right`, `justified`, `<N>pt`, `font=<name>`).
- **Modifiers.** `click e5 with shift`, `drag e3 e9 with option+cmd`; `keydown shift` … `keyup shift` holds a key across steps.
- **Dialogs that may appear.** `on window "Ersetzen" : escalate "overwrite"` runs its step if that appears during the run.
- `time_budget_ms` (default 45000, at most 600000) and `max_steps` (default 200) bound the run. `observe: "full"` returns the whole observation instead of the changes; `image: true` attaches a JPEG of the focused window.

## Reading the result

- `completed`: every step ran and its own expectations held. No outcome was proven (the program has no `done:`, or one that shows only a reaction such as `changed`): read the changes to see whether the app did what you meant.
- `succeeded`: the `done:` outcome was verified (a file written by this call, a value or a text style read back).
- `needs_help: step N failed: …`: the program stopped there; later steps did not run. The changes show what the earlier steps did. Fix the step and send the rest.
- `needs_confirmation`: an irreversible or persistent step (delete, overwrite, send, purchase, discard, quit, System Settings, or an app's own preferences as `settings`) is waiting. Ask the user, then call again with `allow: ["overwrite"]` (the named class). Replacing a file the same run created is not asked about.
- A `cancelled:` line means the call stopped acting (cancelled or out of time); steps listed before it may already have taken effect.
- A step marked `ok (no effect seen yet)` was sent and nothing proved it arrived. If the changes do not show its effect, give the step an expectation (a failed expectation with no change in the app sends the step once more as real input) or call again with `foreground: true`.

Do not tell the user a task is done on `completed` alone. The changes, a `done:` check, or the file on disk are what show it.

## What text cannot show

Use `image: true` (on `look` or `act`) when the answer is in the pixels: a canvas, a colour, a layout, an app that exposes few controls. Then aim with fractions of the window or element you see (`w1@(0.42,0.31)`). For everything else the text is faster and exact.

### Saving and opening files

A save or open panel is shown without its sidebar and file list, because you do not need them: type the full path and the server enters the folder and the file name through the panel itself. `press @AXButton"Save"` presses the panel's default button whatever the app calls it (Sichern, Exportieren, Öffnen).

```
key cmd+s -> exists @AXSheet
type "/Users/me/Documents/report.rtf"
press @AXButton"Save" -> gone @AXSheet within 10s
done: file "/Users/me/Documents/report.rtf"
```

An open panel needs only the path: `type "/Users/me/Documents/report.rtf"` opens that file and closes the panel (a press of its Open button written after it is skipped).

Do not press cmd+shift+g or click through folders yourself. Typing the path brings the app to the front for a moment (a file panel takes no background keys). A format pop-up in the panel is a control like any other: set it before the `press`. When the panel asks whether to replace a file that is there, the run stops with `needs_confirmation` (`overwrite`) and leaves the question open; a call with `allow: ["overwrite"]` answers it itself, and so does one that presses the question's button. `done: file "…"` holds only for a file this call wrote.

### Drawing

1. Select the tool, colour and size through the app's own controls (`press`, `click`, `set`, `menu`), as a person would.
2. Draw with one `draw` step on the canvas element, or on the window when the canvas has no element of its own: `draw T "<data>"`.

The data is SVG path data (`M L H V C S Q T A Z`, absolute and relative; each subpath is one stroke) or a point list `"x,y x,y …; x,y …"` (`;` starts a new stroke, an optional third number per point is pen pressure 0–1). Coordinates live in a box, by default `0 0 100 100`, that is mapped into the target's frame keeping proportions and centred. Options: `box=minx,miny,width,height`, `fit=stretch`, `pressure=taper` or `pressure=<0..1>`, `speed=<points per second>` (default 2400).

```
press @AXButton"Brush"
draw e7 "M 20 80 C 20 20 80 20 80 80 Z M 40 55 L 60 55" pressure=taper
```

All strokes of one `draw` go out as a single input batch, so put a whole figure into one step; start a new `draw` step when the tool or colour changes. Look at the result with `image: true`.

### Tables

Select the first cell, then paste the rows. Columns are separated by tabs, rows by line breaks; one `paste` fills the whole block from the selected cell, and the pasteboard is put back afterwards.

```
click e31
paste "{rows}"
done: contains @AXTable "Pears"
```

with `inputs: {"rows": "Item\tQty\nApples\t3\nPears\t5"}`. `inputs` is an object of named string values, used in a program as `{name}`: put tables, long texts and path data there. A number passed as an input can be computed with: `"{=n*2}"`.

## The other tools

- `do(app, goal)` hands a whole task to a small planning model inside the server (it needs a model key). It cannot see what you see and knows nothing of the conversation: it is slower and less sure than the loop above, and `succeeded` there means its own checks held. Use it only for a short routine task whose steps you do not care about, and confirm the result with `look`.
- `ask` has a small vision model answer yes/no and choice questions about a window. You can look yourself with `image: true`.
- `job(job_id)` waits for a call that returned a job id (one still working after about 55 s). Do not start the task again.

## Safety

- Never enter passwords, payment details or API keys, change security settings, or solve CAPTCHAs. The server refuses to type into secure fields and does not drive Keychain, password managers or terminals.
- Irreversible actions always stop for confirmation unless the user explicitly allowed that class for this call.
- `paste` goes through the pasteboard for a moment and then restores what was there.

## When something is off

- "permission missing": the host app (Claude, Terminal, Codex) needs Accessibility and Screen Recording in System Settings › Privacy & Security. The user grants these; you cannot.
- "has not been looked at in this session" or "no observation … has shown you": a ref was used that this server session never showed you (a ref from before the server restarted, or one from another app). The result shows the app; use the refs it lists.
- "no element matches e12": the element is gone or is no longer what you were shown. Read the changes in the result, or `look` again.
- An app is named as the system shows it (its name in the user's language also works), by bundle id or by pid.
- An app that ignores background input: pass `foreground: true`. A drag that drops one item onto another (a file onto a folder) always needs it: the drop is the real pointer's.
- Diagnostics: the user can run `rcu doctor` in a terminal.
