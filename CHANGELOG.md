# Changelog

All notable changes are listed here. The project follows [Semantic Versioning](https://semver.org).

## Unreleased

- `do` plans in rounds, like a person at the screen: each program names only controls the screen shows and stops with
  `next:` where a step opens something unseen; the rest is planned from the new screen. A step the app reacts to
  differently than expected leads to the same look-again instead of a failed replan. Plans that guess labels of
  dialogs or menus not yet open rank lower.
- Removed the `paint` tool, the `rcu paint` commands and the Krita painting pipeline (`RCUCanvas`, `Packages/RCUPaint`).
  Drawing is an ordinary `do` goal now: it is planned from what the app shows and drawn with the mouse like any other
  task.
- Removed the short-task benchmark suite (`rcu bench suite`, `compare`, `krita`, `score`, `diff`, `offset`) and its
  trial records. `rcu bench capture` remains; the dogfood tasks are the test bed across apps.
- The planner's examples no longer use Krita; they show the same techniques in app-neutral settings.
- `rcu doctor` asks OpenRouter whether it accepts the key (a free key-info request), so a revoked, expired or exhausted
  key no longer goes unnoticed while every request fails.

## 0.1.0 — first public release

- MCP server and CLI in one Swift binary (`rcu`) for Claude Code and Codex, with these tools:

  | Tool | Purpose |
  |---|---|
  | `do` | Whole tasks: plan, act, wait and verify in one call. |
  | `look` | An app's state as compact text. |
  | `ask` | Typed visual questions. |
  | `act` | Exact plan-language steps. |
  | `paint` | Reproduce a picture in Krita. |
  | `job` | Follow long-running work. |

- Planning with Inception Mercury 2.5: three parallel drafts, admission against the goal, ranking, hedged requests, and an
  optional direct Inception fallback. Visual questions use OpenAI GPT-6 Luna Decisions. Both models run through
  OpenRouter.
- Background-first input: accessibility actions, routed keys and menu commands. A step that shows no effect is repeated as
  foreground input.
- Event-driven waits (AX notifications, frame changes) with bounded deadlines and cancellation that stops input within one
  event.
- Goal contracts: saved files must be fresh, quoted texts must appear in text outputs, raster sizes must match, criteria
  are checked as stated. Runs without proof are reported as unverified.
- Learned skills: verified runs replay without model calls, guarded by element fingerprints.
- Safety gate for irreversible actions (`allow` classes), password-field refusal and denied apps.
- Localisation-aware matching of standard UI words and Unicode spacing.
- Krita painting pipeline: offline stroke planning with quality prediction, then GUI execution with verified layers,
  colours and sizes, correction passes and resumable checkpoints.
- Benchmark tooling: the short-task suite with immutable trial records, dogfood tasks, and an evaluation set.
