# Contributing

Bug reports and focused pull requests are welcome. Development requires macOS 15.2 or later and Xcode 26 / Swift 6.2.

## Build and check

```bash
swift build -c release
swift test
make plugin
claude plugin validate plugin/ras-computer-use
claude plugin validate .
```

Unit tests use synthetic data and require no API keys or macOS automation permissions. To try the CLI with a live app,
configure permissions and a key as described in [README.md](README.md).

## Guidelines

- Keep the engine general-purpose. Do not add app-specific routines or workflows.
- Preserve the module boundaries and execution contracts in [AGENTS.md](AGENTS.md) and
  [docs/architecture.md](docs/architecture.md).
- Use Swift 6 concurrency and Swift Testing. Prefer small regression cases with synthetic data.
- Use bounded, event-driven waits in the engine. Keep MCP stdout exclusively for JSON-RPC.
- Resolve credentials through `RCUModels.Secrets`; never print or log them.
- Keep changes focused and update documentation when behavior changes.
- Do not commit build products, captured app content, logs, credentials, or personal paths.

## Reporting problems

Include the macOS version, app and version, goal, host, and relevant result. Remove private app content from reports.
For vulnerabilities, follow [SECURITY.md](SECURITY.md).
