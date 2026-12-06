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
- **Pair a phone…** and the Wi-Fi option only open for the Mac's real mouse, trackpad or keyboard.
  A click that Claude makes, or one relayed from a phone, does not open them.
- **A page opened in a browser on the Mac itself is not a phone.** Claude can work a browser, so
  such a page may watch and chat but cannot tap Allow, work the mouse and keyboard, set the
  clipboard, switch apps, or switch approvals off. (A test copy started by hand with
  `--print-code` trusts its own Mac.)
- There is an option to allow phones on the same Wi-Fi without Tailscale. It is not encrypted and
  is off by default. Leave it off unless you know why you need it.

## What Claude may do

Every action Claude asks for is checked on the Mac before it happens.

| | |
| --- | --- |
| **Runs straight away** | Looking at the screen, clicking, typing, scrolling, opening ordinary apps, searching the web, reading files in its own empty work folder. |
| **Waits for you to tap Allow** | Terminal commands. Typing into a terminal app. Creating or changing files. Reading your own files. Opening a web address directly. Anything inside System Settings, Passwords, Keychain Access, Script Editor, Automator, Shortcuts, Console or Disk Utility. |
| **Refused** | Changing Telehand's own files. Commands too long to show in full on the phone. |

### Switching the Allow step off

**More → Claude → Ask before commands and file changes** is on unless you switch it off. Off means
everything in the "waits for you to tap Allow" row runs straight away: terminal commands, creating
and changing files, reading your own files, opening web addresses, and acting inside System
Settings, Passwords and the other system apps.

How it can be switched off, and by whom:

- **From a phone.** The Mac accepts it only when it can confirm the request came from another
  device. Over Wi-Fi that is the sender's address. Through Tailscale it is the sender Tailscale
  names, and that is believed only when the connection was made by Tailscale's own program: an app
  part carrying Tailscale's signature, or a daemon that `install.sh` accepted: one installed in
  the usual Homebrew, MacPorts or system folders, or running from there. The installer shows
  which, and asks before accepting one that was not there at the last install. Their identities
  are kept with the seal; a look-alike in the same place does not pass, and neither does a build
  with no code signature.
- **At the Mac**, with **Ask before commands and file changes** in the menu bar menu. It only
  obeys the Mac's real mouse, trackpad or keyboard.
- A page in a browser on the Mac itself can do neither. If the Mac cannot confirm that a request
  came from a phone, it refuses, and the menu is the way. This always happens when Tailscale runs
  as the system rather than as you, because the Mac cannot look at that program.
- Claude is given no way to switch it off, and is told not to try. See the limits below.
- Switching it back on is allowed from anywhere, and takes effect at once, in the middle of a task
  too. Switching it off takes effect from your next instruction, though the phone shows it at once.

What still protects you while it is off:

- **Commands that name Telehand's own things, or climb out of a folder with `..`, still ask.**
  That covers its folder, its app, its settings and its login items. This is a speed bump, not a
  wall: a command can reach a file without spelling out its name.
- **What ran unasked is written down** in three places: the chat ("Not asked", with the command or
  file under it when you tap the line), the agent's log, and
  `~/Library/Application Support/Telehand/ran-without-asking.log`, which New chat does not clear.
  The chat keeps only its last 400 lines and long file contents are cut short there; the log file
  has the whole text. Switching the setting off or on is written into the chat too.
- The phone shows "not asking" above the message box while it is off.
- Claude is told at the start of each such instruction that nobody is checking, and to ask you
  before destructive commands. That is an instruction to the model, not a lock.

What you give up, plainly:

- Nobody sees a command before it runs. A web page, email or file that Claude reads could talk it
  into running something harmful, and a command is usually finished before you could press Stop.
- Your files can be read and sent somewhere without a "command" ever appearing, because reading a
  file and opening a web address no longer ask either.
- One command can change Telehand itself, including the guards on this page, and can change
  anything else you can change: login items, shell settings, keys. After a task you do not trust,
  switch asking back on, run `./install.sh` again to put Telehand's own files back, and use
  **Forget this Mac** on each phone, then pair again. That repairs Telehand; it does not undo
  whatever else the command did.
- It stays off, for every paired phone, until someone switches it back on. It survives restarts.

### Stopping Claude

A task can be stopped at any moment, from the phone (the Stop button in the chat, on the live
picture and in the Screen view) or at the Mac (a small Stop Claude button that floats on the Mac's
screen while Claude works, and Stop Claude in the menu bar menu). The floating button only obeys
the Mac's real mouse or trackpad: clicks and drags made by Claude or relayed from a phone do
nothing to it, and Claude is told when one of its clicks landed there. If Claude does not stop
within about twelve seconds of a Stop, from the phone or the Mac, the helper ends it. The menu's
Stop Claude has no such guard, so Claude could choose it; that only stops Claude.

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
- **The phone page and the agent are sealed, and the seal has limits.** The phone page, the
  agent's code and `agent.json` sit in `~/Library/Application Support/Telehand`, an ordinary folder.
  Claude's file tools are refused there, but a file could still be changed through an ordinary app,
  for example by dragging one over another in Finder or editing one in a text editor. So
  `install.sh` takes a fingerprint of those files and keeps it in your keychain, and the helper
  compares before it serves the page, before it starts the agent, and at each new instruction. If a
  file was changed, added or removed (Finder's own `.DS_Store` files aside), the page is held back
  and Claude is not started, with a message to run `./install.sh` again. The seal stops a changed
  file from being used. It is not a wall, and it is only as strong as the rule that commands need
  your Allow:
  - **Whatever can run a command can seal again.** The seal is written by `install.sh`, so
    anything that manages to run a program as you can replace both the files and the seal. With
    asking switched off, that is any command.
  - **Opening things is not gated.** Claude can open files and apps the way you do, with a
    double-click or a shortcut. Opening a script or an app runs it, and no Allow is asked. This is
    the widest gap in the design. Do not let Claude work through content you do not trust.
  - **The copy you install from is not sealed.** `./install.sh` installs whatever is in your
    checkout of this repository. If that could have been changed, get a fresh copy first.
  - **Not covered:** the helper app itself (macOS ties its permissions to its signature, so a
    replaced app can no longer see the screen or click), the login item, the programs the agent is
    run with (Bun, Claude Code), the list of paired phones, the chat and the settings.
  - **The login item is a plain file.** The switches meant for testing (`--print-code`, `--web`,
    `--port`) are ignored by the copy the login item starts, so editing that file cannot turn the
    guards off that way. It could still be edited to start some other program at login.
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
