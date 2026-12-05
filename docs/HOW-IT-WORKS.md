# How it works

Telehand is like having a helper sitting at your Mac whom you can phone. The helper shows you the
screen, presses keys for you, and can hand the keyboard to Claude when you ask for something in
words. Everything runs on your own Mac and phone; the only outside service is Claude itself.

## The parts

```mermaid
flowchart TB
  Phone["Phone (iPhone or Android): the home-screen app<br/>chat, voice, live picture"]
  Road["Tailscale: a private, encrypted link<br/>between your own devices"]
  subgraph Mac["Your Mac"]
    Helper["Helper (menu bar app)<br/>films the screen, moves the mouse,<br/>types, turns speech into text"]
    Agent["Claude agent<br/>runs only during a task"]
  end
  Claude["Claude, on your API key<br/>or your Claude Code sign-in"]
  Phone <--> Road <--> Helper
  Helper <-->|"screenshots, clicks, keys"| Agent
  Agent <--> Claude
```

| Part | Folder | What it does |
| --- | --- | --- |
| Phone app | `web/` | A plain web app. It shows the chat and the live picture, records your voice, and sends what you tap. It holds no logic about the Mac. |
| Helper | `helper/` | A native Mac app in Swift. It serves the phone app, films the screen, performs clicks and keys, turns speech into text, keeps the chat, and starts the agent. |
| Claude agent | `agent/` | A small TypeScript program using the Claude Agent SDK. It cannot touch the Mac by itself; it can only ask the helper for a screenshot or an action. |
| Test server | `mock/` | Stands in for the helper, so the phone app can be developed without a Mac to control. |

Every message between the parts is listed in [PROTOCOL.md](../PROTOCOL.md).

## One instruction, step by step

```mermaid
sequenceDiagram
  participant P as Phone
  participant H as Helper
  participant A as Claude agent
  participant C as Claude
  P->>H: voice recording
  H-->>P: text (about half a second)
  P->>H: instruction
  H->>A: instruction + short summary of the chat so far
  loop until the task is done
    A->>H: take a screenshot
    H-->>A: picture, and which app is in front
    A->>C: picture + question
    C-->>A: next action
    Note over A: safety check: free, ask the person, or refuse
    A->>H: click / type / press a key
    H-->>P: step shown live
  end
  A-->>H: answer
  H-->>P: answer (can be read aloud)
```

Each instruction is its own Claude session. When it ends, the session is closed, and the next
instruction starts a fresh one with a short text summary of the conversation. This matters for
speed: screenshots stay in a session and are uploaded again on every step, so one long session
grows until every step takes minutes.

## Why each piece is built the way it is

| Piece | Built with | Why |
| --- | --- | --- |
| Phone app | A web app added to the home screen | No App Store, no Google Play and no developer account. One app serves iPhone, iPad and Android. Updating it means changing files on the Mac. |
| Private link | Tailscale and its HTTPS `serve` | Works from any network without exposing the Mac. The secure address is also what lets the phone use its microphone and video decoder. |
| Live picture | ScreenCaptureKit, H.264 through VideoToolbox, decoded on the phone with WebCodecs | About 16 times less data than sending pictures. A small "preview" stream is used inside the chat, the full picture in the Screen view. JPEG is the fallback where WebCodecs is missing. A switch in More makes the browser decode the video itself, for phones whose video chip shows it wrong. |
| Mouse and keyboard | CGEvent, under the Accessibility permission | The Mac treats these like real input, so they work in every app. Text is sent as characters, so any language types correctly. |
| Speech to text | Apple's on-device speech recognizer | Fast, and the audio never leaves the Mac. It is given the names of the open apps and a personal word list. |
| Reading aloud | The phone's built-in speech voice | Nothing to install. |
| Claude | Claude Agent SDK, with an in-process set of "Mac" tools and a gate on every tool call | The model decides; the gate decides what it is allowed to do without asking. |
| Claude's sign-in | An API key in the macOS keychain, or the Claude Code sign-in already on the Mac | The agent looks the key up at the start of each task, so changing it needs no restart. It never falls back from one to the other. |
| Web server | A small HTTP and WebSocket server written for the helper on Apple's Network framework | No outside libraries in the helper. |
| Start at login | Two launchd login items | The helper and the link come back by themselves. |

## Where things live once installed

| What | Where |
| --- | --- |
| The helper app | `~/Applications/Telehand.app` |
| Phone app files | `~/Library/Application Support/Telehand/web` |
| Claude agent | `~/Library/Application Support/Telehand/agent` |
| The chat so far | `~/Library/Application Support/Telehand/chat.json` |
| Paired phones (hashes only) | `~/Library/Application Support/Telehand/phones.json` |
| Model choice | `~/Library/Application Support/Telehand/ai-settings.json` |
| Your word list for speech | `~/Library/Application Support/Telehand/vocabulary.txt` |
| Logs | `~/Library/Logs/Telehand.log`, `~/Library/Logs/Telehand-agent.log` |

The phone app and the agent live outside the app bundle on purpose: updating them does not change
the helper's signature, so macOS does not reset its permissions.
