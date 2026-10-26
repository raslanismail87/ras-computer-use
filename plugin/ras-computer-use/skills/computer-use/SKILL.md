---
name: computer-use
description: Use when a task needs a native macOS app's UI (TextEdit, Finder, Notes, Krita, System apps, any app without its own tool): typing, menus, dialogs, saving files, reading what an app shows, or drawing. Hand the whole task to the `do` tool in one call instead of clicking step by step.
---

# Computer use on macOS

The `computer` MCP server drives Mac apps through accessibility, keyboard and mouse, mostly in the background (the user's frontmost app stays in front). It plans and verifies internally, so one tool call usually finishes a whole task.

## Hand over whole tasks

- Put the entire task into one `do` call, with every value it needs: app, text, file names, absolute paths, options. Example: `do(app: "TextEdit", goal: "Create a new document, type 'Agenda' then a new line and 'Budget review', make only the first line bold, and save it as RTF to /Users/me/Desktop/agenda.rtf")`.
- Do not split a task into clicks or call `look` first "to see the screen": `do` observes by itself. Several independent tasks in the same app can go into one goal as a numbered list.
- Read the result's `status`:
  - `succeeded`: the outcome was verified (`verification: verified`): files the goal saves were written by this call, values and text styles were read back.
  - `succeeded` with `verification: answer_shown`: a question was answered from what the app shows; the steps were checked, the answer was not. Read the answer from the result's observation and judge whether it answers the question before relying on it.
  - `needs_help` with `verification: unverified`: every step ran, but nothing proved the outcome; the result names what is unproven. Check it yourself (`look`, or read the file) before telling the user it is done.
  - `needs_confirmation`: an irreversible or persistent step (delete, overwrite, send, purchase, discard, quit, System Settings, or an app's own preferences as `settings`) is waiting. Ask the user. Re-call with `allow: ["overwrite"]` (the named class) only after they approve.
  - `needs_help` or `failed` otherwise: the result lists the steps, the reason and the current state (often with a picture). Fix the goal (clearer values, a precondition) and retry once, or tell the user.
  - A `cancelled:` line means the call stopped acting (cancelled or out of time); steps listed before it may already have taken effect.
- A goal that draws or paints is proven only by what is shown (a visual check or a pixel colour), not by the saved file: without the visual judge such runs end `unverified` even when the file was written. Check the image yourself before relying on it.
- A call that runs longer than about 45 s returns a job id. Call `job(job_id: ...)` to wait for it; do not start the task again. A finished job returns the same result the call would have returned, with the job state (`succeeded`, `needs_help`, `needs_confirmation`, `failed`, `cancelled`) in its first line.
- Repeated tasks with the same wording replay from memory in a few seconds without model calls, so phrase recurring tasks consistently.

## Other tools

- `look`: the app's state as compact text (windows, controls, labels, values; `menu: true` adds menu commands) in milliseconds. Use `query` to get a short answer instead of the full text, and `image: true` only when you truly need pixels.
- `ask`: visual questions about the window (yes/no, choice, score) in one call. It can be wrong about fine detail such as font weight; prefer `look` for text, values and formatting.
- `act`: exact steps in the plan language when you already know them, e.g. `1 menu "File › New"`, `2 type "Hello"`, `3 key cmd+s`, `4 drag (100,200) (300,400)`. A malformed step, check or handler rejects the whole program before anything runs. Targets: `e12` (ref), `@AXButton"Save"`, `text"…"`, `mark"…"` (a visual control), `e42@(0.3,0.4)` (a point inside element e42, e.g. a blank canvas), `(x,y)`. Checks include `file "…"`, `value T "…"`, `style T "…" bold`, `color T "#RRGGBB"`, and `{=12*3}` for numbers the executor computes. Prefer `do`.
- `paint`: reproduce a reference image in Krita on named layers (a long job).

## Safety

- Never ask it to enter passwords, payment details or API keys, to change security settings, or to solve CAPTCHAs. It refuses to type into secure fields and does not drive Keychain, password managers or terminals.
- Irreversible actions always stop for confirmation unless the user explicitly allowed that class for this call.

## When something is off

- "permission missing": the host app (Claude, Terminal, Codex) needs Accessibility and Screen Recording in System Settings › Privacy & Security. The user grants these; you cannot.
- "planner unavailable": the OpenRouter key is not configured. The user runs `rcu setup --from <path to .env>` once.
- Diagnostics: the user can run `rcu doctor` in a terminal.
