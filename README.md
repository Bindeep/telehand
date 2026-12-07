# Telehand

Run your Mac from your phone, iPhone or Android. See the screen, work the mouse and keyboard, or
just say what you want and let Claude do it while you watch.

It is self-hosted: a small helper on your own Mac, a web app on your own phone, and a private link
between them. There is no account to create with this project and no server in the middle.

<p>
  <img src="docs/images/approval.png" width="260" alt="Claude working on the Mac, with a live picture above the chat, asking before it runs a terminal command">
  <img src="docs/images/chat.png" width="260" alt="The finished task in the chat, with the steps Claude took">
</p>
<p>
  <img src="docs/images/screen.png" width="528" alt="The Mac's screen on the phone, held sideways, with keyboard and trackpad controls">
</p>

<p>
  <img src="docs/images/android.png" width="260" alt="The same approval prompt in Chrome on Android, on an emulator">
</p>

<sub>The pictures show the test server's drawn desktop, not a real Mac. The first three were taken
in an iPhone-sized window, the last one in Chrome on an Android emulator.</sub>

## What it does

| | |
| --- | --- |
| **Chat with Claude** | Type or speak an instruction, such as "open Slack and tell me what I missed". Claude looks at the screen, clicks and types, and tells you what it did. |
| **Watch it work** | A live picture of the Mac sits above the chat, with a caption of the step Claude is on. Stop it at any moment, or take over yourself. |
| **Asks before risky steps** | Terminal commands, file changes and a few other things wait for your Allow on the phone. You can switch that off; read [SECURITY.md](SECURITY.md) first. |
| **Stop from anywhere** | A Stop button in the chat, on the live picture and in the Screen view, and a floating Stop Claude button on the Mac's own screen while Claude works. |
| **Direct control** | The Mac's screen with pinch to zoom, trackpad and touch modes, the phone keyboard plus a row of Mac keys, and a list of open apps. |
| **Voice both ways** | Speech is turned into text on the Mac itself in about half a second. Replies can be read aloud. |
| **From anywhere** | Any Wi-Fi or mobile data, through Tailscale, without opening your Mac to the internet. |

## How it fits together

```mermaid
flowchart LR
  Phone["iPhone or Android phone<br/>home-screen web app"] <-->|"Tailscale<br/>private link"| Helper
  subgraph Mac["Your Mac"]
    Helper["Helper<br/>screen, mouse, keyboard, speech"] <--> Agent["Claude agent"]
  end
  Agent <--> Claude["Claude"]
```

- **The phone app** only shows and sends. It is a plain web app added to the home screen, so there
  Telehand itself does not come from the App Store or Google Play. The same app runs on iPhone,
  iPad and Android.
- **The helper** is a small native Mac app in the menu bar. It is the hands and eyes: it films the
  screen, clicks, types and turns speech into text.
- **The Claude agent** is the brain. It cannot touch the Mac by itself; it can only ask the helper,
  and every request passes a safety check first.

More detail, with a step-by-step picture of one instruction, in
[docs/HOW-IT-WORKS.md](docs/HOW-IT-WORKS.md).

## Which devices it works with

| Role | Device | State |
| --- | --- | --- |
| The computer being controlled | A Mac | The only computer it can control. The helper is written for macOS. |
| The remote | iPhone or iPad, in Safari | Built and used daily on an iPhone 15 Pro. Not tried on an iPad. |
| The remote | Android phone, in Chrome | Checked on an Android 16 emulator with Chrome 133. Not yet run on a real Android phone; see [Status](#status). |
| The remote | A browser on another computer | Pairs the same way and works with a mouse, scroll wheel and keyboard. Checked in a desktop browser against the test server. |

It cannot control a Windows PC, a Linux computer or an Android phone.

## Read this before you install

This software gives a phone full control of your Mac and lets an AI model operate it. The guards
are real, but they are not complete:

- Clicking and typing in ordinary apps is **not** gated. Claude is instructed to ask before
  sending messages, deleting or paying, but that is an instruction, not a lock.
- The phone page and the agent are sealed: if either is changed after installing, the helper
  notices and refuses to use it. Nothing else is, and Claude can open files and apps, which runs
  them, without asking.
- Text on the screen (a web page, an email) can try to steer the model.
- Screenshots of your Mac are sent to Anthropic during a task; that is how the model sees.

[SECURITY.md](SECURITY.md) lists what is checked, what is not, and how to report a problem.

## Requirements

- A Mac on macOS 14 or newer, with Apple's command line tools
- A phone: an iPhone or iPad with Safari, or an Android phone with Chrome
- A free [Tailscale](https://tailscale.com) account
- [Bun](https://bun.sh)
- For the AI chat: [Claude Code](https://claude.com/claude-code) 2.1.248 or newer on the Mac, plus either
  your Claude subscription or an Anthropic API key (see [How Claude signs in](#how-claude-signs-in)).
  Without it, direct control still works.

## Install

On the Mac:

```
git clone https://github.com/Bindeep/telehand.git
cd telehand
(cd agent && bun install)        # downloads the Claude Agent SDK, about 450 MB
scripts/setup-signing.sh         # optional: keeps macOS permissions across updates
./install.sh                     # builds and installs the helper, about 10 seconds
scripts/use-subscription.sh      # AI chat on your Claude subscription (or scripts/set-api-key.sh for an API key)
scripts/login-items.sh install   # starts it now and at every login
tailscale serve --bg 8377        # gives it a private https address
tailscale serve status           # shows that address
```

On the phone: install the Tailscale app, sign in to the same account and switch it on. Then:

| | iPhone or iPad | Android |
| --- | --- | --- |
| Open the address in | Safari | Chrome |
| Add the app | Share → **Add to Home Screen** | **⋮** menu → **Add to Home screen** → **Install** |

Open the new icon and pair with the code from **Pair a phone…** in the helper's menu.

That is the short version. **[docs/INSTALL.md](docs/INSTALL.md)** is the step-by-step guide: what
each step is for, what you should see, the three macOS permissions, the Tailscale choices, the
phone steps for iPhone and for Android, and a table of what to do when something is wrong.

To remove everything again: `scripts/uninstall.sh`.

## Documentation

| | |
| --- | --- |
| [docs/INSTALL.md](docs/INSTALL.md) | Step-by-step installation, updating, removing, troubleshooting |
| [docs/HOW-IT-WORKS.md](docs/HOW-IT-WORKS.md) | The parts, one instruction step by step, and why each piece is built the way it is |
| [SECURITY.md](SECURITY.md) | Who can connect, what Claude may do, what is not covered |
| [PROTOCOL.md](PROTOCOL.md) | Every message the phone, the helper and the agent exchange |
| [CONTRIBUTING.md](CONTRIBUTING.md) | How to work on it, including without a Mac to control |

## Status

A personal project, shared in case it is useful to others. It was built and used on one setup:
macOS 26 on Apple silicon with an iPhone 15 Pro. The install steps were tested from a fresh copy
of this repository on that Mac.

**Android** was checked on an emulator (Android 16, Chrome 133) against the test server: pairing,
the chat, the Allow and Deny prompts, typing on the Android keyboard, touch control, the sideways
layout and voice recording all worked, and Chrome offered to install the app. It has not yet been
run on a real Android phone, or from one over Tailscale. If you try it, please open an issue and
say how it went.

**The Android work also changed three things every phone uses:** the sound format the microphone
asks for, how the message box sizes itself, and the new **Fix wrong colours** switch. These were
checked in Chrome on the emulator and in a desktop browser, but not yet again on the iPhone.

Known gaps on Android:

- On the Android emulator, the live picture showed green and pink patches on every second frame
  until **More → Picture → Fix wrong colours** was switched on. That was the emulator's video
  decoder; whether any real phone does the same is not known. The switch is there in case one does.
- Reading replies aloud was not checked on Android (the emulator has no sound).
- Chrome on Android showed its **Install app** box for Telehand, but the install could not be
  finished on the emulator, which has no Play Store. The installed, full-screen app is unchecked.

Known gaps in general:

- It has not been tried on an iPad.
- The Mac must be awake and logged in. A locked screen is untested.
- Voice input is English only.
- The API-key sign-in was tested only with a made-up key: the key is picked up, and a rejected key
  is reported clearly on the phone. A whole task on a real key has not been run.
- macOS ignores automated clicks on its own permission prompts; tap those yourself.
- Intel Macs and older macOS versions are untested.

## How Claude signs in

The AI chat runs the [Claude Agent SDK](https://code.claude.com/docs/en/agent-sdk/overview) on
your own Mac. Nothing is routed through anyone else's server. You choose one of two sign-ins, on
the Mac:

| | Your Claude subscription | API key |
| --- | --- | --- |
| Set up | `scripts/use-subscription.sh` | `scripts/set-api-key.sh`, then paste the key |
| Who pays | Your Claude plan (Pro, Max and so on), within its limits | Your Anthropic API account, per use |
| Where it is kept | Claude Code's own sign-in on the Mac; Telehand does not read or copy it | Your macOS keychain |
| Used when | No key is stored | A key is stored |

**Your Claude subscription.** If Claude Code on the Mac is already signed in with your Claude
account, there is nothing to set up: Telehand uses that sign-in. `scripts/use-subscription.sh`
checks it for you. It says whether Claude Code is signed in and with what, offers to sign in if it
is not, and offers to remove a stored API key, which would otherwise be used instead.
`scripts/use-subscription.sh --status` only reports and changes nothing.

Read Anthropic's terms before relying on this one. Their documentation
says: "Unless previously approved, Anthropic does not allow third party developers to offer
claude.ai login or rate limits for their products, including agents built on the Claude Agent
SDK." See the [Agent SDK overview](https://code.claude.com/docs/en/agent-sdk/overview) and
[Legal and compliance](https://code.claude.com/docs/en/legal-and-compliance). Whether running this
on your own Mac with your own sign-in fits your plan's terms is for you to decide.

**API key.** This is the sign-in Anthropic's documentation describes for tools built on the Agent
SDK, so it is the one to use if you are unsure. Keys are made in the
[Anthropic Console](https://console.anthropic.com/settings/keys). `scripts/set-api-key.sh --remove`
deletes the stored key, and `--status` says which sign-in is in use.

Telehand never moves from one sign-in to the other by itself. If a key is stored, only that key
is used; if it is rejected, the task stops and the phone says so. The phone shows which sign-in is
in use under **More → Claude**.

The Agent SDK is a separate package with its own licence. It is not part of this repository and
is downloaded when you run `bun install`.

## Developing

The phone app can be worked on without a Mac to control, against a test server that plays a
scripted run:

```
bun mock/mock.ts        # then open http://127.0.0.1:8399 and pair with 123456
```

A complete second copy of the app can be installed next to a real one for testing; see the end of
[docs/INSTALL.md](docs/INSTALL.md).

## Licence

[MIT](LICENSE).

Telehand is an independent project. It is not affiliated with, endorsed by or sponsored by Apple,
Google, Anthropic or Tailscale. Mac, macOS, iPhone, iPad and Safari are trademarks of Apple Inc.
Android and Chrome are trademarks of Google LLC. Claude is a trademark of Anthropic, PBC. Tailscale
is a trademark of Tailscale Inc.
