# Contributing

Thanks for your interest. Bug reports, app-specific failures and pull requests are welcome.

## Setup

- macOS 15.2 or later.
- Xcode 26 (Swift 6.2).
- An OpenRouter key, only if you want to run goals live. The unit tests need no key and no permissions.

```bash
swift build -c release
```

```bash
swift test
```

```bash
cd Packages/RCUPaint && swift test
```

`make plugin` builds the universal binary into `plugin/ras-computer-use/libexec/rcu`, which the hosts launch. Validate
the plugin manifests with:

```bash
claude plugin validate plugin/ras-computer-use
```

```bash
claude plugin validate .
```

### Opt-in tests

A few RCUPaint tests need a picture or document of your own. They are skipped unless you name one:

| Variable | Used by |
|---|---|
| `RCUPAINT_REFERENCE=<png>` | Reference-plan and metric tests (`swift test -c release --filter referencePlan`). |
| `RCUPAINT_KRA=<kra>` | The `.kra` reader test. |
| `RCUPAINT_SCRATCH=<dir>` | Where debug images go (default: a temporary folder). |

See [Packages/RCUPaint/README.md](Packages/RCUPaint/README.md).

### Trying goals live

Grant Accessibility and Screen Recording to your terminal (`rcu doctor` shows what is missing), then run:

```bash
.build/release/rcu do --app TextEdit "Create a new document, type Hello and save it to ~/Desktop/hello.rtf" --json
```

Progress goes to stderr, and `--json` prints the full result. The diagnostic variables in
[docs/configuration.md](docs/configuration.md#diagnostics) show more detail. `rcu dev plan --app <App> --runs 5 "<goal>"`
samples plans without acting.

## Rules

[AGENTS.md](AGENTS.md) holds the full rules and the macOS behaviours the engine relies on. Read it before you change
input, resolution or verification code. The short version:

- **Module boundaries:**
  - `RCUCore` is platform-free (Foundation only) and talks to the world through `DesktopIO`, `Planner` and `Judge`.
  - `RCUPaint` never touches the desktop.
  - Only `Sources/rcu` combines the concrete implementations.
- **App-agnostic engine:** no app-specific code paths in `RCUCore` or `RCUCanvas`. Fix the general behaviour (a toolkit
  quirk, a localisation rule) instead of special-casing an app.
- **No fixed sleeps** in engine code. Waits are event-driven (`WaitHub`) and always bounded.
- **Verification over hope:** a change that adds a way to act needs a way to verify its effect. "Something changed"
  never proves an outcome.
- **Swift 6 strict concurrency:** keep C-callback state in dedicated `@unchecked Sendable` thread classes.
- **Tests:** Swift Testing (`import Testing`). A fix comes with a regression test, using the fakes in
  `Tests/RCUCoreTests/Fakes.swift` where possible.
- **Comments only where necessary.** Explain *why*, not *what*.
- **Stdout of `rcu mcp` carries only MCP JSON-RPC.** Log to stderr.
- **Secrets:** never read, print or log key files or API keys. Keys are resolved at runtime by `RCUModels.Secrets`.

## Pull requests

1. Keep a change focused, and describe the behaviour it fixes or adds.
2. Make sure `swift build -c release` has no warnings and both test suites pass.
3. Update `README.md`, `docs/` or `AGENTS.md` when user-visible behaviour or an engine contract changes.
4. Do not commit build products (`libexec/rcu`), run outputs, logs, recorded trials, sandboxes, reference pictures you
   do not own, or personal paths. `.gitignore` covers the usual ones.

## Reporting a failing goal

Include these details:

- the macOS version;
- the app and its version;
- the exact goal;
- the `rcu do … --json` result.

Results and logs can contain text from your apps, so remove anything private before you post them. For security
problems, see [SECURITY.md](SECURITY.md) instead of opening an issue.
