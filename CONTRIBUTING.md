# Contributing

Thanks for wanting to help. This is a small project, so the process is light.

## Before you start

- For anything bigger than a small fix, open an issue first and describe what you want to change.
- Security problems: do not open a public issue. See [SECURITY.md](SECURITY.md).

## Working on it

- The three parts and how they talk are described in [docs/HOW-IT-WORKS.md](docs/HOW-IT-WORKS.md).
  Every message between them is listed in [PROTOCOL.md](PROTOCOL.md). If you change a message,
  change that file in the same pull request.
- The phone app can be developed without a Mac helper, against the test server:

  ```
  bun mock/mock.ts
  ```

  Then open `http://127.0.0.1:8399` and pair with the code `123456`. The test server plays a
  scripted run, so you can work on the chat, approvals and live picture without anything touching
  your real Mac.
- To try the phone app in Chrome on an Android emulator, with the test server running:

  ```
  adb reverse tcp:8399 tcp:8399
  ```

  Then open `http://localhost:8399` in the emulator's Chrome. Use `localhost`, not the Mac's
  address: Chrome only allows the video decoder and the microphone on a secure address, and
  `localhost` counts as one. Start the emulator with `-gpu host`; with software graphics the page
  is drawn with ghost copies of its text. The emulator's own video decoder also garbles every
  second frame, so switch on **More → Picture → Fix wrong colours** there.
- The installed phone page and agent are sealed (see SECURITY.md): the helper stops using them if
  a file is changed in place. Change the files in this repository and run `./install.sh --web` or
  `./install.sh --agent`, which seals them again. To work on the page against a real helper
  without reinstalling each time, start a test copy with `--web <folder>`; a page served that way
  is not checked.
- The helper builds with `./build.sh` and installs with `./install.sh`. To try a change without
  touching the copy you use every day, install a separate test copy; see "A second copy, for
  testing" at the end of [docs/INSTALL.md](docs/INSTALL.md).

## What a good change looks like

- It keeps the safety rules intact: nothing that runs commands, changes files or types into a
  terminal may skip the approval step. Changes to `agent/agent.ts` in the `judge` and `gate`
  functions get extra scrutiny.
- It has been run for real. Say in the pull request what you tried and what you saw.
- It contains nothing personal: no machine names, network names, tokens, or real screenshots.
  Use the test server's pictures for screenshots.
