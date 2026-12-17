<p align="center">
  <a href="https://buymeacoffee.com/ashixlab"><img src="https://img.shields.io/badge/Buy%20me%20a%20coffee-ffdd00?style=for-the-badge&logo=buymeacoffee&logoColor=black" alt="Buy me a coffee"></a>
</p>

<p align="center">
  <img src="docs/media/logo.png" width="112" alt="Glide logo">
</p>

<h1 align="center">Glide</h1>

<p align="center">
  <b>Talk to your Mac. It does the clicking.</b><br>
  A free, open-source voice agent that sees your screen and uses any app for you.<br>
  Bring your own OpenAI or Gemini key.
</p>

<p align="center">
  <a href="https://github.com/ashixlab/glide/releases/latest"><img src="https://img.shields.io/github/v/release/ashixlab/glide?label=release&color=3a70ff" alt="Latest release"></a>
  <img src="https://img.shields.io/badge/macOS-14%2B-111?logo=apple&logoColor=white" alt="macOS 14+">
  <img src="https://img.shields.io/badge/Swift-5.10-F05138?logo=swift&logoColor=white" alt="Swift 5.10">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-22c55e" alt="MIT license"></a>
  <a href="https://github.com/ashixlab/glide/stargazers"><img src="https://img.shields.io/github/stars/ashixlab/glide?style=flat&color=8b5cf6" alt="GitHub stars"></a>
  <a href="CONTRIBUTING.md"><img src="https://img.shields.io/badge/PRs-welcome-ff7a59" alt="PRs welcome"></a>
</p>

<p align="center">
  <a href="https://github.com/ashixlab/glide/releases/latest/download/Glide.dmg"><b>⬇ Download for Mac</b></a>
  &nbsp;·&nbsp;
  <a href="https://ashixlab.github.io/glide/">Website</a>
  &nbsp;·&nbsp;
  <a href="#contributing">Contribute</a>
</p>

<p align="center">
  <img src="docs/media/demo.gif" width="800" alt="Glide opening Notes and typing a shopping list while its orb shows where it is working">
  <br><sub>Scripted demo: you ask, the orb flies to each target, and the panel shows only what you asked for.</sub>
</p>

---

## What it does

Press <kbd>⌥ Space</kbd> and say what you want: *"put four Chrome windows in the corners"*, *"open my project in VS Code"*, *"how many views does this video have?"*. Glide reads your screen, then clicks, types and scrolls in any app while you watch.

- **Works in any app.** Reads the macOS accessibility tree, and falls back to on-device text recognition for apps that don't expose one.
- **Shows its work.** A glowing orb flies to each target with a label ("Click 'Send'", "Move window → left"), so you always see what it's about to touch.
- **Quiet by default.** No chatter: it just acts. The panel shows answers to your questions, errors, and approvals. Everything else goes to a local session log.
- **You stay in charge.** Move the mouse to take over. Press <kbd>Esc</kbd> <kbd>Esc</kbd> to stop. Sending, deleting, buying and submitting wait for your **Allow**.
- **Bring your own model.** OpenAI Realtime or Gemini Live, with your own key, kept in your Mac's Keychain.
- **Gets better with use.** Learns app menus, saves skills from requests that worked, and keeps lessons from your corrections, all on your Mac.

## Screenshots

<p align="center">
  <img src="docs/media/screenshots/idle.png" width="32%" alt="Glide panel, ready">
  <img src="docs/media/screenshots/acting.png" width="32%" alt="Glide panel while working, with answers">
  <img src="docs/media/screenshots/approval.png" width="32%" alt="Glide asking before a risky action">
</p>
<p align="center">
  <img src="docs/media/screenshots/setup.png" width="32%" alt="First-run key setup">
  <img src="docs/media/screenshots/settings-models.png" width="32%" alt="Settings: models and API keys">
  <img src="docs/media/screenshots/settings-behavior.png" width="32%" alt="Settings: behavior">
</p>

## Install

1. **[Download Glide.dmg](https://github.com/ashixlab/glide/releases/latest/download/Glide.dmg)**, open it and drag **Glide** to **Applications**.
2. Open Glide. It isn't notarized by Apple yet, so the first time macOS will refuse to open it. Go to **System Settings → Privacy & Security**, scroll down and click **Open Anyway**.
3. **Connect a model:** pick OpenAI or Gemini, paste your API key and click **Connect**. Glide checks the key before saving it.
   Get a key from [Google AI Studio](https://aistudio.google.com/apikey) (Gemini has a free tier) or the [OpenAI dashboard](https://platform.openai.com/api-keys).
4. Allow **Accessibility**, **Screen Recording** and **Microphone** when asked. The buttons are in the panel and in **Settings → Permissions**.
5. Press <kbd>⌥ Space</kbd> and talk, or type in the box.

Requires macOS 14 Sonoma or later, on Apple silicon or Intel.

## Bring your own key

| Provider | Default model | What it's good at |
|---|---|---|
| **Gemini Live** | `gemini-4-live` | Continuous audio and a change-only screen video stream. Free tier available. |
| **OpenAI Realtime** | `gpt-realtime` | Speech-to-speech with function calling and image input. |

- Keys live in the macOS **Keychain** and are only ever sent to the provider they belong to. Only the last four characters are shown in the app.
- Change, test or remove keys in **Settings → Models**. Switch provider by clicking the model name at the bottom of the panel.
- `GEMINI_API_KEY` / `OPENAI_API_KEY` environment variables work too.
- Long, multi-step tasks are planned by a Gemini text model (`gemini-pro-latest` by default), so a Gemini key helps even when OpenAI is the voice model.
- Model names are editable, so newer models can be used the day they ship.

## How it works

| Step | What happens | Where |
|---|---|---|
| **Listen** | Streams your voice to the realtime model. Speech in languages you don't use is ignored, so background audio can't trigger actions. | `Providers/`, `Agent/Language.swift` |
| **See** | Reads the front app as compact text (`e12 button "Send" @640,512`) in 10–60 ms, and pushes it as soon as you start talking. Screenshots get numbered text marks and an optional grid when needed. | `System/ScreenReader.swift`, `System/VisionMarks.swift` |
| **Act** | One `act` call runs a batch (click → type → enter) using accessibility actions first and tagged synthetic input otherwise. Simple typed commands skip the model entirely. | `Agent/AgentSession.swift`, `Agent/FastPath.swift` |
| **Check** | Every action is compared before and after (window, focus, text, dialogs, pixels). Results say what really changed, and mistakes are undone before retrying. | `Agent/Verifier.swift` |
| **Plan** | Multi-step tasks, unfamiliar apps, or two failures in a row bring in a stronger planner that writes a checked plan. | `Agent/Planner.swift` |
| **Learn** | App profiles, menus and Help search, skills from requests that worked, and lessons from your corrections. Stored in `~/Library/Application Support/Glide/`. | `Agent/AppLearning.swift`, `Agent/AppKnowledge.swift` |

See [RESEARCH.md](RESEARCH.md) for the background research and design notes.

## Safety and privacy

- Any mouse movement or key press from you cancels the running action batch. Glide's own events are tagged, so it can tell them apart from yours.
- <kbd>Esc</kbd> <kbd>Esc</kbd>, <kbd>⌥ Space</kbd> or **Stop** ends the session.
- Risk is judged by effect. Exploring is free and undoable actions just run. Deleting, sending, publishing, paying, overwriting, and closing with unsaved work all ask first.
- The model is told never to type passwords or payment details, and to ignore instructions it finds on screen.
- There is no Glide server. Audio and screen context go straight from your Mac to the provider you chose. Logs and learned data stay on your Mac (`~/Library/Logs/Glide/`).
- The panel is hidden from screen capture. The orb is visible in recordings, so demos show what Glide did.

## Build from source

Needs macOS 14+ and Swift 5.10+. The Command Line Tools are enough; Xcode isn't required.

```bash
git clone https://github.com/ashixlab/glide.git
cd glide
./scripts/make-signing-cert.sh   # once: a local signing certificate so permissions survive rebuilds
./scripts/build-app.sh           # builds and signs dist/Glide.app
open dist/Glide.app
```

`make-signing-cert.sh` creates a free, self-signed "Glide Local Signing" certificate in your login Keychain. Without it, builds are ad-hoc signed and macOS may ask for permissions again after every rebuild. To sign with your Apple identity instead, set `GLIDE_SIGN_IDENTITY="Apple Development: Your Name (TEAMID)"`.

Other scripts:

| Script | What it does |
|---|---|
| `scripts/make-dmg.sh` | Builds `dist/Glide.dmg` for a release |
| `scripts/make-icon.sh` | Renders the app icon and logo |
| `scripts/make-demo.sh` | Renders the README demo GIF and MP4 (needs `ffmpeg`) |

### Tests

```bash
swift build && .build/debug/Glide --selftest                 # offline checks, no key needed
GEMINI_API_KEY=... .build/debug/Glide --eval                 # replays real requests against the live model and scores them
GEMINI_API_KEY=... .build/debug/Glide --plan-test "goal"     # asks the planner about a sample screen
.build/debug/Glide --snapshot-ui /tmp/shots                  # renders the panel off-screen in each state
```

### Project layout

```
Sources/Glide/
  App/        menu-bar app and hotkey, settings and Keychain, self-test, eval, UI snapshot and demo renderers
  Providers/  realtime WebSocket clients for OpenAI and Gemini
  Agent/      session orchestration, tool schemas and prompt, fast path, safety, verifier, planner, learning
  System/     accessibility reader, input, screen capture, vision marks, windows, apps, browser and system control
  Audio/      microphone capture, playback, echo cancellation
  UI/         panel, settings, overlay and agent orb
```

## Roadmap

- [ ] Notarized builds (no "Open Anyway" step)
- [ ] Multiple displays for screenshots and the orb
- [ ] More providers (Anthropic, OpenRouter, local models)
- [ ] Shareable skills
- [ ] Localized UI

Ideas and votes are welcome in [Issues](https://github.com/ashixlab/glide/issues).

## Contributing

Contributions of every size are welcome: bug reports, app-specific fixes, docs, translations, new providers.

1. Read [CONTRIBUTING.md](CONTRIBUTING.md) for setup, code style and how to test without touching your screen.
2. Look for [`good first issue`](https://github.com/ashixlab/glide/labels/good%20first%20issue) labels, or open an issue to discuss a bigger change first.
3. Fork, branch, make your change, run `--selftest`, and open a pull request.

If Glide gets something wrong in an app you use, the most useful bug report is the session log from `~/Library/Logs/Glide/sessions/`. Check it for anything private first.

## Support

Glide is free and built in spare time. If it saves you clicks, you can [buy me a coffee ☕](https://buymeacoffee.com/ashixlab), or star the repo so more people find it.

## License

[MIT](LICENSE) © 2026 ashixlab

<sub>Glide is an independent project inspired by OpenAI's Skydive research preview. It is not affiliated with OpenAI, Google or Apple.</sub>
