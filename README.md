<div align="center">

<img src="Resources/OpenDiveIcon.png" width="128" alt="OpenDive icon">

# OpenDive

[Beta releases](https://github.com/zicojiao/opendive/releases) · [Installation](docs/installation.md) · [Privacy](docs/privacy.md)

**A voice-first AI agent that sees your Mac's screen and drives it for you.**

Talk to it or type a task. It looks at the screen, moves the mouse, clicks and types like a
person, and shows what it is doing with an on-screen companion, a status pill and captions.

![Model](https://img.shields.io/badge/model-Gemini%20Live-4285F4) ![License](https://img.shields.io/badge/license-MIT-22C55E)

**English** · [简体中文](./README.zh-CN.md)

</div>

---

OpenDive is an open-source macOS agent inspired by OpenAI's Skydive. The current prototype
connects directly to Gemini Live. It can click and type on your real desktop, so watch it
while it works.

## What it does

- **Voice conversation.** Click the mic and talk. OpenDive streams your microphone to Gemini Live
  and keeps the session open between requests. Try “Turn on dark mode” or “What does this error mean?”
  Replies appear as captions by default. Turn on `voiceReplies` for spoken replies.
- **Typed tasks.** ⌥⌘Space opens the composer. Type a task; while it runs, anything you type
  steers it ("use the other window").
- **Separate pointer by default.** A blue arrow follows the agent while the Mac pointer stays available.
  The session controls stay in place. Drag them away from a target if needed.
  Virtual input is limited to visible windows of the frontmost app. It uses an undocumented macOS
  event field and window-location function. Apps that poll the hardware cursor may ignore these events.
  Select **System Cursor Takeover** between tasks for those apps. OpenDive never switches automatically.
- **You stay in control.** Moving the mouse interrupts an active virtual batch except during approval.
  Press Esc twice, ⌘⇧. or ■ to stop. Use ▶ to continue when available, or × to dismiss the result. During a task, × stops it and hides the overlays. The Session menu offers both actions. The menu bar stop button shows Screen or Screen + Mic. A requested review (`confirm`) requires approval before its timer expires.

## Requirements

- macOS 14 or later, Xcode 16 / Swift 6 toolchain
- A [Gemini API key](https://aistudio.google.com/apikey) with access to a Gemini Live model
  (default `gemini-4-live`; change with `defaults write io.opendive.agent model <name>`)
- Permissions you grant in System Settings › Privacy & Security: **Accessibility** (input),
  **Screen Recording** (screenshots), **Microphone** (voice mode)

## Quick start

```bash
git clone https://github.com/zicojiao/opendive.git
cd opendive
cp .env.example .env        # then put your key in it
scripts/build.sh --run
```

`scripts/build.sh` signs the app with your Apple Development identity if you have one. macOS
ties the Accessibility and Screen Recording grants to the signature; with ad-hoc signing
(no identity) you have to grant them again after every rebuild. Override with
`OPENDIVE_SIGN_IDENTITY` and `OPENDIVE_BUNDLE_ID`.

Use **OpenDive → Gemini API Key…** to save a key in Keychain. Environment settings override it. The key is read from `GEMINI_API_KEY` / `GOOGLE_API_KEY` in the environment, or from a `.env`
next to the project. It is never logged.

## How it works

```mermaid
flowchart LR
    Mic["Microphone"] -->|16 kHz PCM| Live
    Screen["ScreenCaptureKit screenshot"] -->|JPEG + context| Live["Gemini Live<br/>WebSocket"]
    Live -->|"computer(commands)"| Exec["Executor<br/>line by line"]
    Live -->|captions| UI["Companion, pill, caption"]
    Exec --> Input["CGEvent input"]
    Exec -->|results + new screenshot| Live
```

The model acts through a single tool, `computer(commands)`, whose argument is a few lines of a
small command language. Lines run in order; the first failure skips the rest of the batch and
releases anything held. After each batch OpenDive waits until the screen stops changing, takes a
new screenshot and sends it back with the results and a context header (time, held input, recent
commands, displays).

Voice and typed tasks use the same desktop controls. Speech transcripts never trigger local
keystrokes. The model can request a key press through the tool when the instruction and screen
context call for it.

For DiveKit clients, the former `DirectVoice` and `Agent.directionKeys` shortcuts have been removed.
Use `Agent.startVoice()` for a voice session or `Agent.onHeard` to observe transcripts.

### Command language

Coordinates are on a 0–1000 grid over the screenshot.

```
open APP · url ADDRESS
move X,Y [fast|balanced|deliberate|PTS/S] · move +DX,-DY
click [left|right|middle] [N] · click X,Y [BUTTON] [N] · doubleclick X,Y · rightclick X,Y
drag X1,Y1 X2,Y2 · hold KEY|left|right|middle · release
scroll X,Y up|down|left|right [N] · scroll DY[,DX]
type TEXT · press cmd+l [N] · wait MS · display ID
confirm MS X,Y TEXT                      approve the next matching click or single press before timeout
rect|line|arrow X1,Y1 X2,Y2 [COLOR] [id NAME] · circle CX,CY,R · label X,Y [COLOR] : TEXT · clear [NAME]
say TEXT · done TEXT
```

Drawings (`rect`, `arrow`, `label`, …) are shown only to you and never appear in the model's
screenshots.

## Privacy: what leaves your Mac

- **To Gemini Live (Google):** a screenshot of the display under the pointer or the display explicitly previewed by the model at the start of a
  task and after every batch of commands, the text of your task, and, in voice mode, your
  microphone audio.
- **Stays on your Mac:** the task logs in `~/Library/Logs/OpenDive/`. By default they hold only timings, command verbs and
  errors, with no screenshots or text. `defaults write io.opendive.agent logLevel debug` also keeps
  every screenshot the model saw and the full text (useful for debugging); `off` writes nothing.

Enable **Share Starting Display Only** to restrict screenshots to the display under the pointer at task start. Changing this setting stops a running task. This does not isolate keyboard focus or individual windows.

Move private windows out of view on all displays before starting a task. The display command previews another screen without moving the pointer. A preview still sends a screenshot. Return and Enter require explicit approval, even for ordinary line breaks. Send one line per type command. The url command is limited to recognized browsers. OpenDive checks common English and Chinese button labels and certain Command shortcuts locally. Custom controls and other actions can still escape detection. Supervise sensitive tasks.

Try the offline demo before granting permissions. During a task, click **Screen** or **Screen + Mic** in the menu bar to stop. **Review Interrupted Request…** lets you edit the original text if it is still in local history. Check what already happened before submitting it again. Approvals never carry over.

**Share Starting App Only** restores focus to the previous app and filters ScreenCaptureKit images to that process. Other visible windows from the same process may appear. Switching apps may stop the task. This limits capture and does not sandbox system input. Combine it with the display option as needed. REC indicates debug logging.

In takeover mode, **Pin Session Panel** keeps status and captions at the top of the primary display while the pointer follows actions. After a disconnect during an approved action, check the result before submitting again. Label checks and local image comparisons are heuristic. Supervise desktop actions.

## Configuration

| Setting | Default | |
|---|---|---|
| `defaults write io.opendive.agent model NAME` | `gemini-4-live` | Live model |
| `… settle -float S` | `1.0` | Max wait for the screen to settle after actions |
| `… silenceMs -int MS` | `350` | Silence that ends your spoken turn |
| `… contextTokens -int N` | `12000` | Trim the model's context past N tokens to keep each step fast |
| `… mediaResolution LOW\|MEDIUM\|HIGH` | `HIGH` | Screenshot detail sent to the model |
| `… logLevel off\|metrics\|debug` | `metrics` | What task logs keep |
| `… voiceReplies -bool YES` | off | Also speak replies aloud (the mic is muted while it talks) |
| `… voiceProcessing -bool YES` | off | Echo cancellation, requested automatically with voice replies (silent on some Macs) |

Scripting and tests use the `opendive://` URL scheme. Because any web page or app can open these
URLs, by default they can only show the composer (`run` fills in the task; you still press Return)
or stop a task. To allow the routes below, opt in on your own Mac:

```bash
defaults write io.opendive.agent allowURLControl -bool YES
open -g "opendive://run?task=Open%20Chrome%20and%20search%20for%20weather"   # agent task
open -g "opendive://exec?lines=open%20Google%20Chrome"          # run lines, no model
open -g "opendive://voice"                                       # start a voice session
open -g "opendive://stop"
```

## Project layout

| Path | What |
|---|---|
| `Sources/DiveKit/Commands` | Command language and parser |
| `Sources/DiveKit/Input` | CGEvent input driver, key map, app launcher |
| `Sources/DiveKit/Screen` | ScreenCaptureKit capture, grid mapping, change detection |
| `Sources/DiveKit/Model` | Gemini Live client, credentials |
| `Sources/DiveKit/Audio` | Two-way voice |
| `Sources/DiveKit/Agent` | Agent loop, executor, task log |
| `Sources/OpenDive` | The app: composer, companion, captions, drawings, menus, URL scheme |

## Model connection

OpenDive connects directly to Gemini Live for voice, text, screenshots and tool calls. Desktop actions run locally on your Mac.

## Related links

- [LINUX DO](https://linux.do/)

## Credits

- Inspired by Skydive, [cua](https://github.com/trycua/cua), [Agent-S](https://github.com/simular-ai/Agent-S) and [computer-use-preview](https://github.com/google-gemini/computer-use-preview).
- Key map adapted from [open-computer-use](https://github.com/iFurySt/open-computer-use) ([MIT notice](THIRD_PARTY_NOTICES.md)).

## License

[MIT](LICENSE)
