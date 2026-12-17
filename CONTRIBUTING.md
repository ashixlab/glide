# Contributing to Glide

Thanks for helping. Glide is small enough that one person can read all of it, and we'd like to keep it that way: simple code, few dependencies (none outside Apple's SDKs), and a quiet, predictable agent.

## Ways to help

- **Report a bug.** Say what you asked, what Glide did, and what you expected. Attach the session log from `~/Library/Logs/Glide/sessions/` if you can, after removing anything private.
- **Fix an app.** If Glide struggles in a particular app, the fix is usually general (better reading of the screen, verification, or a prompt rule), not an app-specific special case. Open an issue first if you're unsure.
- **Docs and translations.** README fixes, clearer setup steps, translations of the UI.
- **New providers.** Add a realtime provider by implementing `RealtimeProvider` in `Sources/Glide/Providers/`.

## Set up

```bash
git clone https://github.com/ashixlab/glide.git
cd glide
./scripts/make-signing-cert.sh   # once, so macOS keeps permissions across rebuilds
./scripts/build-app.sh
open dist/Glide.app
```

You need macOS 14+ and Swift 5.10+ (Command Line Tools are enough).

## Test without touching your screen

Glide drives the real mouse and keyboard, so most checks run without it:

| Command | What it checks |
|---|---|
| `.build/debug/Glide --selftest` | Offline unit checks: fast path, schemas, safety rules, language gate, skills, pixel checks. No key needed. **Run this before every PR.** |
| `.build/debug/Glide --snapshot-ui <dir>` | Renders the real panel off-screen in every state. Attach before/after images for UI changes. |
| `GEMINI_API_KEY=… .build/debug/Glide --eval` | Replays recorded requests against the live model with fake screens and scores the first actions. |
| `GEMINI_API_KEY=… .build/debug/Glide --plan-test "goal"` | Asks the planner about a sample screen. |

If you do test live, use a throwaway window or a test user account, not your real email or chats.

## Code style

- Swift, AppKit and SwiftUI only. No third-party packages.
- Builds with Command Line Tools, so the SwiftUI `@State` macro isn't available; use `ObservableObject` classes for view state (see `PanelUIState`).
- Keep the agent general: no `if app == "X"` special cases. Teach the model through tools, verification and prompts instead.
- The panel stays quiet: only answers the user asked for, errors and approvals. Everything else goes to the session log.
- Comments explain *why*, not *what*.

## Pull requests

1. Fork and branch from `main`.
2. Keep each PR to one change, with a short description of what and why.
3. Run `--selftest`; for UI changes, include `--snapshot-ui` images.
4. Never commit API keys, logs or screenshots with personal data.

By contributing you agree that your work is released under the [MIT License](LICENSE). Please follow the [Code of Conduct](CODE_OF_CONDUCT.md).
