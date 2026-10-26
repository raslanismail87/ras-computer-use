**What this changes**

<!-- The behaviour fixed or added, and why. -->

**Checks**

- [ ] `swift build -c release` without warnings
- [ ] `swift test` and `(cd Packages/RCUPaint && swift test)` pass
- [ ] A regression test covers the fix (Swift Testing)
- [ ] No app-specific code paths in `RCUCore` / `RCUCanvas`; no fixed sleeps
- [ ] Docs updated (`README.md`, `docs/`, `AGENTS.md`) if behaviour or a contract changed
- [ ] No build products, logs, run outputs, personal paths or keys committed
