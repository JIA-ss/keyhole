// Client input capture (design 6.5 and 9.6): pointer, click counting, wheel, keyboard, IME.
// The top half is pure and runs under Node for tests; InputController binds it to the page.

import { msg, Mods, Limits, splitText } from './proto.js';
import { isModifier, isNeverSent } from './keymap.js';
import { translateKey, pointerMods } from './winkeys.js';
import { classifyPaste } from './transfer.js';

// ---- coordinates (6.5) -------------------------------------------------------------------

export const NORM_MAX = 1 - 1e-6;

// rect: { left, top, width, height } of the canvas in client coordinates.
export function normalize(clientX, clientY, rect) {
  return { nx: (clientX - rect.left) / rect.width, ny: (clientY - rect.top) / rect.height };
}
// A button down, or a move with no button held, counts only inside the picture.
export function inRange(nx, ny) {
  return nx >= 0 && nx < 1 && ny >= 0 && ny < 1;
}
// While a button is held the point is clamped into [0, 1 - 1e-6]. NaN maps to 0.
export function clampNorm(v) {
  if (!(v >= 0)) return 0;
  return v > NORM_MAX ? NORM_MAX : v;
}

// ---- click counting ----------------------------------------------------------------------

// PointerEvent.detail is 0 on pointerdown, so the count is computed here: same button, within
// 500 ms and 4 CSS px of the previous down -> count + 1, clamped to 1..3.
export class ClickCounter {
  constructor({ intervalMs = 500, radiusPx = 4 } = {}) {
    this.intervalMs = intervalMs;
    this.radiusPx = radiusPx;
    this.last = null;
  }
  down(button, timeMs, x, y) {
    const p = this.last;
    let n = 1;
    if (p && p.button === button && timeMs - p.t >= 0 && timeMs - p.t <= this.intervalMs &&
        Math.abs(x - p.x) <= this.radiusPx && Math.abs(y - p.y) <= this.radiusPx) {
      n = Math.min(3, p.n + 1);
    }
    this.last = { button, t: timeMs, x, y, n };
    return n;
  }
  reset() {
    this.last = null;
  }
}

// ---- wheel -------------------------------------------------------------------------------

const LINE_PX = 16;

// Deltas accumulate as floats; take() returns the integer part on each send and
// carries the fractional remainder. Each value is clamped to +-2000; the excess is dropped.
export class WheelAccumulator {
  constructor() {
    this.ax = 0;
    this.ay = 0;
  }
  add(deltaX, deltaY, deltaMode, pageHeightPx) {
    const f = deltaMode === 1 ? LINE_PX : deltaMode === 2 ? pageHeightPx : 1;
    if (Number.isFinite(deltaX)) this.ax += deltaX * f;
    if (Number.isFinite(deltaY)) this.ay += deltaY * f;
  }
  take() {
    const ix = Math.trunc(this.ax);
    const iy = Math.trunc(this.ay);
    this.ax -= ix;
    this.ay -= iy;
    const c = (v) => (v > Limits.wheelMax ? Limits.wheelMax : v < -Limits.wheelMax ? -Limits.wheelMax : v) || 0;
    return { dx: c(ix), dy: c(iy) };
  }
  reset() {
    this.ax = 0;
    this.ay = 0;
  }
}

// When the browser already turned Shift+wheel into a horizontal delta, Shift must not travel
// again, or the Mac would turn it back.
export function wheelMods(ev, isMac) {
  let mods = pointerMods(ev, isMac);
  if (ev.shiftKey && ev.deltaX !== 0 && ev.deltaY === 0) mods &= ~Mods.SHIFT;
  return mods;
}

// ---- keyboard decision -------------------------------------------------------------------

function isPrintable(key) {
  if (typeof key !== 'string' || key.length === 0) return false;
  const cps = [...key];
  if (cps.length === 1) {
    const cp = key.codePointAt(0);
    return !(cp < 0x20 || (cp >= 0x7f && cp <= 0x9f));
  }
  return /[^\x00-\x7f]/.test(key); // named keys are ASCII words; anything else is text
}

// Decides what a keydown means. `ev` is a KeyboardEvent or a plain object with the same fields
// (plus `altGraph` in place of getModifierState). env: { isMac, caps, pasteMode }.
//   ignore  leave the event alone (the browser may act on it)
//   text    let it reach the IME field; it arrives through `input` / composition events
//   paste   let the browser paste its own clipboard into the IME field
//   hint    show a one-line hint, send nothing
//   send    { vk, mods, ch?, rep } -> a `k` message; the caller prevents the default
export function classifyKeydown(ev, env) {
  const { isMac = false, caps = {}, pasteMode = 'local' } = env || {};
  if (ev.isComposing || ev.keyCode === 229) return { action: 'ignore' };
  const key = ev.key;
  if (key === 'Dead' || key === 'Process' || key === 'Unidentified') return { action: 'text' };
  if (isModifier(ev.code, key)) return { action: 'ignore' };

  const printable = isPrintable(key);
  const altGraph = typeof ev.getModifierState === 'function' ? ev.getModifierState('AltGraph') : !!ev.altGraph;
  const chord = !!(ev.ctrlKey || ev.metaKey || ev.altKey);
  if (printable) {
    if (!chord || altGraph) return { action: 'text' };
    // On a Mac, Option + key types a character (the Mac's AltGr); it is text, not a chord.
    if (isMac && ev.altKey && !ev.ctrlKey && !ev.metaKey) return { action: 'text' };
  }

  const cmd = isMac ? ev.metaKey && !ev.ctrlKey : ev.ctrlKey && !ev.metaKey;
  if (printable && cmd && !ev.altKey) {
    const lower = key.toLowerCase();
    if (lower === 'v' && !(caps.paste && pasteMode === 'mac')) return { action: 'paste' };
    if ((lower === 'c' || lower === 'x') && !caps.copy) return { action: 'hint', hint: 'copy_off' };
  }

  const tr = translateKey(ev, isMac);
  if (!tr) return { action: 'ignore' };
  if (tr.ch === undefined && isNeverSent(tr.vk)) return { action: 'ignore' };
  const out = { action: 'send', vk: tr.vk, mods: tr.mods, rep: !!ev.repeat };
  if (tr.ch !== undefined) out.ch = tr.ch;
  return out;
}

// ---- ordered, paced output for text and keys ---------------------------------------------

// The server limits `text` to 2000 UTF-16 units and 30 messages per second per connection.
// Long pastes are cut into pieces and paced below that; keys sent meanwhile wait behind the
// queued text so "paste, then Enter" keeps its order.
export class OrderedSender {
  constructor({ send, now = () => performance.now(), setTimer = (cb, ms) => setTimeout(cb, ms), clearTimer = (id) => clearTimeout(id),
                unitsPerSec = 1800, msgsPerSec = 20, chunkUnits = 900 } = {}) {
    this.send = send;
    this.now = now;
    this.setTimer = setTimer;
    this.clearTimer = clearTimer;
    this.unitsPerSec = unitsPerSec;
    this.msgsPerSec = msgsPerSec;
    this.chunkUnits = chunkUnits;
    this.queue = [];
    this.sent = []; // { t, units } within the last second
    this.timer = null;
  }
  // Text that has to wait for a send slot is merged into the piece already waiting (up to
  // `chunkUnits`), so a key that repeats faster than `msgsPerSec` does not build a queue of
  // one-character messages that keeps typing after the key is up. Order is kept: text is only
  // ever added to the last queued item, never moved in front of a key.
  text(s) {
    let rest = s;
    const last = this.queue[this.queue.length - 1];
    if (last && last.units > 0 && last.units < this.chunkUnits && rest) {
      const room = this.chunkUnits - last.units;
      let head = '';
      if (rest.length <= room) head = rest;
      else if (room >= 2) [head] = splitText(rest, room);
      else if (!/^[\ud800-\udbff]/.test(rest)) head = rest[0];
      if (head) {
        last.m = msg.text(last.m.s + head);
        last.units += head.length;
        rest = rest.slice(head.length);
      }
    }
    for (const piece of splitText(rest, this.chunkUnits)) this.queue.push({ m: msg.text(piece), units: piece.length });
    this.flush();
  }
  key(m) {
    this.queue.push({ m, units: 0 });
    this.flush();
  }
  get pending() {
    return this.queue.length;
  }
  flush() {
    if (this.timer !== null) {
      this.clearTimer(this.timer);
      this.timer = null;
    }
    const t = this.now();
    while (this.sent.length && t - this.sent[0].t >= 1000) this.sent.shift();
    while (this.queue.length) {
      const item = this.queue[0];
      if (item.units > 0) {
        const used = this.sent.reduce((a, x) => a + x.units, 0);
        if (this.sent.length >= this.msgsPerSec || (this.sent.length > 0 && used + item.units > this.unitsPerSec)) {
          const wait = Math.max(1, 1000 - (t - this.sent[0].t));
          this.timer = this.setTimer(() => {
            this.timer = null;
            this.flush();
          }, wait);
          return;
        }
        this.sent.push({ t, units: item.units });
      }
      this.queue.shift();
      this.send(item.m);
    }
  }
  clear() {
    this.queue = [];
    if (this.timer !== null) {
      this.clearTimer(this.timer);
      this.timer = null;
    }
  }
}

// ---- page binding ------------------------------------------------------------------------

const UA_INTERVAL_MS = 30000;
const MOVE_BACKLOG_BYTES = 65536;
const WHEEL_INTERVAL_MS = Math.ceil(1000 / 60); // server wheel limit; independent of monitor refresh rate

export class InputController {
  // opts: canvas, ime (textarea), surface (positioned ancestor of both), send(messageObject),
  //       bufferedAmount(), getGeomId(), isMac, onHint(name), win,
  //       onFiles(files, 'paste') -> boolean: pasted files; false when this server takes no uploads
  constructor(opts) {
    this.canvas = opts.canvas;
    this.ime = opts.ime;
    this.surface = opts.surface;
    this.sendRaw = opts.send;
    this.bufferedAmount = opts.bufferedAmount || (() => 0);
    this.getGeomId = opts.getGeomId;
    this.isMac = !!opts.isMac;
    this.onHint = opts.onHint || (() => {});
    this.onFiles = opts.onFiles || (() => false);
    this.win = opts.win || globalThis;

    this.enabled = false;
    this.caps = {};
    this.pasteMode = 'local';
    this.maxText = Limits.maxText;

    this.clicks = new ClickCounter();
    this.wheel = new WheelAccumulator();
    this.out = new OrderedSender({ send: (m) => this.send(m) });
    this.dirty = false; // an input message went out since the last `act release`
    this.grab = null;
    this.lastDownPoint = null;
    this.pendingMove = null;
    this.wheelAt = null; // { x, y, mods } of the latest wheel event
    this.wheelTimer = null;
    this.raf = 0;
    this.pressed = new Map(); // code -> { vk, mods, ch }
    this.composing = false;
    this.swallowNextInput = false;
    this.committed = '';
    // Remote points relative to the stream's geometry anchor; independent of client DPI and zoom.
    this.stage = { ox: 0, oy: 0, w: 1, h: 1 };
    this.imeAnchor = null;
    this.lastUA = -Infinity;
    this.listeners = [];
  }

  setCaps(caps) {
    this.caps = caps || {};
    if (!this.caps.hover && this.pendingMove?.b === 0) this.pendingMove = null;
  }
  setMaxText(n) {
    if (Number.isFinite(n) && n >= 1) this.maxText = Math.min(n, Limits.maxText);
  }
  setPasteMode(mode) {
    this.pasteMode = mode === 'mac' ? 'mac' : 'local';
  }
  // Input is forwarded only while this client is the controller of an input-capable session.
  setEnabled(on) {
    on = !!on;
    if (this.enabled === on) return;
    if (!on) this.dropLocalState();
    this.enabled = on;
  }
  // The connection went away: the server has released everything on its side.
  connectionLost() {
    this.dropLocalState();
    this.imeAnchor = null;
    this.out.clear();
    this.dirty = false;
  }

  attach({ pointerOnly = false } = {}) {
    this.pointerOnly = pointerOnly;
    const c = this.canvas;
    const i = this.ime;
    const w = this.win;
    const on = (target, type, fn, opts) => {
      target.addEventListener(type, fn, opts);
      this.listeners.push(() => target.removeEventListener(type, fn, opts));
    };
    on(c, 'pointerdown', (e) => this.onPointerDown(e));
    on(c, 'pointermove', (e) => this.onPointerMove(e));
    on(c, 'pointerup', (e) => this.onPointerUp(e));
    on(c, 'pointercancel', (e) => this.onPointerLost(e));
    on(c, 'lostpointercapture', (e) => this.onPointerLost(e));
    // No autoscroll, history navigation, context menu, selection or image drag over the picture.
    for (const type of ['mousedown', 'mouseup', 'auxclick', 'contextmenu', 'dragstart', 'selectstart', 'dblclick']) {
      on(c, type, (e) => e.preventDefault());
    }
    on(c, 'wheel', (e) => this.onWheel(e), { passive: false });
    on(this.surface, 'scroll', () => this.positionIme(), { passive: true });

    if (!pointerOnly) {
      on(i, 'keydown', (e) => this.onKeyDown(e));
      on(i, 'keyup', (e) => this.onKeyUp(e));
      on(i, 'compositionstart', () => this.onCompositionStart());
      on(i, 'compositionupdate', () => this.sizeIme());
      on(i, 'compositionend', (e) => this.onCompositionEnd(e));
      on(i, 'input', (e) => this.onInput(e));
      on(i, 'paste', (e) => this.onPaste(e));
    }
    on(i, 'blur', () => this.releaseAll());
    on(w, 'blur', () => this.releaseAll());
    on(w, 'pagehide', () => this.releaseAll());
    on(w, 'beforeunload', () => this.releaseAll());
  }
  detach() {
    for (const off of this.listeners) off();
    this.listeners = [];
    this.dropLocalState();
  }

  // ---- shared helpers ----

  send(m) {
    if (m.t !== 'ua' && m.t !== 'act') this.dirty = true;
    this.sendRaw(m);
  }
  humanTouched(ev) {
    if (ev && ev.isTrusted === false) return;
    const t = performance.now();
    if (t - this.lastUA < UA_INTERVAL_MS) return;
    this.lastUA = t;
    this.send(msg.ua());
  }
  focusIme() {
    if (this.win.document && this.win.document.activeElement === this.ime) return;
    try {
      this.ime.focus({ preventScroll: true });
    } catch {
      this.ime.focus();
    }
  }
  dropLocalState() {
    this.pressed.clear();
    this.clicks.reset();
    this.lastDownPoint = null;
    this.pendingMove = null;
    this.wheel.reset();
    this.wheelAt = null;
    if (this.wheelTimer !== null) this.win.clearTimeout(this.wheelTimer);
    this.wheelTimer = null;
    if (this.grab) {
      const id = this.grab.pointerId;
      this.grab = null;
      try {
        this.canvas.releasePointerCapture(id);
      } catch { /* already released */ }
    }
  }
  // Blur, hidden page, unload: finish a held button, forget held keys, ask the server to release.
  // Without `force`, nothing is sent when no input went out since the previous release.
  releaseAll(force = false) {
    if (this.grab && !this.pointerOnly) this.endGrab(null);
    this.dropLocalState();
    if (this.enabled && (force || this.dirty)) this.send(msg.act('release'));
    this.dirty = false;
  }
  schedule() {
    if (this.raf) return;
    this.raf = this.win.requestAnimationFrame(() => {
      this.raf = 0;
      this.tick();
    });
  }
  // At most one pointer move per animation frame.
  tick() {
    const mv = this.pendingMove;
    this.pendingMove = null;
    if (mv && this.getGeomId() != null && this.enabled && this.bufferedAmount() <= MOVE_BACKLOG_BYTES) {
      this.send(msg.m(mv));
    }
  }
  point(ev) {
    return normalize(ev.clientX, ev.clientY, this.canvas.getBoundingClientRect());
  }

  layoutChanged(stage) {
    this.stage = stage;
    if (this.composing) this.sizeIme();
    else this.positionIme();
  }

  positionIme() {
    const surface = this.surface.getBoundingClientRect();
    const canvas = this.canvas.getBoundingClientRect();
    const field = this.ime.getBoundingClientRect();
    const stage = this.stage;
    const nx = this.imeAnchor ? (this.imeAnchor.x - stage.ox) / stage.w : 0;
    const ny = this.imeAnchor ? (this.imeAnchor.y - stage.oy) / stage.h : 0;
    const x = canvas.left - surface.left + nx * canvas.width;
    const y = canvas.top - surface.top + ny * canvas.height;
    // Clamp to the visible scrollport before converting to the absolute textarea's content coordinates.
    this.ime.style.left = `${this.surface.scrollLeft + Math.max(0, Math.min(x, this.surface.clientWidth - field.width))}px`;
    this.ime.style.top = `${this.surface.scrollTop + Math.max(0, Math.min(y, this.surface.clientHeight - field.height))}px`;
  }

  // ---- pointer ----

  onPointerDown(ev) {
    ev.preventDefault(); // keeps focus on the IME field; stops autoscroll and text selection
    this.focusIme();
    this.humanTouched(ev);
    if (ev.button !== 0 && ev.button !== 2) return; // middle, back, forward: not in the protocol
    if (!this.enabled || this.grab) return;
    if (ev.button === 2 && !this.caps.rightClick) {
      this.onHint('right_click_off');
      return;
    }
    const g = this.getGeomId();
    if (g === null || g === undefined) return;
    const { nx, ny } = this.point(ev);
    if (!inRange(nx, ny)) return;
    const screenX = ev.screenX ?? ev.clientX, screenY = ev.screenY ?? ev.clientY;
    const n = this.clicks.down(ev.button, ev.timeStamp, screenX, screenY);
    const mods = pointerMods(ev, this.isMac);
    // A stage or desktop-window refit between clicks must not move a stationary
    // double click. The Mac still checks the pictured point against its live windows.
    const previous = this.lastDownPoint;
    const samePoint = n > 1 && previous?.screenX === screenX && previous.screenY === screenY;
    const point = samePoint ? previous : { g, x: nx, y: ny, screenX, screenY };
    this.lastDownPoint = point;
    this.grab = { pointerId: ev.pointerId, button: ev.button, mask: ev.button === 0 ? 1 : 2, point, n, mods };
    if (this.pointerOnly) this.grab.start = { screenX, screenY };
    this.pendingMove = null;
    const stage = this.stage;
    if (!samePoint) this.imeAnchor = { x: stage.ox + nx * stage.w, y: stage.oy + ny * stage.h };
    if (!this.composing) {
      // Parked at the click already, so an IME opens its candidate window near it.
      this.positionIme();
    }
    try {
      this.canvas.setPointerCapture(ev.pointerId);
    } catch { /* synthetic pointer */ }
    this.send(msg.b({ g: point.g, x: point.x, y: point.y, btn: ev.button, down: true, n, mods }));
  }

  updateGrabPoint(grab, ev) {
    const screenX = ev.screenX ?? ev.clientX, screenY = ev.screenY ?? ev.clientY;
    if (screenX === grab.point.screenX && screenY === grab.point.screenY) return false;
    const g = this.getGeomId();
    if (g == null) return false;
    const { nx, ny } = this.point(ev);
    grab.point = { g, x: clampNorm(nx), y: clampNorm(ny), screenX, screenY };
    this.lastDownPoint = null;
    return true;
  }

  onPointerMove(ev) {
    const grab = this.grab;
    if (grab) {
      if (ev.pointerId !== grab.pointerId) return;
      if (grab.start && (Math.abs((ev.screenX ?? ev.clientX) - grab.start.screenX) > 4 ||
                         Math.abs((ev.screenY ?? ev.clientY) - grab.start.screenY) > 4)) {
        this.releaseAll(true);
        return;
      }
      if ((ev.buttons & grab.mask) === 0) {
        this.endGrab(ev); // released while another button stayed down: no pointerup arrives
        return;
      }
      grab.mods = pointerMods(ev, this.isMac);
      // A target that cannot be dragged in the background (hello.caps.drag false) refuses every
      // move between a down and an up with a note; a click during which the mouse moved by a pixel
      // would show "dragging is not supported". The up carries the final position anyway.
      if (!this.updateGrabPoint(grab, ev) || this.caps.drag === false) return;
      const { g, x, y } = grab.point;
      this.pendingMove = { g, x, y, b: grab.mask, mods: grab.mods };
      this.schedule();
      return;
    }
    if (!this.enabled || !this.caps.hover || ev.buttons !== 0) return;
    const { nx, ny } = this.point(ev);
    const g = this.getGeomId();
    if (g == null || !inRange(nx, ny)) return;
    this.pendingMove = { g, x: nx, y: ny, b: 0, mods: pointerMods(ev, this.isMac) };
    this.schedule();
  }

  onPointerUp(ev) {
    if (!this.grab || ev.pointerId !== this.grab.pointerId) return;
    if (ev.button !== this.grab.button && (ev.buttons & this.grab.mask) !== 0) return;
    this.endGrab(ev);
  }

  onPointerLost(ev) {
    if (!this.grab || ev.pointerId !== this.grab.pointerId) return;
    if (this.pointerOnly) { this.releaseAll(true); return; }
    this.endGrab(null); // synthetic up at the last known position
  }

  // An up is always sent for an accepted down, with the point clamped into the picture.
  endGrab(ev) {
    const grab = this.grab;
    if (!grab) return;
    this.grab = null;
    this.pendingMove = null;
    if (ev && Number.isFinite(ev.clientX)) {
      this.updateGrabPoint(grab, ev);
      grab.mods = pointerMods(ev, this.isMac);
    }
    try {
      this.canvas.releasePointerCapture(grab.pointerId);
    } catch { /* already released */ }
    if (this.getGeomId() == null) return; // connection reset: the server released on its side
    const { g, x, y } = grab.point;
    this.send(msg.b({ g, x, y, btn: grab.button, down: false, n: grab.n, mods: grab.mods }));
  }

  // ---- wheel ----

  onWheel(ev) {
    ev.preventDefault(); // Ctrl+wheel must not zoom the page
    if (!this.enabled) return;
    this.humanTouched(ev);
    // A trackpad pinch arrives as a wheel event with ctrlKey on Mac browsers; it is not a scroll.
    if (this.isMac && ev.ctrlKey) return;
    const { nx, ny } = this.point(ev);
    if (!inRange(nx, ny)) return;
    this.wheel.add(ev.deltaX, ev.deltaY, ev.deltaMode, this.canvas.getBoundingClientRect().height);
    this.wheelAt = { x: nx, y: ny, mods: wheelMods(ev, this.isMac) };
    if (this.wheelTimer === null) this.flushWheel();
  }

  flushWheel() {
    const at = this.wheelAt;
    if (!at) return;
    this.wheelAt = null;
    const { dx, dy } = this.wheel.take();
    const g = this.getGeomId();
    if ((!dx && !dy) || g == null || !this.enabled) return;
    this.send(msg.w({ g, x: at.x, y: at.y, dx, dy, mods: at.mods }));
    // Send an isolated gesture immediately, then accumulate trackpad deltas until
    // the next send slot. The timer stops as soon as the gesture ends.
    this.wheelTimer = this.win.setTimeout(() => {
      this.wheelTimer = null;
      this.flushWheel();
    }, WHEEL_INTERVAL_MS);
  }

  // ---- keyboard ----

  onKeyDown(ev) {
    const d = classifyKeydown(ev, { isMac: this.isMac, caps: this.caps, pasteMode: this.pasteMode });
    if (d.action === 'ignore') return;
    this.humanTouched(ev);
    if (d.action === 'text' || d.action === 'paste') return;
    if (d.action === 'hint') {
      if (this.enabled) this.onHint(d.hint);
      return;
    }
    ev.preventDefault();
    if (!this.enabled) return;
    const down = { vk: d.vk, down: true, mods: d.mods, rep: d.rep };
    if (d.ch !== undefined) down.ch = d.ch;
    this.out.key(msg.k(down));
    if (d.mods & Mods.COMMAND) {
      // Browsers on macOS deliver no keyup while Command is held, so the pair is sent at once.
      this.out.key(msg.k({ ...down, down: false, rep: false }));
    } else {
      this.pressed.set(ev.code, { vk: d.vk, mods: d.mods, ch: d.ch });
    }
  }

  onKeyUp(ev) {
    const p = this.pressed.get(ev.code);
    if (!p) return;
    this.pressed.delete(ev.code);
    ev.preventDefault();
    if (!this.enabled) return;
    const up = { vk: p.vk, down: false, mods: p.mods, rep: false };
    if (p.ch !== undefined) up.ch = p.ch;
    this.out.key(msg.k(up));
  }

  // ---- IME and text: one commit path ----

  sendText(s) {
    if (!this.enabled || !s) return;
    if (s.length > this.maxText) {
      const pieces = splitText(s, this.maxText);
      s = pieces[0];
      this.onHint('text_truncated');
    }
    if (s) this.out.text(s);
  }

  onCompositionStart() {
    this.composing = true;
    this.ime.classList.add('composing');
    this.sizeIme();
  }
  sizeIme() {
    if (!this.composing) return;
    this.ime.style.width = '2em';
    this.ime.style.width = `${Math.min(this.surface.clientWidth, Math.max(32, this.ime.scrollWidth + 8))}px`;
    this.positionIme();
  }
  onCompositionEnd(ev) {
    this.composing = false;
    if (ev.data) this.sendText(ev.data);
    this.ime.value = '';
    // Firefox fires one more `input` for the committed text after compositionend; Chrome and
    // Safari do not. Only that repeat is swallowed (see onInput); the timer just clears the flag.
    this.swallowNextInput = true;
    this.committed = ev.data || '';
    this.win.setTimeout(() => {
      this.swallowNextInput = false;
    }, 0);
    this.ime.classList.remove('composing');
    this.ime.style.width = '';
    this.positionIme();
  }
  onInput(ev) {
    if (ev.isComposing || this.composing) return;
    if (this.swallowNextInput) {
      this.swallowNextInput = false;
      // Is this the commit once more, or the next thing the user typed? An IME that ends a
      // composition because a space or punctuation key was pressed delivers that character right
      // behind the commit, before any timer runs; it must not be dropped.
      const type = ev.inputType;
      const repeat = type === 'insertCompositionText' || type === 'insertFromComposition'
        || (!type && (ev.data === this.committed || this.ime.value === this.committed));
      if (repeat) {
        this.ime.value = '';
        return;
      }
    }
    const v = this.ime.value;
    this.ime.value = '';
    if (v) this.sendText(v);
  }
  // The browser's own paste: this PC's clipboard travels as a `text` message, and files or a
  // picture on it as an upload (docs/transfer.md T6.1).
  onPaste(ev) {
    const data = ev.clipboardData;
    if (!data) return; // the pasted text will arrive through `input`
    ev.preventDefault();
    this.humanTouched(ev);
    const s = data.getData('text/plain');
    const files = data.files ? Array.from(data.files) : [];
    // With uploads off, onFiles shows a hint and text that came along keeps its path.
    if (files.length && classifyPaste({ text: s, files }) === 'upload' && this.onFiles(files, 'paste')) return;
    if (s) this.sendText(s);
  }
}
