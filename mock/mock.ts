// Mock Telehand helper for testing the phone app without the real Mac helper.
//   bun mock/mock.ts            (port 8399, pairing code 123456)
// Serves web/, pairing, and a WebSocket that plays test frames (JPEG, or H.264 when asked).
// Extra test-only addresses:  /_log  /_log?clear=1  /_perm?screen=0&input=1  /_kick
// AI mode: a scripted Claude run answers every "send".  /_ai?fill=200 loads a long chat,
// /_ai?clear=1 empties it, /_ai?speed=0.2 plays runs five times faster, /_ai?error=1 ends the next run with an error.
// Voice: every "voice" recording is answered with a canned sentence after about 1.2 s.
//   /_voice?empty=1 (hears nothing)  ?error=1  ?slow=1 (never answers)  ?delay=8000  ?ready=0 (Mac cannot transcribe)  ?reset=1
//   /_net?pong=0 stops answering pings;  /_net?forget=0 makes /api/forget fail, as if the Mac were out of reach
// Stream: every "start" (with its quality and fps) and every "stop" is in /_log, in order; /_log?stream=1 gives just those.
// Claude settings: "config" in aiHistory and as events; /_ai?noconfig=1 leaves it out, like an older helper.
// /_ai?auth=api-key or =claude sets which sign-in it reports; =none reports neither.
// /_ai?local=1 makes it refuse to switch approvals off, as the real helper does for a page open on the Mac itself.
// /_drive, /_drive.js, /_report: run a test script inside the page on a device that has no console (see below).
// Staying paired: pairing sets a cookie; /api/check and /ws accept it without a token; /api/forget clears it.
import { readdirSync, readFileSync, existsSync } from "fs";
import { join, normalize, extname } from "path";

const PORT = Number(process.env.PORT || 8399);
const ROOT = join(import.meta.dir, "..");
const WEB = join(ROOT, "web");
const FRAMEDIR = join(import.meta.dir, "frames");
const CODE = "123456";
const TOKEN = "mocktoken0123456789abcdef";
const NAME = "Mock MacBook Pro";

const jpegs = readdirSync(FRAMEDIR).filter((f) => f.endsWith(".jpg")).sort().map((f) => readFileSync(join(FRAMEDIR, f)));

// ---- H.264 test clip: split the Annex B file into frames and build the avcC box ----
type H264 = { codec: string; desc: string; frames: { key: boolean; data: Uint8Array }[] };
function loadH264(): H264 | null {
  const p = join(FRAMEDIR, "clip.h264");
  if (!existsSync(p)) return null;
  const b = readFileSync(p);
  const nals: Uint8Array[] = [];
  let i = 0, start = -1;
  while (i + 3 <= b.length) {
    const sc3 = b[i] === 0 && b[i + 1] === 0 && b[i + 2] === 1;
    if (sc3) {
      if (start >= 0) { let end = i; while (end > start && b[end - 1] === 0) end--; nals.push(b.subarray(start, end)); }
      start = i + 3;
      i += 3;
    } else i++;
  }
  if (start >= 0) nals.push(b.subarray(start));
  let sps: Uint8Array | null = null, pps: Uint8Array | null = null;
  const frames: { key: boolean; parts: Uint8Array[] }[] = [];
  for (const n of nals) {
    const type = n[0] & 0x1f;
    if (type === 7) { sps = sps || n; continue; }
    if (type === 8) { pps = pps || n; continue; }
    if (type !== 1 && type !== 5) continue;
    const firstSlice = (n[1] & 0x80) !== 0; // first_mb_in_slice == 0
    if (firstSlice || !frames.length) frames.push({ key: type === 5, parts: [] });
    frames[frames.length - 1].parts.push(n);
  }
  if (!sps || !pps || !frames.length) return null;
  const avcc = [1, sps[1], sps[2], sps[3], 0xff, 0xe1, sps.length >> 8, sps.length & 255, ...sps, 1, pps.length >> 8, pps.length & 255, ...pps];
  if ([100, 110, 122, 144].includes(sps[1])) avcc.push(0xfd, 0xf8, 0xf8, 0);
  const hex = (v: number) => v.toString(16).padStart(2, "0");
  return {
    codec: `avc1.${hex(sps[1])}${hex(sps[2])}${hex(sps[3])}`,
    desc: Buffer.from(avcc).toString("base64"),
    frames: frames.map((f) => {
      const len = f.parts.reduce((a, p) => a + 4 + p.length, 0);
      const out = new Uint8Array(len);
      const dv = new DataView(out.buffer);
      let o = 0;
      for (const p of f.parts) { dv.setUint32(o, p.length); out.set(p, o + 4); o += 4 + p.length; }
      return { key: f.key, data: out };
    }),
  };
}
const h264 = loadH264();
console.log(`frames: ${jpegs.length} jpeg, h264: ${h264 ? `${h264.frames.length} frames ${h264.codec}` : "none"}`);

const svgIcon = (color: string, letter: string) =>
  "data:image/svg+xml;base64," + Buffer.from(
    `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64"><rect width="64" height="64" rx="14" fill="${color}"/><text x="32" y="43" font-size="30" font-family="Helvetica" font-weight="700" text-anchor="middle" fill="#fff">${letter}</text></svg>`,
  ).toString("base64");
const APPS = [
  ["Finder", "#2f7cf6"], ["Safari", "#1c9cf6"], ["Terminal", "#22252b"], ["Claude", "#d97757"], ["Xcode", "#1575f9"], ["Notes", "#f7c948"],
  ["Mail", "#2a8cf7"], ["Messages", "#34c759"], ["Visual Studio Code", "#2c8fe0"], ["System Settings", "#8e8e93"], ["Music", "#fa2d48"], ["Preview", "#5f8fd9"],
].map(([name, color], i) => ({ pid: 400 + i, name, active: i === 2, icon: i === 9 ? "" : svgIcon(color, name[0]) }));

const displays = [
  { id: 1, name: "Built-in Retina Display", w: 1512, h: 982, main: true },
  { id: 2, name: "Studio Display", w: 2560, h: 1440, main: false },
];
let perm = { screen: true, input: true };
const VOICE_LANGS = [{ id: "en-US", name: "English" }];
const voiceTest = { empty: false, error: false, slow: false, ready: true, delay: 1200 };
const net = { pong: true, forget: true }; // /_net?pong=0 drops pings; /_net?forget=0 makes /api/forget fail like an unreachable Mac
const COOKIE = "pm_pair";
const hasCookie = (req: Request) => (req.headers.get("cookie") || "").split(/;\s*/).includes(`${COOKIE}=${TOKEN}`);
const voiceInfo = () => voiceTest.ready
  ? { ready: true, langs: VOICE_LANGS }
  : { ready: false, why: "Speech Recognition is not allowed for Telehand on the Mac.", langs: VOICE_LANGS };
let clip = "Text that was on the Mac clipboard";
const log: any[] = [];
const sockets = new Set<any>();

type Sock = { timer: any; codec: string; idx: number; cursor: { x: number; y: number }; display: number };

// ---- AI mode: one shared chat, like the real helper ----
const aiLog: any[] = [];
let aiState = "idle";
let aiRun = 0;            // goes up when a run is stopped or the chat is reset, which ends the script in flight
let aiBusy = false;
let aiSpeed = Number(process.env.MOCK_AI_SPEED || 1);
let aiFailNext = false;
let askSeq = 0;
const aiQueue: string[] = [];
const aiWaiting = new Map<string, (a: any) => void>();
const aiCursor = { x: 0.5, y: 0.5 };
// Claude settings (PROTOCOL.md): which model and how hard it thinks. /_ai?noconfig=1 behaves like an older helper.
let driveScript = "", driveReports: string[] = []; // see /_drive below
let aiLocal = false; // /_ai?local=1: behave as if the page were open on the Mac itself
const aiConfig = {
  model: "claude-opus-5-5", effort: "medium", approve: "ask", // "auto": approvals switched off, nothing waits for Allow
  models: [{ id: "claude-haiku-5-5", name: "Fastest", note: "Haiku 5.5" }, { id: "claude-sonnet-5-5", name: "Balanced", note: "Sonnet 5.5" }, { id: "claude-opus-5-5", name: "Smartest", note: "Opus 5.5" }],
  efforts: [{ id: "low", name: "Quick" }, { id: "medium", name: "Normal" }, { id: "high", name: "Careful" }],
  auth: "claude" as string | undefined,   // /_ai?auth=api-key, =claude, or =none for a helper that does not say
};
let aiNoConfig = false;

function aiEmit(ev: any) {
  ev.ts = Date.now();
  aiLog.push(ev);
  if (aiLog.length > 400) aiLog.splice(0, aiLog.length - 400);
  if (ev.k === "state") aiState = ev.state;
  const msg = JSON.stringify({ t: "ai", ev });
  for (const ws of sockets) ws.send(msg);
}
const aiSleep = (ms: number) => new Promise((r) => setTimeout(r, ms * aiSpeed));
function aiAsk(ev: any): Promise<any> {
  const id = "q" + ++askSeq;
  aiEmit({ k: "ask", id, ...ev });
  aiEmit({ k: "state", state: "asking" });
  return new Promise((resolve) => aiWaiting.set(id, (a) => { aiWaiting.delete(id); resolve({ id, ...a }); }));
}

const LONG_COMMAND = `cd ~/Projects/my-website && \\
  git fetch --all --prune && \\
  git status --short --branch && \\
  find . -name "*.log" -not -path "./node_modules/*" -mtime +14 -print0 | xargs -0 ls -lh && \\
  du -sh node_modules .next public/uploads 2>/dev/null | sort -h && \\
  echo "This is a deliberately long line to check wrapping inside the approval card on a narrow phone: aVeryLongUnbrokenTokenThatHasNoSpacesAtAllAndMustStillWrapInsideTheBoxWithoutPushingThePageSideways"`;

async function aiPlay(text: string) {
  const run = ++aiRun;
  const live = () => run === aiRun;
  const t0 = Date.now();
  // Each step moves the Mac pointer somewhere new, gliding there, so a phone watching can follow it.
  const glide = async (tx: number, ty: number, ms: number) => {
    const from = { ...aiCursor };
    const n = 5;
    for (let i = 1; i <= n && live(); i++) {
      await aiSleep(ms / n);
      aiCursor.x = from.x + ((tx - from.x) * i) / n;
      aiCursor.y = from.y + ((ty - from.y) * i) / n;
      const msg = JSON.stringify({ t: "cursor", x: +aiCursor.x.toFixed(4), y: +aiCursor.y.toFixed(4) });
      for (const ws of sockets) { ws.data.cursor = { ...aiCursor }; ws.send(msg); }
    }
  };
  let stepNo = 0;
  const step = async (tool: string, label: string, ms = 520) => {
    stepNo++;
    const moves = tool !== "wait" && tool !== "screenshot" && tool !== "read" && tool !== "web";
    if (moves) await glide(0.12 + ((stepNo * 37) % 76) / 100, 0.14 + ((stepNo * 53) % 70) / 100, ms); else await aiSleep(ms);
    if (live()) aiEmit({ k: "step", tool, text: label });
    return live();
  };
  aiBusy = true;
  aiEmit({ k: "state", state: "working" });
  await aiSleep(600); if (!live()) return;
  aiEmit({ k: "text", text: "I'll take a look at the screen first, then do it step by step." });
  const first: [string, string][] = [
    ["screenshot", "Took a screenshot"], ["apps", "Checked which apps are open"], ["open", "Opened Safari"],
    ["click", "Clicked the address bar"], ["type", "Typed “" + text.slice(0, 40) + "”"], ["key", "Pressed Return"],
    ["wait", "Waited 2 seconds for the page to load"], ["scroll", "Scrolled down the results"], ["screenshot", "Took a screenshot"],
    ["move", "Moved the pointer to the first result"], ["drag", "Dragged the window to the left half of the screen"],
    ["display", "Switched to the Studio Display"], ["web", "Read the page at example.com/flights"],
  ];
  for (const [tool, label] of first) if (!(await step(tool, label))) return;
  if (aiFailNext) {
    aiFailNext = false;
    await aiSleep(400); if (!live()) return;
    aiEmit({ k: "error", text: "Claude is not signed in on the Mac. Open Terminal on the Mac and run claude to sign in again." });
    aiEmit({ k: "state", state: "error", text: "Claude is not signed in on the Mac." });
    aiBusy = false;
    return;
  }
  await aiSleep(500); if (!live()) return;
  aiEmit({ k: "text", text: "To check the project I need to run a command in Terminal." });
  let a1: any;
  if (aiConfig.approve === "auto") {
    // Approvals are switched off: nothing waits, and the chat only notes what ran unasked.
    a1 = { allow: true };
    aiEmit({ k: "asked", id: "auto-" + Date.now(), title: "Run this terminal command?", detail: LONG_COMMAND, answer: "Not asked" });
  } else {
    a1 = await aiAsk({ kind: "approve", title: "Run this terminal command?", detail: LONG_COMMAND });
    if (!live()) return;
    aiEmit({ k: "asked", id: a1.id, answer: a1.allow ? "Allowed" : "Denied" });
    aiEmit({ k: "state", state: "working" });
  }
  if (a1.allow) {
    if (!(await step("bash", "Ran the command in Terminal", 900))) return;
    if (!(await step("read", "Read the output (38 lines)"))) return;
  } else {
    await aiSleep(400); if (!live()) return;
    aiEmit({ k: "text", text: "Okay, I won't run that. I'll use what is on the screen instead." });
  }
  if (!(await step("screenshot", "Took a screenshot"))) return;
  if (!(await step("click", "Clicked the Search button"))) return;
  if (!(await step("other", "Compared the three cheapest results"))) return;
  const a2 = await aiAsk({ kind: "question", title: "Which result should I open?", options: ["The cheapest one (Northwind Air, $89)", "The earliest flight (Skyline Air, 6:45 am)", "Neither, just list them for me"] });
  if (!live()) return;
  aiEmit({ k: "asked", id: a2.id, answer: a2.choice || a2.text || "Answered" });
  aiEmit({ k: "state", state: "working" });
  if (!(await step("click", "Opened the result you picked"))) return;
  if (!(await step("screenshot", "Took a screenshot", 700))) return;
  await aiSleep(600); if (!live()) return;
  aiEmit({ k: "text", text: "**Done.** Here is what I found:\n\n- Cheapest: **$89** on Northwind Air, leaving 9:10 am\n- Earliest: Skyline Air at 6:45 am\n- The page is open in Safari, in the tab `Flights to Lisbon`\n\nTell me if you want me to go on to the booking page. I have not entered any payment details." });
  aiEmit({ k: "done", secs: Math.max(1, Math.round((Date.now() - t0) / 1000)) });
  aiEmit({ k: "state", state: "idle" });
  aiBusy = false;
}

async function aiPump() {
  if (aiBusy) return;
  while (aiQueue.length) {
    const text = aiQueue.shift()!;
    await aiPlay(text);
    if (aiBusy) return; // the run was stopped or reset; whoever did that cleans up
  }
}

function aiStop(reset: boolean) {
  const was = aiBusy;
  aiRun++;
  aiBusy = false;
  aiQueue.length = 0;
  for (const [, fn] of [...aiWaiting]) fn({ stopped: true });
  aiWaiting.clear();
  if (reset) {
    aiLog.length = 0;
    aiState = "idle";
    const msg = JSON.stringify({ t: "ai", ev: { k: "reset", ts: Date.now() } });
    for (const ws of sockets) ws.send(msg);
    return;
  }
  if (was) {
    aiEmit({ k: "text", text: "Stopped. I left everything as it was at that point." });
    aiEmit({ k: "done", secs: 3 });
    aiEmit({ k: "state", state: "idle" });
  }
}

function aiMessage(ws: any, m: any) {
  switch (m.op) {
    case "history": ws.send(JSON.stringify({ t: "aiHistory", events: aiLog.slice(-400), state: aiState, ...(aiNoConfig ? {} : { config: aiConfig }) })); break;
    case "config": {
      if (aiNoConfig) break;
      if (aiConfig.models.some((x) => x.id === m.model)) aiConfig.model = m.model;
      if (aiConfig.efforts.some((x) => x.id === m.effort)) aiConfig.effort = m.effort;
      let refused = false;
      if ((m.approve === "ask" || m.approve === "auto") && m.approve !== aiConfig.approve) {
        // The real helper lets only a phone switch approvals off, never a browser on the Mac itself. /_ai?local=1 plays that browser.
        if (m.approve === "auto" && aiLocal) refused = true;
        else {
          aiConfig.approve = m.approve;
          aiEmit({ k: "asked", id: "approve-" + Date.now(), title: "Ask before commands and file changes", answer: m.approve === "auto" ? "Switched off" : "Switched on" });
        }
      }
      if (refused) ws.send(JSON.stringify({ t: "ai", ev: { k: "config", ...aiConfig, refused: "approve", ts: Date.now() } }));
      const msg = JSON.stringify({ t: "ai", ev: { k: "config", ...aiConfig, ts: Date.now() } }); // a setting, not chat: not kept in the log
      for (const s of sockets) s.send(msg);
      break;
    }
    case "send":
      if (typeof m.text !== "string" || !m.text.trim()) break;
      aiEmit({ k: "user", text: m.text });
      aiQueue.push(m.text);
      aiPump();
      break;
    case "stop": aiStop(false); break;
    case "new": aiStop(true); break;
    case "answer": { const fn = aiWaiting.get(String(m.id)); if (fn) fn(m); break; }
  }
}

function aiFill(n: number) {
  aiStop(true);
  const tools = ["screenshot", "click", "type", "key", "scroll", "open", "wait", "move", "drag", "bash", "read", "web", "apps", "display", "other"];
  let ts = Date.now() - n * 4000, i = 0, q = 0;
  const add = (ev: any) => { ev.ts = (ts += 4000); aiLog.push(ev); i++; };
  while (i < n) {
    add({ k: "user", text: q % 3 === 0 ? "Open Mail and tell me if anything from the bank came in today, then archive the newsletters I never read" : "And now check item " + (q + 1) });
    add({ k: "text", text: "On it. I'll open the app and look." });
    const steps = 3 + (q * 5) % 14;
    for (let j = 0; j < steps && i < n; j++) add({ k: "step", tool: tools[(q + j) % tools.length], text: ["Took a screenshot", "Clicked the Inbox", "Typed “bank”", "Pressed Return", "Scrolled the list"][j % 5] + " (" + (j + 1) + ")" });
    if (q % 4 === 1) { add({ k: "ask", id: "h" + q, kind: "approve", title: "Run this terminal command?", detail: "ls -la ~/Downloads | head -20" }); add({ k: "asked", id: "h" + q, answer: q % 8 === 1 ? "Allowed" : "Denied" }); }
    add({ k: "text", text: "**Result " + (q + 1) + ".** Two messages matched:\n- `Statement for November` from the bank, 9:14 am\n- A one-time code, already expired\n\nA longer paragraph follows so the list has realistic variety in height. Nothing was deleted, and the newsletters were moved to the archive folder as you asked." });
    add({ k: "done", secs: 8 + q * 7 });
    q++;
  }
}

const hello = (d: Sock) => {
  const disp = displays.find((x) => x.id === d.display)!;
  return JSON.stringify({ t: "hello", name: NAME, display: { id: disp.id, w: disp.w, h: disp.h, pw: disp.w * 2, ph: disp.h * 2 }, displays, perm, voice: voiceInfo() });
};

function startStream(ws: any) {
  const d: Sock = ws.data;
  clearInterval(d.timer);
  d.idx = 0;
  const useH = d.codec === "h264" && h264;
  ws.send(JSON.stringify(useH ? { t: "video", codec: h264!.codec, w: 1512, h: 982, desc: h264!.desc } : { t: "video", codec: "jpeg", w: 1512, h: 982 }));
  const tick = () => {
    if (!perm.screen) return;
    if (useH) {
      const f = h264!.frames[d.idx % h264!.frames.length];
      const out = new Uint8Array(f.data.length + 1);
      out[0] = f.key ? 1 : 2;
      out.set(f.data, 1);
      ws.send(out);
    } else {
      const j = jpegs[d.idx % jpegs.length];
      const out = new Uint8Array(j.length + 1);
      out[0] = 3;
      out.set(j, 1);
      ws.send(out);
    }
    d.idx++;
  };
  tick();
  d.timer = setInterval(tick, 125);
}

const TYPES: Record<string, string> = { ".html": "text/html; charset=utf-8", ".js": "text/javascript; charset=utf-8", ".css": "text/css; charset=utf-8", ".json": "application/json", ".png": "image/png" };
const json = (o: any, status = 200) => new Response(JSON.stringify(o), { status, headers: { "Content-Type": "application/json", "Cache-Control": "no-store" } });

Bun.serve<Sock, {}>({
  port: PORT,
  hostname: "127.0.0.1",
  async fetch(req, server) {
    const url = new URL(req.url);
    const p = url.pathname;
    if (p === "/ws") {
      const tok = url.searchParams.get("token");
      if (tok === null ? !hasCookie(req) : tok !== TOKEN) return new Response("unauthorized", { status: 401 });
      const ok = server.upgrade(req, { data: { timer: null, codec: "jpeg", idx: 0, cursor: { x: 0.5, y: 0.5 }, display: 1 } });
      return ok ? undefined : new Response("upgrade failed", { status: 400 });
    }
    if (p === "/api/pair" && req.method === "POST") {
      const body: any = await req.json().catch(() => ({}));
      log.push({ http: "pair", code: body.code, name: body.name });
      if (body.code !== CODE) return json({ error: "wrong code" }, 403);
      const res = json({ token: TOKEN, name: NAME });
      res.headers.set("Set-Cookie", `${COOKIE}=${TOKEN}; Max-Age=315360000; Path=/; HttpOnly; SameSite=Strict`);
      return res;
    }
    if (p === "/api/check") {
      const tok = url.searchParams.get("token");
      if (tok !== null) return tok === TOKEN ? json({ ok: true, name: NAME }) : json({ ok: false }, 401);
      return hasCookie(req) ? json({ ok: true, name: NAME, cookie: true }) : json({ ok: false }, 401);
    }
    if (p === "/_net") {
      const q = url.searchParams;
      if (q.has("pong")) net.pong = q.get("pong") !== "0";
      if (q.has("forget")) net.forget = q.get("forget") !== "0";
      return json(net);
    }
    if (p === "/api/forget" && req.method === "POST") {
      const body: any = await req.json().catch(() => null);
      log.push({ http: "forget", ok: net.forget, body });
      if (!net.forget) return new Response("unreachable", { status: 503 });
      const res = json({ ok: true });
      res.headers.set("Set-Cookie", `${COOKIE}=; Max-Age=0; Path=/; HttpOnly; SameSite=Strict`);
      return res;
    }
    if (p === "/_voice") {
      const q = url.searchParams;
      if (q.has("reset")) Object.assign(voiceTest, { empty: false, error: false, slow: false, ready: true, delay: 1200 });
      if (q.has("delay")) voiceTest.delay = Number(q.get("delay")) || 1200;
      for (const k of ["empty", "error", "slow"] as const) if (q.has(k)) voiceTest[k] = q.get(k) !== "0";
      if (q.has("ready")) voiceTest.ready = q.get("ready") !== "0";
      if (q.has("ready") || q.has("reset")) for (const ws of sockets) ws.send(hello(ws.data));
      return json(voiceTest);
    }
    if (p === "/_log") {
      const only = url.searchParams.has("stream");
      const out = json(only ? log.filter((m) => m.t === "start" || m.t === "stop").map((m) => (m.t === "start" ? `start ${m.codec} ${m.quality} ${m.fps}` : "stop")) : log.slice());
      if (url.searchParams.has("clear")) log.length = 0;
      return out;
    }
    if (p === "/_perm") {
      perm = { screen: url.searchParams.get("screen") !== "0", input: url.searchParams.get("input") !== "0" };
      for (const ws of sockets) ws.send(JSON.stringify({ t: "perm", ...perm }));
      return json(perm);
    }
    if (p === "/_kick") { for (const ws of [...sockets]) ws.close(); return json({ kicked: true }); }
    // Driving the page on a real phone or a simulator, where there is no console to type into:
    // POST a script to /_drive, open the page as /?drive=1 and it runs that script after loading;
    // the script reports with POST /_report, and GET /_report reads back what it said.
    if (p === "/_drive" && req.method === "POST") { driveScript = await req.text(); driveReports = []; return json({ ok: true, bytes: driveScript.length }); }
    if (p === "/_drive.js") return new Response(driveScript, { headers: { "Content-Type": "text/javascript; charset=utf-8", "Cache-Control": "no-store" } });
    if (p === "/_report" && req.method === "POST") { driveReports.push(await req.text()); return json({ ok: true }); }
    if (p === "/_report") return json(driveReports);
    if (p === "/_ai") {
      const q = url.searchParams;
      if (q.has("speed")) aiSpeed = Number(q.get("speed")) || 1;
      if (q.has("noconfig")) aiNoConfig = q.get("noconfig") !== "0";
      if (q.has("local")) aiLocal = q.get("local") !== "0";
      if (q.has("auth")) {
        aiConfig.auth = q.get("auth") === "none" ? undefined : q.get("auth") === "api-key" ? "api-key" : "claude";
        if (!aiNoConfig) for (const ws of sockets) ws.send(JSON.stringify({ t: "ai", ev: { k: "config", ...aiConfig, ts: Date.now() } }));
      }
      if (q.has("error")) aiFailNext = true;
      if (q.has("clear")) aiStop(true);
      if (q.has("fill")) aiFill(Number(q.get("fill")) || 200);
      return json({ events: aiLog.length, state: aiState, speed: aiSpeed, busy: aiBusy, config: { model: aiConfig.model, effort: aiConfig.effort } });
    }
    const rel = normalize(p === "/" ? "/index.html" : decodeURIComponent(p));
    if (rel.includes("..")) return new Response("no", { status: 400 });
    const file = join(WEB, rel);
    if (!existsSync(file)) return new Response("not found", { status: 404 });
    if (rel === "/index.html" && url.searchParams.has("drive")) { // the page, plus the test script from /_drive
      const html = readFileSync(file, "utf8").replace("</body>", '<script src="/_drive.js"></script></body>');
      return new Response(html, { headers: { "Content-Type": TYPES[".html"], "Cache-Control": "no-store" } });
    }
    return new Response(readFileSync(file), { headers: { "Content-Type": TYPES[extname(file)] || "application/octet-stream", "Cache-Control": "no-cache" } });
  },
  websocket: {
    open(ws) {
      sockets.add(ws);
      ws.send(hello(ws.data));
    },
    message(ws, raw) {
      let m: any;
      try { m = JSON.parse(String(raw)); } catch { return; }
      const d = ws.data;
      if (m.t === "voice") { // keep the recording itself out of the log
        const brief = { t: "voice", id: m.id, mime: m.mime, lang: m.lang, b64len: String(m.data || "").length };
        log.push(brief); console.log(JSON.stringify(brief));
      } else if (m.t !== "ping") { log.push(m); console.log(JSON.stringify(m)); }
      const sendCursor = () => ws.send(JSON.stringify({ t: "cursor", x: +d.cursor.x.toFixed(4), y: +d.cursor.y.toFixed(4) }));
      const disp = displays.find((x) => x.id === d.display)!;
      switch (m.t) {
        case "ping": if (net.pong) ws.send(JSON.stringify({ t: "pong", n: m.n })); break;
        case "start": d.codec = m.codec; startStream(ws); break;
        case "stop": clearInterval(d.timer); d.timer = null; break;
        case "keyframe": if (d.timer) d.idx = 0; break; // frame 0 of the clip is a key frame
        case "move": d.cursor = { x: m.x, y: m.y }; sendCursor(); break;
        case "moveBy":
          d.cursor.x = Math.min(1, Math.max(0, d.cursor.x + m.dx / disp.w));
          d.cursor.y = Math.min(1, Math.max(0, d.cursor.y + m.dy / disp.h));
          sendCursor();
          break;
        case "down": case "click": if (m.x != null) { d.cursor = { x: m.x, y: m.y }; sendCursor(); } break;
        case "apps": ws.send(JSON.stringify({ t: "apps", apps: APPS })); break;
        case "activate": for (const a of APPS) a.active = a.pid === m.pid; break;
        case "clipGet": ws.send(JSON.stringify({ t: "clip", s: clip })); break;
        case "clipSet": clip = String(m.s); break;
        case "display": if (displays.some((x) => x.id === m.id)) { d.display = m.id; ws.send(hello(d)); } break;
        case "ai": aiMessage(ws, m); break;
        case "voice": {
          if (voiceTest.slow) break; // never answers
          const said: Record<string, string> = { "en-US": "Open Safari and search for flights to Lisbon" };
          setTimeout(() => {
            const out: any = { t: "voiceText", id: m.id };
            if (voiceTest.error) out.error = "The Mac could not understand the recording.";
            else out.text = voiceTest.empty ? "" : (said[String(m.lang)] || said["en-US"]);
            try { ws.send(JSON.stringify(out)); } catch { /* the phone left */ }
          }, voiceTest.delay);
          break;
        }
      }
    },
    close(ws) {
      clearInterval(ws.data.timer);
      sockets.delete(ws);
    },
  },
});
console.log(`mock helper on http://127.0.0.1:${PORT}  (pairing code ${CODE})`);
