# OpenAI Skydive: how it works and how to build a fast clone

Research date: 2026-12-16 (Skydive launched 2026-12-14, so everything here is two days old and may change).

---

## 1. What Skydive is

A real-time "computer use" mode in the **ChatGPT macOS app** (also in Codex desktop). You talk (or type) and the model drives your Mac (clicks, types, scrolls, switches apps) while you watch, interrupt, or correct it mid-task.

- **Model:** GPT-6.1 Terra (OpenAI's computer-use model from October 2026). The livestream reportedly described it as a "fast continuous-streaming model based on 6.1 Terra", meaning a variant tuned for streaming. That detail is secondhand.
- **Origin:** built by OpenAI's frontier-interfaces team, led by Ari Weinstein. Weinstein joined through OpenAI's October 2025 acquisition of Software Applications Inc. (the "Sky" Mac app), whose founders previously built Workflow, which became Apple Shortcuts.
- **Platforms:** macOS only. Windows is "coming soon".
- **Who gets it:** Pro (outside EEA/UK/Switzerland) and Business Premium. It is compute-heavy: Pro 500 gets about 25 h/week at Default speed and about 2.7 h/week at Fastest speed.

## 2. How it works (published facts)

### The core idea: stream, don't loop
The old computer-use loop is: **screenshot → send → model thinks → one action → screenshot again**. Every step pays a full round trip plus image prefill.

Skydive replaces that with:
1. **A live video feed of the whole desktop** (all monitors), streamed continuously, *including while actions are running*.
2. **Voice sent straight into the model as audio tokens**, with no separate speech-to-text step.
3. **One model that sees, listens, reasons and acts at the same time.** It "understands the passage of time".
4. **It starts on step one while you are still describing the task.**
5. OpenAI rebuilt its inference stack for streaming audio and images, and rebuilt the client software that connects the model to the computer.

### Client behaviour (macOS)
- Permissions: **Screen Recording + Accessibility** (no Full Disk Access).
- Actions: click, type, scroll. No pinch-zoom.
- **On-screen overlay:** draws circles, highlights and text over apps (for example "click here").
- **The user always wins:** moving the physical mouse takes control back immediately.
- Stop with an on-screen button, **double-Esc**, or the start shortcut (Control+Space).
- Adjustable cursor/typing speed (Deliberate / Balanced / Fast).
- **Pauses a few seconds for review** before risky actions such as sending messages or permanently deleting files.
- It detects when you are talking *to it* versus talking to someone else (no push-to-talk). The mechanism isn't published.

### Safety (two-tier, synchronous, runs at full speed)
- **Tier 1:** lightweight **probes on the model's internal activations** that check every token before it executes. These probes are larger than usual.
- **Tier 2:** escalation to a low-latency **reasoning monitor**.
- Raw audio and video are never stored. Flagged sessions keep a transcript, a text summary of the screen and an action log for 30 days.

### Speed numbers
| Metric | Value |
|---|---|
| Reaction time ("see new info → click") vs existing ChatGPT computer use (Terra, Fast tier) | **17× faster (Default), 26× faster (Fastest)** |
| OSWorld 2.1 average task time | **~11 min → ~2 min (>5×)**, accuracy roughly unchanged |
| Human median on the same tasks | 1.6 h per task |
| Fastest mode click rate | ~300 clicks/min *(tweet, unverified)* |
| Reaction time | faster than the human median of 273 ms *(tweet, unverified)* |
| Transport | WebRTC *(tweet, unverified)* |

**Important:** "17×" is **reaction latency**, not task time. End-to-end, the gain is about 5×. OpenAI also says the remaining bottleneck is **apps and websites loading**, not the model.

### Not published
Frame rate, resolution, codec, how frames are tokenized, the action output format, the latency budget split (model / network / client), and OSWorld accuracy percentages.

## 3. Why it's fast: the levers that matter

Ranked by how much each one is likely to contribute:

1. **No screenshot round trip.** The model already has the current screen when it decides. A frame costs a few ms to capture and send, and sending only *changed* frames keeps prefill small.
2. **A streaming model with persistent context** (KV cache stays warm across the session). There is no re-prefill of the whole history each step. This is the main lever, and the hardest one to copy without your own model.
3. **Acting while still decoding:** an action runs the moment its tokens are complete, not after the full response.
4. **Starting before the user finishes speaking** (audio tokens go in directly, with no STT → LLM hop).
5. **A native client:** low-latency capture (ScreenCaptureKit), direct CGEvent input, fast cursor movement.
6. **Safety checks that run inline** (activation probes) instead of a second LLM call per action.

## 4. Existing open-source attempts (useful references)

| Project | Approach | Measured speed | Takeaway |
|---|---|---|---|
| [wr-web/openskydive](https://github.com/wr-web/openskydive) | Python + Electron HUD; 1–30 fps JPEG over WebSocket; tile-diff gate; local Qwen2.5-Omni-3B LoRA on vLLM; compact action DSL; executes actions while streaming | **p50 ~220 ms per action** (virtual desktop, RTX 5060 Ti); 3-step task 0.8–1 s; but accuracy on real video is only 6% | The client-side tricks are good. A small local model isn't accurate enough yet. Windows-first. |
| [omerfeyzioglu/agentp-macos](https://github.com/omerfeyzioglu/agentp-macos) | macOS **Accessibility tree as text**, no screenshots; big model plans once, small fast model picks each step | **median 0.64 s/step**, 86% step accuracy | The AX tree beats pixels for both speed and accuracy on native apps. |
| [kadaliao/axline](https://github.com/kadaliao/open-computer-use) (formerly open-computer-use) | Swift AX helper + TS/Bun; element refs (`e112 CheckBox "Bold"`); returns only *diffs* after each action; caches and replays successful tasks | press in a few ms, read window in tens of ms; **2× faster and 8× fewer tokens** than Vercel agent-desktop | Diff-only observations plus action caching save a lot. |
| sambuild04/screen-voice-agent | OpenAI Realtime API voice + AX tree + vision fallback | n/a | Closest existing "voice + AX" design. |
| Vercel Labs agent-desktop | Cross-platform AX-tree CLI | n/a | A tool layer, not an agent. |

## 5. Proposed architecture for our clone

We can't train GPT-6.1 Terra, so we win speed differently: **give the model less to look at, ask it to decide less often, and run more things in parallel.**

```
┌──────────────── macOS native app (Swift) ────────────────┐
│  Voice in (mic, VAD)  ─┐                                  │
│  ScreenCaptureKit ─► frame diff gate ─┐                   │
│  AXUIElement tree ─► compact text + refs, diff-only ─┐    │
│                                                      ▼    │
│            Session gateway (persistent WebSocket/WebRTC) ─┼──► Realtime multimodal model
│                                                      ▲    │   (audio+image+text in,
│  Action executor ◄─ streaming action parser ◄────────┘    │    streamed tool calls out)
│   • AXPress / AXSetValue (no pixels needed)               │
│   • CGEvent mouse/keyboard fallback                       │
│   • L0 fast path: open app, shortcuts, scroll (<50 ms)    │
│  Overlay window (highlights, cursor trail, stop button)   │
│  Guardrails: user-input override, double-Esc, confirm     │
│   before send/delete/pay, local rule-based risk check     │
└───────────────────────────────────────────────────────────┘
```

### Key design decisions
1. **Native Swift client, not Electron/Python.** ScreenCaptureKit gives low-latency capture, AXUIElement gives the tree, CGEvent handles input, and an NSPanel provides the overlay. This removes tens to hundreds of ms per step compared with Python `screencapture`.
2. **AX tree first, pixels second.** Most Mac apps expose an accessibility tree. Sending around 1–3k tokens of `ref role "label"` text is faster and more accurate than a screenshot. Screen frames go only to apps with poor AX trees (canvas, games, some Electron apps), and then **only when the screen changed**.
3. **A realtime model with a persistent session** (audio in directly, tool calls streamed out), so we don't re-send history every step. Candidate backends are below.
4. **A streaming action parser:** execute each tool call or DSL line the moment it parses. Ask the model for **batched actions** ("click e12; type 'hello'; key cmd+enter") to cut round trips.
5. **An L0 local fast path:** a tiny intent matcher for "open Safari", "scroll down", "new tab" and similar runs instantly with 0 model calls.
6. **Planner/actor split (optional):** a strong model plans once and a fast model picks each step (AgentP pattern).
7. **Action cache:** replay a known-good sequence for repeated tasks with no model call (axline pattern).
8. **Speculative start:** stream partial transcripts so the model can start the obvious first step (open the app) while the user is still talking.
9. **Safety:** user input always overrides the agent; double-Esc kills; mandatory confirm before send, delete, purchase or password entry; a local rule check on every action (cheap and synchronous). We can't do activation probes on a hosted model.

### Model backend options (decision needed)
| Option | Pros | Cons |
|---|---|---|
| **OpenAI Realtime API** (speech-to-speech, tool calls, image input) | Lowest voice latency; mature tool calling; persistent session | Paid per token; image input per turn, not true video |
| **Google Gemini Live API** | Native **continuous video + audio** stream, the closest analog to Skydive's design | Video frame rate is low (~1 fps); weaker pixel grounding |
| **Claude API (computer-use tool) + separate STT/TTS** | Strong reasoning and computer-use accuracy; prompt caching | Not a native audio stream, so an extra STT hop |
| **Local model** (e.g. Qwen-Omni / UI-TARS on Apple Silicon via MLX) | Free, private, no network | Much lower accuracy today (openskydive saw 6% on real video) |

Recommendation: start with **AX-tree + a realtime voice model with tool calling** for the speed, behind a pluggable `ModelProvider` interface so we can swap backends and benchmark them.

## 6. Realistic speed targets

| Path | Target |
|---|---|
| L0 local command (open app, shortcut) | < 50 ms |
| Screen/AX change → next action (cloud model) | 300–700 ms |
| Multi-step native-app task (5–10 actions) | a few seconds plus app load time |

Honest expectation: we can match or beat Skydive on **native apps with good accessibility trees** and on simple, repeated or cached tasks. On **visual-only** work (canvas apps, games, complex web pages) we will be slower than Skydive until a true streaming video model is available to us. The 17–26× number comes from OpenAI owning both the model and the inference stack.

## 7. Build plan (phased)

1. **M0, harness (week 1):** Swift menu-bar app; permissions onboarding; AX tree dump → compact text; CGEvent and AXPress executor; overlay; double-Esc kill switch; mouse-override detection.
2. **M1, text agent:** typed command → model → batched tool calls → execute → diff-only observation loop. Add latency instrumentation at each hop from day one.
3. **M2, voice:** realtime voice session, VAD, interruption mid-action, speculative first step.
4. **M3, vision fallback:** ScreenCaptureKit stream with diff gating, sent only when the AX tree is thin.
5. **M4, speed:** L0 fast path, action cache, planner/actor split, speed tiers.
6. **M5, safety and polish:** confirm-before-risk, audit log, benchmarks on an OSWorld-style task set compared against our own baseline.

Note: we should ship under our **own name and branding**, not "Skydive".

---

## Sources
- [OpenAI: Meet Skydive](https://openai.com/index/meet-skydive/)
- [GPT-6.1 Terra system card: Skydive appendix](https://deploymentsafety.openai.com/gpt-6-1-terra/skydive)
- [TechCrunch](https://techcrunch.com/2026/12/14/openais-skydive-offers-high-speed-voice-controlled-computer-use/)
- [SiliconANGLE](https://siliconangle.com/2026/12/14/openai-launches-skydive-a-faster-real-time-way-for-chatgpt-to-operate-a-mac/)
- [MacRumors](https://www.macrumors.com/2026/12/14/openai-skydive-real-time-mac-control/)
- [The National](https://www.thenationalnews.com/future/technology/2026/12/15/openai-launches-skydive-as-fastest-way-for-ai-to-operate-a-computer/)
- [VentureBeat](https://venturebeat.com/orchestration/openai-unveils-skydive-a-persistent-audio-visual-agent-that-controls-your-entire-computer-by-voice-in-near-realtime)
- [Latent Space AINews](https://latent.space/p/ainews-template-substack-style-6ccd999f58f86e89/)
- [ToolColumn explainer](https://www.toolcolumn.com/learn/what-is-openai-skydive)
- Repos: [openskydive](https://github.com/wr-web/openskydive), [agentp-macos](https://github.com/omerfeyzioglu/agentp-macos), [axline / open-computer-use](https://github.com/kadaliao/open-computer-use), [screen-voice-agent](https://github.com/sambuild04/screen-voice-agent), [opendive](https://github.com/Amixx/opendive)
