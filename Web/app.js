// Page entry point (design 7.4, "Reconnect"): connect, reconnect with a status probe, wiring.
// The policy helpers at the top are pure and tested under Node; App runs only in a browser.

import { msg, encode, parseServerMessage, ClockSync, CloseCode, PROTOCOL_VERSION } from './proto.js';
import { chooseCodec, VideoPlayer } from './video.js';
import { StageLayout, applyRect } from './layout.js';
import { InputController } from './input.js';
import { detectMac } from './winkeys.js';
import { UI, pickLocale, bannersFor, inputAllowed, serverViewOnly, targetCursor } from './ui.js';
import { TransferController } from './transfer.js';

// ---- reconnect policy --------------------------------------------------------------------

// 0.5 / 1 / 2 / 4 / 8 s, then 8 s; up to 25% jitter on top, capped at 10 s.
export class Backoff {
  constructor({ stepsMs = [500, 1000, 2000, 4000, 8000], capMs = 10000, jitter = 0.25, random = Math.random } = {}) {
    this.stepsMs = stepsMs;
    this.capMs = capMs;
    this.jitter = jitter;
    this.random = random;
    this.attempt = 0;
  }
  next() {
    const base = this.stepsMs[Math.min(this.attempt, this.stepsMs.length - 1)];
    this.attempt += 1;
    return Math.min(this.capMs, Math.round(base * (1 + this.jitter * this.random())));
  }
  reset() {
    this.attempt = 0;
  }
}

// What to do when the socket has closed. The WebSocket API does not expose the handshake status,
// so every close that is not final is followed by a probe of /api/status.
export function closeAction({ code, bye }) {
  if (code === CloseCode.VERSION_UNSUPPORTED) return 'version';
  if (bye === 'logout') return 'login';
  return 'probe';
}

export const TOO_MANY_RETRY_MS = 10000;

// What the answer of GET /api/status means. status 0 = network error.
export function statusAction(status) {
  if (status === 401) return { kind: 'login' };
  if (status === 503) return { kind: 'wait', delayMs: TOO_MANY_RETRY_MS };
  if (status === 200) return { kind: 'reconnect' };
  return { kind: 'backoff' };
}

// `state.controller` is a JSON boolean: true when this connection holds control. The words
// "you" / "other" / "none" are accepted as well; a string that is none of them is compared with
// the id the server gave this connection in `hello`, when it gave one.
export function controllerFrom(prev, hello, state) {
  const c = state ? state.controller : undefined;
  if (typeof c === 'boolean') return c;
  if (c === null) return false;
  if (c === 'you') return true;
  if (c === 'other' || c === 'none') return false;
  if (typeof c === 'string' && hello) {
    const me = hello.logId ?? hello.id ?? hello.you;
    if (typeof me === 'string') return c === me;
  }
  return prev;
}

// ---- application -------------------------------------------------------------------------

const PING_MS = 2000;
const SILENCE_LIMIT_MS = 20000;
const STABLE_MS = 5000;
const RESIZE_DEBOUNCE_MS = 150;

class App {
  constructor(win) {
    this.win = win;
    const doc = win.document;
    const nav = win.navigator;
    this.ui = new UI(doc, pickLocale(nav.languages && nav.languages.length ? [...nav.languages] : [nav.language]));
    this.canvas = doc.getElementById('screen');
    this.viewport = doc.getElementById('viewport');
    this.ime = doc.getElementById('ime');
    this.params = new URLSearchParams(win.location.search);
    this.preview = win.location.hash?.startsWith('#window=') === true;
    this.windowToken = this.preview ? win.location.hash.slice(8) : null;
    this.role = this.preview || this.params.get('role') === 'view' ? 'view' : 'control';

    this.clock = new ClockSync();
    this.layout = new StageLayout();
    this.backoff = new Backoff();
    this.conn = null;
    this.hello = null;
    this.state = null;
    this.isController = false;
    this.pasteMode = 'local';
    this.jpegFallback = false;
    this.masked = false;
    this.everConnected = false;
    this.renewOnUnauthorized = false;
    this.quickFailures = 0;
    this.retryTimer = 0;
    this.pingTimer = 0;
    this.resizeTimer = 0;
    this.windowFollow = null;
    this.stoppingWindowFollow = false;
    this.rectSig = '';
    this.sent = {};
    this.pip = null;
    this.openingPip = false;

    this.player = new VideoPlayer({
      canvas: this.canvas,
      send: (m) => this.send(m),
      clock: this.clock,
      onDraw: (d) => this.onDraw(d),
      onCodec: (codec, why) => this.onCodec(codec, why),
      env: win,
    });
    this.input = new InputController({
      canvas: this.canvas,
      ime: this.ime,
      surface: this.viewport,
      send: (m) => this.send(m),
      bufferedAmount: () => (this.conn ? this.conn.ws.bufferedAmount : 0),
      getGeomId: () => this.player.currentGeomId,
      isMac: detectMac(nav),
      onHint: (name) => this.ui.hint(name),
      onFiles: (files, gesture) => this.transfer.offerFiles(files, gesture),
      win,
    });
    this.transfer = new TransferController({
      win,
      ui: this.ui,
      send: (m) => this.send(m),
      stage: this.viewport,
      overlay: doc.getElementById('drop-overlay'),
    });
  }

  async start() {
    const win = this.win;
    this.player.codec = this.preview ? 'jpeg' : await chooseCodec(win);
    if (this.preview && (win.location.protocol !== 'https:' || !/^[a-f0-9]{32}$/.test(this.windowToken))) {
      this.endPreview();
      return;
    }
    this.measure();
    this.input.attach({ pointerOnly: this.preview });
    if (this.preview) {
      this.ime.readOnly = true;
      // The child shares its owner's authenticated cookie; exiting this view should not log out all windows.
      this.win.document.querySelector('#toolbar form[action="/logout"]').hidden = true;
    }
    this.transfer.attach();
    this.wireUi();
    win.addEventListener('resize', () => {
      win.clearTimeout(this.resizeTimer);
      this.resizeTimer = win.setTimeout(() => {
        this.onResize();
        const follow = this.windowFollow;
        if (follow && (follow.outerW !== win.innerWidth || follow.outerH !== win.innerHeight)) {
          follow.outerW = win.innerWidth;
          follow.outerH = win.innerHeight;
          follow.width = this.viewport.offsetWidth;
          follow.height = this.viewport.offsetHeight;
          this.sendWindowFollow();
        }
      }, RESIZE_DEBOUNCE_MS);
    });
    win.document.addEventListener('visibilitychange', () => this.onVisibility());
    win.setInterval(() => this.updateStats(), 1000);
    // Read-only handle for diagnostics and browser tests.
    win.__keyhole = {
      app: this,
      get connected() { return !!(this.app.conn && this.app.conn.opened && !this.app.conn.closed); },
      get codec() { return this.app.player.activeCodec; },
      get geomId() { return this.app.player.currentGeomId; },
      get stats() { return this.app.player.stats; },
      get sent() { return this.app.sent; },
    };
    this.refreshUi();
    this.connect();
  }

  wireUi() {
    const ui = this.ui;
    ui.on('btn-fit', () => this.applyLayout(this.layout.fit()));
    ui.on('btn-windows', () => this.send(msg.act('windows')));
    ui.on('btn-preview-pointer', () => this.send(msg.act('windowPointer')));
    ui.on('btn-window-size', () => {
      if (!inputAllowed(this.hello, this.state, this.isController) || this.state.target !== 'visible' ||
          typeof this.state.windowMatched !== 'boolean') return;
      if (this.state.windowMatched) {
        this.send(msg.resizeWindow('restore'));
      } else if (this.player.currentGeomId !== null) {
        this.send(msg.resizeWindow('match', this.player.currentGeomId, this.viewport.offsetWidth, this.viewport.offsetHeight));
      }
    });
    ui.on('btn-window-follow', () => {
      if (!this.canFollowWindow() || this.stoppingWindowFollow) return;
      if (this.windowFollow || this.state.windowFollowing) {
        this.clearWindowFollow();
        this.stoppingWindowFollow = this.send(msg.resizeWindow('restore'));
      } else if (!this.state.windowMatched && this.player.currentGeomId !== null) {
        this.windowFollow = { active: false, pending: null, timer: 0, lastSent: -Infinity, confirmed: null,
          outerW: this.win.innerWidth, outerH: this.win.innerHeight,
          width: this.viewport.offsetWidth, height: this.viewport.offsetHeight };
        this.sendWindowFollow();
      }
      this.refreshUi();
    });
    ui.on('btn-actual', () => this.applyLayout(this.layout.setScale(1)));
    ui.on('btn-reload', () => this.win.location.reload());
    ui.on('btn-input-limits', () => {
      if (!ui.$('dlg-input-limits').open) ui.$('dlg-input-limits').showModal();
    });
    ui.on('btn-pip', () => this.togglePip());
    ui.on('btn-control', async () => {
      if (this.isController) {
        this.send(msg.ctl('release'));
      } else if (await ui.confirmTake()) {
        this.send(msg.ctl('take'));
      }
    });
    ui.on('btn-paste', () => {
      this.pasteMode = this.pasteMode === 'mac' ? 'local' : 'mac';
      this.input.setPasteMode(this.pasteMode);
      this.refreshUi();
    });
    ui.on('btn-mode', () => {
      const next = this.state && this.state.mode === 'takeover' ? 'background' : 'takeover';
      this.send(msg.set({ mode: next }));
    });
    ui.$('quality').addEventListener('change', (event) => {
      const preset = event.target.value;
      if (this.isController && this.state?.quality && !serverViewOnly(this.hello, this.state)) {
        this.send(msg.set({ quality: preset }));
      }
      // Keep displaying the host's confirmed setting until its next state arrives.
      this.refreshUi();
    });
    ui.onAction('restore', () => this.send(msg.act('restore')));
  }

  // ---- connection ----

  send(m) {
    const c = this.conn;
    if (!c || !c.opened || c.closed || c.ws.readyState !== 1) return false;
    let text;
    try {
      text = encode(m);
    } catch (e) {
      console.warn('keyhole: message not sent:', e.message);
      return false;
    }
    c.ws.send(text);
    if (!this.win.document.hidden) {
      let kind;
      if (m.t === 'w') {
        kind = 'wheel';
        c.localInputKinds.add('pointer'); // Older hosts report scroll refusals under pointer.
      } else if ((m.t === 'b' && m.down) || (m.t === 'm' && m.b)) kind = 'pointer';
      else if (m.t === 'k' && m.down) kind = 'key';
      else if (m.t === 'text') kind = 'text';
      else if (m.t === 'set' && m.mode) kind = 'mode';
      if (kind) c.localInputKinds.add(kind);
    }
    this.sent[m.t] = (this.sent[m.t] || 0) + 1;
    return true;
  }

  connect() {
    const win = this.win;
    win.clearTimeout(this.retryTimer);
    this.ui.setConnection(this.everConnected ? 'reconnecting' : 'connecting');
    const url = `${win.location.protocol === 'https:' ? 'wss:' : 'ws:'}//${win.location.host}/ws`;
    const conn = { ws: null, opened: false, closed: false, bye: null, openedAt: 0, lastRx: 0,
      localInputKinds: new Set(), legacyInputNotes: new Set() };
    this.conn = conn;
    try {
      conn.ws = new win.WebSocket(url);
    } catch {
      this.onClose(conn, 1006);
      return;
    }
    conn.ws.binaryType = 'arraybuffer';
    conn.ws.onopen = () => this.onOpen(conn);
    conn.ws.onmessage = (ev) => {
      if (this.conn !== conn || conn.closed) return;
      conn.lastRx = win.performance.now();
      conn.pingAt = null; // anything that arrives answers the question the ping asked
      if (typeof ev.data === 'string') this.onText(conn, ev.data);
      else if (!this.preview || this.hello?.caps?.windowPreview === true) this.player.onBinary(ev.data);
    };
    conn.ws.onclose = (ev) => this.onClose(conn, ev.code, ev.reason);
    conn.ws.onerror = () => {};
  }

  onOpen(conn) {
    if (this.conn !== conn) return;
    const win = this.win;
    conn.opened = true;
    conn.openedAt = conn.lastRx = win.performance.now();
    this.everConnected = true;
    this.player.reset();
    this.layout.reset();
    this.clock.reset();
    this.statsPrev = { t: conn.openedAt, drawn: this.player.stats.drawn, bytes: this.player.stats.bytes };
    this.rectSig = '';
    this.measure();
    const hello = msg.hello({ codec: this.player.codec, role: this.role, dpr: win.devicePixelRatio || 1, vw: this.layout.vw, vh: this.layout.vh });
    if (this.preview) hello.windowToken = this.windowToken;
    this.send(hello);
    if (win.document.hidden) this.send(msg.set({ paused: true }));
    this.ui.setPlaceholder(true);
    this.ui.setConnection('waiting');
    // The connection is dead when a ping that really went out has been unanswered for the silence
    // limit. Time since the last message alone does not say that: in a hidden tab the stream is
    // paused and the timer itself may run a minute late (timer throttling, a stalled main thread, a
    // short system sleep), and then "nothing for 60 s" only means that nothing was asked.
    conn.pingAt = null;
    const ping = () => {
      const now = win.performance.now();
      if (conn.pingAt !== null && now - conn.pingAt > SILENCE_LIMIT_MS) {
        this.onClose(conn, 1006);
        return;
      }
      if (conn.pingAt === null) conn.pingAt = now;
      this.send(msg.ping(now));
    };
    ping();
    this.pingTimer = win.setInterval(ping, PING_MS);
  }

  onText(conn, text) {
    const m = parseServerMessage(text);
    if (!m) return;
    switch (m.t) {
      case 'hello':
        if (this.preview && m.caps?.windowPreview !== true) {
          this.onClose(conn, 1008, 'preview ended');
          return;
        }
        if (m.v !== PROTOCOL_VERSION) {
          this.onClose(conn, CloseCode.VERSION_UNSUPPORTED);
          return;
        }
        this.hello = m;
        conn.authenticated = true;
        this.isController = m.role === 'control';
        this.ui.setTarget(m.target && typeof m.target.name === 'string' ? m.target.name : '');
        this.input.setCaps(m.caps);
        if (m.limits) this.input.setMaxText(m.limits.maxText);
        this.transfer.setHello(m);
        this.refreshUi();
        break;
      case 'config':
        this.player.onConfig(m);
        break;
      case 'geom':
        this.player.onGeom(m);
        break;
      case 'state':
        this.state = m;
        const hadControl = this.isController;
        this.isController = controllerFrom(this.isController, this.hello, m);
        if (hadControl !== this.isController) {
          conn.localInputKinds.clear();
          conn.legacyInputNotes.clear();
          this.ui.clearTransientToasts();
        }
        if (this.isController) conn.lostControl = false;
        else if (hadControl) conn.lostControl = true;
        if (this.hello && typeof m.hover === 'boolean') {
          this.input.setCaps({ ...this.hello.caps, hover: m.hover });
        }
        this.refreshUi();
        break;
      case 'pong':
        this.clock.sample(this.win.performance.now(), m.c, m.s);
        break;
      case 'resizeResult':
        this.windowFollowResult(m);
        break;
      case 'note':
        if (m.why === 'control_taken') {
          conn.lostControl = true;
          this.isController = false;
          conn.localInputKinds.clear();
          conn.legacyInputNotes.clear();
          this.ui.clearTransientToasts();
          this.refreshUi();
        }
        if (m.why === 'side_effect' && ['pointer', 'wheel', 'key', 'text', 'mode'].includes(m.kind)) {
          conn.legacyInputNotes.add(m.kind);
          this.refreshUi();
        }
        // Keep older restrictions available in Input status without announcing a new
        // failure on a window that was just opened or brought back from the tray.
        const inputNotice = ['side_effect', 'background_profile_off', 'background_focus_changed',
          'takeover_not_front', 'takeover_restore_failed'].includes(m.why);
        if (!this.win.document.hidden && (!inputNotice || conn.localInputKinds.has(m.kind))) this.ui.note(m);
        break;
      case 'windows':
        if (this.isController && this.hello?.caps?.windows) this.offerWindows(m.items);
        break;
      case 'attention':
        if (this.hello && this.conn === conn && !conn.closed) {
          this.win.dispatchEvent(new this.win.Event('keyhole-attention'));
          if (!this.win.document.hidden && this.win.document.hasFocus()) {
            this.ui.toast(this.ui.t('app.attention'));
          }
        }
        break;
      case 'paste':
      case 'clip':
        this.transfer.onMessage(m);
        break;
      case 'bye':
        conn.bye = m.why;
        this.transfer.offerGone();
        break;
      case 'err':
        console.warn('keyhole: server error', m.code);
        break;
      default:
        break;
    }
  }

  onClose(conn, code, reason) {
    if (conn.closed) return;
    conn.closed = true;
    if (conn.ws) {
      conn.ws.onopen = conn.ws.onmessage = conn.ws.onclose = conn.ws.onerror = null;
      try {
        conn.ws.close();
      } catch { /* not open */ }
    }
    if (this.conn !== conn) return;
    const win = this.win;
    win.clearInterval(this.pingTimer);
    this.ui.clearTransientToasts();
    this.pip?.window.close();
    this.input.connectionLost();
    this.transfer.connectionLost();
    this.player.reset();
    this.state = null;
    this.isController = false;
    this.stoppingWindowFollow = false;
    this.ui.setPlaceholder(true, 'placeholder.disconnected');
    this.ui.$('btn-pip').hidden = true;
    this.refreshUi();
    this.ui.setStats(null);

    if (this.preview) { this.endPreview(); return; }
    if (this.hello?.caps?.windows) {
      win.dispatchEvent(new win.Event('keyhole-close-windows'));
      this.ui.$('dlg-windows')?.close();
    }
    const stable = conn.opened && win.performance.now() - conn.openedAt >= STABLE_MS;
    if (stable) {
      this.backoff.reset();
      this.quickFailures = 0;
    } else {
      this.quickFailures += 1;
    }
    const action = closeAction({ code, bye: conn.bye });
    // A shutdown can be followed by refused upgrades until the host is back. Keep its
    // proof through those failures only. Older hosts also called quota evictions "expired".
    if (conn.opened || conn.bye || code !== 1006) {
      this.renewOnUnauthorized = !!conn.authenticated && !conn.lostControl && (
        (code === CloseCode.SESSION_ENDED && conn.bye === 'expired' && reason === 'session_timeout') ||
        (code === CloseCode.SHUTDOWN && conn.bye === 'shutdown' && reason === 'shutdown')
      );
    }
    if (action === 'version') {
      this.ui.setConnection('version');
      return;
    }
    if (action === 'login') {
      this.goToLogin();
      return;
    }
    this.ui.setConnection(conn.bye === 'shutdown' || code === CloseCode.SHUTDOWN ? 'shutdown' : 'reconnecting');
    this.probe();
  }

  async probe() {
    let status = 0;
    let unauthorized = false;
    try {
      const r = await this.win.fetch('/api/status', { credentials: 'same-origin', cache: 'no-store', redirect: 'manual' });
      unauthorized = r.status === 401;
      status = r.type === 'opaqueredirect' ? 401 : r.status;
    } catch {
      status = 0;
    }
    const a = statusAction(status);
    if (a.kind === 'login') {
      const renew = unauthorized && this.renewOnUnauthorized;
      this.renewOnUnauthorized = false;
      this.goToLogin(renew);
    }
    else if (a.kind === 'wait') this.retryIn(a.delayMs, 'too_many');
    else if (a.kind === 'reconnect') {
      this.renewOnUnauthorized = false;
      // The server is up and the session is valid. Reconnect at once, unless the socket keeps failing.
      if (this.quickFailures <= 1) this.connect();
      else this.retryIn(this.backoff.next(), 'retry');
    } else this.retryIn(this.backoff.next(), 'retry');
  }

  retryIn(delayMs, uiState) {
    this.ui.setConnection(uiState, { s: Math.max(1, Math.ceil(delayMs / 1000)) });
    this.win.clearTimeout(this.retryTimer);
    this.retryTimer = this.win.setTimeout(() => this.connect(), delayMs);
  }

  goToLogin(renew = false) {
    this.ui.setConnection('ended');
    if (renew && this.win.location.protocol === 'https:' &&
        !this.win.dispatchEvent(new this.win.Event('keyhole-session-renew', { cancelable: true }))) return;
    this.win.location.assign('/login');
  }

  // ---- state and layout ----

  canFollowWindow() {
    const native = this.win.keyholeNativeWindows || !!this.win.chrome?.webview;
    return !this.preview && (!native || this.win.keyholeCanFollowSize === true) &&
      !this.win.document.hidden && inputAllowed(this.hello, this.state, this.isController) &&
      this.state.target === 'visible' && typeof this.state.windowFollowing === 'boolean';
  }

  clearWindowFollow() {
    if (!this.windowFollow) return;
    this.win.clearTimeout(this.windowFollow.timer);
    this.windowFollow = null;
  }

  // Keep only the last viewport and one request in flight. A resize of the captured picture, or
  // showing the toolbar, does not set a new target. Only an outer viewer resize does.
  sendWindowFollow() {
    const f = this.windowFollow;
    if (!f || f.pending || !this.canFollowWindow() || this.player.currentGeomId === null) return;
    const request = msg.resizeWindow(f.active ? 'update' : 'follow', this.player.currentGeomId, f.width, f.height);
    if (f.confirmed?.w === request.w && f.confirmed?.h === request.h) return;
    const now = this.win.performance.now(), delay = 1050 - (now - f.lastSent);
    this.win.clearTimeout(f.timer);
    if (delay > 0) {
      f.timer = this.win.setTimeout(() => this.sendWindowFollow(), delay);
    } else if (this.send(request)) {
      f.pending = request;
      f.lastSent = now;
    }
  }

  windowFollowResult(result) {
    if (result.a === 'restore' && this.stoppingWindowFollow) {
      this.stoppingWindowFollow = false;
      this.refreshUi();
      return;
    }
    const f = this.windowFollow;
    if (!f?.pending || f.pending.a !== result.a) return;
    const sent = f.pending;
    f.pending = null;
    if (!result.why) {
      f.active = true;
      f.confirmed = sent;
    } else if (f.active && (result.why === 'rate' || result.why === 'stale_geom')) {
      // The host retained the original window receipt. Retry the latest size with the newest
      // drawn geometry; the previous geometry can still be in flight after a successful write.
      f.lastSent = this.win.performance.now();
    } else {
      this.clearWindowFollow();
      if (result.why === 'rate' || result.why === 'stale_geom') this.ui.note({ kind: 'control', why: result.why });
    }
    this.refreshUi();
    this.sendWindowFollow();
  }

  refreshUi() {
    const { hello, state, isController, ui } = this;
    const live = !!(hello && state);
    const viewOnly = serverViewOnly(hello, state);
    if (this.pip && (state?.session !== 'ok' || state.target !== 'visible' || state.capture !== 'running')) this.pip.window.close();
    const allowed = inputAllowed(hello, state, isController);
    this.canvas.style.cursor = targetCursor(state, allowed && !this.win.document.hidden);
    this.input.setEnabled(allowed || (this.preview && state?.previewPointer === true));
    this.transfer.setControl({ controller: live && isController && !viewOnly, allowed });
    const previewPointer = this.preview && state?.previewPointer === true;
    ui.setRole(!live ? null : previewPointer ? 'pointer' : viewOnly ? 'view_only' : isController ? 'controller' : 'viewer');
    ui.setQuality(live && isController && !viewOnly ? state.quality : null);
    const canFollow = this.canFollowWindow();
    if (!canFollow || (this.windowFollow?.active && !state.windowFollowing)) this.clearWindowFollow();
    if (!isController) this.stoppingWindowFollow = false;
    ui.setWindowSize(allowed && state.target === 'visible' ? state.windowMatched : null, this.player.currentGeomId !== null,
      canFollow, !!this.windowFollow || (canFollow && state.windowFollowing), this.stoppingWindowFollow);
    ui.setControlButton(!live || viewOnly ? null : isController ? 'release' : 'take');
    const caps = (hello && hello.caps) || {};
    ui.setInputLimits(isController && live ? state : null, isController && live ? this.conn?.legacyInputNotes : null, caps.takeover === true);
    const windowButton = ui.$('btn-windows');
    const pointerButton = ui.$('btn-preview-pointer');
    if (pointerButton) {
      pointerButton.hidden = !(this.preview && caps.previewPointer && typeof state?.previewPointer === 'boolean');
      pointerButton.textContent = ui.t(state?.previewPointer ? 'preview.pointerOff' : 'preview.pointerOn');
      pointerButton.setAttribute('aria-pressed', String(state?.previewPointer === true));
    }
    if (windowButton) windowButton.hidden = !(live && isController && caps.windows && this.win.location.protocol === 'https:');
    if (!isController && ui.$('dlg-windows')?.open) ui.$('dlg-windows').close();
    ui.setPasteButton(live && caps.paste && isController ? this.pasteMode : null);
    ui.setModeButton(live && caps.takeover && isController ? (state.mode === 'takeover' ? 'takeover' : 'background') : null);
    const banners = bannersFor(hello, state, { isController, masked: this.masked && live, jpegFallback: this.jpegFallback });
    ui.setBanners(previewPointer ? banners.filter(b => b.id !== 'input') : banners);
  }

  offerWindows(items) {
    const list = this.ui.$('window-list'), dialog = this.ui.$('dlg-windows');
    if (!list || !dialog) return;
    list.replaceChildren();
    if (!items.length) list.textContent = this.ui.t('preview.empty');
    for (const [index, item] of items.entries()) {
      const button = this.win.document.createElement('button');
      button.type = 'button';
      button.textContent = this.ui.t('preview.item', { n: index + 1, w: item.w, h: item.h });
      button.addEventListener('click', () => {
        dialog.close();
        if (!this.isController || !this.hello?.caps?.windows || this.win.location.protocol !== 'https:') return;
        const scale = Math.min(1, (this.win.screen.availWidth - 24) / item.w, (this.win.screen.availHeight - 56) / item.h);
        const width = Math.max(240, Math.round(item.w * scale)), height = Math.max(160, Math.round(item.h * scale));
        const open = new this.win.CustomEvent('keyhole-open-window', { cancelable: true, detail: { token: item.token, width, height } });
        if (this.win.dispatchEvent(open)) {
          this.win.open('/#window=' + item.token, '_blank', `popup,noopener,noreferrer,width=${width},height=${height}`);
        }
      });
      list.append(button);
    }
    if (!dialog.open) dialog.showModal();
  }

  endPreview() {
    this.canvas.width = this.canvas.height = 2;
    const placeholder = this.ui.$('placeholder');
    placeholder.textContent = this.ui.t('preview.ended');
    placeholder.hidden = false;
    this.win.dispatchEvent(new this.win.Event('keyhole-close-preview'));
  }

  onCodec(codec, why) {
    this.ui.setCodec(codec);
    if (why) {
      this.jpegFallback = true;
      this.refreshUi();
    }
  }

  measure() {
    // The outer size: scrollbars of a manually zoomed picture must not shrink the viewport.
    this.layout.setViewport(this.viewport.offsetWidth, this.viewport.offsetHeight);
  }

  applyLayout(r) {
    if (!r) return;
    this.viewport.classList.toggle('scroll', this.layout.manual); // scrollbars only for a user-chosen scale
    const sig = `${r.left},${r.top},${r.width},${r.height},${this.layout.geom.g},${this.layout.vw},${this.layout.vh}`;
    if (sig === this.rectSig) return;
    this.rectSig = sig;
    applyRect(this.canvas, r);
    this.input.layoutChanged(this.layout.geom);
  }

  // A frame was drawn: the layout follows the geometry of exactly that frame.
  onDraw(d) {
    if (!this.conn || this.conn.closed) return;
    if (!this.conn.hasPicture) {
      this.conn.hasPicture = true;
      this.ui.setConnection('live');
    }
    if (d.geom) this.applyLayout(this.layout.update(d.geom));
    if (this.pip) this.drawPip();
    const pipButton = this.ui.$('btn-pip');
    pipButton.hidden = !this.win.documentPictureInPicture || this.win.keyholeNativeWindows === true || this.state?.session !== 'ok';
    this.ui.setPlaceholder(false);
    if (d.newEpoch || d.masked !== this.masked) {
      this.masked = d.masked;
      this.refreshUi();
    }
  }

  drawPip() {
    const { canvas, context } = this.pip;
    if (canvas.width !== this.canvas.width) canvas.width = this.canvas.width;
    if (canvas.height !== this.canvas.height) canvas.height = this.canvas.height;
    context.drawImage(this.canvas, 0, 0);
  }

  async togglePip() {
    if (this.pip) { this.pip.window.close(); return; }
    const conn = this.conn;
    if (this.openingPip || !conn || conn.closed || this.state?.session !== 'ok' || this.state.target !== 'visible' ||
        this.state.capture !== 'running' || this.player.currentGeomId === null) return;
    this.openingPip = true;
    let popup;
    try {
      const aspect = this.canvas.width / this.canvas.height;
      popup = await this.win.documentPictureInPicture.requestWindow({
        width: Math.round(Math.min(480, 360 * aspect)), height: Math.round(Math.min(360, 480 / aspect)),
      });
      if (this.conn !== conn || conn.closed || this.state?.session !== 'ok' || this.state.target !== 'visible' ||
          this.state.capture !== 'running') { popup.close(); return; }
      const doc = popup.document;
      const style = doc.createElement('link');
      style.rel = 'stylesheet';
      style.href = new URL('/app.css', this.win.location.href).href;
      doc.head.append(style);
      doc.title = this.ui.$('target-name').textContent || 'Keyhole';
      const canvas = doc.createElement('canvas');
      canvas.className = 'pip-preview';
      doc.body.append(canvas);
      const context = canvas.getContext('2d', { alpha: false });
      if (!context) throw new Error('Canvas unavailable');
      this.pip = { window: popup, canvas, context };
      this.ui.$('btn-pip').setAttribute('aria-pressed', 'true');
      this.player.useRefreshWindow(popup);
      this.drawPip();
      popup.addEventListener('pagehide', () => {
        if (this.pip?.window !== popup) return;
        this.pip = null;
        this.ui.$('btn-pip').setAttribute('aria-pressed', 'false');
        this.player.useRefreshWindow(null);
        if (!conn.closed && this.win.document.hidden) this.onVisibility();
      }, { once: true });
    } catch {
      popup?.close();
      if (!conn.closed) this.ui.hint('pip_failed');
    } finally {
      this.openingPip = false;
    }
  }

  onResize() {
    this.measure();
    this.applyLayout(this.layout.manual ? this.layout.setScale(this.layout.s) : this.layout.fit());
    this.send(msg.set({ vw: this.layout.vw, vh: this.layout.vh, dpr: this.win.devicePixelRatio || 1 }));
  }

  onVisibility() {
    const hidden = this.win.document.hidden;
    this.ui.clearTransientToasts();
    this.conn?.localInputKinds.clear();
    if (hidden) {
      if (!this.stoppingWindowFollow && (this.windowFollow || (this.isController && this.state?.windowFollowing))) {
        this.clearWindowFollow();
        this.stoppingWindowFollow = this.send(msg.resizeWindow('restore'));
      }
      this.canvas.style.cursor = '';
      this.input.releaseAll(true);
      this.send(msg.set({ paused: !this.pip }));
      this.player.setVisible(!!this.pip);
    } else {
      this.refreshUi();
      this.send(msg.set({ paused: false }));
      this.player.setVisible(true);
    }
  }

  updateStats() {
    const c = this.conn;
    if (!c || !c.opened || c.closed) return;
    const t = this.win.performance.now();
    const s = this.player.stats;
    const p = this.statsPrev;
    const dt = (t - p.t) / 1000;
    if (p.t && dt > 0 && s.drawn >= p.drawn) {
      this.ui.setStats({
        fps: (s.drawn - p.drawn) / dt,
        kbps: ((s.bytes - p.bytes) * 8) / 1000 / dt,
        rttMs: this.clock.rtt,
        latencyMs: this.player.latencyMs(),
      });
    }
    this.statsPrev = { t, drawn: s.drawn, bytes: s.bytes };
  }
}

if (typeof window !== 'undefined' && typeof document !== 'undefined') {
  const boot = () => new App(window).start();
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', boot, { once: true });
  else boot();
}
