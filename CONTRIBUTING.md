# Contributing

Use Apple silicon, macOS 15.2 or newer and Swift 6.2 or newer. The plugin is built from source.

```sh
swift build -c release
swift test
python3 -I scripts/host-bench/selftest.py
make plugin
claude plugin validate plugin/ras-computer-use
claude plugin validate .
```

`make plugin` signs an arm64 executable under a temporary name and then replaces the plugin
binary atomically. The default signature is ad hoc. Pass `APP_SIGN_ID` in your shell if needed.
Keep signing identities, secrets, generated binaries, logs, screenshots and personal paths out
of version control. Refresh any host cache before testing the installed plugin.

Read the [architecture](docs/architecture.md) and [security boundaries](SECURITY.md).
Keep Swift 6 concurrency checks enabled. Keep the platform-free engine separate from native
adapters. New behavior should generalize across toolkits and input languages. Do not teach
the engine the names, coordinates or sequences used by a demo app.

Use Swift Testing and synthetic data for unit coverage. Prefer a regression case for an
observed failure. Do not post real input from `swift test`. When changing motion, capture or
focus, run the [live checks](docs/benchmark.md) on an idle test desktop. Record the OS,
hardware, inputs, failures and independent evidence. A successful dispatch alone is insufficient.
