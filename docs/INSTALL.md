# Installation guide

This takes about 20 minutes. Steps 1 to 6 are on the Mac, step 7 is on the phone.

Each step says what to run, what you should see, and why the step exists. The Mac-side steps and
their output were checked by running them from a fresh copy of this repository.

```mermaid
flowchart LR
  A[1 Check tools] --> B[2 Get the code] --> C[3 Signing identity<br/>optional] --> D[4 Build and install]
  D --> E[5 Start it and<br/>give permission] --> F[6 Private link] --> G[7 Phone]
```

## Before you start

Read [SECURITY.md](../SECURITY.md). This software lets a phone, and an AI model, control your Mac.

You need a Mac on macOS 14 or newer, and a phone: an iPhone or iPad with Safari, or an Android
phone with Chrome. The Mac is the computer that gets controlled; the phone is the remote.

It was built and tested on macOS 26.6 on Apple silicon with an iPhone 15 Pro; Intel Macs and older
macOS versions are untested. Android was checked on an Android 16 emulator with Chrome 133, not yet
on a real phone.

## 1. Check the tools

| Tool | Why it is needed | Check | Get it |
| --- | --- | --- | --- |
| Apple's command line tools | Build the helper | `swiftc --version` | `xcode-select --install` |
| Bun | Runs the Claude agent | `bun --version` | [bun.sh](https://bun.sh) |
| Claude Code 2.1.248 or newer | Runs Claude for the AI chat | `claude --version` | [claude.com/claude-code](https://claude.com/claude-code), or `claude update`. How it signs in is chosen in step 4. |
| Tailscale | The private link to your phone | `tailscale version` | See step 6 |
| ffmpeg (optional) | Reads voice recordings from browsers that cannot record AAC sound, such as Firefox. Safari on iPhone and Chrome on Android do not need it. | `ffmpeg -version` | `brew install ffmpeg` |

Without Bun or Claude Code, everything except the AI chat still works.

Tested with Swift 6.4, Bun 1.3, Claude Code 2.1 and Tailscale 1.104.

## 2. Get the code

```
git clone https://github.com/Bindeep/telehand.git
cd telehand
(cd agent && bun install)
```

`bun install` downloads the Claude Agent SDK, about 450 MB, so the first run can take a few
minutes. You should see:

```
+ @anthropic-ai/claude-agent-sdk@0.3.333
+ zod@4.6.7
```

## 3. Give the helper a signing identity (optional, recommended)

**Why:** macOS ties Screen Recording and Accessibility permission to an app's signature. Without a
stable signature, every rebuild counts as a new app and both permissions reset. This step makes a
signing identity that exists only on your Mac, so they stay on.

**The trade-off:** anything that can use that signing key could produce an app that macOS trusts
as this one. The key sits in its own keychain, which is locked again after every build. If you
would rather not have it, skip this step and switch the permissions on again after each update.

```
scripts/setup-signing.sh
```

You should see:

```
Created the signing identity "Telehand Local Signing".
Its keychain password is in: ~/Library/Application Support/Telehand/signing-password (readable only by you).
Next: ./install.sh
```

## 4. Build and install

```
./install.sh
```

You should see, after about 10 seconds:

```
building Telehand (about 10 seconds)...
signed with: Telehand Local Signing
built build/Telehand.app
phone app files updated
Claude agent files updated
installed ~/Applications/Telehand.app
files sealed
next: scripts/login-items.sh install   (starts it now and at every login)
```

`files sealed` means the installer took a fingerprint of the phone page and the agent and put it
in your keychain. The helper compares against it, and refuses to use those files if they were
changed afterwards.

If step 3 was skipped, the second line says `signed ad-hoc` instead. That is fine.

What went where:

| What | Where |
| --- | --- |
| The helper app | `~/Applications/Telehand.app` (the Applications folder in your home folder) |
| The phone app's files, the Claude agent, and later your paired phones and chat | `~/Library/Application Support/Telehand` |

### Choose how Claude signs in

Skip this if you only want direct control. Otherwise pick one of the two.

**Your Claude subscription.** Telehand can use the sign-in Claude Code already has on this Mac, so
tasks count against your Claude plan and nothing is billed per use. Run:

```
scripts/use-subscription.sh
```

If Claude Code is signed in with your Claude account, you should see:

```
Telehand runs Claude on your Claude subscription (max), through Claude Code's sign-in on this Mac.
Nothing else to set up; it applies from your next instruction. To use an API key instead: scripts/set-api-key.sh
```

The word in brackets is your plan. If Claude Code is not signed in, the script offers to sign in
and opens a browser window. If an API key is stored for Telehand, it offers to remove it, because a
stored key is used instead of the subscription. Read
[How Claude signs in](../README.md#how-claude-signs-in) first: Anthropic's terms have something to
say about this route.

**An Anthropic API key.** Usage is billed to your API account. Make a key in the
[Anthropic Console](https://console.anthropic.com/settings/keys), then:

```
scripts/set-api-key.sh
```

Paste the key and press Return; it is not shown as you type. You should see:

```
Stored. Telehand now runs Claude on this API key, from your next instruction.
Usage is billed to that API account. To go back: scripts/set-api-key.sh --remove
```

The key is kept in your macOS login keychain, not in a file.

You can change your mind at any time. `scripts/use-subscription.sh --status` says which one is in
use, and a change applies from your next instruction.

## 5. Start it and give it permission

```
scripts/login-items.sh install
```

You should see `Telehand is running, and starts at every login.` and a small phone icon in the
menu bar. If your menu bar is full the icon may be hidden; open Telehand from Spotlight instead
and a small window appears with the same options.

**Why a login item:** so the Mac is reachable after a restart without you touching it, and so the
helper comes back by itself if it ever stops.

macOS now needs three permissions. Each exists for one reason:

| Permission | Why | When macOS asks |
| --- | --- | --- |
| Speech Recognition | Turns what you say on the phone into text. The audio stays on the Mac. | Right away, at first start. Click **Allow**. |
| Screen Recording | Shows the Mac's screen on the phone, and lets Claude look at it. | The first time a phone asks for the picture. |
| Accessibility | Moves the mouse and types. | The first time a phone taps or types. |

To switch on the last two now, without waiting: click the menu bar icon and choose
**Screen Recording: OFF. Click to turn on…**, switch Telehand on in the page that opens, then do
the same for **Accessibility**. If Telehand is not in a list, press **+** and choose Telehand
from the Applications folder in your home folder.

After Screen Recording is switched on, macOS may quit the helper to apply it. It comes back by
itself within about ten seconds.

Check it is alive:

```
curl -s -o /dev/null -w "%{http_code}\n" http://127.0.0.1:8377/
```

`200` means the helper is running. It only listens on the Mac itself; nothing is reachable from
outside yet.

## 6. Create the private link

**Why Tailscale:** it connects your phone and your Mac directly and privately, from any Wi-Fi or
mobile data, without opening the Mac to the internet. It also gives the phone app a real secure
(https) address, which iPhones and Android phones both require before they allow the microphone
and video.

Pick one of the two.

### A. You already use the Tailscale app on this Mac

```
tailscale serve --bg 8377
```

### B. You do not

This runs Tailscale's open-source daemon under your own account. It needs no administrator
password and adds nothing to the menu bar.

```
brew install tailscale
scripts/login-items.sh install --with-tailscale
scripts/ts up
scripts/ts serve --bg 8377
```

`scripts/ts up` prints a link. Open it and sign in to Tailscale (a free account is enough).
In option B, use `scripts/ts` wherever this guide says `tailscale`.

### Both: switch on HTTPS, not Funnel

The first `serve` prints a link to enable the feature for your Tailscale network. Open it.

- Enable **HTTPS**.
- If the page also offers **Funnel**, untick it. Funnel would put your Mac on the public internet.

Run the `serve` command again, then read the address:

```
tailscale serve status
```

You should see something like:

```
https://your-mac.your-tailnet.ts.net (tailnet only)
|-- / proxy http://127.0.0.1:8377
```

The words **tailnet only** matter: they mean only your own devices can reach it.

Optional: in the Tailscale admin page, under Machines, choose **Disable key expiry** for this Mac,
so the link does not sign itself out after a few months.

## 7. On the phone

The phone app is the same on every phone. Only the way you add it to the home screen differs.
Follow the part for your phone, then pair.

### iPhone or iPad

1. Install the **Tailscale** app from the App Store, sign in with the same account you used on the
   Mac, and switch it on. A VPN badge appears at the top of the screen.
2. Open the address from step 6 in **Safari**. It has to be Safari.
3. Tap the Share button (a square with an arrow pointing up), then **Add to Home Screen**. If you
   do not see it, scroll to the bottom of the sheet and tap **Edit Actions…**.
4. Open **Telehand from the home screen**.

### Android

1. Install the **Tailscale** app from Google Play, sign in with the same account you used on the
   Mac, and switch it on. Android shows a small key at the top of the screen while it is on.
2. Open the address from step 6 in **Chrome**. Use Chrome: other Android browsers may lack the
   video decoder or the install option.
3. Tap the **⋮** menu at the top right, then **Add to Home screen**. A box titled **Install app**
   appears with Telehand's icon. Tap **Install**.
4. Open **Telehand from the home screen**. An installed web app should open full screen, without
   Chrome's address bar.

Steps 1 and 4 are written from how Android and Chrome normally behave. They have not been run for
Telehand yet: the test was on an emulator with no Play Store and no Tailscale. See
[Status](../README.md#status).

### Pair the phone

On the Mac, click the menu bar icon and choose **Pair a phone…**. Type the 6-digit code it shows
into the phone.

**Why pairing:** being on your Tailscale network is not enough by itself to control the Mac. The
code proves the person holding the phone is also at the Mac. It works once, for five minutes, and
you only do it once per phone.

### The first time you use the microphone

The phone asks whether Telehand may use the microphone. Choose **Allow**. The recording goes only
to your own Mac, which turns it into text.

### From another computer

The same address also opens in a browser on a laptop or a second Mac that is signed in to your
Tailscale network. It pairs the same way and works with a mouse, scroll wheel and keyboard. On a
wide screen the chat and the Mac's picture sit side by side.

## Check it works

1. In the app, tap **Screen**. You should see your Mac's screen, and tapping should click.
2. Tap **Chat** and send: `What is on my screen right now?` Claude should answer in a few seconds.
3. Tap the microphone, say something, and tap again. The text should appear in the box.

On Android, also look at the live picture for a few seconds. If it flickers, or shows green and
pink patches, tap **More**, and under **Picture** switch on **Fix wrong colours**.

## Everyday use

- Type or speak an instruction. Claude looks at the screen, acts, and says what it did.
- Terminal commands, file changes and a few other risky things wait for you to tap **Allow**.
  [SECURITY.md](../SECURITY.md) has the full list, and what is *not* covered.
- **More → Claude → Ask before commands and file changes** switches that Allow step off, so Claude
  no longer asks. It can be switched off from a phone, or in the menu bar menu on the Mac, and it
  stays off until you switch it back on. Read "Switching the Allow step off" in
  [SECURITY.md](../SECURITY.md) before you do.
- **Stop** ends what Claude is doing. It is in the chat, on the live picture and in the Screen
  view. While Claude works, the Mac itself also shows a small floating **Stop Claude** button; drag
  it by its left edge if it is in the way.
- **More → Claude** picks the model and how carefully it thinks.
- **More → Watching** decides when the live picture runs.
- To teach the speech recognizer your own words and names, copy `vocabulary.example.txt` to
  `~/Library/Application Support/Telehand/vocabulary.txt` and add one per line.

## Updating

```
git pull
(cd agent && bun install)
./install.sh
```

| Command | What it updates | Restarts the helper |
| --- | --- | --- |
| `./install.sh` | Everything | Yes |
| `./install.sh --web` | Only the phone app | No |
| `./install.sh --agent` | Only the Claude agent | No |

A restart ends a task Claude is in the middle of, so update when it is idle. The chat itself
survives a restart.

After updating Tailscale itself (for example with `brew upgrade tailscale`), run `./install.sh`
once more in a Terminal window, before the next restart. The installer remembers exactly which
Tailscale programs it trusts. It shows a program that was not there at the last install and asks
whether to trust it; answer `y` if you have just updated Tailscale. Run without a Terminal window
it cannot ask, and leaves the new program untrusted. A program that is not trusted cannot say who
is connecting, so the phone drops to watching and chatting the next time Tailscale restarts, and
that cannot be put right from the phone.

Always update with `install.sh`, never by copying files into
`~/Library/Application Support/Telehand` by hand. Each run seals the files again; files changed any
other way no longer match the seal, and the helper stops using them.

## Removing it

```
tailscale serve reset
scripts/uninstall.sh
```

Reset the link first, while Tailscale is still running. The script lists what it will delete and
asks first. It removes the login items, the app's entries
in Privacy & Security, the signing identity, the app, its folder with your paired phones and chat,
the API key stored for it, if any, and the helper's remembered settings. If you started Tailscale
with `--with-tailscale`, that copy of Tailscale and its sign-in go too. Then delete the icon from
the phone.

## When something is wrong

| What you see | Cause and fix |
| --- | --- |
| Safari: "the server can't be found". Chrome: "This site can't be reached" | Tailscale is off on the phone, or the phone is signed in to a different Tailscale account. |
| Android: the live picture flickers, or shows green and pink patches | The phone's video chip is showing the picture wrong. Tap **More**, and under **Picture** switch on **Fix wrong colours**. The phone then decodes the picture itself, which uses a little more battery. |
| Android: there is no **Add to Home screen** in the menu | Open the address in Chrome, not in another browser or inside another app. |
| Android: the microphone does nothing, or says it is not allowed | In Chrome, open **⋮ → Settings → Site settings → Microphone** and allow your Mac's address. |
| Android: the app opens with Chrome's address bar | It was probably added as a plain shortcut, not installed. Remove the icon, then add it again and tap **Install**. (Not seen in testing; this is how Chrome normally behaves.) |
| The page loads but asks to pair every time | Pair inside the home-screen icon, not in Safari. On some iOS versions the two keep separate memories. |
| "Pairing is not open" | Choose **Pair a phone…** on the Mac first; the code is only valid for five minutes. |
| The phone shows the Mac but taps do nothing | Accessibility is off for Telehand. |
| A black picture, or "Screen Recording is off" | Screen Recording is off for Telehand. |
| The microphone button is greyed out | Speech Recognition is off for Telehand, or English dictation has not been downloaded (System Settings → Keyboard → Dictation). |
| Both permissions reset after every update | The app is signed ad-hoc. Run `scripts/setup-signing.sh`, then `./install.sh`, and grant them once more. |
| `./install.sh` stops with "the saved password does not open the signing keychain" | The signing identity from step 3 cannot be used. Nothing was installed. Start over with `scripts/setup-signing.sh --remove && scripts/setup-signing.sh`, run `./install.sh`, and grant the two permissions once more. |
| "Claude is not signed in on the Mac" | Run `scripts/use-subscription.sh` on the Mac to sign in with your Claude subscription, or store an API key with `scripts/set-api-key.sh`. |
| "The API key stored for Telehand was not accepted" | The key is wrong or was revoked. Run `scripts/set-api-key.sh` with a working key, or `scripts/set-api-key.sh --remove` to use the Claude Code sign-in. |
| "…signed in with an API key, not a Claude account" | Claude Code itself is set up with a key. Telehand does not borrow it. Store a key for Telehand on purpose with `scripts/set-api-key.sh`. |
| The phone shows "Telehand is not safe to use right now", or Claude answers "Telehand's own files on the Mac were changed since they were installed" | A file of the phone page or the agent no longer matches what was installed. If you changed it yourself, or updated by hand, run `./install.sh` again. If you did not, something else changed it: run `./install.sh` again, use **Forget this Mac** on each phone and pair again. |
| The phone shows "The Mac is treating this page as open on the Mac itself", and tapping or Allow does nothing | The Mac could not confirm that the request came from another device; the line under the message says how it came in. If Tailscale was updated, run `./install.sh` again. If Tailscale runs as the system rather than as you, the Mac cannot look at it at all: use Wi-Fi mode, or run the open-source daemon under your own account (step 6, option B). |
| "Telehand's files on the Mac have no seal yet" | The files were installed by an older version, or one part was never installed. Run `./install.sh` once. |
| "Telehand could not read its seal from the keychain" | The Mac's keychain is locked. Unlock the Mac (log in at it) and try again. |
| "…no credit left, or is on hold" | The API account behind the key needs credit or attention in the Anthropic Console. |
| "…would not hand it over" or "could not check the Mac's keychain" | The Mac's keychain is locked or slow to answer. Unlock the Mac and try again. Telehand stops rather than switch sign-ins by itself. |
| "…Claude Code did not use it" | Run `scripts/set-api-key.sh` again. If it keeps happening, check `claude --version` and update Claude Code. |
| "Claude Code on the Mac is version …" | It is too old. Run `claude update` in Terminal. Older versions would read a file named after an `@` in an instruction without asking you. |
| "The AI part … is not installed" | Run `(cd agent && bun install)` and `./install.sh --agent`. |
| Claude says another app is in front | Someone is using the Mac. Claude holds off instead of typing into the wrong app. |
| `tailscale serve` says it is not enabled | Open the link it prints and enable HTTPS (step 6). |

Logs:

```
tail -50 ~/Library/Logs/Telehand.log          # the helper
tail -50 ~/Library/Logs/Telehand-agent.log    # the Claude agent
```

## A second copy, for testing

You can install a completely separate copy next to your real one: its own app, folder, port, login
item and signing identity. This is how the install steps above were tested.

```
export TELEHAND_NAME=TelehandTest TELEHAND_PORT=8378
scripts/setup-signing.sh
./install.sh
scripts/login-items.sh install
# ... try things at http://127.0.0.1:8378 ...
scripts/uninstall.sh
```

A page opened on the Mac itself can only watch and chat: it cannot tap Allow or work the mouse and
keyboard (see SECURITY.md for why). To try those from a browser on the same Mac, start the test
copy by hand instead of as a login item: `open ~/Applications/TelehandTest.app --args --print-code`.
That also opens pairing and writes the code to `~/Library/Logs/TelehandTest.log`.

With those two variables set, every script acts on the test copy only. Open a new Terminal window,
or `unset` them, to go back to the real one.

A name is letters and digits only, starting with a letter. Two copies are separate as long as
their names differ by more than capital letters.

To keep your installed copy under a name of your own, put `TELEHAND_NAME=MyRemote` in
`scripts/config.local.sh` (git ignores it). The file is skipped whenever `TELEHAND_NAME` is set in
the environment, so a test copy never touches the copy that file describes.
