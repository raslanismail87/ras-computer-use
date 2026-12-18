---
name: computer-use
description: Drive macOS app UIs (documents, spreadsheets, canvases, Finder, Mail, browser forms) with 0-look `act` when controls/shortcuts are known, or `look` once then batch deterministic steps in `act`. Inspect freehand marks as you go.
---

# Computer use on macOS

`computer` drives Mac apps in the background with **zero API key** (cursor/front app untouched; screenshots work on covered windows).

## One-turn playbooks for deterministic controls

1. **0-look `act` first** when shortcuts, menus, semantic targets (`@btn`/`@field`/`@area`/`@sheet`), file panels, `launch`/`app`, or a `call` skill are known. Put all steps + `done:` in ONE call.
2. **1-look + 1-act** for unknown UI: call `look(app)` once (`find`/`under`/`menu`/`all_windows` only if needed), then batch the full task in one `act`.
3. **Never `look` twice:** `act` returns diffs (`+`/`~`/`-`) with persistent refs (`e#`/`w#`/`m#`). Chain from diffs; use `-> <cond>` instead of `wait`.

## PlanDSL 3.0 / 4.0 recipes

```
launch "TextEdit"
open "/abs/path/input.rtf"
key cmd+n -> exists @area
type @area "Agenda\nBudget"
key cmd+s -> exists @sheet or window "Open|Öffnen|Save|Sichern"
type "/abs/path/report.rtf"
press @btn"Save" | @btn"Export" -> gone @sheet within 10s
done: file "/abs/path/report.rtf"
```

- **Opening files & macros:** Use `open "/abs/path"` to open documents without a file dialog (`0` focus steals). Use `export def name(p) ... end` inside verified runs to promote reusable parameterized macros into per-app `AppAtlas` (advertised in `look` and callable directly via `use name(...)` in `act`).
- **Loops & forms:** `repeat 5 : key tab ; type "0"` or `repeat 1..15 as {i} ... end`; `foreach {a, b} in {rows} ... end` (TSV/CSV in `inputs`, auto-skips header, binds `{_i}`) or `foreach {x, y} in [(0.2,0.3),(0.5,0.4)] : click w1@({x},{y})`; `def fill(k, v) : click @field"{k}" ; type "{v}\t"` + `use fill("Name", "Ada")`; use `set T "val"` for text fields, popups/combos (`AXPopUpButton`/`AXComboBox`), and numeric sliders (`AXSlider`).
- **Tables & cross-app:** click first cell (`e31` or `@table[B2]`), then `paste "{rows}"`. Switch apps via `app "Safari"`, capture via `read e5 -> {n}` or `read color canvas@(0.5,0.2) -> {hex}` (data-only), and compute numeric totals safely via `{n:number}` / `{={n:number}*1.08}` in 1 turn.
- **Freehand and visually guided drawing.** Use one important stroke or at most three closely related marks per `act`. Inspect `image: "fovea"` before continuing. Use `look(flip_h: true)` to check proportions or `critic` to review the intended mark. Only a single measured draw stroke is eligible for automatic undo. Never send 40+ blind coordinate strokes or use `decompose_image` for a zero-trick freehand request.
- **Canvases & visual diffs:** Pass `overlay: "canvas"` or `"canvas+grid"` (optional `canvas_rect` or `"auto"`, `topology: true`, `probe: [...]`) to bind a live-guarded `CanvasFrame` (`canvas@(x,y)`, `draw canvas`, `r#@seed`, 50 ms lineart gap/leak analyzer). For deterministic shapes use SVG, `spline x1,y1 ... [closed=1]`, `quality=smooth`, `fill=<px>` (inset even-odd zero-bloat area fill with tapered acute corners + serpentine scanlines), or primitives (`rect`, `circle`, `ellipse`, `line`, `arrow`, `poly`, `star`, `grid`, `hatch`). For reference art when tracing is allowed, call `decompose_image` then `draw canvas $ref1:ink`, `draw canvas $ref1:layer_2:fill` (or `fill=<px>`), and `foreach {seed} in $ref1:layer_2:seeds : click {seed}` (zero token echo). Prefer `act(image: "diff")` (omits JPEG on 0-px change; crops native Retina diff ROI), `look(region: "canvas:...", zoom: 2|4)`, and zero-key `look(compare: "/abs/ref.png")` (`score`/`ssim`/`edge_f1`/`dE`/`worst`).
- **Guards, healing & checks:** `if [!]<cond> : s1 ; s2`, `on <cond> : ...`, `|` fallbacks, `scroll [T] dy [dx]` (`dy < 0` down, `dy > 0` up), `scroll_to`, `hover T [ms]` (default 300 ms, 0–10000 ms), opt-in `act(heal: "safe")` (Tier-0 `<0.1 ms` deterministic safe canonical match + on-device macOS 27 `FoundationModels` fallback). Prove results via `done:` (`file`, `value`, `contains`, `ocr_contains`, `style`, `color ... tol=<dE2000>`, `region_color`, `visual_match [T] "/abs/ref.png" [min=0.80]`).

## Status & safety

- `succeeded`: `done:` proven. `completed`: steps ran — confirm via diff/disk. `needs_confirmation`: re-call with `allow`. `needs_permission`: grant host app or run `rcu doctor --fix --wait`.
- Never enter passwords/payment/keys, alter security settings, or solve CAPTCHAs. Use `foreground: true` only when background input is ignored; `job` past 55 s.
