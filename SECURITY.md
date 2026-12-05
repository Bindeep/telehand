# Security

Telehand gives a phone full control of a Mac, and lets an AI model operate it. Read this before
you install it, and decide whether the trade-offs suit you.

## Reporting a problem

Please do not open a public issue for a security problem. Use GitHub's **Report a vulnerability**
button on this repository (Security tab), so it can be fixed before it is public.

## Who can reach the Mac

- The helper listens only on the Mac itself (`127.0.0.1`). It is reached from outside through
  Tailscale, so only devices signed in to your own Tailscale account can connect. Never switch on
  Tailscale **Funnel** for it: that would expose the Mac to the internet.
- A phone must also pair once with a 6-digit code. Pairing is closed until you choose
  **Pair a phone…** on the Mac; the code works once, for five minutes, and the window closes after
  five wrong tries.
- After pairing, the phone holds a long random token. The Mac stores only a hash of it.
- There is an option to allow phones on the same Wi-Fi without Tailscale. It is not encrypted and
  is off by default. Leave it off unless you know why you need it.

## What Claude may do

Every action Claude asks for is checked on the Mac before it happens.

| | |
| --- | --- |
| **Runs straight away** | Looking at the screen, clicking, typing, scrolling, opening ordinary apps, searching the web, reading files in its own empty work folder. |
| **Waits for you to tap Allow** | Terminal commands. Typing into a terminal app. Creating or changing files. Reading your own files. Opening a web address directly. Anything inside System Settings, Passwords, Keychain Access, Script Editor, Automator, Shortcuts, Console or Disk Utility. |
| **Refused** | Changing Telehand's own files. Commands too long to show in full on the phone. |

Other guards:

- Keystrokes are only sent if the app Claude named is the one in front at that instant.
- If someone is using the Mac's real keyboard or mouse, Claude holds off.
- A click only counts on the display Claude last looked at.
- The Mac's own Claude Code settings, rules and tools are not loaded; the agent gets a fixed, small
  set of tools.
- Your instruction reaches Claude exactly as written. Claude Code's own shortcuts are switched off:
  an `@` in front of a file path does not attach that file, and a leading `/` is not a command.
  Versions of Claude Code too old to honour this are refused.

## What these guards do not cover

Be clear-eyed about these.

- **Clicking and typing in ordinary apps is not gated.** Claude can send a message, delete a file
  in Finder, or press Buy in a browser without an approval step. It is instructed to ask you
  before anything that cannot be undone or that reaches other people, but that is an instruction
  to the model, not a lock.
- **Text on the screen can try to steer Claude.** A web page, email or document might contain
  text written to look like instructions. Claude is told that only you give instructions, and the
  approval step limits the damage, but treat this as a real risk. Do not point it at content you
  do not trust while it has access to things that matter.
- **The terminal guard works by app name.** A terminal inside another app, such as an editor's
  built-in terminal, is not recognised, so Claude could type commands there without a card.
- **Screenshots go to the model provider.** For Claude to see the screen, pictures of it are sent
  to Anthropic under the sign-in you chose. Whatever is on screen during a task is included.
- **A stored API key.** If you use `scripts/set-api-key.sh`, the key is kept in your macOS login
  keychain and handed to the Claude process when a task starts. It is not written to a file or a
  log, and commands Claude runs do not get it in their environment. It is not hidden from other
  programs running as you: they can ask the keychain for it the same way Telehand does.
- **Your voice** is turned into text on the Mac by Apple's on-device recognizer and is not sent
  anywhere.
- **The chat is saved on the Mac** in plain text, in
  `~/Library/Application Support/Telehand/chat.json`.
- **The local signing identity.** `scripts/setup-signing.sh` creates a signing key so that macOS
  keeps the helper's permissions across updates. Anything that can use that key can produce an
  app macOS treats as Telehand, with its permissions. The build locks the key's keychain after
  each use. If that worries you, skip the script and re-grant permissions after each build.
- **Other software on the Mac.** A program already running as you can read the token store and the
  chat, as it can read your other files. Telehand does not defend against software that is
  already running under your account.

## Untested

- What happens when the Mac is locked or asleep.
- Macs with an Intel processor, and macOS versions before 26.
