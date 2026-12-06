# Telehand protocol

The Mac helper listens on port **8377**. It serves the phone web app (files in `web/`),
a small pairing API, and one WebSocket that carries video down and input up.

## HTTP

| Request | Answer |
| --- | --- |
| `GET /` and other static paths | files from `web/` (`/` is `index.html`), `Cache-Control: no-cache` |
| `POST /api/pair` body `{"code":"123456","name":"iPhone"}` | `200 {"token":"<hex>","name":"<Mac name>"}`, `403 {"error":"wrong code"}`, `403 {"error":"pairing closed"}`, `429 {"error":"too many tries"}`. Must be sent as `Content-Type: application/json` |
| `GET /api/check?token=<hex>` | `200 {"ok":true,"name":"<Mac name>"}` or `401 {"ok":false}` |
| `GET /ws?token=<hex>` | WebSocket upgrade, or `401` when the token is unknown |

Pairing is closed until the user chooses "Pair a phone" in the helper's menu. That shows a 6-digit code which pairs one phone and expires after 5 minutes or 5 wrong tries. Every request must name the Mac in its `Host` header by localhost, one of its own addresses, its `.local` name or a `.ts.net` name. The token is kept by the phone
(localStorage) and sent on every WebSocket connect.

## WebSocket: Mac to phone

Text frames are JSON with a `t` field. Binary frames are video.

- `{"t":"hello","name":"My Mac","display":{"id":1,"w":1512,"h":982,"pw":3024,"ph":1964},"displays":[{"id":1,"name":"Built-in","w":1512,"h":982,"main":true}],"perm":{"screen":true,"input":true}}`
  sent once after connect. `w`,`h` are screen points (the unit for pointer moves); `pw`,`ph` are real pixels.
  Sent again after the phone switches display.
- `{"t":"video","codec":"avc1.640033","w":1512,"h":982,"desc":"<base64 avcC>"}` before the first H.264 key frame and whenever the stream changes.
  For JPEG: `{"t":"video","codec":"jpeg","w":1512,"h":982}`.
- Binary frame: byte 0 is the kind, the rest is the payload.
  - `1` H.264 key frame, `2` H.264 delta frame. Payload is AVCC (4-byte length-prefixed NAL units), to be used with the `desc` above as the WebCodecs `description`.
  - `3` one whole JPEG picture.
  Frames only arrive when the screen changes. A still screen sends nothing.
- `{"t":"cursor","x":0.5,"y":0.5}` pointer position on the shown display, 0..1 from top-left. Sent when it moves (about 30 a second at most). The pointer is also drawn into the video.
- `{"t":"apps","apps":[{"pid":123,"name":"Safari","active":true,"icon":"data:image/png;base64,..."}]}`
- `{"t":"clip","s":"text on the Mac clipboard"}`
- `{"t":"perm","screen":false,"input":true}` permission state on the Mac; sent when it changes or when something failed because of it.
- `{"t":"pong","n":7}`
- `{"t":"error","msg":"..."}`

## WebSocket: phone to Mac

All JSON text frames.

- `{"t":"start","codec":"h264","quality":"fast","fps":30}` start (or change) the video. `codec` is `h264` or `jpeg`. `quality` is `fast` (screen points size) or `sharp` (full pixels, H.264 only). JPEG is capped at 12 frames a second.
- `{"t":"stop"}` stop the video (app in background).
- `{"t":"keyframe"}` ask for a fresh key frame (after a decode error or dropped frames).
- `{"t":"move","x":0.25,"y":0.5}` put the pointer at this spot, 0..1.
- `{"t":"moveBy","dx":12,"dy":-3}` move the pointer by this many screen points.
- `{"t":"down","b":"left"}` and `{"t":"up","b":"left"}` press and release a button where the pointer is. `b` is `left`, `right` or `middle`. Optional `x`,`y` (0..1) move there first. Moves between down and up are a drag.
- `{"t":"click","b":"left","x":0.25,"y":0.5,"n":2}` press and release. `x`,`y` and `n` are optional. Without `n` the Mac counts double clicks itself from timing.
- `{"t":"scroll","dx":0,"dy":40}` scroll in points. Positive `dy` is what two fingers dragged down do on a Mac with natural scrolling (content moves down). Positive `dx` moves content right.
- `{"t":"text","s":"hello"}` type this text. Any language. `\n` presses Return.
- `{"t":"key","k":"Enter","mods":["cmd","shift"]}` press one key with optional modifiers (`cmd`, `ctrl`, `alt`, `shift`).
  Key names: single characters `a`-`z`, `0`-`9` and US punctuation, plus `Enter`, `Tab`, `Space`, `Backspace`, `Delete`, `Escape`,
  `ArrowUp`, `ArrowDown`, `ArrowLeft`, `ArrowRight`, `Home`, `End`, `PageUp`, `PageDown`, `F1` to `F12`.
- `{"t":"mod","k":"cmd","down":true}` hold a modifier key down (`down:false` lets it go). While held it applies to every key and pointer event, and things like the Cmd+Tab switcher stay open. The Mac lets go of everything when the phone disconnects.
- Pointer messages (`move`, `moveBy`, `down`, `up`, `click`, `scroll`) also take an optional `mods` list, for Cmd-click, Shift-click, Option-drag and so on. `down` also takes an optional `n` click count.
- `{"t":"apps"}` ask for the list of open apps.
- `{"t":"activate","pid":123}` bring that app to the front.
- `{"t":"clipGet"}` ask for the Mac clipboard text.
- `{"t":"clipSet","s":"text"}` put text on the Mac clipboard.
- `{"t":"display","id":2}` show another display.
- `{"t":"ping","n":7}`

## AI mode (Claude operates the Mac)

The phone has a Chat tab. Instructions go to a Claude agent running on the Mac (signed in through the
Mac's Claude Code, or with an API key stored on the Mac). The agent takes screenshots and uses the same mouse and keyboard
actions as the phone. Everything below rides on the same WebSocket, as JSON text frames with `t: "ai"`.

### Phone to Mac

- `{"t":"ai","op":"send","text":"open Safari and search for flights to Lisbon"}` a new instruction. If Claude is already working, it is queued as a follow-up.
- `{"t":"ai","op":"stop"}` stop what Claude is doing now.
- `{"t":"ai","op":"new"}` start a fresh chat. Claude forgets the earlier conversation.
- `{"t":"ai","op":"answer","id":"q1","allow":true}` answer an approval (`allow` true or false).
  For a question: `{"t":"ai","op":"answer","id":"q1","choice":"Yes, send it"}` or `{"t":"ai","op":"answer","id":"q1","text":"free text answer"}`.
- `{"t":"ai","op":"history"}` ask for the chat so far. The Mac answers with `aiHistory`.

### Mac to phone

- `{"t":"aiHistory","events":[ ...events as below... ],"state":"idle"}` the whole chat so far (at most the last 400 events) and the current state. Sent in answer to `history`.
- `{"t":"ai","ev":{...}}` one new event. Every event has `k` (kind) and `ts` (milliseconds since 1970):
  - `{"k":"user","text":"..."}` an instruction someone sent (echoed to every connected phone, including the sender, so do not also draw it locally).
  - `{"k":"text","text":"..."}` something Claude said. Plain text; may contain line breaks, `**bold**`, `` `code` `` and simple `- ` lists.
  - `{"k":"step","tool":"click","text":"Clicked the Send button"}` one action Claude took. `tool` is one of `screenshot`, `click`, `move`, `drag`, `scroll`, `type`, `key`, `open`, `apps`, `wait`, `display`, `bash`, `read`, `web`, `other`. Meant to be shown small, as an activity line.
  - `{"k":"ask","id":"q1","kind":"approve","title":"Run this terminal command?","detail":"ls -la ~/Desktop"}` Claude needs an Allow or Deny. With `"kind":"question"` it is a question: `title` is the question, `options` (optional list of strings) are suggested answers, and free text is also allowed.
  - `{"k":"asked","id":"q1","answer":"Allowed"}` that ask has been answered (by any phone). `answer` is `Allowed`, `Denied`, the chosen option, or the typed text.
    When approvals are switched off (see Claude settings), nothing is asked. The Mac then sends only
    `{"k":"asked","id":"auto-…","title":"Run this terminal command?","detail":"<the command or file>","answer":"Not asked"}`,
    with no `ask` before it, as a note of what ran unasked. Switching approvals off or on is noted the same way:
    `{"k":"asked","id":"approve-…","title":"Ask before commands and file changes","answer":"Switched off"}` (or `"Switched on"`).
  - `{"k":"state","state":"working"}` the state changed. `state` is `idle`, `working` (Claude is busy), `asking` (waiting for an answer) or `error`. Optional `text` gives a short note.
  - `{"k":"done","secs":14}` the run finished after that many seconds.
  - `{"k":"error","text":"Claude is not signed in on the Mac"}` something went wrong; the run is over.
  - `{"k":"reset"}` the chat was cleared (after `new`).

## Voice

Speaking an instruction: the phone records the microphone and sends the recording to the Mac, which
turns it into text. (Done on the Mac because speech recognition is not reliable inside a
home-screen web app.) Reading replies aloud is done on the phone itself with its own speech voice
and needs no messages.

- `hello` carries `"voice":{"ready":true,"langs":[{"id":"en-US","name":"English"}]}`. English is the only language now (the others were too slow); the Mac ignores `lang` in `voice` messages.
  `ready` is false, with a short `why`, when the Mac cannot transcribe (for example Speech Recognition is not allowed for Telehand).
  `langs` is what the Mac can transcribe, best first.
- Phone to Mac: `{"t":"voice","id":"v7","mime":"audio/mp4","lang":"en-US","data":"<base64 of the recording>"}`.
  One recording per message, at most 60 seconds and 2.5 MB of base64. `mime` is whatever the recorder produced
  (`audio/mp4` holding AAC on iPhone and on Chrome, `audio/webm` where AAC cannot be recorded); the Mac converts it. `lang` is one of the ids from `hello`.
- Mac to phone: `{"t":"voiceText","id":"v7","text":"open safari and search for flights"}` when it worked
  (text may be empty if nothing was heard), or `{"t":"voiceText","id":"v7","error":"..."}`.
  It usually answers within a second or two.

## Staying paired

Pairing sets a long-lived, HttpOnly cookie as well as returning the token, so that Safari and the
home-screen icon share one pairing.

- `GET /api/check` with no `token` answers from the cookie: `200 {"ok":true,"name":"<Mac name>","cookie":true}` or `401`.
- `GET /ws` with no `token` signs in with the cookie. It must be a same-origin page (the browser sends the cookie by itself).
- A phone that has a token keeps sending it as before; both ways work.
- `POST /api/forget` clears the cookie on this phone (used by "Forget this Mac").

## Lighter live picture, and choosing the Claude model

### Preview quality

`start` takes a third `quality`: `"preview"`. It is a small, light picture meant for watching in Chat:
at most 960 pixels wide, at most 10 frames a second, about a seventh of the data of `fast`.
The phone asks for `preview` whenever the picture is shown inside Chat (small or large), and for
`fast` or `sharp` in the Screen view. It sends `stop` whenever nobody is looking, so that the Mac's
upload is left free for Claude.

### Claude settings

- Phone to Mac: `{"t":"ai","op":"config","model":"claude-sonnet-5-5","effort":"low","approve":"ask"}`. Any field may be left out.
  `model` and `effort` apply from the next instruction; a run that is already going keeps them.
  `approve: "ask"` applies at once, in the middle of a run too; `approve: "auto"` applies from the next instruction.
- Mac to phone: `{"t":"ai","ev":{"k":"config","model":"claude-sonnet-5-5","effort":"low","approve":"ask","models":[...],"efforts":[...],"auth":"claude"}}`
  whenever the settings change (from any phone), and `aiHistory` carries the same object as `"config"`.
  - `models` is the list to offer, in order: `[{"id":"claude-haiku-5-5","name":"Fastest","note":"Haiku 5.5"},{"id":"claude-sonnet-5-5","name":"Balanced","note":"Sonnet 5.5"},{"id":"claude-opus-5-5","name":"Smartest","note":"Opus 5.5"}]`
  - `efforts` likewise: `[{"id":"low","name":"Quick"},{"id":"medium","name":"Normal"},{"id":"high","name":"Careful"}]`
  - `auth` says which sign-in Claude runs on: `"claude"` (the Mac's Claude Code sign-in) or `"api-key"`
    (a key stored on the Mac with `scripts/set-api-key.sh`). It is chosen on the Mac, so the phone only
    shows it. A helper that does not send it is an older one; the phone then shows nothing.
  - `approve` is `"ask"` (the default: terminal commands, file changes and the like wait for Allow) or
    `"auto"` (the person switched that off, and they run without asking). What is refused outright
    stays refused either way. A helper that does not send it is an older one, which always asks.
    The Mac accepts `"auto"` only from a page it can confirm is on another device, never from one
    open in a browser on the Mac itself: there the sender could be Claude working that browser.
    "Another device" means the connection's own address is not one of the Mac's, or the connection
    was made by Tailscale's program and the last `X-Forwarded-For` entry is not one of the Mac's
    addresses. A page that fails this gets the unchanged settings back with `"refused":"approve"`
    added, sent to it alone. The same setting can be changed in the helper's menu on the Mac.

### A page on the Mac itself

- Mac to page: `{"t":"local","why":"directly from this Mac"}`, once, right after `hello`, when the
  Mac takes the page to be open in a browser on the Mac itself. `why` says in words how the
  request came in; the page shows it. From such a page the Mac ignores the input messages (`move`, `moveBy`, `down`, `up`,
  `click`, `scroll`, `text`, `key`, `mod`), `activate`, `clipSet`, an `answer` with `"allow":true`,
  and `"approve":"auto"`. Everything else works, so it can watch, chat, answer questions and Deny.
  A helper started by hand with `--print-code` (a test copy) does not send it and ignores nothing.
  The copy the login item starts never honours `--print-code`, `--web` or `--port`.
  - `config` events are settings, not chat: they are not part of `aiHistory.events`.
