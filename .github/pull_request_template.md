**What this changes**

<!-- The behaviour fixed or added, and why. -->

**Checks**

- [ ] `swift build -c release` without warnings
- [ ] `swift test` passes
- [ ] A regression test covers the fix (Swift Testing)
- [ ] No app-specific code paths or scripted routines in `RCUCore`; no fixed sleeps
- [ ] Docs updated (`README.md`, `docs/`, `AGENTS.md`) if behaviour or a contract changed
- [ ] No build products, logs, run outputs, personal paths or keys committed
