---
name: computer-use
description: Use when a task needs a macOS app's UI (documents, spreadsheets, drawing and editing apps, Finder, Mail, forms in a browser window, any app without its own tool): typing, menus, dialogs, forms, saving files, drawing on a canvas, filling tables, reading what an app shows. Hand a whole task to `do` in one call, or `look` once and run your own steps with `act`.
---

# Computer use on macOS

The `computer` MCP server drives Mac apps through accessibility, keyboard and mouse. Pointer and keyboard input reach an app's window while it is in the background: the cursor does not move, the user's frontmost app stays in front and keeps keyboard focus. Screenshots (`look` with `image: true`, `ask`) also work on windows that are covered or in the background. Input that shows no visible effect stays in the background: it is not sent again, and the app is not brought to the front for it. Only these are sent once more as real input (the app comes to the front and the pointer moves), and only after the app stayed silent for 2 s and shows no change: a step whose expectation failed; typed or pasted text that its readable field did not show after the first key; and, in `do`, a double or right click with no visible effect. When that repeat proves its effect, the rest of the call sends that kind of input the same way. Pass `foreground: true` for an app that ignores background input.

## Which tool

- `do`: you describe the task and the server works out the steps. It observes, plans, acts, waits and verifies in one call. Use it when the steps depend on what the app shows and you have not looked.
- `look`, then `act`: you write the steps. `look` returns the app's windows and controls as text with refs (`e12`, `w1`); `act` runs a program of steps in one call, without a planning model. Use it when you already know the steps, or when the content comes from you: a drawing, table rows, a long text. One `look` and one `act` are usually enough; `act` does not need a `look` when its targets are named by role and label (`@AXButton"Save"`) or are menu commands.
- `ask`: typed visual questions about the focused window (yes/no, choice, score). It can be wrong about fine detail such as font weight; prefer `look` for text, values and formatting.
- `job`: wait for, inspect or cancel a call that returned a job id.

## `do`

- Put the entire task into one call, with every value it needs: app, text, file names, absolute paths, options. Example: `do(app: "TextEdit", goal: "Create a new document, type 'Agenda' then a new line and 'Budget review', make only the first line bold, and save it as RTF to /tmp/agenda.rtf")`.
- Do not split a task into clicks. Several independent tasks in the same app can go into one goal as a numbered list.
- Bulk data goes in `inputs`, not in the goal text: `do(app: "Numbers", goal: "Enter {rows} into the table starting at the selected cell", inputs: {"rows": "Item\tQty\nApples\t3"})`.
- Repeated tasks with the same wording replay from memory without model calls, so phrase recurring tasks consistently.

## `act`

A program is one step per line, `<n> <act> <args> [-> <expectation>]`, with an optional last line `done: <expectation>` that names the outcome to verify. An expectation stays on its step's line, and lines starting with `#` are comments. The whole program is rejected before anything runs when a line is anything else (a step without its number, an expectation on a line of its own, prose), names an unknown act, or has an expectation that does not parse; the error names the lines by number. The `act` tool description lists every act, target and expectation.

```
1 menu "File › New"
2 type "Agenda\nBudget review"
3 select "Agenda"
4 menu "Format › Font › Bold"
done: style "Agenda" bold
```

- Targets: `e12` (a ref from the latest `look`; refs are renumbered by every `look`), `w1` (a window), `@AXButton"Save"`, `text"visible text"`, `mark"description"` (an unlabeled control, found visually), `e42@(0.3,0.6)` or `w1@(0.5,0.5)` (a point as fractions of an element or window), `(x,y)` (screen points).
- `click`, `dclick`, `rclick`, `drag`, `scroll` and `draw` take modifiers: `click e5 with shift`, `drag e3 e9 with option+cmd`. `keydown shift` … `keyup shift` holds a key across steps.
- An expectation is also what lets a step go once more as real input when the app shows no change; a step without one is sent once. The exception is typed or pasted text that its readable field did not show after the first key: it is typed once more as real input after 2 s of silence and an unchanged look. A `dclick` or `rclick` without an expectation is not resent in `act`: write `dclick e5 -> exists @AXTextField`.
- Formatting is checked on the text, not on the button that sets it: `style T "text" bold,centered,24pt` (traits: `bold`, `italic`, `underline`, `strikethrough`, `regular`, `left`, `centered`, `right`, `justified`, `<N>pt`, `font=<name>`, `!` for not).
- `time_budget_ms` (default 45000, at most 600000) and `max_steps` (default 200) bound the run. `image: true` attaches a JPEG of the app's focused window after the run.
- A program too large to inline goes into a text file passed as `program_file` (a regular file you own).

### Drawing

1. Select the tool, colour and size through the app's own controls (`press`, `click`, `set`, `menu`), as a person would.
2. Draw with one `draw` step on the canvas element, or on the window when the canvas has no element of its own: `draw T "<data>"`.

The data is SVG path data (`M L H V C S Q T A Z`, absolute and relative; each subpath is one stroke) or a point list `"x,y x,y …; x,y …"` (`;` starts a new stroke, an optional third number per point is pen pressure 0–1). Coordinates live in a box, by default `0 0 100 100`, that is mapped into the target's frame keeping proportions and centred. Options: `box=minx,miny,width,height` (the box your coordinates use), `fit=stretch` (fill the whole frame), `pressure=taper` or `pressure=<0..1>` (draw as a pen), `speed=<points per second>` (default 2400).

```
1 press @AXButton"Brush"
2 draw e7 "M 20 80 C 20 20 80 20 80 80 Z M 40 55 L 60 55" pressure=taper
```

All strokes of one `draw` go out as a single input batch, so put a whole figure into one step; start a new `draw` step when the tool or colour changes. Look at the result with `look(image: true)`.

### Tables

Select the first cell, then paste the rows. Columns are separated by tabs, rows by line breaks; one `paste` fills the whole block from the selected cell, and the pasteboard is put back afterwards.

```
1 click e31
2 paste "{rows}"
done: contains @AXTable "Pears"
```

with `inputs: {"rows": "Item\tQty\nApples\t3\nPears\t5"}`. For a few cells, `type "Apples\t3\nPears\t5\n"` also works: `\t` and `\n` inside typed text are the real Tab and Return keys (next cell; commit and next row).

### Inputs

`inputs` is an object of named string values, available to a program (and to a `do` goal) as `{name}`. Names are letters, digits and `_`. Put tables, long texts and path data there instead of copying them into the program. An input wins over a `param` line of the same name. A number passed as an input can be computed with: `"{=n*2}"`. A value arrives as given; one that itself holds `{=…}` arithmetic or another input's `{name}` is refused, because the plan language would compute or fill it in.

## Reading the result

- `succeeded`: the outcome was verified (`verification: verified`): files the goal saves were written by this call, values and text styles were read back. When the only evidence was a window or field that opened, or text the run typed itself, a look at the screen confirmed the goal's result.
- `succeeded` with `verification: answer_shown`: a question was answered from what the app shows; the steps were checked, the answer was not. Judge whether it answers the question before relying on it.
- `needs_help` with "step N failed: …" (`act`): the program stopped at the first step whose expectation did not hold; later steps did not run.
- `needs_help` with "stopped before step N": the plan wanted to open a document you did not name (from a recent-documents menu or an Open panel). Name the document in the goal, or open it yourself with `act`.
- `completed` (only `act`): every step ran and its own checks held, but the program named no outcome (no `done:` line), so none was checked. Add a `done:` line, or check with `look`, when the outcome matters.
- `needs_help` with `verification: unverified`: every step ran, but nothing proved the outcome; the result names what is unproven. Check it yourself (`look`, or read the file) before telling the user it is done.
- `needs_confirmation`: an irreversible or persistent step (delete, overwrite, send, purchase, discard, quit, System Settings, or an app's own preferences as `settings`) is waiting. Ask the user. Re-call with `allow: ["overwrite"]` (the named class) only after they approve. Replacing a file the same run created is not asked about.
- `needs_help` or `failed` otherwise: the result lists the steps, the reason and the current state, with a picture of the app's focused window (left out when the run used up its time and the picture could not be taken before the call had to be answered; `look(image: true)` gets it). Fix the goal or program (clearer values, a precondition) and retry once, or tell the user.
- A `cancelled:` line means the call stopped acting (cancelled or out of time); steps listed before it may already have taken effect.
- A summary that names steps which "showed no effect in the background and were not sent again" means nothing proved those inputs arrived: check with `look`, then give the steps expectations or call again with `foreground: true`.

Results without a picture also carry the same facts as structured content (`status`, `summary`, `verification`, `steps`, `timing`).

A call is answered when its run ends, which is at most a few seconds after its time budget. A call that is still working about 55 s after it arrived (a longer budget, or a wait for another call) returns a job id instead. Call `job(job_id: ...)` to wait for it; do not start the task again. A finished job returns the same result the call would have returned, with the job state in its first line. A result that was read is kept only until a few later ones have been read.

## Safety

- Never ask it to enter passwords, payment details or API keys, to change security settings, or to solve CAPTCHAs. It refuses to type into secure fields and does not drive Keychain, password managers or terminals.
- Irreversible actions always stop for confirmation unless the user explicitly allowed that class for this call.
- `paste` goes through the pasteboard for a moment and then restores what was there.

## When something is off

- "permission missing": the host app (Claude, Terminal, Codex) needs Accessibility and Screen Recording in System Settings › Privacy & Security. The user grants these; you cannot.
- "planner unavailable": no model key is configured. The user runs `rcu setup --from <path to .env>` once. `look` and `act` programs without `mark` or `check` work without a key.
- An app is named as the system shows it (its name in the user's language also works), by bundle id or by pid. An app outside the Applications folders is found by the name of its bundle (`Simulator`), as `open -a` finds it.
- A summary saying the app "did not take background …" means the call switched that input to real input; pass `foreground: true` next time.
- Diagnostics: the user can run `rcu doctor` in a terminal.
