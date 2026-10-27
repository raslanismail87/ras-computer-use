# Architecture

One Swift binary, `rcu`, serves as both the MCP stdio server (`rcu mcp`, launched by the host through
`plugin/ras-computer-use/bin/rcu-mcp`) and a CLI. The code is split so that the task engine has no platform dependencies
and can be tested with fakes.

## Modules

| Module | Role | May import |
|---|---|---|
| `Sources/RCUCore` | Platform-free types and the task engine: plan language, resolver, waits, safety gate, goal contracts, skills, jobs. | Foundation only |
| `Sources/RCUMac` | The macOS implementation of `DesktopIO`: accessibility snapshots and actions, AX notifications, capture (ScreenCaptureKit), OCR (Vision), input events, background delivery, menus, apps. | RCUCore, Apple frameworks |
| `Sources/RCUModels` | OpenRouter clients: the Mercury planner, the Luna judge, routing to the direct Inception fallback, secrets, telemetry. | RCUCore, Foundation, CoreGraphics/ImageIO (image encoding, mark overlays) |
| `Sources/RCUServer` | MCP JSON-RPC over stdio, tool catalogue and argument validation, job semantics. | RCUCore |
| `Sources/rcu` | CLI wiring; the only place that combines the concrete implementations. Also the developer checks. | everything |

The engine reaches the outside world only through three protocols:

- `DesktopIO`: observe, act, capture, wait;
- `Planner`: goal + observation → plan;
- `Judge`: typed visual questions.

## A `do` call

1. **Contract.** `GoalContract` reads the goal before any planning. It records which files must be written, which quoted
   texts must appear in text outputs, raster sizes, the caller's success criterion, and whether the goal is a question to
   answer.
2. **Skill lookup.** `SkillMemory` matches the goal against learned templates. Before matching, it canonicalizes quotes,
   spacing and a leading app phrase. A match replays its steps without any model call. Each replayed step is guarded: a
   recorded element that is gone fails the step, and the engine plans afresh.
3. **Observe.** `AXSnapshotter` walks the app's accessibility tree, typically in about 20 ms for a few hundred elements.
   `MenuIndexer` lists the menu commands. `ObservationRenderer` turns both into compact text with element refs (`e12`),
   within a token budget.
4. **Plan.** The planner writes steps only for what the observation shows (and the standard macOS panels). Where a step
   opens something it has not seen, the program ends with `next:` and the rest is planned in a later round, from the
   screen that step produced. `MercuryPlanner` asks for three drafts in parallel. If no draft has arrived by 3.5 s, it starts a hedge
   request; when the direct Inception route is configured, it joins at that first hedge. `PlanScore.select` first *admits*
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
   (Luna) only for visual facts. A run without proof ends `needs_help` with `verification: unverified`.
9. **Look again, replan or learn.** A program that ended with `next:`, or a step the app reacted to differently than
   expected, leads to a new round planned from the current screen: progress, not failure. A failed step leads to a
   replan from the new state, within a budget that grows only while each replan starts from new progress. Rounds and
   replans that leave the screen as an earlier plan saw it count as being stuck. A verified run is stored as a skill
   that holds the steps of every round.

## Execution contracts

Every UI-driving tool call runs as one `OperationContext` under the process-wide `DesktopLease`. Cancellation, an expired
budget or SIGINT/SIGTERM revokes the operation's signal:

- queued input batches never start, and a drag stops within one event;
- after revocation, only key and button releases are sent;
- menus left open are reported, never closed with more input;
- the lease passes to the next call only after the cancelled operation's mutations have stopped.

[AGENTS.md](../AGENTS.md) lists the full set of contracts and the macOS behaviours they guard against.

## Models

| Purpose | Model | Route |
|---|---|---|
| Planning, short answers | `inception/mercury-2.5` (diffusion LLM, text only) | OpenRouter; optional direct Inception fallback (`mercury-2.5`) |
| Visual questions, grounding unlabeled controls | `openai/gpt-6-luna-decisions` (typed choice / yes-no / score over text and images) | OpenRouter |

When OpenRouter rejects the key (HTTP 401/402/403), it is not asked again for 60 s. During that time Mercury goes straight
to the direct fallback, and Luna fails at once. Rate limits (HTTP 429) are waited out as `Retry-After` asks when that fits
the call's deadline. When the visual judge is unavailable, plans that need it (`mark`, `check`) are not admitted.
