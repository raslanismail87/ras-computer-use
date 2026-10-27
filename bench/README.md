# Evaluation tools

Tools for measuring the plugin. They are not needed to use it. Everything they produce stays out of git (see
`.gitignore`), including logs, results and sandboxes.

| Folder or command | What it measures | Entry point |
|---|---|---|
| [`dogfood/`](dogfood/README.md) | Everyday tasks across many apps (documents, spreadsheets, files, a web app, a code editor, a drawing app), each with an independent outcome check. | `python3 -I bench/dogfood/dogfood.py` |
| [`eval/`](eval/README.md) | Planner and routing policies on declared fixtures with stubbed providers, plus a resampling of the local model log. | `swift test --filter /evaluation`, `bench/eval/*.py` |
| `rcu bench capture` | Screen and window capture latency, and JPEG encoding (p50/p95). | `rcu bench capture --app <App>` |

No task here gets help the plugin would not have in normal use: no app scripting, no edited app config files, and no
steps written for a particular app.
