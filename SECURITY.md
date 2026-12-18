# Security

## Reporting a vulnerability

Please report vulnerabilities privately through GitHub: open the repository's **Security** tab and choose **Report a
vulnerability**. Do not open a public issue for security problems. You can expect an acknowledgement within a week.

Examples of what counts:

- a way to make the plugin perform an irreversible action without `allow`;
- typing into a password field;
- driving a denied app (Keychain, password managers, terminals);
- leaking a key or screen content beyond what [Privacy](README.md#privacy) describes;
- writing outside the documented data locations.

## Security model

The plugin controls your Mac with the permissions of the app that launches it (Accessibility and Screen Recording).
Keep the following in mind:

- **Content from your apps is untrusted input.** Window text goes to the planner as context. A document or web page can
  contain text written to steer an agent. The engine treats observed text as data, and every step passes through the safety
  gate. The gate classifies the resolved control and the plan's intent, and it stops irreversible steps (delete, overwrite,
  send, purchase, discard, quit, System Settings, app settings) until the caller passes the matching `allow` class.
  Approve those classes only for the task at hand.
- **Refused targets.** Password fields are never typed into. Keychain, password managers and terminals are refused before
  launch, and they can never be allowed.
- **Keys:**
  - Key files must be regular files that you own, with no group or other access. Anything else is ignored.
  - Keys are redacted from errors and are never logged.
  - The model log records latency, tokens and cost, never content.
  - The key lookup includes the host project's `.env`. If you work in a project whose `.env` holds a different
    `OPENROUTER_API_KEY`, that key is used unless an earlier source has one (see
    [docs/configuration.md](docs/configuration.md#api-keys)).
- **Data sent off the machine:**
  - Accessibility text goes to OpenRouter for planning (Claude Haiku 5.5 by default). A Mercury planner sends it to
    Inception directly.
  - Screenshots go to OpenRouter (Nace Drex Max, or OpenAI Luna for larger requests) only for visual questions;
    `RCU_NO_REMOTE_IMAGES=1` disables that.
  - Set `RCU_PRIVACY_CEILING=local_engine` (or `local_only`) to block remote client construction, warmup probes, and
    remote Inception fallback entirely (only explicit loopback `RCU_LOCAL_BASE_URL` endpoints are permitted; note that a
    loopback URL alone does not guarantee offline privacy if a local proxy forwards traffic off-machine).
- **Learned procedures:** Skills and exported `AppAtlas` macros are content-addressed and require at least 2 matching
  verified runs before automatic replay or autonomous planner `call` (explicit `act` may invoke single-run candidates
  with live guards; any semantic, version, or dependency change resets reputation to candidate, and any rejected macro
  line drops the whole macro).
- **Local data:**
  - Learned skills (step sequences, labels, goal templates) are kept in
    `~/Library/Application Support/ras-computer-use/skills`.
  - Cross-process lock files (PID/operation/generation metadata only; no user or document content) are kept in
    `~/Library/Application Support/ras-computer-use/locks` (`0700` dir, `0600` regular files opened with `O_NOFOLLOW`).
  - The model log is kept in `~/Library/Logs/ras-computer-use`.

## Supported versions

Only the latest release is supported.
