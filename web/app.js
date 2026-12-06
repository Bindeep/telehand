/* Telehand phone app. Talks to the Mac helper as described in PROTOCOL.md. */
(() => {
  'use strict';

  const $ = (s, r = document) => r.querySelector(s);
  const clamp = (v, lo, hi) => Math.min(hi, Math.max(lo, v));
  const now = () => performance.now();

  const store = {
    get(k) { try { return localStorage.getItem(k); } catch { return null; } },
    set(k, v) { try { localStorage.setItem(k, v); } catch { /* private mode */ } },
    del(k) { try { localStorage.removeItem(k); } catch { /* private mode */ } },
  };
  const LS = { token: 'pm.token', cookie: 'pm.cookie', forget: 'pm.forget', mode: 'pm.mode', quality: 'pm.quality', mac: 'pm.mac', lang: 'pm.lang', read: 'pm.read', autosend: 'pm.autosend', watch: 'pm.watch', live: 'pm.live', soft: 'pm.soft' };

  const params = new URLSearchParams(location.search);
  const canH264 = window.isSecureContext && 'VideoDecoder' in window && 'EncodedVideoChunk' in window
    && params.get('codec') !== 'jpeg';

  const state = {
    token: store.get(LS.token),
    mode: store.get(LS.mode) === 'touch' ? 'touch' : 'trackpad',
    quality: store.get(LS.quality) === 'sharp' ? 'sharp' : 'fast',
    soft: store.get(LS.soft) === '1', // decode the video in the browser itself, for phones whose video chip shows it wrong
    macName: store.get(LS.mac) || 'Mac',
    cookie: store.get(LS.cookie) === '1', // paired through the Mac's cookie (shared by Safari and the home-screen icon) rather than a stored token
    tab: 'chat', // which view is showing: the chat with Claude (the main screen, always first) or the Mac screen
    voice: { ready: false, why: '', langs: [] }, // what the Mac said about turning speech into text
    ws: null,
    display: { id: 0, w: 1512, h: 982 },
    displays: [],
    perm: { screen: true, input: true },
    video: { codec: '', w: 1512, h: 982 },
    cursor: { x: 0.5, y: 0.5 },
    view: { zoom: 1, tx: 0, ty: 0 },
    mods: { ctrl: 0, alt: 0, cmd: 0, shift: 0 }, // 0 off, 1 armed for one key, 2 locked
    kbOpen: false,
    gotFrame: false,
    latency: -1,
  };

  // ---------- elements ----------
  const app = $('#app'), pair = $('#pair'), main = $('#main'), stage = $('#stage'), canvas = $('#screen');
  const wring = $('#wring');
  const ring = $('#ring'), ripple = $('#ripple'), placeholder = $('#placeholder'), phText = $('#ph-text');
  const banners = $('#banners'), zoompill = $('#zoompill'), toastEl = $('#toast');
  const keyrow = $('#keyrow'), keysEl = $('#keys'), kb = $('#kb');
  const statusEl = $('#status'), latEl = $('#lat'), backdrop = $('#backdrop');
  const ctx = canvas.getContext('2d', { alpha: false });

  // ---------- small UI helpers ----------
  let toastTimer = 0;
  function toast(msg, ms = 2400) {
    // With the chat open the stage is only a small picture, so the note shows above the chat input instead.
    const cl = document.body.classList;
    const inChat = cl.contains('chat') && !cl.contains('split');
    const box = inChat ? $('#chat-toast') : toastEl;
    (inChat ? toastEl : $('#chat-toast')).hidden = true;
    box.textContent = msg;
    box.hidden = false;
    box.style.animation = 'none';
    void box.offsetWidth;
    box.style.animation = '';
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => { box.hidden = true; }, ms);
  }
  const icon = (name) => `<svg><use href="#i-${name}"/></svg>`;

  // ====================================================================
  // Pairing
  // ====================================================================
  const codeInput = $('#code-input'), codeLabel = $('.code'), codeBoxes = [...document.querySelectorAll('.code-boxes i')];
  const pairMsg = $('#pair-msg'), pairGo = $('#pair-go');
  let pairBusy = false;

  function showPair(msg) {
    closeSocket();
    main.hidden = true;
    pair.hidden = false;
    codeInput.value = '';
    renderCode();
    setPairMsg(msg || '', true);
    setTimeout(() => { try { codeInput.focus(); } catch { /* needs a tap on iOS */ } }, 50);
  }
  function setPairMsg(text, info) {
    pairMsg.textContent = text;
    pairMsg.classList.toggle('info', !!info);
  }
  function renderCode() {
    const v = codeInput.value;
    codeBoxes.forEach((b, i) => {
      b.textContent = v[i] || '';
      b.classList.toggle('at', i === Math.min(v.length, 5) && document.activeElement === codeInput && v.length < 6);
    });
    pairGo.disabled = v.length !== 6 || pairBusy;
  }
  codeInput.addEventListener('input', () => {
    codeInput.value = codeInput.value.replace(/\D/g, '').slice(0, 6);
    codeLabel.classList.remove('bad');
    renderCode();
    if (codeInput.value.length === 6) submitCode();
  });
  codeInput.addEventListener('focus', renderCode);
  codeInput.addEventListener('blur', renderCode);
  codeInput.addEventListener('keydown', (e) => { if (e.key === 'Enter') submitCode(); });
  pairGo.addEventListener('click', submitCode);

  function deviceName() {
    const ua = navigator.userAgent;
    if (/iPhone/.test(ua)) return 'iPhone';
    if (/iPad/.test(ua)) return 'iPad';
    if (/Android/.test(ua)) return 'Android phone';
    return 'Browser';
  }

  async function submitCode() {
    const code = codeInput.value;
    if (code.length !== 6 || pairBusy) return;
    pairBusy = true;
    renderCode();
    setPairMsg('Pairing…', true);
    try {
      const r = await fetch('api/pair', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ code, name: deviceName() }),
      });
      const j = await r.json().catch(() => ({}));
      if (r.ok && j.token) {
        store.del(LS.forget); // paired afresh: an unsent "forget" must not undo this new pairing later
        state.token = j.token;
        store.set(LS.token, j.token);
        if (j.name) { state.macName = j.name; store.set(LS.mac, j.name); }
        codeInput.blur();
        showMain();
        connect();
      } else {
        codeLabel.classList.add('bad');
        codeInput.value = '';
        setPairMsg(r.status === 429
          ? 'Too many tries. On the Mac, choose Pair a phone again for a new code.'
          : j.error === 'pairing closed'
            ? 'Pairing is not open. On the Mac, click the Telehand icon and choose Pair a phone.'
            : 'That code is not right. Check the code showing on the Mac.');
      }
    } catch {
      setPairMsg("Can't reach the Mac. Check that Telehand is running and this phone is on the same network.");
    }
    pairBusy = false;
    renderCode();
  }

  async function checkToken() {
    // true = good, false = the Mac no longer knows this phone, null = Mac unreachable
    try {
      const r = await fetch('api/check?token=' + encodeURIComponent(state.token), { cache: 'no-store' });
      if (r.status === 401) return false;
      if (r.ok) {
        const j = await r.json().catch(() => ({}));
        if (j.name) { state.macName = j.name; store.set(LS.mac, j.name); }
        return true;
      }
      return null;
    } catch { return null; }
  }

  // The Mac also remembers this phone in a cookie. Safari and the home-screen icon keep separate
  // storage but share that cookie, so a phone paired in one is already paired in the other.
  async function checkCookie() {
    // true = good, false = no (or no longer a) pairing cookie, null = Mac unreachable
    if (forgetPending()) return false; // the person forgot this Mac: its cookie must not sign them back in
    try {
      const r = await fetch('api/check', { cache: 'no-store', credentials: 'same-origin' });
      if (r.status === 401) return false;
      if (r.ok) {
        const j = await r.json().catch(() => ({}));
        if (j.ok === false) return false;
        if (j.name) { state.macName = j.name; store.set(LS.mac, j.name); }
        return true;
      }
      return null;
    } catch { return null; }
  }
  function setCookiePaired(on) {
    state.cookie = on;
    if (on) store.set(LS.cookie, '1'); else store.del(LS.cookie);
  }
  // Is this phone still paired? The stored token first; if the Mac no longer knows it, the cookie.
  async function checkPaired() {
    if (state.token) {
      const ok = await checkToken();
      if (ok !== false) return ok;
      const viaCookie = await checkCookie();
      if (viaCookie === null) return null;
      state.token = null;
      store.del(LS.token);
      setCookiePaired(viaCookie);
      return viaCookie;
    }
    const ok = await checkCookie();
    if (ok !== null) setCookiePaired(ok);
    return ok;
  }
  // On the pairing screen with the Mac out of reach: keep looking, in case the cookie lets us straight in.
  let probeTimer = 0, probeBusy = false;
  function probeLater() { clearTimeout(probeTimer); probeTimer = setTimeout(probeCookie, 3000); }
  async function probeCookie() {
    clearTimeout(probeTimer);
    if (probeBusy || pair.hidden || state.token || pairBusy) return; // one look at a time, however often it is asked for
    probeBusy = true;
    try {
      if (forgetPending()) { // still owed to the Mac: keep trying to tell it, and stay on this screen
        if (!(await sendForget()) && !pair.hidden && !state.token) probeLater();
        return;
      }
      const ok = await checkCookie();
      if (pair.hidden || state.token) return;
      if (ok) { setCookiePaired(true); showMain(); connect(); }
      else if (ok === null) probeLater();
    } finally { probeBusy = false; }
  }

  // "Forget this Mac" is remembered here until the Mac has confirmed it, so it holds even if the
  // Mac cannot be reached right now. The note keeps the old token, for the Mac to revoke as well.
  const forgetPending = () => store.get(LS.forget) != null;
  let forgetAsked = 0, forgetInFlight = null;
  function sendForget() {
    if (forgetInFlight) return forgetInFlight; // never two at once
    forgetInFlight = sendForgetOnce().finally(() => { forgetInFlight = null; });
    return forgetInFlight;
  }
  async function sendForgetOnce() {
    const owed = store.get(LS.forget);
    if (owed == null) return true;
    if (now() - forgetAsked < 2500 && forgetAsked) return false; // asked a moment ago: wait for the next round
    forgetAsked = now();
    try {
      const r = await fetch('api/forget', {
        method: 'POST', credentials: 'same-origin', keepalive: true,
        headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ token: owed === '-' ? '' : owed }),
      });
      if (r.ok) { if (store.get(LS.forget) === owed) store.del(LS.forget); return true; }
    } catch { /* the Mac is out of reach: asked again on the next start */ }
    return false;
  }

  function forget() {
    store.set(LS.forget, state.token || '-');
    state.token = null;
    store.del(LS.token);
    setCookiePaired(false);
    // Clears the Mac's cookie on this phone too. If the Mac cannot be reached, it is asked again every few seconds and on the next start.
    sendForget().then((ok) => { if (!ok) probeLater(); });
    hideSheet();
    showPair('This phone has forgotten the Mac. Enter a code to pair again.');
  }

  // ====================================================================
  // Connection
  // ====================================================================
  let backoff = 500, reconnectTimer = 0, pingTimer = 0, pingN = 0, lastPong = 0, frameWatch = 0;
  const pingSent = new Map();

  function showMain() {
    pair.hidden = true;
    main.hidden = false;
    applyTab();
  }

  // Pointer messages carry the armed or locked modifier keys, so Cmd-click, Shift-click and
  // Option-drag work. An armed (one-shot) modifier is used up by the click or drag it applied to.
  const POINTER_MSGS = { move: 1, moveBy: 1, down: 1, up: 1, click: 1, scroll: 1 };
  function send(obj) {
    const ws = state.ws;
    if (!(ws && ws.readyState === 1)) return false;
    if (POINTER_MSGS[obj.t]) {
      const m = Object.keys(state.mods).filter((k) => state.mods[k] > 0);
      if (m.length) {
        obj = Object.assign({}, obj, { mods: m });
        ws.send(JSON.stringify(obj));
        if (obj.t === 'click' || obj.t === 'up') consumeMods();
        return true;
      }
    }
    ws.send(JSON.stringify(obj));
    return true;
  }

  function setStatus(kind) {
    statusEl.classList.toggle('off', kind !== 'online');
    if (kind !== 'online') { statusEl.classList.remove('slow'); latEl.textContent = kind === 'connecting' ? 'linking' : 'offline'; }
    else if (state.latency < 0) latEl.textContent = 'live';
    renderChatStatus();
    renderCaption();
  }

  function setPlaceholder(text) {
    if (text == null) { placeholder.classList.add('gone'); return; }
    phText.textContent = text;
    placeholder.classList.remove('gone');
  }

  function closeSocket() {
    clearTimeout(reconnectTimer);
    clearInterval(pingTimer);
    clearTimeout(frameWatch);
    const ws = state.ws;
    state.ws = null;
    if (ws) { ws.onclose = ws.onmessage = ws.onerror = ws.onopen = null; try { ws.close(); } catch { /* already closed */ } }
    closeDecoder();
  }

  function scheduleReconnect() {
    clearTimeout(reconnectTimer);
    reconnectTimer = setTimeout(connect, backoff);
    backoff = Math.min(backoff * 2, 8000);
  }

  function connect() {
    if (!state.token && !state.cookie) { showPair(); return; }
    if (document.hidden) return; // reconnects when the app is shown again
    closeSocket();
    setStatus('connecting');
    if (!state.gotFrame) setPlaceholder('Connecting to your Mac…');
    const u = new URL('ws', location.href);
    u.protocol = location.protocol === 'https:' ? 'wss:' : 'ws:';
    u.search = state.token ? '?token=' + encodeURIComponent(state.token) : ''; // no token: the browser sends the pairing cookie
    let ws;
    try { ws = new WebSocket(u.href); } catch { scheduleReconnect(); return; }
    ws.binaryType = 'arraybuffer';
    state.ws = ws;
    let opened = false, greeted = false;

    ws.onopen = () => {
      opened = true;
      uploading = false;
      backoff = 500;
      state.latency = -1;
      lastPong = now();
      setStatus('online');
      clearInterval(pingTimer);
      pingTimer = setInterval(ping, 2000);
      ping();
    };
    ws.onmessage = (e) => {
      if (ws !== state.ws) return;
      if (typeof e.data !== 'string') { onBinary(e.data); return; }
      let m;
      try { m = JSON.parse(e.data); } catch { return; }
      if (m.t === 'hello') {
        onHello(m);
        if (!greeted) { greeted = true; stream.sent = null; syncStream(true); requestWake(); askAiHistory(); voiceOnConnect(); }
      } else onJson(m);
    };
    ws.onerror = () => {};
    ws.onclose = async () => {
      if (ws !== state.ws) return;
      state.ws = null;
      // The Mac lets go of held modifiers when the link drops, so show them as off here too.
      for (const k of Object.keys(state.mods)) state.mods[k] = 0;
      renderMods();
      clearInterval(pingTimer);
      clearTimeout(frameWatch);
      closeDecoder();
      setStatus('offline');
      canvas.classList.add('stale');
      setPlaceholder(state.gotFrame ? 'Reconnecting…' : "Can't reach the Mac. Trying again…");
      voiceOnDisconnect();
      if (!opened) {
        const ok = await checkPaired();
        if (ok === false) { showPair('This phone is no longer paired. Enter the code from the Mac.'); return; }
      }
      scheduleReconnect();
    };
  }

  let uploading = false;
  function ping() {
    const ws = state.ws;
    // A big frame (a voice recording) may still be on its way out, with the pongs queued behind it.
    // That is a slow upload, not a dead link: do not count it, and start the count afresh once it has gone.
    if (ws && ws.readyState === 1 && ws.bufferedAmount > 0) { uploading = true; return; }
    if (uploading) { uploading = false; lastPong = now(); }
    if (now() - lastPong > 9000) { // the link went quiet: start over
      if (ws) { try { ws.close(); } catch { /* ignore */ } if (ws.onclose) ws.onclose(); }
      return;
    }
    pingN += 1;
    pingSent.set(pingN, now());
    if (pingSent.size > 20) pingSent.delete(pingSent.keys().next().value);
    send({ t: 'ping', n: pingN });
  }


  function onHello(m) {
    if (m.name) { state.macName = m.name; store.set(LS.mac, m.name); }
    ctName.textContent = state.macName;
    if (m.display) state.display = m.display;
    state.displays = Array.isArray(m.displays) ? m.displays : [];
    if (m.perm) state.perm = { screen: m.perm.screen !== false, input: m.perm.input !== false };
    setVoiceInfo(m.voice);
    renderBanners();
    renderMore();
    if (!state.gotFrame || canvas.classList.contains('stale')) {
      setPlaceholder(state.perm.screen ? 'Waiting for the Mac screen…' : 'Screen Recording is off on the Mac.');
    }
  }

  function onJson(m) {
    switch (m.t) {
      case 'video': onVideoConfig(m); break;
      case 'cursor': onCursor(m); break;
      case 'apps': renderApps(m.apps || []); break;
      case 'clip': showMacClip(m.s || ''); break;
      case 'local': // this page is open in a browser on the Mac itself: it may watch and chat, nothing more
        state.localPage = true;
        state.localWhy = typeof m.why === 'string' ? m.why.slice(0, 300) : '';
        renderBanners();
        break;
      case 'perm':
        state.perm = { screen: m.screen !== false, input: m.input !== false };
        renderBanners();
        if (!state.perm.screen && !state.gotFrame) setPlaceholder('Screen Recording is off on the Mac.');
        break;
      case 'pong': {
        lastPong = now();
        const t0 = pingSent.get(m.n);
        if (t0 != null) {
          pingSent.delete(m.n);
          const ms = Math.round(now() - t0);
          state.latency = state.latency < 0 ? ms : Math.round(state.latency * 0.6 + ms * 0.4);
          latEl.textContent = state.latency + ' ms';
          statusEl.classList.toggle('slow', state.latency > 150);
          updateInfo();
        }
        break;
      }
      case 'error': if (m.msg) toast(String(m.msg), 3500); break;
      case 'ai': if (m.ev) addEvent(m.ev); break;
      case 'aiHistory': onAiHistory(m); break;
      case 'voiceText': onVoiceText(m); break;
      default: break;
    }
  }

  function renderBanners() {
    banners.textContent = '';
    const add = (html) => {
      const d = document.createElement('div');
      d.className = 'banner';
      d.innerHTML = icon('warn') + '<div>' + html + '</div>';
      banners.appendChild(d);
    };
    if (!state.perm.screen) add('<b>Screen Recording is off.</b> On the Mac open System Settings, Privacy &amp; Security, Screen Recording and switch on Telehand.');
    if (!state.perm.input) add('<b>Accessibility is off, so taps and typing do nothing.</b> On the Mac open System Settings, Privacy &amp; Security, Accessibility and switch on Telehand.');
    if (state.localPage) {
      // Either this really is a browser on the Mac, or the Mac could not confirm that it is a phone.
      const d = document.createElement('div');
      d.className = 'banner';
      d.innerHTML = icon('warn') + '<div><b>The Mac is treating this page as open on the Mac itself.</b> You can watch and chat here. Tapping Allow, and working the mouse and keyboard, need a phone. <span></span></div>';
      if (state.localWhy) d.querySelector('span').textContent = 'How it came in: ' + state.localWhy + '.';
      banners.appendChild(d);
    }
  }

  // ====================================================================
  // Video
  // ====================================================================
  let decoder = null, decCfg = null, waitKey = true, tsCounter = 0, lastKeyReq = 0, forceJpeg = false, decErrors = 0;
  let jpegBusy = false, jpegNext = null;
  const wantH264 = () => canH264 && !forceJpeg;

  function b64ToBytes(b64) {
    const bin = atob(b64);
    const out = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
    return out;
  }

  function setCanvasSize(w, h) {
    if (!w || !h || (canvas.width === w && canvas.height === h)) return;
    canvas.width = w;
    canvas.height = h;
    main.style.setProperty('--asp', (w / h).toFixed(4)); // the small picture beside the chat keeps the Mac screen's shape
    sizeStage();
    layoutView();
  }

  function markFrame() {
    if (!state.gotFrame) state.gotFrame = true;
    canvas.classList.add('live');
    canvas.classList.remove('stale');
    setPlaceholder(null);
  }

  let keyTimer = 0;
  function requestKey() {
    const t = now(), wait = 1000 - (t - lastKeyReq);
    if (wait > 0) {
      // Asked too soon after the last one: ask when the pause is over instead of dropping the
      // request, or a still screen would leave a stale picture.
      if (!keyTimer) keyTimer = setTimeout(() => { keyTimer = 0; requestKey(); }, wait + 20);
      return;
    }
    lastKeyReq = t;
    send({ t: 'keyframe' });
  }

  function closeDecoder() {
    if (decoder) { try { if (decoder.state !== 'closed') decoder.close(); } catch { /* ignore */ } }
    decoder = null;
    waitKey = true;
  }

  function openDecoder() {
    closeDecoder();
    if (!wantH264() || !decCfg) return false;
    try {
      const d = new VideoDecoder({
        output: (frame) => {
          if (d !== decoder) { frame.close(); return; }
          const w = frame.displayWidth, h = frame.displayHeight;
          if (canvas.width !== w || canvas.height !== h) setCanvasSize(w, h);
          ctx.drawImage(frame, 0, 0, w, h);
          frame.close();
          decErrors = 0;
          markFrame();
        },
        error: (err) => { if (d === decoder) onDecodeError(err); },
      });
      d.configure(decCfg);
      decoder = d;
      waitKey = true;
      return true;
    } catch (err) {
      onDecodeError(err);
      return false;
    }
  }

  function onDecodeError(err) {
    console.warn('video decode problem', err);
    decErrors += 1;
    decoder = null;
    waitKey = true;
    if (decErrors >= 3 && state.soft && decCfg) {
      // The browser's own decoder is not usable here. Switch it off again and go back to the phone's
      // video chip, rather than leaving the switch on and failing the same way after every reload.
      state.soft = false;
      store.set(LS.soft, '0');
      delete decCfg.hardwareAcceleration;
      decErrors = 0;
      renderMore();
      toast('"Fix wrong colours" does not work on this phone, so it was switched off.', 4000);
      if (openDecoder()) requestKey();
      return;
    }
    if (decErrors >= 3) { // this phone cannot play the H.264 stream: use pictures instead
      forceJpeg = true;
      decCfg = null;
      syncStream(true);
      renderMore();
      return;
    }
    if (openDecoder()) requestKey();
  }

  function onVideoConfig(m) {
    state.video = { codec: m.codec || '', w: m.w, h: m.h };
    if (!state.gotFrame) setCanvasSize(m.w, m.h); // later sizes arrive with their first frame, so the old picture is never blanked
    updateInfo();
    if (m.codec === 'jpeg') { decCfg = null; closeDecoder(); return; }
    if (!wantH264()) return;
    decCfg = { codec: m.codec, codedWidth: m.w, codedHeight: m.h, optimizeForLatency: true };
    if (m.desc) decCfg.description = b64ToBytes(m.desc);
    if (state.soft) decCfg.hardwareAcceleration = 'prefer-software';
    openDecoder();
  }

  function onBinary(buf) {
    const u8 = new Uint8Array(buf);
    if (u8.length < 2) return;
    const kind = u8[0];
    const payload = u8.subarray(1);
    if (kind === 3) {
      jpegNext = payload;
      pumpJpeg();
      return;
    }
    if (kind !== 1 && kind !== 2) return;
    const key = kind === 1;
    if (!decoder || decoder.state !== 'configured') { if (decCfg && !decoder) openDecoder(); if (!decoder) return; }
    if (decoder.decodeQueueSize > 3) { // falling behind: throw the queue away and start from a key frame
      try { decoder.reset(); decoder.configure(decCfg); } catch { openDecoder(); }
      waitKey = true;
    }
    if (waitKey && !key) { requestKey(); return; }
    waitKey = false;
    tsCounter += 33333;
    try {
      decoder.decode(new EncodedVideoChunk({ type: key ? 'key' : 'delta', timestamp: tsCounter, data: payload }));
    } catch (err) {
      onDecodeError(err);
    }
  }

  function pumpJpeg() {
    if (jpegBusy || !jpegNext) return;
    const data = jpegNext;
    jpegNext = null;
    jpegBusy = true;
    createImageBitmap(new Blob([data], { type: 'image/jpeg' })).then((bmp) => {
      if (canvas.width !== bmp.width || canvas.height !== bmp.height) setCanvasSize(bmp.width, bmp.height);
      ctx.drawImage(bmp, 0, 0);
      if (bmp.close) bmp.close();
      markFrame();
    }).catch(() => { /* a broken picture: wait for the next one */ }).finally(() => {
      jpegBusy = false;
      pumpJpeg();
    });
  }

  // ====================================================================
  // View: fit, zoom, pan, follow the pointer
  // ====================================================================
  let stageW = 1, stageH = 1, stageLeft = 0, stageTop = 0, base = 1;
  let fullH = 0, fitWide = null, softKb = false;
  let viewBusy = false; // a finger is panning or pinching right now

  const dispW = () => canvas.width * base * state.view.zoom;
  const dispH = () => canvas.height * base * state.view.zoom;
  const maxZoom = () => Math.max(3, 3 / base);
  const pxPerPoint = () => dispW() / (state.display.w || canvas.width);

  function fitApp() {
    const vv = window.visualViewport;
    const h = vv ? vv.height : window.innerHeight;
    const top = vv ? vv.offsetTop : 0;
    app.style.height = h + 'px';
    app.style.transform = top ? `translateY(${top}px)` : '';
    // Remember the tallest the visible area has been in this orientation: it tells a phone keyboard
    // (the area shrinks) from a real keyboard (it does not).
    const wide = window.innerWidth > window.innerHeight;
    if (wide !== fitWide) { fitWide = wide; fullH = 0; }
    fullH = Math.max(fullH, h, window.innerHeight);
    softKb = fullH - h > 120;
    sizeStage();
    layoutView();
    if (!chatEl.hidden && ai.pinned) chatList.scrollTop = chatList.scrollHeight;
  }

  function layoutView() {
    if (main.hidden) return;
    const r = stage.getBoundingClientRect();
    stageW = Math.max(1, r.width);
    stageH = Math.max(1, r.height);
    stageLeft = r.left;
    stageTop = r.top;
    base = Math.min(stageW / canvas.width, stageH / canvas.height) || 1;
    clampView();
    applyView();
  }

  function clampView() {
    const v = state.view;
    v.zoom = clamp(v.zoom, 1, maxZoom());
    const dw = dispW(), dh = dispH();
    v.tx = dw <= stageW ? (stageW - dw) / 2 : clamp(v.tx, stageW - dw, 0);
    v.ty = dh <= stageH ? (stageH - dh) / 2 : clamp(v.ty, stageH - dh, 0);
  }

  function applyView() {
    const v = state.view;
    canvas.style.width = dispW() + 'px';
    canvas.style.height = dispH() + 'px';
    canvas.style.transform = `translate3d(${v.tx}px, ${v.ty}px, 0)`;
    placeRing();
    const zoomed = v.zoom > 1.02;
    zoompill.hidden = !zoomed;
    if (zoomed) zoompill.textContent = v.zoom.toFixed(1) + '×';
  }

  // Whenever the picture's frame changes size (growing or shrinking in Chat, the keyboard, a
  // rotation), fit the picture to it again. Without this a still screen, which sends no new
  // frames, kept its old size inside the new frame and showed only a corner of the Mac.
  if (window.ResizeObserver) new ResizeObserver(() => layoutView()).observe(stage);

  function zoomAt(px, py, factor) {
    const v = state.view;
    const nz = clamp(v.zoom * factor, 1, maxZoom());
    const k = nz / v.zoom;
    v.tx = px - (px - v.tx) * k;
    v.ty = py - (py - v.ty) * k;
    v.zoom = nz;
    clampView();
    applyView();
  }

  function followCursor() {
    // Only in trackpad mode: in touch mode the pointer goes where the finger tapped,
    // and moving the picture under the finger would make the next tap miss.
    if (viewBusy || state.mode !== 'trackpad') return;
    const v = state.view, dw = dispW(), dh = dispH();
    if (dw <= stageW + 1 && dh <= stageH + 1) return;
    const cx = v.tx + state.cursor.x * dw, cy = v.ty + state.cursor.y * dh;
    const mx = Math.min(stageW * 0.2, 80), my = Math.min(stageH * 0.2, 80);
    if (cx < mx) v.tx += mx - cx; else if (cx > stageW - mx) v.tx -= cx - (stageW - mx);
    if (cy < my) v.ty += my - cy; else if (cy > stageH - my) v.ty -= cy - (stageH - my);
    clampView();
    applyView();
  }

  // Finger position on the phone -> 0..1 position on the Mac screen. Null when outside the picture.
  function toNorm(cx, cy, clampIt) {
    const v = state.view;
    const x = (cx - stageLeft - v.tx) / dispW(), y = (cy - stageTop - v.ty) / dispH();
    if (!clampIt && (x < 0 || x > 1 || y < 0 || y > 1)) return null;
    return { x: +clamp(x, 0, 1).toFixed(5), y: +clamp(y, 0, 1).toFixed(5) };
  }

  let ringTimer = 0, lastLocalMove = 0;
  function placeRing() {
    const v = state.view;
    const t = `translate3d(${v.tx + state.cursor.x * dispW()}px, ${v.ty + state.cursor.y * dispH()}px, 0)`;
    ring.style.transform = t;
    wring.style.transform = t; // the watching ring sits on the same spot of the (letterboxed) picture
  }
  function showRing() {
    if (state.mode !== 'trackpad') return;
    ring.classList.add('on');
    clearTimeout(ringTimer);
    ringTimer = setTimeout(() => { if (!ring.classList.contains('drag')) ring.classList.remove('on'); }, 1600);
  }
  function onCursor(m) {
    if (now() - lastLocalMove < 180) return; // our own guess is fresher than this echo
    state.cursor.x = clamp(+m.x || 0, 0, 1);
    state.cursor.y = clamp(+m.y || 0, 0, 1);
    placeRing();
    followCursor();
  }

  function showRipple(cx, cy, hold) {
    ripple.style.left = (cx - stageLeft) + 'px';
    ripple.style.top = (cy - stageTop) + 'px';
    ripple.classList.remove('go', 'hold');
    void ripple.offsetWidth;
    ripple.classList.add(hold ? 'hold' : 'go');
  }
  function endRippleHold() { ripple.classList.remove('hold'); }

  zoompill.addEventListener('click', () => { state.view.zoom = 1; clampView(); applyView(); });

  // ====================================================================
  // Sending pointer moves, batched once per screen refresh
  // ====================================================================
  const acc = { mdx: 0, mdy: 0, sdx: 0, sdy: 0, abs: null };
  let flushQueued = false;
  function queueFlush() { if (!flushQueued) { flushQueued = true; requestAnimationFrame(flush); } }
  function flush() {
    flushQueued = false;
    if (acc.mdx || acc.mdy) {
      const dx = Math.round(acc.mdx * 10) / 10, dy = Math.round(acc.mdy * 10) / 10;
      acc.mdx = acc.mdy = 0;
      if (dx || dy) {
        send({ t: 'moveBy', dx, dy });
        state.cursor.x = clamp(state.cursor.x + dx / (state.display.w || 1), 0, 1);
        state.cursor.y = clamp(state.cursor.y + dy / (state.display.h || 1), 0, 1);
        lastLocalMove = now();
        showRing();
        placeRing();
        followCursor();
      }
    }
    if (acc.abs) {
      const p = acc.abs;
      acc.abs = null;
      send({ t: 'move', x: p.x, y: p.y });
      state.cursor.x = p.x;
      state.cursor.y = p.y;
      lastLocalMove = now();
      placeRing();
    }
    if (acc.sdx || acc.sdy) {
      const dx = Math.round(acc.sdx), dy = Math.round(acc.sdy);
      if (dx || dy) { send({ t: 'scroll', dx, dy }); acc.sdx -= dx; acc.sdy -= dy; }
    }
  }

  // ====================================================================
  // Gestures
  // ====================================================================
  const SLOP = 8, TAP_MS = 280, DTAP_MS = 250, LONG_MS = 450, HOLD_MS = 110;
  const pts = new Map(); // fingers now on the stage
  let g = null; // the gesture in progress
  let pendingClick = 0; // a trackpad tap waiting to see if a second tap follows
  let tapStreak = 0;
  const lastTap = { t: 0, x: 0, y: 0, n: null };

  const clickHere = () => send({ t: 'click', b: 'left' });

  function pointerGain(speed) {
    // 1:1 with what is shown, slower for careful moves, faster for flicks
    const gain = clamp(1 / pxPerPoint(), 0.35, 3.2);
    const accel = speed < 0.12 ? 0.55 : Math.min(2.2, 0.55 + (speed - 0.12) * 1.5);
    return gain * accel;
  }

  function startOne(e, t) {
    g = { kind: 'one', id: e.pointerId, x0: e.clientX, y0: e.clientY, lx: e.clientX, ly: e.clientY, t0: t, lt: t,
      moved: false, drag: false, long: false, tapDrag: false, timer: 0, n: null };
    if (state.mode === 'trackpad') {
      if (pendingClick) { // a tap just happened: this may be the second tap, or tap-hold-drag
        clearTimeout(pendingClick);
        pendingClick = 0;
        g.tapDrag = true;
      }
    } else {
      g.n = toNorm(e.clientX, e.clientY, false);
      const mine = g;
      g.timer = setTimeout(() => {
        if (g !== mine || mine.moved || !mine.n) return;
        mine.long = true;
        showRipple(mine.x0, mine.y0, true);
        send({ t: 'move', x: mine.n.x, y: mine.n.y });
      }, LONG_MS);
    }
  }

  function moveOne(e, t) {
    const one = g;
    const far = Math.hypot(e.clientX - one.x0, e.clientY - one.y0);
    if (state.mode === 'trackpad') {
      if (!one.moved) {
        if (far < SLOP) return;
        one.moved = true;
        if (one.tapDrag) {
          if (t - one.t0 >= HOLD_MS) { // tap, hold, drag
            one.drag = true;
            send({ t: 'down', b: 'left' });
            ring.classList.add('on', 'drag');
          } else {
            clickHere(); // it was a plain tap followed by a quick move
          }
        }
        one.lx = e.clientX; one.ly = e.clientY; one.lt = t;
        return;
      }
      const dx = e.clientX - one.lx, dy = e.clientY - one.ly;
      const gain = pointerGain(Math.hypot(dx, dy) / Math.max(1, t - one.lt));
      acc.mdx += dx * gain;
      acc.mdy += dy * gain;
      one.lx = e.clientX; one.ly = e.clientY; one.lt = t;
      queueFlush();
      return;
    }
    // touch mode
    if (one.long) {
      if (!one.drag) {
        if (far < SLOP) return;
        one.drag = true;
        send({ t: 'down', b: 'left', x: one.n.x, y: one.n.y });
      }
      acc.abs = toNorm(e.clientX, e.clientY, true);
      showRipple(e.clientX, e.clientY, true);
      queueFlush();
      return;
    }
    if (!one.moved) {
      if (far < SLOP) return;
      one.moved = true;
      clearTimeout(one.timer);
      viewBusy = true;
      one.lx = e.clientX; one.ly = e.clientY;
      return;
    }
    state.view.tx += e.clientX - one.lx;
    state.view.ty += e.clientY - one.ly;
    one.lx = e.clientX; one.ly = e.clientY;
    clampView();
    applyView();
  }

  function upOne(t, cancelled) {
    const one = g;
    clearTimeout(one.timer);
    endRippleHold();
    if (state.mode === 'trackpad') {
      if (one.drag) {
        flush();
        send({ t: 'up', b: 'left' });
        ring.classList.remove('drag');
        showRing();
        tapStreak = 0;
        lastTap.t = 0;
      } else if (!one.moved && one.tapDrag) { // second tap of a double tap
        clickHere();
        if (!cancelled) clickHere();
        tapStreak = 2;
        lastTap.t = t;
        showRing();
      } else if (!one.moved && !cancelled && t - one.t0 < TAP_MS) {
        showRing();
        if (tapStreak >= 2 && t - lastTap.t < DTAP_MS + 120) { // third tap and on: no waiting
          clickHere();
          tapStreak += 1;
        } else {
          tapStreak = 1;
          pendingClick = setTimeout(() => { pendingClick = 0; clickHere(); }, DTAP_MS);
        }
        lastTap.t = t;
      } else {
        flush();
      }
      return;
    }
    // touch mode
    if (one.drag) {
      flush();
      send({ t: 'up', b: 'left' });
    } else if (cancelled) {
      /* nothing */
    } else if (one.long) {
      send({ t: 'click', b: 'right', x: one.n.x, y: one.n.y });
    } else if (!one.moved && one.n) {
      let n = one.n;
      const again = t - lastTap.t < 340 && lastTap.n && Math.hypot(one.x0 - lastTap.x, one.y0 - lastTap.y) < 32;
      if (again) n = lastTap.n; // land a double tap on the very same spot
      send({ t: 'click', b: 'left', x: n.x, y: n.y });
      state.cursor.x = n.x; state.cursor.y = n.y;
      showRipple(one.x0, one.y0, false);
      lastTap.t = t; lastTap.x = one.x0; lastTap.y = one.y0; lastTap.n = n;
    }
  }

  function abortOne() {
    const one = g;
    clearTimeout(one.timer);
    endRippleHold();
    flush();
    if (one.drag) { send({ t: 'up', b: 'left' }); ring.classList.remove('drag'); }
    else if (state.mode === 'trackpad' && one.tapDrag && !one.moved) clickHere(); // the tap we were holding back
  }

  function twoGeom() {
    const [a, b] = [...pts.values()];
    return { d: Math.hypot(a.x - b.x, a.y - b.y), mx: (a.x + b.x) / 2, my: (a.y + b.y) / 2 };
  }

  function startTwo(t) {
    if (g && g.kind === 'one') abortOne();
    const q = twoGeom();
    g = { kind: 'two', d0: q.d, mx0: q.mx, my0: q.my, ld: q.d, lmx: q.mx, lmy: q.my, t0: t, what: '' };
  }

  function moveTwo() {
    const two = g, q = twoGeom();
    if (!two.what) {
      if (Math.abs(q.d - two.d0) > 16) two.what = 'pinch';
      else if (Math.hypot(q.mx - two.mx0, q.my - two.my0) > 10) two.what = 'scroll';
      else return;
      if (two.what === 'pinch') viewBusy = true;
      two.ld = q.d; two.lmx = q.mx; two.lmy = q.my;
      return;
    }
    if (two.what === 'pinch') {
      state.view.tx += q.mx - two.lmx;
      state.view.ty += q.my - two.lmy;
      zoomAt(q.mx - stageLeft, q.my - stageTop, q.d / Math.max(1, two.ld));
    } else {
      const k = clamp(1 / pxPerPoint(), 1, 2.5);
      acc.sdx += (q.mx - two.lmx) * k;
      acc.sdy += (q.my - two.lmy) * k;
      queueFlush();
    }
    two.ld = q.d; two.lmx = q.mx; two.lmy = q.my;
  }

  function upTwo(t, cancelled) {
    const two = g;
    flush();
    if (!two.what && !cancelled && t - two.t0 < 340) { // two-finger tap
      if (state.mode === 'trackpad') {
        send({ t: 'click', b: 'right' });
        showRing();
      } else {
        const n = toNorm(two.mx0, two.my0, false);
        if (n) { send({ t: 'click', b: 'right', x: n.x, y: n.y }); showRipple(two.mx0, two.my0, false); }
      }
    }
    g = { kind: 'done' }; // wait for every finger to lift
  }

  stage.addEventListener('pointerdown', (e) => {
    if (e.target.closest('[data-ui]')) return;
    if (isPreview()) return; // in the chat the picture, small or large, is only for watching: it never moves the Mac pointer
    if (e.pointerType === 'mouse') { mouseDown(e); return; }
    try { stage.setPointerCapture(e.pointerId); } catch { /* synthetic event */ }
    pts.set(e.pointerId, { x: e.clientX, y: e.clientY });
    const t = now();
    if (pts.size === 1) startOne(e, t);
    else if (pts.size === 2) startTwo(t);
    else {
      if (g && g.kind === 'one') abortOne();
      flush();
      g = { kind: 'done' };
    }
  });
  stage.addEventListener('pointermove', (e) => {
    if (isPreview()) return;
    if (e.pointerType === 'mouse') { mouseMove(e); return; }
    const p = pts.get(e.pointerId);
    if (!p) return;
    p.x = e.clientX; p.y = e.clientY;
    if (!g) return;
    if (g.kind === 'one' && e.pointerId === g.id) moveOne(e, now());
    else if (g.kind === 'two') moveTwo();
  });
  function pointerEnd(e, cancelled) {
    if (e.pointerType === 'mouse') { mouseUp(e); return; }
    if (!pts.has(e.pointerId)) return;
    const t = now();
    if (g && g.kind === 'one' && e.pointerId === g.id) upOne(t, cancelled);
    else if (g && g.kind === 'two') upTwo(t, cancelled);
    pts.delete(e.pointerId);
    if (pts.size === 0) { g = null; viewBusy = false; }
  }
  stage.addEventListener('pointerup', (e) => pointerEnd(e, false));
  stage.addEventListener('pointercancel', (e) => pointerEnd(e, true));

  // Keep the iPhone keyboard up while the stage is touched, and stop Safari's own gestures.
  stage.addEventListener('touchstart', (e) => { if (!e.target.closest('[data-ui]') && e.cancelable) e.preventDefault(); }, { passive: false });
  stage.addEventListener('touchmove', (e) => { if (e.cancelable) e.preventDefault(); }, { passive: false });
  stage.addEventListener('contextmenu', (e) => e.preventDefault());
  document.addEventListener('gesturestart', (e) => e.preventDefault());
  document.addEventListener('dblclick', (e) => e.preventDefault());

  // ---------- desktop mouse (for testing, and for an iPad with a mouse) ----------
  let mouse = null;
  function mouseDown(e) {
    const n = toNorm(e.clientX, e.clientY, false);
    if (!n) return;
    e.preventDefault();
    try { stage.setPointerCapture(e.pointerId); } catch { /* synthetic event */ }
    const b = ['left', 'middle', 'right'][e.button] || 'left';
    mouse = { b };
    send({ t: 'down', b, x: n.x, y: n.y });
    state.cursor.x = n.x; state.cursor.y = n.y;
  }
  function mouseMove(e) {
    if (!mouse) return;
    acc.abs = toNorm(e.clientX, e.clientY, true);
    queueFlush();
  }
  function mouseUp() {
    if (!mouse) return;
    flush();
    send({ t: 'up', b: mouse.b });
    mouse = null;
  }
  stage.addEventListener('mousedown', (e) => { if (!e.target.closest('[data-ui]')) e.preventDefault(); });
  stage.addEventListener('wheel', (e) => {
    if (isPreview()) return; // the small picture beside the chat is only for watching
    e.preventDefault();
    if (e.ctrlKey) { zoomAt(e.clientX - stageLeft, e.clientY - stageTop, Math.exp(-e.deltaY * 0.01)); return; }
    acc.sdx -= e.deltaX;
    acc.sdy -= e.deltaY;
    queueFlush();
  }, { passive: false });

  // ====================================================================
  // Keyboard
  // ====================================================================
  const SENT = '​'.repeat(64); // hidden filler so Backspace always has something to delete
  let kbPrev = SENT;
  const modTime = { ctrl: 0, alt: 0, cmd: 0, shift: 0 };
  const SHIFTED = { '!': '1', '@': '2', '#': '3', '$': '4', '%': '5', '^': '6', '&': '7', '*': '8', '(': '9', ')': '0',
    '_': '-', '+': '=', '{': '[', '}': ']', '|': '\\', ':': ';', '"': "'", '<': ',', '>': '.', '?': '/', '~': '`' };
  const PLAIN = /^[a-z0-9\-=\[\]\\;',.\/`]$/;

  const KEYS = [
    { k: 'Escape', l: 'esc' }, { k: 'Tab', l: 'tab' }, null,
    { mod: 'ctrl', l: 'ctrl' }, { mod: 'alt', l: 'opt' }, { mod: 'cmd', l: 'cmd' }, { mod: 'shift', l: 'shift' }, null,
    { k: 'ArrowLeft', l: '←', arrow: 1 }, { k: 'ArrowDown', l: '↓', arrow: 1 }, { k: 'ArrowUp', l: '↑', arrow: 1 }, { k: 'ArrowRight', l: '→', arrow: 1 }, null,
    { k: 'Delete', l: 'del', rep: 1 }, { k: 'Home', l: 'home' }, { k: 'End', l: 'end' }, { k: 'PageUp', l: 'pgup', rep: 1 }, { k: 'PageDown', l: 'pgdn', rep: 1 }, null,
    ...Array.from({ length: 12 }, (_, i) => ({ k: 'F' + (i + 1), l: 'F' + (i + 1) })),
  ];
  for (const def of KEYS) {
    if (!def) { const s = document.createElement('span'); s.className = 'keysep'; keysEl.appendChild(s); continue; }
    const b = document.createElement('button');
    b.className = 'key' + (def.mod ? ' mod' : '') + (def.arrow ? ' arrow' : '');
    b.textContent = def.l;
    b.type = 'button';
    b.tabIndex = -1;
    if (def.mod) { b.dataset.mod = def.mod; b.setAttribute('aria-pressed', 'false'); }
    else b.dataset.k = def.k;
    if (def.arrow || def.rep) b.dataset.rep = '1';
    if (def.arrow) b.setAttribute('aria-label', def.k.replace('Arrow', 'Arrow '));
    keysEl.appendChild(b);
  }

  const activeMods = () => Object.keys(state.mods).filter((m) => state.mods[m] > 0);
  function renderMods() {
    for (const b of keysEl.querySelectorAll('.mod')) {
      const s = state.mods[b.dataset.mod];
      b.classList.toggle('armed', s === 1);
      b.classList.toggle('locked', s === 2);
      b.setAttribute('aria-pressed', s ? 'true' : 'false');
    }
  }
  function toggleMod(name) {
    const t = now(), cur = state.mods[name];
    if (cur === 0) { state.mods[name] = 1; modTime[name] = t; }
    else if (cur === 1 && t - modTime[name] < 420) state.mods[name] = 2; // double tap locks
    else state.mods[name] = 0;
    // A locked modifier is really held down on the Mac (so the Cmd+Tab switcher stays open
    // while you step through it) and let go when it is unlocked.
    if (state.mods[name] === 2) send({ t: 'mod', k: name, down: true });
    else if (cur === 2) send({ t: 'mod', k: name, down: false });
    renderMods();
  }
  function consumeMods() {
    let changed = false;
    for (const m of Object.keys(state.mods)) if (state.mods[m] === 1) { state.mods[m] = 0; changed = true; }
    if (changed) renderMods();
  }

  function sendKey(k, extra) {
    const mods = [...new Set([...activeMods(), ...(extra || [])])];
    const msg = { t: 'key', k };
    if (mods.length) msg.mods = mods;
    send(msg);
    consumeMods();
  }

  // One typed character while a modifier is armed: goes as a key press, not as text.
  function sendCharKey(ch, extra) {
    const more = [...(extra || [])];
    let k = ch;
    if (ch === ' ') k = 'Space';
    else if (/^[A-Z]$/.test(ch)) { k = ch.toLowerCase(); more.push('shift'); }
    else if (SHIFTED[ch]) { k = SHIFTED[ch]; more.push('shift'); }
    else if (!PLAIN.test(ch)) { send({ t: 'text', s: ch }); consumeMods(); return; } // no such key: type it plainly
    sendKey(k, more);
  }

  function typeText(s) {
    s = s.replace(/​/g, '').replace(/\r\n?/g, '\n');
    if (!s) return;
    const parts = s.split('\n');
    parts.forEach((part, i) => {
      if (i > 0) sendKey('Enter');
      if (!part) return;
      if (activeMods().length) {
        for (const ch of Array.from(part)) {
          if (activeMods().length) sendCharKey(ch); else send({ t: 'text', s: ch });
        }
      } else send({ t: 'text', s: part });
    });
  }

  function kbReset() {
    kb.value = SENT;
    kbPrev = SENT;
    try { kb.setSelectionRange(SENT.length, SENT.length); } catch { /* not focused */ }
  }

  // Compare the hidden box before and after each change. This copes with autocorrect,
  // dictation and keyboards that rewrite what was already typed.
  kb.addEventListener('input', (e) => {
    const cur = kb.value;
    const a = Array.from(kbPrev), b = Array.from(cur);
    let p = 0;
    while (p < a.length && p < b.length && a[p] === b[p]) p++;
    for (let i = a.length - p; i > 0; i--) sendKey('Backspace');
    const added = b.slice(p).join('');
    if (added) typeText(added);
    kbPrev = cur;
    if (e.isComposing) return;
    const tail = cur.slice(-1);
    if (b.length < 16 || b.length > 400 || (b.length > 160 && (tail === ' ' || tail === '\n'))) kbReset();
  });
  kb.addEventListener('compositionend', () => { if (kb.value.length > 160) kbReset(); });

  const SPECIAL = { Enter: 'Enter', Tab: 'Tab', Escape: 'Escape', ArrowUp: 'ArrowUp', ArrowDown: 'ArrowDown', ArrowLeft: 'ArrowLeft',
    ArrowRight: 'ArrowRight', Home: 'Home', End: 'End', PageUp: 'PageUp', PageDown: 'PageDown', Delete: 'Delete' };
  for (let i = 1; i <= 12; i++) SPECIAL['F' + i] = 'F' + i;

  kb.addEventListener('keydown', (e) => {
    if (e.isComposing || e.keyCode === 229) return;
    const hw = [];
    if (e.metaKey) hw.push('cmd');
    if (e.ctrlKey) hw.push('ctrl');
    if (e.altKey) hw.push('alt');
    const k = SPECIAL[e.key];
    if (k) {
      e.preventDefault();
      if (e.shiftKey) hw.push('shift');
      sendKey(k, hw);
    } else if (hw.length && e.key.length === 1) { // a real keyboard shortcut, e.g. from an iPad keyboard
      e.preventDefault();
      sendCharKey(e.key, hw);
    }
  });

  function openKeyboard() {
    kbReset();
    kb.focus({ preventScroll: true });
  }
  function closeKeyboard() { kb.blur(); }
  kb.addEventListener('focus', () => {
    state.kbOpen = true;
    document.body.classList.add('kb');
    keyrow.hidden = false;
    kbReset();
    fitApp();
    setTimeout(() => { fitApp(); followCursor(); }, 350); // the keyboard slides in
  });
  kb.addEventListener('blur', () => {
    state.kbOpen = false;
    document.body.classList.remove('kb');
    keyrow.hidden = true;
    fitApp();
    setTimeout(fitApp, 350);
  });

  // Key row presses. Taps must not take focus from the hidden box, and a sideways
  // swipe scrolls the row instead of pressing a key.
  let kp = null;
  function pressKeyEl(el) {
    if (el.id === 'kb-hide') { closeKeyboard(); return; }
    if (el.dataset.mod) toggleMod(el.dataset.mod);
    else if (el.dataset.k) sendKey(el.dataset.k);
  }
  function endKp() {
    if (!kp) return;
    clearTimeout(kp.timer);
    kp.el.classList.remove('down');
    kp = null;
  }
  keyrow.addEventListener('pointerdown', (e) => {
    const el = e.target.closest('.key');
    if (!el) return;
    endKp();
    const mine = kp = { el, x: e.clientX, id: e.pointerId, repeated: false, timer: 0 };
    el.classList.add('down');
    if (el.dataset.rep) {
      const rep = () => {
        if (kp !== mine) return;
        mine.repeated = true;
        pressKeyEl(el);
        mine.timer = setTimeout(rep, 70);
      };
      mine.timer = setTimeout(rep, 420);
    }
  });
  keyrow.addEventListener('pointermove', (e) => { if (kp && e.pointerId === kp.id && Math.abs(e.clientX - kp.x) > 10) endKp(); });
  keyrow.addEventListener('pointerup', (e) => {
    if (!kp || e.pointerId !== kp.id) return;
    const { el, repeated } = kp;
    endKp();
    if (!repeated) pressKeyEl(el);
  });
  keyrow.addEventListener('pointercancel', endKp);
  keyrow.addEventListener('touchend', (e) => { if (e.cancelable) e.preventDefault(); }, { passive: false });
  keyrow.addEventListener('mousedown', (e) => e.preventDefault());
  keyrow.addEventListener('contextmenu', (e) => e.preventDefault());

  // ====================================================================
  // Sheets
  // ====================================================================
  let openSheetEl = null;
  function showSheet(id) {
    if (openSheetEl) hideSheet();
    if (state.kbOpen) closeKeyboard();
    const el = $('#' + id);
    openSheetEl = el;
    el.style.transform = '';
    el.classList.add('open');
    el.setAttribute('aria-hidden', 'false');
    backdrop.hidden = false;
    requestAnimationFrame(() => backdrop.classList.add('on'));
  }
  function hideSheet() {
    const el = openSheetEl;
    if (!el) return;
    openSheetEl = null;
    if (el.contains(document.activeElement)) document.activeElement.blur();
    el.classList.remove('open', 'dragging');
    el.style.transform = '';
    el.setAttribute('aria-hidden', 'true');
    backdrop.classList.remove('on');
    setTimeout(() => { if (!openSheetEl) backdrop.hidden = true; }, 240);
  }
  backdrop.addEventListener('click', hideSheet);
  for (const sheet of document.querySelectorAll('.sheet')) {
    for (const x of sheet.querySelectorAll('button[data-close]')) x.addEventListener('click', hideSheet);
    // drag the top of a sheet down to close it
    let drag = null;
    const start = (e) => {
      if (e.target.closest('button')) return;
      drag = { y: e.clientY, id: e.pointerId, dy: 0 };
      sheet.classList.add('dragging');
      try { e.currentTarget.setPointerCapture(e.pointerId); } catch { /* ignore */ }
    };
    const move = (e) => {
      if (!drag || e.pointerId !== drag.id) return;
      drag.dy = Math.max(0, e.clientY - drag.y);
      sheet.style.transform = `translateY(${drag.dy}px)`;
    };
    const end = (e) => {
      if (!drag || e.pointerId !== drag.id) return;
      const dy = drag.dy;
      drag = null;
      sheet.classList.remove('dragging');
      sheet.style.transform = '';
      if (dy > 70) hideSheet();
    };
    for (const part of [sheet.querySelector('.grab'), sheet.querySelector('header')]) {
      part.addEventListener('pointerdown', start);
      part.addEventListener('pointermove', move);
      part.addEventListener('pointerup', end);
      part.addEventListener('pointercancel', end);
    }
  }

  // ---------- Apps sheet ----------
  const QUICK = [
    { l: 'Spotlight', i: 'search', k: 'Space', m: ['cmd'], keys: true },
    { l: 'Mission Control', i: 'mission', k: 'ArrowUp', m: ['ctrl'] },
    { l: 'Switch app', i: 'switch', k: 'Tab', m: ['cmd'] },
    { l: 'Close window', i: 'closewin', k: 'w', m: ['cmd'] },
    { l: 'Copy', i: 'copy', k: 'c', m: ['cmd'] },
    { l: 'Paste', i: 'paste', k: 'v', m: ['cmd'] },
    { l: 'Undo', i: 'undo', k: 'z', m: ['cmd'] },
    { l: 'Select all', i: 'selectall', k: 'a', m: ['cmd'] },
  ];
  const quickEl = $('#quick'), appsEl = $('#apps');
  for (const q of QUICK) {
    const b = document.createElement('button');
    b.type = 'button';
    b.innerHTML = icon(q.i) + '<span></span>';
    b.lastChild.textContent = q.l;
    b.addEventListener('click', () => {
      send({ t: 'key', k: q.k, mods: q.m });
      hideSheet();
      if (q.keys) openKeyboard(); // Spotlight wants typing next
    });
    quickEl.appendChild(b);
  }

  function renderApps(list) {
    appsEl.textContent = '';
    if (!list.length) {
      const p = document.createElement('p');
      p.className = 'muted';
      p.textContent = 'No open apps found.';
      appsEl.appendChild(p);
      return;
    }
    for (const a of list) {
      const b = document.createElement('button');
      b.type = 'button';
      b.className = 'app' + (a.active ? ' active' : '');
      const name = String(a.name || 'App');
      if (typeof a.icon === 'string' && a.icon.startsWith('data:image/')) {
        const img = document.createElement('img');
        img.src = a.icon;
        img.alt = '';
        img.draggable = false;
        b.appendChild(img);
      } else {
        const d = document.createElement('div');
        d.className = 'noicon';
        d.textContent = name.slice(0, 1).toUpperCase();
        b.appendChild(d);
      }
      const s = document.createElement('span');
      s.textContent = name;
      b.appendChild(s);
      b.addEventListener('click', () => { send({ t: 'activate', pid: a.pid }); hideSheet(); });
      appsEl.appendChild(b);
    }
  }

  // ---------- More sheet ----------
  const segQuality = $('#seg-quality'), swSoft = $('#sw-soft'), segMode = $('#seg-mode'), displayBlock = $('#display-block'), displaysEl = $('#displays');
  const clipOut = $('#clip-out'), clipIn = $('#clip-in'), clipCopy = $('#clip-copy'), clipPaste = $('#clip-paste');
  const MODE_HINT = {
    trackpad: 'Drag to move the pointer, tap to click. Two fingers scroll.',
    touch: 'Tap where you want to click. Long press for a right click.',
  };

  function updateInfo() {
    const v = state.video;
    const kind = !v.codec ? '' : v.codec === 'jpeg' ? 'pictures' : 'H.264 video';
    const bits = [];
    if (v.codec) bits.push(`${v.w} × ${v.h}`, kind);
    if (state.latency >= 0 && state.ws) bits.push(state.latency + ' ms');
    $('#mac-info').textContent = bits.length ? bits.join('  ·  ') : 'Not connected';
  }

  function renderMore() {
    $('#mac-name').textContent = state.macName;
    updateInfo();
    const h264 = wantH264();
    for (const b of segQuality.children) {
      b.classList.toggle('on', b.dataset.v === (h264 ? state.quality : 'fast'));
      b.disabled = !h264 && b.dataset.v === 'sharp';
    }
    $('#quality-hint').textContent = h264
      ? 'Fast uses less data. Sharp sends every pixel, best for small text.'
      : 'Sharp needs the secure private link (https). It becomes available once that is set up.';
    $('#soft-block').hidden = !h264;
    swSoft.setAttribute('aria-checked', state.soft ? 'true' : 'false');
    for (const b of segMode.children) b.classList.toggle('on', b.dataset.v === state.mode);
    $('#mode-hint').textContent = MODE_HINT[state.mode];
    displayBlock.hidden = state.displays.length < 2;
    displaysEl.textContent = '';
    for (const d of state.displays) {
      const b = document.createElement('button');
      b.type = 'button';
      b.className = d.id === state.display.id ? 'on' : '';
      b.innerHTML = icon('display') + '<span></span><small></small>';
      b.children[1].textContent = d.name || 'Display';
      b.children[2].textContent = `${d.w} × ${d.h}` + (d.main ? ' · main' : '');
      b.addEventListener('click', () => {
        if (d.id === state.display.id) return;
        send({ t: 'display', id: d.id });
        state.view.zoom = 1;
        layoutView();
        hideSheet();
      });
      displaysEl.appendChild(b);
    }
    clipPaste.hidden = !(navigator.clipboard && navigator.clipboard.readText && window.isSecureContext);
    renderVoiceSettings();
  }

  // Some phones' video chips show the stream with wrong colours. The browser's own decoder is slower
  // but right, so this switch lets the person choose it. It takes effect from the next key frame.
  swSoft.addEventListener('click', () => {
    state.soft = !state.soft;
    store.set(LS.soft, state.soft ? '1' : '0');
    if (decCfg) {
      if (state.soft) decCfg.hardwareAcceleration = 'prefer-software'; else delete decCfg.hardwareAcceleration;
      decErrors = 0;
      if (openDecoder()) requestKey();
    }
    renderMore();
  });

  segQuality.addEventListener('click', (e) => {
    const b = e.target.closest('button');
    if (!b || b.disabled || b.dataset.v === state.quality) return;
    state.quality = b.dataset.v;
    store.set(LS.quality, state.quality);
    renderMore();
    syncStream(true);
  });
  segMode.addEventListener('click', (e) => {
    const b = e.target.closest('button');
    if (b) setMode(b.dataset.v, false);
  });

  function setMode(mode, tell) {
    state.mode = mode === 'touch' ? 'touch' : 'trackpad';
    store.set(LS.mode, state.mode);
    $('#mode-icon').setAttribute('href', state.mode === 'touch' ? '#i-touch' : '#i-trackpad');
    $('#mode-label').textContent = state.mode === 'touch' ? 'Touch' : 'Trackpad';
    if (state.mode === 'touch') ring.classList.remove('on', 'drag');
    renderMore();
    if (tell) toast((state.mode === 'touch' ? 'Touch: ' : 'Trackpad: ') + MODE_HINT[state.mode]);
  }

  clipPaste.addEventListener('click', async () => {
    try {
      const s = await navigator.clipboard.readText();
      if (s) clipOut.value = s; else toast('The phone clipboard has no text.');
    } catch { toast('Paste was not allowed. Long press the box and choose Paste.'); }
  });
  $('#clip-send').addEventListener('click', () => {
    const s = clipOut.value;
    if (!s) { toast('Type or paste some text first.'); return; }
    if (send({ t: 'clipSet', s })) toast('Sent. Paste it on the Mac with cmd V.'); else toast('Not connected.');
  });
  $('#clip-get').addEventListener('click', () => { if (!send({ t: 'clipGet' })) toast('Not connected.'); });
  function showMacClip(s) {
    clipIn.hidden = false;
    clipCopy.hidden = !s;
    clipIn.value = s;
    clipIn.placeholder = 'The Mac clipboard has no text.';
  }
  clipCopy.addEventListener('click', async () => {
    const s = clipIn.value;
    try {
      if (navigator.clipboard && window.isSecureContext) await navigator.clipboard.writeText(s);
      else { clipIn.focus(); clipIn.select(); clipIn.setSelectionRange(0, s.length); if (!document.execCommand('copy')) throw new Error('copy refused'); clipIn.blur(); }
      toast('Copied to the phone.');
    } catch { toast('Could not copy. Long press the text and choose Copy.'); }
  });

  const forgetBtn = $('#forget');
  let forgetArmed = 0;
  forgetBtn.addEventListener('click', () => {
    if (forgetArmed) { clearTimeout(forgetArmed); forgetArmed = 0; forgetBtn.textContent = 'Forget this Mac'; forget(); return; }
    forgetBtn.textContent = 'Tap again to forget';
    forgetArmed = setTimeout(() => { forgetArmed = 0; forgetBtn.textContent = 'Forget this Mac'; }, 3000);
  });


  // ====================================================================
  // Chat: Claude works the Mac from typed instructions (PROTOCOL.md, AI mode)
  // ====================================================================
  const NS = 'http://www.w3.org/2000/svg';
  const chatEl = $('#chat'), chatList = $('#chat-list'), chatEmpty = $('#chat-empty'), chatExamples = $('#chat-examples');
  const chatJump = $('#chat-jump'), chatStatus = $('#chat-status'), csText = $('#cs-text'), csAct = $('#cs-act');
  const chatInput = $('#chat-input'), chatSend = $('#chat-send'), chatMic = $('#chat-mic'), chatForm = $('#chat-form');
  const chatTop = $('#chat-top'), ctName = $('#ct-name'), ctSub = $('#ct-sub'), stageOpen = $('#stage-open');
  const bChat = $('#b-chat'), bScreen = $('#b-screen'), bNew = $('#b-new'), viewBadge = $('#view-badge');
  // Phone on its side (or a tablet): enough room for the chat and a usable Mac screen side by side.
  const splitMq = window.matchMedia('(orientation: landscape) and (min-width: 620px)');
  const coarse = window.matchMedia('(pointer: coarse)').matches;

  const ai = {
    state: 'idle', note: '', // what the Mac last said Claude is doing
    ready: false, late: false, readyTimer: 0, // has the Mac answered the history request on this connection
    asks: new Map(), group: null, // open ask cards by id; the step block now being added to
    pinned: true, forcePin: false, stopping: false, items: 0, rebuilding: false,
    config: null, runModel: '', // Claude's settings as the Mac last gave them; the model the current run started with
  };

  function el(tag, cls, text) {
    const e = document.createElement(tag);
    if (cls) e.className = cls;
    if (text != null) e.textContent = text;
    return e;
  }
  function svgIcon(id, cls) {
    const s = document.createElementNS(NS, 'svg'), u = document.createElementNS(NS, 'use');
    u.setAttribute('href', '#' + id);
    s.appendChild(u);
    if (cls) s.setAttribute('class', cls);
    s.setAttribute('aria-hidden', 'true');
    return s;
  }

  // ---------- which view is showing ----------
  let savedView = null;
  function isPreview() { return state.tab === 'chat' && !splitMq.matches; }

  function applyTab() {
    const chatOn = state.tab === 'chat', split = chatOn && splitMq.matches, preview = chatOn && !split;
    document.body.classList.toggle('chat', chatOn);
    document.body.classList.toggle('split', split);
    chatEl.hidden = !chatOn;
    chatTop.hidden = !preview;
    stageOpen.hidden = !preview;
    bNew.hidden = !chatOn;
    bChat.classList.toggle('on', chatOn);
    bScreen.classList.toggle('on', !chatOn);
    if (preview) { // the small picture always shows the whole Mac screen
      if (!savedView) savedView = Object.assign({}, state.view);
      state.view.zoom = 1;
      if (state.kbOpen) closeKeyboard();
    } else if (savedView) {
      Object.assign(state.view, savedView);
      savedView = null;
    }
    if (!chatOn && chatEl.contains(document.activeElement)) document.activeElement.blur();
    renderChatStatus();
    applyWatch(false);
    if (!chatOn) { stream.paused = false; stream.tap = false; clearTimeout(stream.idle); } // leaving the chat ends any tap-to-watch or pause
    syncStream(false);
    fitApp();
    if (chatOn && ai.pinned) toBottom();
  }
  function setTab(tab) { // not remembered: the app always opens on the chat
    state.tab = tab === 'chat' ? 'chat' : 'screen';
    if (state.tab !== 'chat') stopAutoSend(); // nothing is sent by itself once the person has left the Chat
    applyTab();
  }
  if (splitMq.addEventListener) splitMq.addEventListener('change', applyTab); else if (splitMq.addListener) splitMq.addListener(applyTab);
  bChat.addEventListener('click', () => setTab('chat'));
  bScreen.addEventListener('click', () => setTab('screen'));
  // The picture in the chat: tap it while paused to watch live, tap it while live to go and work the Mac.
  const openOrWatch = () => { if (state.tab === 'chat' && !stream.live) watchLive(); else setTab('screen'); };
  stageOpen.addEventListener('click', openOrWatch);
  $('#ct-open').addEventListener('click', openOrWatch);
  $('#ct-big').addEventListener('click', () => { if (!stream.live) watchLive(); else setWatchSize('large', true); });
  $('#stage-small').addEventListener('click', () => setWatchSize('small', true));

  // ---------- Claude's text: line breaks, **bold**, `code` and simple lists, built as real elements ----------
  function inline(parent, text) {
    const re = /\*\*([^*\n]+?)\*\*|`([^`\n]+?)`/g;
    let last = 0, m;
    while ((m = re.exec(text))) {
      if (m.index > last) parent.appendChild(document.createTextNode(text.slice(last, m.index)));
      parent.appendChild(m[1] != null ? el('b', '', m[1]) : el('code', '', m[2]));
      last = re.lastIndex;
    }
    if (last < text.length) parent.appendChild(document.createTextNode(text.slice(last)));
  }
  function rich(parent, text) {
    let para = null, list = null;
    for (const raw of String(text).replace(/\r\n?/g, '\n').split('\n')) {
      const line = raw.replace(/\s+$/, '');
      const bullet = /^\s*[-*•]\s+(.*)$/.exec(line), num = /^\s*\d{1,3}[.)]\s+(.*)$/.exec(line);
      if (bullet || num) {
        const tag = bullet ? 'UL' : 'OL';
        if (!list || list.tagName !== tag) { list = el(tag); parent.appendChild(list); }
        const li = el('li');
        inline(li, (bullet || num)[1]);
        list.appendChild(li);
        para = null;
        continue;
      }
      list = null;
      if (!line.trim()) { para = null; continue; }
      if (!para) { para = el('p'); parent.appendChild(para); } else para.appendChild(el('br'));
      inline(para, line);
    }
  }

  // ---------- keeping the newest message in view ----------
  const atBottom = () => chatList.scrollHeight - chatList.scrollTop - chatList.clientHeight < 70;
  let scrollQueued = false;
  function toBottom() {
    chatList.scrollTop = chatList.scrollHeight;
    ai.pinned = true;
    chatJump.hidden = true;
  }
  function afterAdd() {
    if (ai.pinned || chatEl.hidden) {
      if (scrollQueued) return;
      scrollQueued = true;
      requestAnimationFrame(() => { scrollQueued = false; if (ai.pinned) chatList.scrollTop = chatList.scrollHeight; });
    } else chatJump.hidden = false; // the person is reading further up: do not pull them away
  }
  chatList.addEventListener('scroll', () => {
    ai.pinned = atBottom();
    if (ai.pinned) chatJump.hidden = true;
  }, { passive: true });
  chatJump.addEventListener('click', toBottom);

  function push(node) {
    chatEmpty.hidden = true;
    chatList.appendChild(node);
    ai.items += 1;
    afterAdd();
  }

  function clearChat() {
    for (const a of ai.asks.values()) clearTimeout(a.timer);
    ai.asks.clear();
    ai.group = null;
    ai.items = 0;
    for (const n of [...chatList.children]) if (n !== chatEmpty) n.remove();
    chatEmpty.hidden = false;
    ai.pinned = true;
    chatJump.hidden = true;
  }

  // ---------- events from the Mac ----------
  function fmtSecs(v) {
    const n = Math.max(0, Math.round(+v || 0));
    if (n < 60) return n + ' s';
    const m = Math.floor(n / 60), r = n % 60;
    return m + ' min' + (r ? ' ' + r + ' s' : '');
  }
  function clock(ts) {
    const d = new Date(+ts || 0);
    if (!+ts || isNaN(d)) return '';
    return ' · ' + d.toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' });
  }

  function addEvent(ev) {
    if (!ev || typeof ev.k !== 'string') return;
    switch (ev.k) {
      case 'user':
        push(el('div', 'msg user', String(ev.text || '')));
        if (ai.forcePin) { ai.forcePin = false; toBottom(); }
        break;
      case 'text': {
        const d = el('div', 'msg claude');
        rich(d, ev.text || '');
        if (!d.firstChild) break;
        let sayBtn = null;
        if (synth) { // a small speaker under the message: read it aloud, tap again to stop
          const foot = el('div', 'msg-foot'), raw = String(ev.text || '');
          sayBtn = el('button', 'say');
          sayBtn.type = 'button';
          sayBtn.setAttribute('aria-label', 'Read this aloud');
          sayBtn.appendChild(svgIcon('i-say'));
          const b = sayBtn;
          b.addEventListener('click', () => { tts.unlock(); if (tts.btn === b) tts.stop(); else tts.speak(raw, b, false); });
          foot.appendChild(b);
          d.appendChild(foot);
        }
        push(d);
        // New replies are spoken as they arrive when the setting is on; never the old ones on a rebuild.
        // And not while the microphone is in use or a transcript is on its way: the phone would record itself.
        if (tts.on && !ai.rebuilding && !document.hidden && voice.phase === 'idle') tts.speak(ev.text || '', sayBtn, true);
        break;
      }
      case 'step': addStep(ev); if (!ai.rebuilding) watchOnStep(ev); break;
      case 'config': setAiConfig(ev); break; // settings, not chat: never drawn
      case 'ask': addAsk(ev); break;
      case 'asked': resolveAsk(String(ev.id || ''), String(ev.answer == null ? '' : ev.answer), ev.title, ev.detail); break;
      case 'state': setAiState(ev.state, ev.text); break;
      case 'done':
        dropOpenAsks();
        push(el('div', 'divider', (ev.secs != null ? 'Finished in ' + fmtSecs(ev.secs) : 'Finished') + clock(ev.ts)));
        break;
      case 'error': {
        dropOpenAsks();
        const d = el('div', 'cerr');
        d.append(svgIcon('i-warn'), el('span', '', String(ev.text || 'Something went wrong.')));
        push(d);
        break;
      }
      case 'reset': // a fresh chat: nothing is running or waiting any more
        tts.stop();
        clearChat();
        setAiState('idle', '');
        break;
      default: break;
    }
  }

  // What Claude did. Steps in a row share one quiet block: the latest step and a count, opening to show all.
  const TOOLS = { screenshot: 1, click: 1, move: 1, drag: 1, scroll: 1, type: 1, key: 1, open: 1, apps: 1, wait: 1, display: 1, bash: 1, read: 1, web: 1, other: 1 };
  const toolIcon = (t) => svgIcon('t-' + (TOOLS[t] ? t : 'other'));
  function addStep(ev) {
    let grp = ai.group;
    if (!grp || chatList.lastElementChild !== grp.box) {
      const box = el('div', 'steps one'), head = el('button', 'steps-head'), ticon = el('span', 'ticon');
      const text = el('span', 'steps-text'), count = el('span', 'steps-count'), all = el('div', 'steps-all');
      const more = el('button', 'steps-more');
      head.type = more.type = 'button';
      head.setAttribute('aria-expanded', 'false');
      head.append(ticon, text, count, svgIcon('i-chev', 'chev'));
      more.append(svgIcon('i-chev'), el('span'));
      box.append(head, more, all);
      if (grp) settleSteps(grp); // an earlier block of this run folds back to its one line
      const mine = grp = ai.group = { box, head, ticon, text, count, all, more, n: 0, label: '' };
      more.addEventListener('click', () => { box.classList.add('open'); head.setAttribute('aria-expanded', 'true'); });
      if (watch.inRun && !ai.rebuilding) box.classList.add('live');
      head.addEventListener('click', () => {
        if (mine.n < 2) return;
        const open = box.classList.toggle('open');
        head.setAttribute('aria-expanded', open ? 'true' : 'false');
        if (open && box === chatList.lastElementChild && ai.pinned) toBottom();
      });
      push(box);
    } else afterAdd();
    grp.n += 1;
    const label = String(ev.text || 'Did something');
    const row = el('div', 'step');
    row.append(toolIcon(ev.tool), el('span', '', label));
    grp.all.appendChild(row);
    grp.ticon.textContent = '';
    grp.ticon.appendChild(toolIcon(ev.tool));
    grp.label = label;
    // While the run is on, the rows below show the steps themselves, so the top line just names the block.
    grp.text.textContent = grp.box.classList.contains('live') ? 'What Claude is doing' : label;
    grp.count.textContent = grp.n + ' steps';
    grp.box.classList.toggle('one', grp.n < 2);
    grp.box.classList.toggle('many', grp.n > 6);
    grp.more.lastElementChild.textContent = 'Show all ' + grp.n + ' steps';
  }
  // A steps block goes back to its quiet one-line summary: the run ended, or a newer block took over.
  function settleSteps(grp) {
    if (!grp || !grp.box.classList.contains('live')) return;
    grp.box.classList.remove('live', 'open');
    grp.head.setAttribute('aria-expanded', 'false');
    grp.text.textContent = grp.label;
  }
  function liveSteps(grp) { // the newest block of a run that is still going
    if (!grp || grp.box.classList.contains('live') || grp.box !== chatList.lastElementChild) return;
    grp.box.classList.add('live');
    grp.text.textContent = 'What Claude is doing';
  }

  // Claude needs an answer: an Allow / Deny card, or a question with suggested answers and a box to type one.
  function addAsk(ev) {
    const id = String(ev.id || ''), question = ev.kind === 'question';
    const old = ai.asks.get(id);
    if (old && !old.done) return; // the same ask twice
    const titleText = String(ev.title || (question ? 'Claude has a question' : 'Allow this?'));
    const box = el('div', 'ask' + (question ? ' question' : ''));
    const title = el('div', 'ask-title');
    title.append(svgIcon(question ? 'i-question' : 'i-shield'), el('span', '', titleText));
    box.appendChild(title);
    const a = { box, title: titleText, done: false, timer: 0 };
    const answer = (payload) => {
      if (a.done) return;
      if (state.localPage && payload.allow === true) { toast('Allow has to be tapped on your phone, not in a browser on the Mac itself.', 5000); return; }
      if (!send(Object.assign({ t: 'ai', op: 'answer', id }, payload))) { toast('Not connected to the Mac.'); return; }
      box.classList.add('sending'); // the card closes when the Mac confirms with "asked"
      clearTimeout(a.timer);
      a.timer = setTimeout(() => box.classList.remove('sending'), 6000);
    };
    if (!question) {
      if (ev.detail) box.appendChild(el('pre', 'ask-detail', String(ev.detail)));
      const row = el('div', 'ask-actions'), deny = el('button', 'btn deny', 'Deny'), allow = el('button', 'btn primary', 'Allow');
      deny.type = allow.type = 'button';
      deny.addEventListener('click', () => answer({ allow: false }));
      allow.addEventListener('click', () => answer({ allow: true }));
      row.append(deny, allow);
      box.appendChild(row);
    } else {
      if (ev.detail) box.appendChild(el('pre', 'ask-detail', String(ev.detail)));
      const opts = Array.isArray(ev.options) ? ev.options.filter((o) => typeof o === 'string' && o).slice(0, 8) : [];
      if (opts.length) {
        const list = el('div', 'ask-opts');
        for (const o of opts) {
          const b = el('button', 'btn', o);
          b.type = 'button';
          b.addEventListener('click', () => answer({ choice: o }));
          list.appendChild(b);
        }
        box.appendChild(list);
      }
      const row = el('div', 'ask-type'), ta = el('textarea'), go = el('button', 'btn primary', 'Send');
      ta.rows = 1;
      ta.placeholder = opts.length ? 'Or type another answer' : 'Type your answer';
      ta.setAttribute('aria-label', 'Your answer');
      ta.setAttribute('enterkeyhint', 'enter');
      go.type = 'button';
      const sendTyped = () => { const v = ta.value.trim(); if (v) answer({ text: v }); else ta.focus(); };
      ta.addEventListener('input', () => { ta.style.height = 'auto'; ta.style.height = clamp(ta.scrollHeight + 2, 44, 110) + 'px'; });
      ta.addEventListener('keydown', (e) => {
        if (e.key !== 'Enter' || e.shiftKey || e.isComposing || e.keyCode === 229 || softKb) return;
        e.preventDefault();
        sendTyped();
      });
      go.addEventListener('mousedown', (e) => e.preventDefault());
      go.addEventListener('click', sendTyped);
      row.append(ta, go);
      box.appendChild(row);
    }
    ai.asks.set(id, a);
    push(box);
  }

  function resolveAsk(id, answerText, title, detail) {
    let a = ai.asks.get(id);
    const fresh = !a;
    // No card to settle: either its "ask" was before this phone's history, or approvals are switched
    // off and the Mac is only noting what ran without asking (that note carries its own title).
    if (fresh) { a = { box: el('div'), title: title ? String(title).slice(0, 200) : 'Claude asked', done: false, timer: 0 }; ai.asks.set(id, a); }
    if (a.done) return;
    a.done = true;
    clearTimeout(a.timer);
    // "Not asked": approvals are off, and this ran without an Allow. "Switched off": the note that they were turned off.
    const no = answerText === 'Denied' || answerText === 'Not answered', unasked = answerText === 'Not asked' || answerText === 'Switched off';
    if (a.box.contains(document.activeElement)) document.activeElement.blur();
    a.box.className = 'ask done' + (no ? ' no' : unasked ? ' unasked' : '');
    a.box.textContent = '';
    a.box.append(svgIcon(no ? 'i-close' : unasked ? 'i-shield' : 'i-check'), el('span', 'q', a.title), el('span', 'a', answerText || 'Answered'));
    if (fresh && detail) { // what ran unasked: the whole command or file, shown on a tap
      const pre = el('pre', 'ask-detail', String(detail).slice(0, 6000));
      pre.hidden = true;
      a.box.classList.add('more');
      a.box.setAttribute('role', 'button');
      a.box.setAttribute('aria-expanded', 'false');
      a.box.appendChild(pre);
      a.box.addEventListener('click', () => { pre.hidden = !pre.hidden; a.box.setAttribute('aria-expanded', pre.hidden ? 'false' : 'true'); });
    }
    if (fresh) push(a.box); else afterAdd();
  }
  // A run that ended (finished, stopped or failed) no longer waits for anything.
  function dropOpenAsks() {
    for (const [id, a] of ai.asks) if (!a.done) resolveAsk(id, 'Not answered');
  }

  function setAiState(st, text) {
    const wasActive = ai.state === 'working' || ai.state === 'asking';
    ai.state = st === 'working' || st === 'asking' || st === 'error' ? st : 'idle';
    if (!wasActive && (ai.state === 'working' || ai.state === 'asking')) ai.runModel = modelLabel(); // a run keeps the model it started with
    ai.note = text ? String(text) : '';
    ai.stopping = false;
    if (ai.state === 'idle' || ai.state === 'error') dropOpenAsks();
    renderChatStatus();
    if (!ai.rebuilding) watchOnState();
  }

  // The line beside the small picture.
  function renderStrip() {
    const online = !!(state.ws && state.ws.readyState === 1);
    const busy = online && ai.state === 'working', asking = online && ai.state === 'asking';
    const paused = !stream.live;
    ctSub.textContent = !online ? 'Not connected'
      : asking ? 'Claude is waiting for your answer.'
      : paused ? (busy ? 'Claude is working. Tap to watch live.' : 'Paused. Tap to watch live.')
      : busy ? 'Claude is working. Tap to take over.' : 'Live picture. Tap to take over.';
    ctSub.className = busy ? 'is-busy' : asking ? 'is-ask' : '';
  }

  function renderChatStatus() {
    const online = !!(state.ws && state.ws.readyState === 1);
    let cls = '', text = '', act = '';
    if (!online) { cls = 'offline'; text = 'Not connected to the Mac. Trying again…'; }
    else if (!ai.ready && ai.late) { cls = 'error'; text = 'Claude is not set up on this Mac yet. Update Telehand on the Mac.'; }
    else if (ai.state === 'working') {
      cls = 'working';
      text = ai.stopping ? 'Stopping…' : (ai.note || 'Claude is working…') + (ai.runModel ? ' · ' + ai.runModel : '') // which model is on it
        + (ai.config && ai.config.approve === 'auto' ? ' · not asking' : ''); // approvals are switched off
      act = ai.stopping ? '' : 'Stop';
    }
    else if (ai.state === 'asking') { cls = 'asking'; text = (ai.note || 'Waiting for your answer') + (ai.config && ai.config.approve === 'auto' ? ' · not asking' : ''); act = 'Show'; }
    else if (ai.state === 'error') { cls = 'error'; text = ai.note || 'Something went wrong.'; act = 'OK'; }
    else if (ai.config && ai.config.approve === 'auto') { cls = 'noask'; text = 'Not asking before commands and file changes'; } // always in view while it is off
    chatStatus.hidden = !cls;
    chatStatus.className = cls;
    csText.textContent = text;
    csAct.hidden = !act;
    csAct.textContent = '';
    if (act === 'Stop') csAct.appendChild(svgIcon('i-stop'));
    if (act) csAct.appendChild(document.createTextNode(act));
    csAct.dataset.act = act;
    chatList.classList.toggle('working', cls === 'working');
    renderStageStop();
    // the line beside the small picture, and the dot on the Chat tab while the Mac screen is showing
    const busy = online && ai.state === 'working', asking = online && ai.state === 'asking';
    renderStrip();
    viewBadge.hidden = state.tab === 'chat' || !(busy || asking);
    viewBadge.className = asking ? 'is-ask' : 'is-busy';
    if (!chatEl.hidden && ai.pinned) chatList.scrollTop = chatList.scrollHeight;
  }
  // Stop, wherever it was pressed: beside the status line in the chat, or on the Mac's picture.
  function stopRun() {
    tts.stop();
    if (!send({ t: 'ai', op: 'stop' })) { toast('Not connected to the Mac.'); return; }
    ai.stopping = true;
    renderChatStatus();
  }
  const stageStop = $('#stage-stop');
  stageStop.addEventListener('click', stopRun);
  // Shown while Claude is working or waiting, wherever the Mac's picture is what the person is
  // looking at. Beside the small picture in the chat, the status line's own Stop is right there.
  function renderStageStop() {
    let onPicture = false;
    try { onPicture = state.tab !== 'chat' || isBig() || splitMq.matches; } catch { return; } // called before the page has finished setting up
    const online = !!(state.ws && state.ws.readyState === 1);
    const active = ai.state === 'working' || ai.state === 'asking';
    stageStop.hidden = !(online && active && onPicture);
    stageStop.disabled = !!ai.stopping;
    stageStop.lastElementChild.textContent = ai.stopping ? 'Stopping…' : 'Stop';
  }
  csAct.addEventListener('click', () => {
    const act = csAct.dataset.act;
    if (act === 'Stop') {
      stopRun();
    } else if (act === 'Show') {
      let last = null;
      for (const a of ai.asks.values()) if (!a.done) last = a;
      if (last) chatList.scrollTo({ top: last.box.offsetTop - Math.max(0, (chatList.clientHeight - last.box.offsetHeight) / 2), behavior: 'smooth' });
      else toBottom();
    } else if (act === 'OK') {
      ai.state = 'idle';
      ai.note = '';
      renderChatStatus();
    }
  });

  // The whole chat so far, asked for on every connect: a reconnect or a second phone shows the same chat.
  function askAiHistory() {
    ai.ready = false;
    ai.late = false;
    clearTimeout(ai.readyTimer);
    send({ t: 'ai', op: 'history' });
    ai.readyTimer = setTimeout(() => { if (!ai.ready) { ai.late = true; renderChatStatus(); } }, 4000);
  }
  function onAiHistory(m) {
    ai.ready = true;
    ai.late = false;
    clearTimeout(ai.readyTimer);
    clearChat();
    setAiConfig(m.config || null); // an older Mac helper sends none: the Claude settings stay hidden
    chatList.classList.add('fresh'); // no entrance animation for old messages
    ai.state = 'idle';
    ai.note = '';
    ai.rebuilding = true; // old messages: drawn, never read aloud
    try { for (const ev of Array.isArray(m.events) ? m.events : []) addEvent(ev); } finally { ai.rebuilding = false; }
    const st = typeof m.state === 'string' ? m.state : 'idle';
    if (st !== ai.state) setAiState(st, ''); else renderChatStatus();
    watchOnState(true);
    toBottom();
    requestAnimationFrame(() => { toBottom(); chatList.classList.remove('fresh'); });
  }

  // ---------- typing an instruction ----------
  function growInput() {
    // Empty box: the mic is the main button. With text: Send is, and the mic steps back to add more.
    // The buttons change first, because Send appearing makes the box narrower and the text may wrap.
    const has = !!chatInput.value.trim();
    chatSend.hidden = chatSend.disabled = !has;
    chatMic.classList.toggle('main', !has);
    chatInput.style.height = 'auto';
    chatInput.style.height = clamp(chatInput.scrollHeight + 2, 44, 132) + 'px';
    if (ai.pinned) chatList.scrollTop = chatList.scrollHeight;
  }
  function sendChat() {
    stopAutoSend();
    const text = chatInput.value.trim().slice(0, 8000);
    if (!text) return;
    tts.unlock(); // a tap: lets the phone speak Claude's answer later
    tts.stop();
    if (!send({ t: 'ai', op: 'send', text })) { toast('Not connected to the Mac. Your message is still here.'); return; }
    ai.forcePin = true; // the Mac echoes it back as a "user" event, which is what draws it
    chatInput.value = '';
    growInput();
  }
  chatInput.addEventListener('input', growInput);
  chatInput.addEventListener('keydown', (e) => {
    if (e.key !== 'Enter' || e.shiftKey || e.isComposing || e.keyCode === 229) return;
    if (softKb) return; // phone keyboard: Return makes a new line, the Send button sends
    e.preventDefault(); // a real keyboard: Enter sends, Shift+Enter makes a new line
    sendChat();
  });
  // Tapping Send must not take the keyboard away.
  chatSend.addEventListener('mousedown', (e) => e.preventDefault());
  chatSend.addEventListener('touchend', (e) => { if (e.cancelable) e.preventDefault(); if (!chatSend.disabled) sendChat(); }, { passive: false });
  chatSend.addEventListener('click', sendChat);

  // With the phone keyboard up, the bar goes away and the small picture shrinks to leave room for the chat.
  function chatKb(on) {
    if (document.body.classList.contains('ckb') === on) return;
    document.body.classList.toggle('ckb', on);
    fitApp();
    setTimeout(fitApp, 350);
  }
  chatEl.addEventListener('focusin', (e) => { if (coarse && e.target.tagName === 'TEXTAREA') chatKb(true); });
  chatEl.addEventListener('focusout', () => setTimeout(() => {
    const a = document.activeElement;
    if (!(a && a.tagName === 'TEXTAREA' && chatEl.contains(a))) chatKb(false);
  }, 0));

  const EXAMPLES = [
    ['t-web', 'Open Safari and search for…', 'Open Safari and search for '],
    ['t-screenshot', 'What is on my screen right now?', 'What is on my screen right now?'],
    ['t-bash', 'Open Terminal and run git status in my project', 'Open Terminal and run git status in my project'],
    ['t-read', 'Find the latest file in Downloads and open it', 'Find the latest file in Downloads and open it'],
  ];
  for (const [ic, label, fill] of EXAMPLES) {
    const b = el('button');
    b.type = 'button';
    b.append(svgIcon(ic), el('span', '', label));
    b.addEventListener('click', () => {
      chatInput.value = fill;
      growInput();
      chatInput.focus();
      try { chatInput.setSelectionRange(fill.length, fill.length); } catch { /* not focused */ }
    });
    chatExamples.appendChild(b);
  }

  // ====================================================================
  // Reading aloud: the phone's own voice speaks Claude's replies
  // ====================================================================
  const synth = 'speechSynthesis' in window && typeof SpeechSynthesisUtterance !== 'undefined' ? window.speechSynthesis : null;
  const sayToggles = [...document.querySelectorAll('.say-toggle')];
  const swRead = $('#sw-read'), swAutosend = $('#sw-autosend');

  // What gets spoken: the words only. No asterisks, backticks, bullets or web addresses read out.
  function speakable(text) {
    return String(text).replace(/\r\n?/g, '\n')
      .replace(/`([^`\n]*)`/g, '$1')
      .replace(/\*\*([^*\n]+?)\*\*/g, '$1')
      .replace(/https?:\/\/\S+/g, ' a link ')
      .replace(/^\s*[-*•]\s+/gm, '')
      .replace(/^\s*(\d{1,3})[.)]\s+/gm, '$1. ')
      .replace(/[*`_#>|~]+/g, ' ')
      .split('\n').map((l) => l.trim()).filter(Boolean)
      .map((l) => (/[.!?:;,।]$/.test(l) ? l : l + '.')).join(' ')
      .replace(/\s{2,}/g, ' ').trim();
  }
  // Short pieces, a sentence or two each: iOS stops speaking long passages part way through.
  function speechParts(text, max = 180) {
    const out = [];
    let cur = '';
    const flush = () => { if (cur.trim()) out.push(cur.trim()); cur = ''; };
    for (let sentence of text.match(/[^.!?।]+(?:[.!?।]+["')\]]*|$)\s*/g) || []) {
      while (sentence.length > max) { // one very long sentence: break at a comma or a space
        let cut = Math.max(sentence.lastIndexOf(', ', max), sentence.lastIndexOf(' ', max));
        if (cut < max * 0.4) cut = max;
        flush();
        out.push(sentence.slice(0, cut + 1).trim());
        sentence = sentence.slice(cut + 1);
      }
      if (cur.length + sentence.length > max) flush();
      cur += sentence;
    }
    flush();
    return out.filter(Boolean);
  }
  const isDevanagari = (text) => {
    const letters = text.replace(/[^\p{L}]/gu, '');
    return letters.length > 0 && (letters.match(/[ऀ-ॿ]/g) || []).length / letters.length > 0.4;
  };

  const tts = {
    on: store.get(LS.read) === '1',
    unlocked: false, queue: [], current: null, btn: null, token: 0, watch: 0, quiet: 0, ticks: 0,
    // iOS only lets a page speak after a tap. An empty utterance inside a tap opens the door for later.
    unlock() {
      if (!synth || this.unlocked) return;
      this.unlocked = true;
      try { const u = new SpeechSynthesisUtterance(''); u.volume = 0; synth.speak(u); } catch { /* not allowed yet */ }
    },
    busy() { return !!(this.current || this.queue.length); },
    setBtn(btn) {
      if (this.btn === btn) return;
      if (this.btn) { this.btn.classList.remove('speaking'); this.btn.setAttribute('aria-label', 'Read this aloud'); }
      this.btn = btn;
      if (btn) { btn.classList.add('speaking'); btn.setAttribute('aria-label', 'Stop reading'); }
      for (const t of sayToggles) t.classList.toggle('speaking', this.busy());
    },
    stop() {
      this.token += 1;
      this.queue.length = 0;
      this.current = null;
      clearInterval(this.watch);
      this.watch = 0;
      if (synth) { try { synth.cancel(); } catch { /* nothing was speaking */ } }
      this.setBtn(null);
      for (const t of sayToggles) t.classList.remove('speaking');
    },
    // append: add to what is being read (replies arriving one after another) instead of cutting it off
    speak(text, btn, append) {
      if (!synth) { if (!append) toast('This phone cannot read text aloud.'); return; }
      const clean = speakable(text);
      const parts = speechParts(clean);
      if (!parts.length) return;
      if (!append || !this.busy()) this.stop();
      const deva = isDevanagari(clean);
      for (const p of parts) this.queue.push({ text: p, btn: btn || null, deva });
      this.pump();
    },
    pump() {
      if (this.current) return;
      const item = this.queue.shift();
      if (!item) { this.setBtn(null); clearInterval(this.watch); this.watch = 0; for (const t of sayToggles) t.classList.remove('speaking'); return; }
      const u = new SpeechSynthesisUtterance(item.text);
      if (item.deva) { // Nepali or Hindi text: a voice that can read the script, when the phone has one
        const voices = synth.getVoices() || [];
        const v = voices.find((x) => /^ne\b/i.test(x.lang)) || voices.find((x) => /^hi\b/i.test(x.lang));
        if (v) u.voice = v;
        u.lang = v ? v.lang : 'hi-IN';
      }
      const my = this.token;
      const next = () => { if (my !== this.token || this.current !== u) return; this.current = null; this.pump(); };
      u.onend = next;
      u.onerror = next;
      this.current = u; // kept so the browser cannot drop it mid-sentence
      this.setBtn(item.btn);
      for (const t of sayToggles) t.classList.add('speaking');
      try { synth.speak(u); } catch { next(); return; }
      // Some browsers never report the end of a piece. If nothing is being spoken any more, or one
      // short piece has somehow been "speaking" for half a minute, move on.
      this.quiet = 0;
      this.ticks = 0;
      if (!this.watch) {
        this.watch = setInterval(() => {
          if (!this.current) return;
          const stuck = ++this.ticks > 60;
          if (!stuck && (synth.speaking || synth.pending)) { this.quiet = 0; return; }
          if (stuck || ++this.quiet >= 3) {
            if (stuck) { try { synth.cancel(); } catch { /* ignore */ } }
            this.current = null;
            this.pump();
          }
        }, 500);
      }
    },
  };
  if (synth) { try { synth.getVoices(); if (synth.addEventListener) synth.addEventListener('voiceschanged', () => synth.getVoices()); } catch { /* fine */ } }

  function renderSay() {
    for (const t of sayToggles) {
      t.hidden = !synth;
      t.setAttribute('aria-checked', tts.on ? 'true' : 'false');
      t.querySelector('use').setAttribute('href', tts.on ? '#i-say' : '#i-say-off');
    }
    swRead.setAttribute('aria-checked', tts.on ? 'true' : 'false');
    swRead.disabled = !synth;
  }
  function setReadAloud(on, tell) {
    if (on && !synth) { toast('This phone cannot read text aloud.'); return; }
    tts.on = !!on;
    store.set(LS.read, tts.on ? '1' : '0');
    if (tts.on) tts.unlock(); else tts.stop();
    renderSay();
    if (tell) toast(tts.on ? "Claude's replies will be read aloud." : 'Reading aloud is off.', 1800);
  }
  for (const t of sayToggles) t.addEventListener('click', () => setReadAloud(!tts.on, true));
  swRead.addEventListener('click', () => setReadAloud(!tts.on, false));

  // ====================================================================
  // Speaking an instruction: record here, the Mac turns it into text (PROTOCOL.md, Voice)
  // ====================================================================
  const recEl = $('#rec'), recTime = $('#rec-time'), recWave = $('#rec-wave'), recLang = $('#rec-lang');
  const voiceWait = $('#voice-wait'), voiceWaitText = $('#voice-wait-text');
  const segLang = $('#seg-lang'), voiceNote = $('#voice-note');
  const VOICE = { maxMs: 60000, waitMs: 40000, waitOtherMs: 75000, slowNoteMs: 6000, holdMs: 12000, minMs: 350, autoSendMs: 3000, maxB64: 2.5 * 1024 * 1024 };
  const voice = {
    phase: 'idle', // idle, starting (asking for the mic), recording, packing, holding (link is down), waiting (for the Mac's text)
    stream: null, rec: null, chunks: [], mime: '', actx: null, analyser: null, buf: null,
    raf: 0, t0: 0, lastBar: 0, cap: 0, timer: 0, noteTimer: 0, slowNote: false, seq: 0, runs: 0, id: '', pending: null, cancelled: false,
    hadText: false, // the box already held typed text when the recording began
    autosend: store.get(LS.autosend) === '1',
    lang: store.get(LS.lang) || '',
  };
  const isOnline = () => !!(state.ws && state.ws.readyState === 1);

  function setVoiceInfo(v) {
    const langs = v && Array.isArray(v.langs) ? v.langs.filter((l) => l && typeof l.id === 'string').map((l) => ({ id: l.id, name: String(l.name || l.id) })) : [];
    state.voice = v
      ? { ready: v.ready === true, why: String(v.why || ''), langs }
      : { ready: false, why: 'Update Telehand on the Mac to use voice.', langs: [] };
    if (!state.voice.ready && !state.voice.why) state.voice.why = 'The Mac cannot turn voice into text right now.';
    if (langs.length && !langs.some((l) => l.id === voice.lang)) voice.lang = langs[0].id; // the Mac lists its best language first
    renderVoice();
  }
  const langName = () => (state.voice.langs.find((l) => l.id === voice.lang) || { name: 'Language' }).name;
  function setLang(id) {
    if (!state.voice.langs.some((l) => l.id === id)) return;
    voice.lang = id;
    store.set(LS.lang, id);
    renderVoice();
  }
  function renderVoice() {
    chatMic.classList.toggle('off', !state.voice.ready);
    chatMic.setAttribute('aria-disabled', state.voice.ready ? 'false' : 'true');
    recLang.hidden = state.voice.langs.length < 2;
    recLang.lastElementChild.textContent = langName();
    renderVoiceSettings();
  }
  function renderVoiceSettings() {
    renderSay();
    swAutosend.setAttribute('aria-checked', voice.autosend ? 'true' : 'false');
    segLang.textContent = '';
    for (const l of state.voice.langs) {
      const b = el('button', l.id === voice.lang ? 'on' : '', l.name);
      b.type = 'button';
      b.addEventListener('click', () => setLang(l.id));
      segLang.appendChild(b);
    }
    segLang.hidden = state.voice.langs.length < 2;
    const langBlock = document.querySelector('#lang-block'); if (langBlock) langBlock.hidden = state.voice.langs.length < 2; // one language: no choice to show
    $('.lang-hint').hidden = segLang.hidden;
    voiceNote.hidden = state.voice.ready;
    voiceNote.textContent = state.voice.ready ? '' : 'Speaking is not available: ' + state.voice.why;
  }
  swAutosend.addEventListener('click', () => {
    voice.autosend = !voice.autosend;
    store.set(LS.autosend, voice.autosend ? '1' : '0');
    renderVoiceSettings();
  });
  recLang.addEventListener('click', () => { // step to the next language without leaving the recording
    const ls = state.voice.langs;
    if (ls.length < 2) return;
    setLang(ls[(Math.max(0, ls.findIndex((l) => l.id === voice.lang)) + 1) % ls.length].id);
  });

  function setVoiceUI() {
    const p = voice.phase, recording = p === 'starting' || p === 'recording', waiting = p === 'packing' || p === 'holding' || p === 'waiting';
    chatForm.hidden = p !== 'idle';
    recEl.hidden = !recording;
    voiceWait.hidden = !waiting;
    voiceWaitText.textContent = p === 'holding' ? 'Waiting for the Mac to reconnect…'
      : p === 'waiting' && voice.slowNote ? 'This language takes a little longer…' : 'Turning your voice into text…';
    if (ai.pinned) chatList.scrollTop = chatList.scrollHeight;
  }

  function micError(e) {
    const n = e && e.name;
    if (n === 'NotAllowedError' || n === 'SecurityError' || n === 'PermissionDeniedError') {
      const again = 'The microphone is not allowed. Close Telehand, open it again, tap the mic and choose Allow. ';
      const ua = navigator.userAgent;
      if (/Android/.test(ua)) return again + 'If the phone does not ask, open Chrome, then Settings, Site settings, Microphone, and allow this address.';
      if (/iPhone|iPad/.test(ua)) return again + 'If the iPhone does not ask, open Settings, Apps, Safari, Microphone and set it to Ask or Allow.';
      return again + 'If it does not ask, allow the microphone for this address in the browser\'s settings.';
    }
    if (n === 'NotFoundError' || n === 'OverconstrainedError') return 'No microphone was found on this phone.';
    return 'The microphone could not be started. Try again.';
  }

  // Lets go of the microphone (the orange dot on the iPhone goes out) and the level meter.
  function releaseMic() {
    cancelAnimationFrame(voice.raf);
    clearTimeout(voice.cap);
    voice.raf = voice.cap = 0;
    if (voice.stream) { for (const t of voice.stream.getTracks()) { try { t.stop(); } catch { /* already stopped */ } } }
    if (voice.actx) { try { voice.actx.close(); } catch { /* already closed */ } }
    voice.stream = voice.actx = voice.analyser = voice.buf = null;
  }
  function voiceIdle(note, ms) {
    clearTimeout(voice.timer);
    clearTimeout(voice.noteTimer);
    voice.timer = voice.noteTimer = 0;
    voice.slowNote = false;
    voice.pending = null;
    voice.id = '';
    voice.rec = null;
    voice.chunks = [];
    releaseMic();
    voice.phase = 'idle';
    setVoiceUI();
    growInput();
    if (note) toast(note, ms || 4200);
  }

  const fmtRec = (ms) => { const t = Math.floor(ms / 1000); return Math.floor(t / 60) + ':' + String(t % 60).padStart(2, '0'); };
  function drawRec() {
    if (voice.phase !== 'recording') return;
    const t = now(), ms = t - voice.t0;
    recTime.textContent = fmtRec(ms);
    recTime.classList.toggle('near', VOICE.maxMs - ms < 10000);
    if (t - voice.lastBar > 70) { // a new bar about 14 times a second, sliding in from the right like a voice memo
      voice.lastBar = t;
      let level = 0.06 + 0.05 * Math.abs(Math.sin(t / 260)); // no meter available: a gentle idle ripple
      if (voice.analyser) {
        voice.analyser.getByteTimeDomainData(voice.buf);
        let sum = 0;
        for (let i = 0; i < voice.buf.length; i++) { const v = (voice.buf[i] - 128) / 128; sum += v * v; }
        level = Math.min(1, Math.sqrt(sum / voice.buf.length) * 3.2);
      }
      const bar = document.createElement('i');
      bar.style.height = Math.round(3 + level * 23) + 'px';
      recWave.appendChild(bar);
      const room = Math.max(8, Math.floor(recWave.clientWidth / 5));
      while (recWave.childElementCount > room) recWave.firstElementChild.remove();
    }
    voice.raf = requestAnimationFrame(drawRec);
  }

  async function startRecording() {
    if (voice.phase !== 'idle') return;
    tts.unlock(); // a tap: lets the phone speak later
    tts.stop();
    if (!isOnline()) { toast('Not connected to the Mac.'); return; }
    if (!state.voice.ready) { toast(state.voice.why, 5000); return; }
    if (!(navigator.mediaDevices && navigator.mediaDevices.getUserMedia) || typeof MediaRecorder === 'undefined') {
      toast(window.isSecureContext ? 'This browser cannot record sound.' : 'Speaking needs the secure link (https) to the Mac.', 5000);
      return;
    }
    stopAutoSend();
    voice.phase = 'starting';
    voice.cancelled = false;
    voice.hadText = !!chatInput.value.trim();
    const run = ++voice.runs; // tells this attempt from a later one, if the person cancels and taps again quickly
    if (chatEl.contains(document.activeElement)) document.activeElement.blur();
    recTime.textContent = '0:00';
    recTime.classList.remove('near');
    recWave.textContent = '';
    setVoiceUI();
    // Made inside the tap, before any waiting, so iOS lets the level meter run.
    let actx = null;
    try { const AC = window.AudioContext || window.webkitAudioContext; if (AC) actx = new AC(); } catch { actx = null; }
    let stream;
    try {
      stream = await navigator.mediaDevices.getUserMedia({ audio: true });
    } catch (e) {
      if (actx) { try { actx.close(); } catch { /* ignore */ } }
      if (run === voice.runs && voice.phase === 'starting') voiceIdle(micError(e), 9000);
      return;
    }
    if (run !== voice.runs || voice.cancelled || voice.phase !== 'starting') {
      // Cancelled while iOS was still asking: let go of this microphone straight away.
      for (const t of stream.getTracks()) { try { t.stop(); } catch { /* already stopped */ } }
      if (actx) { try { actx.close(); } catch { /* ignore */ } }
      return;
    }
    voice.stream = stream;
    voice.actx = actx;
    const supported = (t) => { try { return MediaRecorder.isTypeSupported(t); } catch { return false; } };
    // AAC first, named outright: the Mac reads it without extra tools. Chrome on Android would
    // otherwise put Opus inside its "audio/mp4", which the Mac can only read with ffmpeg.
    const type = ['audio/mp4;codecs=mp4a.40.2', 'audio/mp4', 'audio/webm;codecs=opus', 'audio/webm'].find(supported) || '';
    let rec;
    try { rec = new MediaRecorder(stream, type ? { mimeType: type, audioBitsPerSecond: 64000 } : undefined); }
    catch { try { rec = new MediaRecorder(stream); } catch { voiceIdle('This phone could not start recording.'); return; } }
    voice.rec = rec;
    voice.chunks = [];
    voice.packed = false;
    voice.mime = String(rec.mimeType || type || 'audio/mp4').split(';')[0] || 'audio/mp4';
    rec.ondataavailable = (e) => { if (e.data && e.data.size) voice.chunks.push(e.data); };
    // The recorder can end without the red button: a phone call takes the microphone, or iOS stops it.
    // Whatever was said up to then is still sent, never left showing "recording" and then lost.
    const ended = () => {
      if (voice.rec !== rec) return;
      if (voice.phase === 'recording') { voice.phase = 'packing'; cancelAnimationFrame(voice.raf); clearTimeout(voice.cap); setVoiceUI(); }
      onRecorderStop(rec);
    };
    rec.onstop = ended;
    rec.onerror = () => {
      if (voice.rec !== rec || voice.phase !== 'recording') return;
      try { if (rec.state !== 'inactive') { rec.stop(); return; } } catch { /* already stopped */ }
      setTimeout(ended, 250); // stopped already and may not report it: finish with what there is
    };
    for (const track of stream.getAudioTracks()) track.addEventListener('ended', () => { if (voice.rec === rec && voice.phase === 'recording') finishRecording(true); });
    try { rec.start(); } catch { voiceIdle('This phone could not start recording.'); return; }
    if (actx) {
      try {
        if (actx.state === 'suspended') actx.resume();
        const an = actx.createAnalyser();
        an.fftSize = 512;
        actx.createMediaStreamSource(stream).connect(an);
        voice.analyser = an;
        voice.buf = new Uint8Array(an.fftSize);
      } catch { voice.analyser = null; }
    }
    voice.phase = 'recording';
    voice.t0 = now();
    voice.lastBar = 0;
    voice.cap = setTimeout(() => { if (voice.rec === rec && voice.phase === 'recording') { toast('That is the 60 second limit. Sending what you said.', 3000); finishRecording(); } }, VOICE.maxMs);
    setVoiceUI();
    drawRec();
  }

  function finishRecording(byItself) {
    if (voice.phase === 'starting') { cancelRecording(); return; }
    if (voice.phase !== 'recording' || !voice.rec) return;
    if (byItself !== true && now() - voice.t0 < VOICE.minMs) { cancelRecording('Tap the mic, say what you want, then tap the red button.'); return; }
    voice.phase = 'packing';
    cancelAnimationFrame(voice.raf);
    clearTimeout(voice.cap);
    setVoiceUI();
    try { voice.rec.stop(); } catch { voiceIdle('The recording could not be finished. Try again.'); }
  }

  function cancelRecording(note) {
    if (voice.phase === 'idle') return;
    voice.cancelled = true;
    const rec = voice.rec;
    if (rec) { rec.onstop = rec.ondataavailable = rec.onerror = null; try { if (rec.state !== 'inactive') rec.stop(); } catch { /* already stopped */ } }
    voiceIdle(typeof note === 'string' ? note : '');
  }

  function blobToB64(blob) {
    return new Promise((resolve, reject) => {
      const fr = new FileReader();
      fr.onload = () => { const s = String(fr.result || ''); resolve(s.slice(s.indexOf(',') + 1)); };
      fr.onerror = () => reject(fr.error || new Error('read failed'));
      fr.readAsDataURL(blob);
    });
  }

  async function onRecorderStop(rec) {
    if (voice.rec !== rec || voice.phase !== 'packing' || voice.packed) return;
    voice.packed = true; // once per recording, however many ways it reported its end
    const blob = new Blob(voice.chunks, { type: voice.mime });
    voice.chunks = [];
    releaseMic(); // the microphone is let go the moment the recording ends
    if (!blob.size) { voiceIdle('Nothing was recorded. Try again.'); return; }
    if (Math.ceil(blob.size / 3) * 4 > VOICE.maxB64) { voiceIdle('That recording is too big to send. Say it in a shorter piece.', 5000); return; }
    let data = '';
    try { data = await blobToB64(blob); } catch { data = ''; }
    if (voice.rec !== rec || voice.phase !== 'packing') return; // cancelled meanwhile
    if (!data) { voiceIdle('The recording could not be read. Try again.'); return; }
    voice.seq += 1;
    voice.id = 'v' + voice.seq;
    voice.pending = { t: 'voice', id: voice.id, mime: voice.mime, lang: voice.lang || (state.voice.langs[0] || {}).id || 'en-US', data };
    sendVoice();
  }

  function sendVoice() {
    const msg = voice.pending;
    if (!msg) return;
    clearTimeout(voice.timer);
    clearTimeout(voice.noteTimer);
    voice.slowNote = false;
    if (isOnline() && send(msg)) {
      voice.pending = null;
      voice.phase = 'waiting';
      // English comes back in a second or two. Other languages are worked out more slowly on the Mac.
      const english = /^en\b/i.test(String(msg.lang || ''));
      voice.timer = setTimeout(() => { if (voice.phase === 'waiting') voiceIdle('The Mac took too long to answer. Tap the mic and try again.', 5000); }, english ? VOICE.waitMs : VOICE.waitOtherMs);
      if (!english) voice.noteTimer = setTimeout(() => { if (voice.phase === 'waiting') { voice.slowNote = true; setVoiceUI(); } }, VOICE.slowNoteMs);
    } else { // the link dropped while you were talking: keep the recording and send it when the Mac is back
      voice.phase = 'holding';
      voice.timer = setTimeout(() => { if (voice.phase === 'holding') voiceIdle('Not connected to the Mac, so your recording was not sent. Try again in a moment.', 5000); }, VOICE.holdMs);
    }
    setVoiceUI();
  }
  function voiceOnConnect() { if (voice.phase === 'holding') sendVoice(); }
  function voiceOnDisconnect() {
    // An answer can no longer arrive on a dropped link. A recording still running carries on.
    if (voice.phase === 'waiting') voiceIdle('The connection dropped before the Mac answered. Tap the mic and say it again.', 5000);
  }

  function onVoiceText(m) {
    if (voice.phase !== 'waiting' || String(m.id) !== voice.id) return;
    const err = typeof m.error === 'string' && m.error ? m.error : '';
    const text = typeof m.text === 'string' ? m.text.trim() : '';
    voiceIdle();
    if (err) { toast(err, 5000); return; }
    if (!text) { toast("I didn't catch that. Tap the mic and try again.", 3500); return; }
    const before = chatInput.value.replace(/\s+$/, '');
    chatInput.value = (before ? before + ' ' : '') + text;
    growInput();
    chatInput.scrollTop = chatInput.scrollHeight;
    // Sent by itself only when that is clearly what the person is waiting for: the app is in front, on the
    // Chat, and the box held nothing they had typed. Even then there are a few seconds to call it back.
    if (voice.autosend && !document.hidden && state.tab === 'chat' && !voice.hadText && !before) startAutoSend();
    else toast('Check it, then tap Send.', 1800);
  }

  // "Send as soon as I stop talking": a short countdown with Cancel, never an instant send.
  const autoEl = $('#auto-send'), autoText = $('#auto-send-text'), autoBar = $('#auto-send-bar');
  const auto = { timer: 0, tick: 0, until: 0, text: '' };
  function startAutoSend() {
    stopAutoSend();
    auto.text = chatInput.value;
    auto.until = now() + VOICE.autoSendMs;
    autoEl.hidden = false;
    autoBar.style.transition = 'none';
    autoBar.style.transform = 'scaleX(1)';
    void autoBar.offsetWidth;
    autoBar.style.transition = `transform ${VOICE.autoSendMs}ms linear`;
    autoBar.style.transform = 'scaleX(0)';
    const show = () => { autoText.textContent = 'Sending in ' + Math.max(1, Math.ceil((auto.until - now()) / 1000)) + '…'; };
    show();
    auto.tick = setInterval(show, 200);
    auto.timer = setTimeout(() => {
      const still = !document.hidden && state.tab === 'chat' && chatInput.value === auto.text && voice.phase === 'idle';
      stopAutoSend();
      if (still) sendChat();
    }, VOICE.autoSendMs);
    if (ai.pinned) chatList.scrollTop = chatList.scrollHeight;
  }
  function stopAutoSend() {
    if (!auto.timer) return;
    clearTimeout(auto.timer);
    clearInterval(auto.tick);
    auto.timer = auto.tick = 0;
    autoEl.hidden = true;
  }
  const autoPending = () => !!auto.timer;
  chatInput.addEventListener('input', stopAutoSend);   // editing the words: the person has taken over
  chatInput.addEventListener('focus', stopAutoSend);

  // Taps must not take the keyboard away first and then miss, so they are caught on touchend as well.
  const tap = (node, fn) => {
    node.addEventListener('mousedown', (e) => e.preventDefault());
    node.addEventListener('touchend', (e) => { if (e.cancelable) e.preventDefault(); fn(); }, { passive: false });
    node.addEventListener('click', fn);
  };
  tap(chatMic, startRecording);
  tap($('#rec-done'), finishRecording);
  tap($('#rec-cancel'), () => cancelRecording());
  tap($('#voice-wait-cancel'), () => cancelRecording());
  tap($('#auto-send-cancel'), () => { stopAutoSend(); toast('Not sent. Your words are in the box.', 1800); });
  renderSay();
  renderVoice();

  // ====================================================================
  // Watching Claude work: the live picture in the chat, small or large
  // ====================================================================
  const capEl = $('#cap'), capIcon = $('#cap-icon'), capText = $('#cap-text');
  const stageSmall = $('#stage-small'), swWatch = $('#sw-watch');
  const WATCH = { shrinkMs: 4000, thinkMs: 2000, maxShare: 0.45, minBig: 110, chatRoom: 64 };
  const watch = {
    size: 'small',                         // what is wanted: small strip or large picture
    auto: store.get(LS.watch) !== '0',     // grow by itself while Claude works (More, Watching)
    manual: false,                         // the person picked a size by hand during this run: leave it alone
    inRun: false, fits: true, shrink: 0, think: 0, step: null, stepAt: 0, raf: 0, until: 0, hold: null,
  };
  // The picture's frame glides to a new size (a CSS transition). The canvas inside is sized by script,
  // so it is re-fitted on every frame until the glide is over; "hold" also keeps the chat from jumping.
  function followStage(hold) {
    watch.until = now() + 320;
    if (hold) watch.hold = hold;
    if (watch.raf) return;
    const frame = () => {
      layoutView();
      if (watch.hold) watch.hold();
      if (now() < watch.until) watch.raf = requestAnimationFrame(frame);
      else { watch.raf = 0; watch.hold = null; }
    };
    watch.raf = requestAnimationFrame(frame);
  }
  function setStageSize(w, h) {
    if (stage.style.width === w && stage.style.height === h) return;
    stage.style.width = w;
    stage.style.height = h;
    followStage();
  }
  // Large only in the upright chat (side by side already shows the Mac big), and only when it leaves room to chat.
  const wantBig = () => state.tab === 'chat' && !splitMq.matches && watch.size === 'large';
  const isBig = () => wantBig() && watch.fits;

  // The exact size of the picture above the chat. Returns true when "large" stopped or started fitting.
  function sizeStage() {
    if (!(state.tab === 'chat' && !splitMq.matches)) {
      if (stage.style.width || stage.style.height) { stage.style.width = ''; stage.style.height = ''; }
      return;
    }
    const vv = window.visualViewport;
    const vh = vv ? vv.height : window.innerHeight, vw = main.clientWidth || window.innerWidth;
    const asp = canvas.width / canvas.height || 1.54;
    // Large: the full width at the Mac's own shape, but never more than 45% of what is visible.
    const natural = vw / asp;
    const bigH = Math.round(Math.min(natural, vh * WATCH.maxShare));
    // With the phone keyboard up there may be no room for a picture worth looking at (at least half its
    // full size), two lines of chat and the input: then it stays the small strip until the keyboard goes.
    const foot = $('#chat-foot').offsetHeight || 62;
    const fits = !(softKb && (bigH < Math.max(WATCH.minBig, natural * 0.5) || bigH + WATCH.chatRoom + foot > vh));
    if (fits !== watch.fits) {
      watch.fits = fits;
      document.body.classList.toggle('big', isBig());
      stageSmall.hidden = !isBig();
      renderCaption();
    }
    if (isBig()) {
      setStageSize(vw + 'px', bigH + 'px');
      main.style.setProperty('--bigh', bigH + 'px'); // lets the read-aloud switch sit on the picture
    } else {
      const pvh = document.body.classList.contains('ckb') ? 64 : 104;
      setStageSize(Math.round(Math.min(pvh * asp, vw * 0.58)) + 'px', pvh + 'px');
    }
  }

  // Switches the look. The picture glides to its new size; what the person is reading in the chat stays put.
  function applyWatch(animate) {
    const big = isBig(), was = document.body.classList.contains('big');
    const pinned = ai.pinned, before = chatList.getBoundingClientRect().top;
    document.body.classList.toggle('big', big);
    document.body.classList.toggle('run', watch.inRun);
    stageSmall.hidden = !big;
    renderCaption();
    if (!animate) stage.style.transition = 'none'; // a rebuilt chat or a change of view: straight to the new size, no glide
    sizeStage();
    if (!animate) { void stage.offsetWidth; stage.style.transition = ''; layoutView(); }
    if (was === big || chatEl.hidden) return;
    if (!animate) { if (pinned) toBottom(); return; }
    let lastTop = before;
    const hold = () => { // the list's top edge moves as the picture changes: keep the same words under the eye
      const top = chatList.getBoundingClientRect().top;
      if (pinned) chatList.scrollTop = chatList.scrollHeight;
      else if (top !== lastTop) chatList.scrollTop += top - lastTop;
      lastTop = top;
      ai.pinned = pinned;
    };
    hold();
    layoutView();
    followStage(hold);
  }

  function setWatchSize(size, byHand) {
    clearTimeout(watch.shrink);
    watch.shrink = 0;
    if (byHand) watch.manual = true; // respected until the next run starts
    if (watch.size === size) return;
    watch.size = size;
    applyWatch(true);
  }

  // Called whenever Claude's state may have changed. fromHistory: the chat was just rebuilt (no gliding, no timers).
  function watchOnState(fromHistory) {
    const active = ai.state === 'working' || ai.state === 'asking';
    if (active && !watch.inRun) { // a run has started
      watch.inRun = true;
      watch.manual = false;
      watch.step = null;
      clearTimeout(watch.shrink);
      watch.shrink = 0;
      streamOnRun(true);
      // Grows by itself only when the picture is going to be live: never with "Only when I tap".
      if (watch.auto && stream.live && watch.size !== 'large') { watch.size = 'large'; applyWatch(!fromHistory); }
      liveSteps(ai.group);
    } else if (!active && watch.inRun) { // the run is over
      watch.inRun = false;
      clearTimeout(watch.think);
      settleSteps(ai.group);
      streamOnRun(false);
      // back to the small strip after a moment, unless the person chose a size themselves during the run
      if (watch.auto && !watch.manual && watch.size === 'large') {
        if (fromHistory) { watch.size = 'small'; applyWatch(false); }
        else watch.shrink = setTimeout(() => { watch.shrink = 0; if (!watch.inRun && !watch.manual) setWatchSize('small', false); }, WATCH.shrinkMs);
      }
    }
    document.body.classList.toggle('run', watch.inRun);
    renderCaption();
  }

  function watchOnStep(ev) {
    watch.step = { tool: TOOLS[ev.tool] ? ev.tool : 'other', text: String(ev.text || '') };
    watch.stepAt = now();
    clearTimeout(watch.think);
    watch.think = setTimeout(renderCaption, WATCH.thinkMs + 50); // nothing new for two seconds: Claude is thinking
    renderCaption();
    if (ev.tool === 'click') { // show where the click landed
      wring.classList.remove('pulse');
      void wring.offsetWidth;
      wring.classList.add('pulse');
    }
  }

  // The line on the picture: the step just taken, "thinking" between steps, or that an answer is needed.
  function renderCaption() {
    renderStageStop();
    const online = !!(state.ws && state.ws.readyState === 1);
    const onPicture = state.tab === 'chat' && (isBig() || splitMq.matches);
    const active = ai.state === 'working' || ai.state === 'asking';
    if (!(onPicture && active && online && stream.live)) { capEl.hidden = true; return; } // only over a picture that is really live
    let cls = '', iconId = '', text = '';
    if (ai.state === 'asking') { cls = 'is-ask'; iconId = 'i-question'; text = 'Waiting for your answer'; }
    else if (watch.step && now() - watch.stepAt < WATCH.thinkMs) { iconId = 't-' + watch.step.tool; text = watch.step.text || 'Working'; }
    else { cls = 'is-think'; iconId = 't-other'; text = 'Claude is thinking…'; }
    capEl.className = cls;
    capIcon.textContent = '';
    capIcon.appendChild(svgIcon(iconId));
    capText.textContent = text;
    capEl.hidden = false;
  }

  function renderWatchSetting() { swWatch.setAttribute('aria-checked', watch.auto ? 'true' : 'false'); }
  swWatch.addEventListener('click', () => {
    watch.auto = !watch.auto;
    store.set(LS.watch, watch.auto ? '1' : '0');
    clearTimeout(watch.shrink); // off: nothing changes size by itself any more, including a shrink already on its way
    watch.shrink = 0;
    renderWatchSetting();
  });
  renderWatchSetting();

  // ====================================================================
  // When the Mac picture is live, and how heavy it is
  // The Mac's upload is shared with Claude's own screenshots, so the picture in the chat is a light
  // one ("preview", 10 frames a second) and only runs when someone is watching it.
  // ====================================================================
  const stagePause = $('#stage-pause'), liveModeEl = $('#live-mode');
  const STREAM = { lingerMs: 5000, tapIdleMs: 120000, debounceMs: 160 };
  const stream = {
    mode: ['work', 'tap', 'always'].includes(store.get(LS.live)) ? store.get(LS.live) : 'work', // More, "Live picture in Chat"
    tap: false,       // the person tapped to watch
    paused: false,    // the person pressed Pause
    lingerUntil: 0,   // a run just ended: stay live a little longer
    linger: 0, idle: 0, timer: 0,
    sent: null,       // what the Mac was last told on this connection: "codec|quality|fps", "stop", or null (nothing yet)
    live: false,
  };

  // Should the picture inside the chat be live right now?
  function chatWantsLive() {
    if (stream.paused) return false;
    if (stream.tap || stream.mode === 'always') return true;
    if (stream.mode === 'work') return watch.inRun || now() < stream.lingerUntil;
    return false;
  }
  function wantedStream() {
    if (document.hidden || main.hidden) return null;
    const codec = wantH264() ? 'h264' : 'jpeg';
    // The Screen view is for working the Mac: the person's own Fast or Sharp, at full speed.
    if (state.tab !== 'chat') return { codec, quality: codec === 'h264' ? state.quality : 'fast', fps: 30 };
    return chatWantsLive() ? { codec, quality: 'preview', fps: 10 } : null;
  }
  const streamKey = (w) => (w ? `${w.codec}|${w.quality}|${w.fps}` : 'stop');

  // Tells the Mac to start, change or stop the picture, but only when that differs from what it was
  // last told. Quick back-and-forth (Chat, Screen, Chat) settles before anything is sent.
  function syncStream(atOnce) {
    const w = wantedStream();
    stream.live = !!w;
    renderLive();
    clearTimeout(stream.timer);
    stream.timer = 0;
    if (streamKey(w) === stream.sent) return;
    const go = () => {
      stream.timer = 0;
      const want = wantedStream(), key = streamKey(want);
      if (key === stream.sent || !(state.ws && state.ws.readyState === 1)) return;
      if (want) {
        send({ t: 'start', codec: want.codec, quality: want.quality, fps: want.fps });
        clearTimeout(frameWatch);
        frameWatch = setTimeout(() => { if (stream.live && (!canvas.classList.contains('live') || canvas.classList.contains('stale'))) send({ t: 'keyframe' }); }, 2500);
      } else if (stream.sent !== null) { // nothing was running on a fresh connection, so there is nothing to stop
        send({ t: 'stop' });
        clearTimeout(frameWatch);
      }
      stream.sent = key;
    };
    if (atOnce) go(); else stream.timer = setTimeout(go, STREAM.debounceMs);
  }

  // How the picture looks: live, or the last picture dimmed with a play badge.
  function renderLive() {
    const inChat = state.tab === 'chat', split = inChat && splitMq.matches, preview = inChat && !split;
    const paused = inChat && !stream.live;
    document.body.classList.toggle('live', stream.live);
    stage.classList.toggle('paused', paused);
    stage.classList.toggle('nopic', paused && !state.gotFrame);
    stageOpen.hidden = !(preview || (split && paused));
    stageOpen.setAttribute('aria-label', paused ? 'Watch the Mac live' : 'Open the Mac screen');
    stagePause.hidden = !(inChat && stream.live);
    renderCaption();
    renderStrip();
  }

  // The person asks to watch: start the picture and show it large.
  function watchLive() {
    stream.paused = false;
    stream.tap = true;
    armTapIdle();
    syncStream(true);
    if (!splitMq.matches) setWatchSize('large', true);
  }
  function pauseLive() {
    stream.paused = true;
    stream.tap = false;
    clearTimeout(stream.idle);
    syncStream(true);
  }
  // A picture started by a tap, with Claude idle and nobody touching the phone, stops by itself.
  function armTapIdle() {
    clearTimeout(stream.idle);
    stream.idle = 0;
    if (!stream.tap || watch.inRun) return;
    stream.idle = setTimeout(() => {
      stream.idle = 0;
      if (!stream.tap || watch.inRun) return;
      stream.tap = false;
      syncStream(true);
      if (!stream.live) setWatchSize('small', false); // back to the strip, which shows the paused picture
    }, STREAM.tapIdleMs);
  }
  for (const type of ['pointerdown', 'keydown']) document.addEventListener(type, () => { if (stream.tap && stream.idle) armTapIdle(); }, true);
  // Side by side (landscape), the live picture can be used to work the Mac. Someone who starts
  // doing that has taken over: keep the picture live for them instead of pausing it when Claude's
  // run ends, which would also drop a button they are holding.
  stage.addEventListener('pointerdown', () => {
    if (document.body.classList.contains('chat') && splitMq.matches && stream.live) { stream.tap = true; armTapIdle(); }
  }, true);

  // Claude started or finished: called from the watching code.
  function streamOnRun(started) {
    clearTimeout(stream.linger);
    if (started) {
      clearTimeout(stream.idle);
      stream.idle = 0;
      if (stream.mode === 'work') stream.paused = false; // a new run is a new reason to look
    } else {
      stream.lingerUntil = now() + STREAM.lingerMs;
      stream.linger = setTimeout(() => syncStream(true), STREAM.lingerMs + 30);
      armTapIdle();
    }
    syncStream(true);
  }

  function renderLiveMode() { for (const b of liveModeEl.children) b.classList.toggle('on', b.dataset.v === stream.mode); }
  liveModeEl.addEventListener('click', (e) => {
    const b = e.target.closest('button');
    if (!b || b.dataset.v === stream.mode) return;
    stream.mode = b.dataset.v;
    store.set(LS.live, stream.mode);
    stream.paused = false;
    stream.tap = false;
    clearTimeout(stream.idle);
    renderLiveMode();
    syncStream(true);
  });
  renderLiveMode();
  stagePause.addEventListener('click', pauseLive);

  // ====================================================================
  // Claude settings: which model works the Mac, and how hard it thinks (PROTOCOL.md, Claude settings)
  // ====================================================================
  const claudeBlock = $('#claude-block'), segModel = $('#seg-model'), segEffort = $('#seg-effort');
  function setAiConfig(c) {
    const list = (a) => (Array.isArray(a) ? a.filter((x) => x && typeof x.id === 'string').map((x) => ({ id: x.id, name: String(x.name || x.id), note: String(x.note || '') })) : []);
    ai.config = c && typeof c === 'object' ? { model: String(c.model || ''), effort: String(c.effort || ''), models: list(c.models), efforts: list(c.efforts), auth: c.auth === 'api-key' || c.auth === 'claude' ? c.auth : '',
      approve: c.approve === 'ask' || c.approve === 'auto' ? c.approve : '' } : null; // '' from an older helper, which always asks
    // The Mac lets only a phone switch approvals off, and could not tell that this page is one
    // (it is open in a browser on the Mac itself, or the request did not come through Tailscale).
    if (c && c.refused === 'approve') ai.approveRefused = true;
    renderClaude();
    renderChatStatus();
  }
  // "Sonnet 5.5": what is running, for the status line.
  function modelLabel() {
    const c = ai.config;
    if (!c) return '';
    const m = c.models.find((x) => x.id === c.model);
    return m ? (m.note || m.name) : '';
  }
  function renderClaude() {
    const c = ai.config;
    claudeBlock.hidden = !(c && c.models.length);
    if (claudeBlock.hidden) return;
    const fill = (seg, items, current, field, tall) => {
      seg.textContent = '';
      for (const it of items) {
        const b = el('button', it.id === current ? 'on' : '');
        b.type = 'button';
        if (tall) { b.append(el('b', '', it.name)); if (it.note) b.append(el('small', '', it.note)); } else b.textContent = it.name;
        b.addEventListener('click', () => {
          if (it.id === current) return;
          if (!send({ t: 'ai', op: 'config', [field]: it.id })) { toast('Not connected to the Mac.'); return; }
          b.classList.add('busy'); // the choice moves when the Mac confirms it, here and on every other phone
          setTimeout(() => b.classList.remove('busy'), 2500);
        });
        seg.appendChild(b);
      }
    };
    fill(segModel, c.models, c.model, 'model', true);
    fill(segEffort, c.efforts, c.effort, 'effort', false);
    segEffort.hidden = !c.efforts.length;
    segEffort.previousElementSibling.hidden = segEffort.hidden;
    // Which sign-in pays for this. It is chosen on the Mac, so here it is only shown. An older helper does not say.
    const authLine = $('#claude-auth');
    authLine.hidden = !c.auth;
    authLine.textContent = c.auth === 'api-key'
      ? 'Running on an Anthropic API key stored on the Mac. Usage is billed to that API account.'
      : 'Running on the Claude Code sign-in on the Mac.';
    // Whether Claude waits for Allow before terminal commands, file changes and the like.
    const asking = c.approve !== 'auto';
    approveBlock.hidden = !c.approve;
    approveBlock.classList.toggle('off', !asking);
    approveBlock.classList.toggle('refused', asking && !!ai.approveRefused);
    swApprove.setAttribute('aria-checked', asking ? 'true' : 'false');
    $('#approve-note').textContent = asking && ai.approveRefused
      ? 'The Mac could not confirm this came from your phone, so it stays on. To switch it off at the Mac, use the menu bar icon there.'
      : asking ? 'Claude waits for your Allow before terminal commands, file changes and a few other risky steps.'
      : 'Off for every paired phone, until someone switches it back on. Claude runs commands and changes files without asking first.';
    if (!asking) approveConfirm.hidden = true;
  }
  const approveBlock = $('#approve-block'), swApprove = $('#sw-approve'), approveConfirm = $('#approve-confirm');
  const setApprove = (v) => {
    if (!send({ t: 'ai', op: 'config', approve: v })) { toast('Not connected to the Mac.'); return; }
    approveConfirm.hidden = true; // the switch itself moves when the Mac confirms, here and on every other phone
  };
  swApprove.addEventListener('click', () => {
    if (!ai.config) return;
    if (ai.config.approve === 'auto') setApprove('ask');          // back to asking: at once, no questions
    else approveConfirm.hidden = !approveConfirm.hidden;           // switching it off takes a second, deliberate tap
  });
  $('#approve-keep').addEventListener('click', () => { approveConfirm.hidden = true; });
  $('#approve-off').addEventListener('click', () => setApprove('auto'));

  // ---------- new chat ----------
  bNew.addEventListener('click', () => {
    if (!ai.items && ai.state === 'idle') { toast('This chat is already empty.'); return; }
    $('#new-note').textContent = ai.state === 'working' || ai.state === 'asking'
      ? 'Claude will stop what it is doing, forget this conversation and start fresh.'
      : 'Claude will forget this conversation and start fresh. Nothing on the Mac is changed.';
    showSheet('sheet-new');
  });
  $('#new-go').addEventListener('click', () => {
    hideSheet();
    if (!send({ t: 'ai', op: 'new' })) toast('Not connected to the Mac.');
  });

  // ---------- bottom bar ----------
  $('#b-kb').addEventListener('click', openKeyboard);
  $('#b-mode').addEventListener('click', () => setMode(state.mode === 'trackpad' ? 'touch' : 'trackpad', true));
  $('#b-apps').addEventListener('click', () => { showSheet('sheet-apps'); send({ t: 'apps' }); });
  $('#b-more').addEventListener('click', () => { renderMore(); showSheet('sheet-more'); });

  // ====================================================================
  // Page life: size changes, going to the background, staying awake
  // ====================================================================
  let wake = null;
  async function requestWake() {
    try {
      if ('wakeLock' in navigator && !document.hidden && !wake) {
        wake = await navigator.wakeLock.request('screen');
        wake.addEventListener('release', () => { wake = null; });
      }
    } catch { wake = null; }
  }

  document.addEventListener('visibilitychange', () => {
    if (document.hidden) {
      stopAutoSend();
      tts.stop();
      if (voice.phase === 'starting' || voice.phase === 'recording') cancelRecording(); // iOS takes the mic away in the background
      syncStream(true); // nobody is looking: stop the picture
      return;
    }
    if (pair.hidden === false) { probeCookie(); return; }
    if (state.ws && state.ws.readyState === 1) { lastPong = now(); syncStream(true); requestWake(); }
    else { backoff = 500; connect(); }
  });
  window.addEventListener('pagehide', () => { tts.stop(); });
  window.addEventListener('pageshow', (e) => { if (e.persisted && pair.hidden && !(state.ws && state.ws.readyState <= 1)) connect(); });
  window.addEventListener('online', () => { if (pair.hidden && !state.ws) { backoff = 500; connect(); } });

  if (window.visualViewport) {
    window.visualViewport.addEventListener('resize', fitApp);
    window.visualViewport.addEventListener('scroll', fitApp);
  }
  window.addEventListener('resize', fitApp);
  window.addEventListener('orientationchange', () => setTimeout(fitApp, 250));
  window.addEventListener('scroll', () => { if (window.scrollY || window.scrollX) window.scrollTo(0, 0); });
  // Older browsers without "overflow: clip": put the app back if focusing a field slid it.
  app.addEventListener('scroll', () => { if (app.scrollTop || app.scrollLeft) { app.scrollTop = 0; app.scrollLeft = 0; } });

  // ---------- start ----------
  setMode(state.mode, false);
  renderMods();
  (async () => {
    if (forgetPending()) { // a "Forget this Mac" the Mac has not heard yet: tell it now, and do not sign in by its cookie
      if (state.token) store.del(LS.forget); // paired again since then
      else { showPair(); if (!(await sendForget())) probeLater(); return; }
    }
    if (!state.token && !state.cookie) {
      // Nothing stored here. The Mac's cookie may still know this phone (paired in Safari, opened from the icon).
      const viaCookie = await checkCookie();
      if (!viaCookie) { showPair(); if (viaCookie === null) probeLater(); return; }
      setCookiePaired(true);
      showMain();
      connect();
      return;
    }
    showMain();
    setStatus('connecting');
    setPlaceholder('Connecting to your Mac…');
    const ok = await checkPaired();
    if (ok === false) { showPair('This phone is no longer paired. Enter the code from the Mac.'); return; }
    connect();
  })();

  // For tests in a desktop browser
  window.__pm = { state, send, toNorm, ai, setTab, voice, VOICE, tts, speakable, speechParts, autoPending, watch, WATCH, setWatchSize, stream, STREAM };
})();
