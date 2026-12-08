// Web/input.js: keyboard decisions, paced text, and the page binding driven through a fake DOM
// (docs/design.md 6.5 and 9.6). No server and no browser.
import test from 'node:test';
import assert from 'node:assert/strict';
import { classifyKeydown, OrderedSender, InputController, NORM_MAX } from '../Web/input.js';
import { Mods, msg } from '../Web/proto.js';
import { FakeElement, FakeWindow } from './lib/fakedom.mjs';

const { SHIFT, CONTROL, OPTION, COMMAND } = Mods;
const key = (code, k, m = '', extra = {}) => ({
  code, key: k, keyCode: 0, isComposing: false, repeat: false,
  shiftKey: m.includes('S'), ctrlKey: m.includes('C'), altKey: m.includes('A'), metaKey: m.includes('M'),
  altGraph: m.includes('G'), ...extra,
});
const win = { isMac: false, caps: {}, pasteMode: 'local' };
const mac = { isMac: true, caps: {}, pasteMode: 'local' };

// ---- classifyKeydown ----------------------------------------------------------------------

test('keydown: nothing is sent during composition', () => {
  assert.deepEqual(classifyKeydown(key('KeyA', 'a', '', { isComposing: true }), win), { action: 'ignore' });
  assert.deepEqual(classifyKeydown(key('KeyA', 'Process', '', { keyCode: 229 }), win), { action: 'ignore' });
  assert.deepEqual(classifyKeydown(key('Enter', 'Enter', '', { keyCode: 229 }), win), { action: 'ignore' });
  assert.deepEqual(classifyKeydown(key('Escape', 'Escape', '', { isComposing: true }), mac), { action: 'ignore' });
});

test('keydown: Dead, Process and Unidentified reach the IME field', () => {
  for (const k of ['Dead', 'Process', 'Unidentified']) assert.deepEqual(classifyKeydown(key('KeyE', k), win), { action: 'text' });
});

test('keydown: modifier keys are never sent', () => {
  for (const [code, k] of [['ShiftLeft', 'Shift'], ['ControlRight', 'Control'], ['AltLeft', 'Alt'], ['MetaLeft', 'Meta'], ['CapsLock', 'CapsLock'], ['AltRight', 'AltGraph']]) {
    assert.deepEqual(classifyKeydown(key(code, k, 'SCAM'), win), { action: 'ignore' }, code);
  }
});

test('keydown: printable keys without a chord modifier are text', () => {
  assert.deepEqual(classifyKeydown(key('KeyA', 'a'), win), { action: 'text' });
  assert.deepEqual(classifyKeydown(key('KeyA', 'A', 'S'), win), { action: 'text' });
  assert.deepEqual(classifyKeydown(key('Space', ' '), mac), { action: 'text' });
  assert.deepEqual(classifyKeydown(key('Digit1', '!', 'S'), mac), { action: 'text' });
  assert.deepEqual(classifyKeydown(key('KeyI', 'İ', 'S'), win), { action: 'text' });
  assert.deepEqual(classifyKeydown(key('Numpad5', '5'), win), { action: 'text' });
});

test('keydown: non-printable keys are sent as key events', () => {
  assert.deepEqual(classifyKeydown(key('Enter', 'Enter'), mac), { action: 'send', vk: 36, mods: 0, rep: false });
  assert.deepEqual(classifyKeydown(key('Tab', 'Tab', 'S'), win), { action: 'send', vk: 48, mods: SHIFT, rep: false });
  assert.deepEqual(classifyKeydown(key('Backspace', 'Backspace', '', { repeat: true }), win), { action: 'send', vk: 51, mods: 0, rep: true });
  assert.deepEqual(classifyKeydown(key('Escape', 'Escape'), win), { action: 'send', vk: 53, mods: 0, rep: false });
  assert.deepEqual(classifyKeydown(key('ArrowDown', 'ArrowDown'), mac), { action: 'send', vk: 125, mods: 0, rep: false });
  assert.deepEqual(classifyKeydown(key('NumpadEnter', 'Enter'), win), { action: 'send', vk: 76, mods: 0, rep: false });
});

test('keydown: chords carry ch from event.key; the key position is only a hint', () => {
  assert.deepEqual(classifyKeydown(key('KeyA', 'a', 'M'), mac), { action: 'send', vk: 0, mods: COMMAND, rep: false, ch: 'a' });
  assert.deepEqual(classifyKeydown(key('KeyA', 'a', 'C'), win), { action: 'send', vk: 0, mods: COMMAND, rep: false, ch: 'a' });
  // AZERTY Ctrl+A: "a" on the Q position stays select-all
  assert.deepEqual(classifyKeydown(key('KeyQ', 'a', 'C'), win), { action: 'send', vk: 12, mods: COMMAND, rep: false, ch: 'a' });
  assert.deepEqual(classifyKeydown(key('KeyZ', 'Z', 'CS'), win), { action: 'send', vk: 6, mods: COMMAND | SHIFT, rep: false, ch: 'z' });
  assert.deepEqual(classifyKeydown(key('KeyY', 'y', 'C'), win), { action: 'send', vk: 6, mods: COMMAND | SHIFT, rep: false, ch: 'z' });
  assert.deepEqual(classifyKeydown(key('KeyA', 'a', 'C'), mac), { action: 'send', vk: 0, mods: CONTROL, rep: false, ch: 'a' });
  assert.deepEqual(classifyKeydown(key('Equal', '=', 'C'), win), { action: 'send', vk: 24, mods: COMMAND, rep: false, ch: '=' });
  assert.deepEqual(classifyKeydown(key('Home', 'Home'), win), { action: 'send', vk: 123, mods: COMMAND, rep: false });
  assert.deepEqual(classifyKeydown(key('Home', 'Home'), mac), { action: 'send', vk: 115, mods: 0, rep: false });
  assert.deepEqual(classifyKeydown(key('ArrowLeft', 'ArrowLeft', 'A'), mac), { action: 'send', vk: 123, mods: OPTION, rep: false });
  assert.deepEqual(classifyKeydown(key('KeyF', 'f', 'A'), win), { action: 'send', vk: 3, mods: OPTION, rep: false, ch: 'f' });
});

test('keydown: AltGr is never a chord; Option+key on a Mac is text', () => {
  // Windows AltGr reports Ctrl+Alt plus the AltGraph state
  assert.deepEqual(classifyKeydown(key('KeyQ', '@', 'CAG'), win), { action: 'text' });
  assert.deepEqual(classifyKeydown(key('KeyE', '€', 'CAG'), win), { action: 'text' });
  // a real KeyboardEvent is asked through getModifierState
  const real = { ...key('Digit2', '²', 'CA'), getModifierState: (n) => n === 'AltGraph' };
  assert.deepEqual(classifyKeydown(real, win), { action: 'text' });
  assert.deepEqual(classifyKeydown(key('KeyA', 'å', 'A'), mac), { action: 'text' });
  assert.deepEqual(classifyKeydown(key('KeyA', 'Å', 'AS'), mac), { action: 'text' });
  // but Option+Command+key on a Mac is a chord
  assert.equal(classifyKeydown(key('KeyD', '∂', 'AM'), mac).action, 'send');
});

test('keydown: clipboard chords', () => {
  // paste: the browser's own clipboard, unless the server allows the Mac clipboard and the user chose it
  assert.deepEqual(classifyKeydown(key('KeyV', 'v', 'C'), win), { action: 'paste' });
  assert.deepEqual(classifyKeydown(key('KeyV', 'v', 'M'), mac), { action: 'paste' });
  assert.deepEqual(classifyKeydown(key('KeyV', 'V', 'CS'), win), { action: 'paste' });
  assert.deepEqual(classifyKeydown(key('KeyV', 'v', 'C'), { isMac: false, caps: { paste: true }, pasteMode: 'local' }), { action: 'paste' });
  assert.deepEqual(classifyKeydown(key('KeyV', 'v', 'C'), { isMac: false, caps: { paste: true }, pasteMode: 'mac' }),
    { action: 'send', vk: 9, mods: COMMAND, rep: false, ch: 'v' });
  assert.deepEqual(classifyKeydown(key('KeyV', 'v', 'C'), { isMac: false, caps: { paste: false }, pasteMode: 'mac' }), { action: 'paste' });
  // copy / cut: a hint and nothing on the wire, unless allowed
  assert.deepEqual(classifyKeydown(key('KeyC', 'c', 'C'), win), { action: 'hint', hint: 'copy_off' });
  assert.deepEqual(classifyKeydown(key('KeyX', 'x', 'M'), mac), { action: 'hint', hint: 'copy_off' });
  assert.deepEqual(classifyKeydown(key('KeyC', 'c', 'M'), { isMac: true, caps: { copy: true } }), { action: 'send', vk: 8, mods: COMMAND, rep: false, ch: 'c' });
  // Control+C on a Mac client is not the clipboard chord
  assert.deepEqual(classifyKeydown(key('KeyC', 'c', 'C'), mac), { action: 'send', vk: 8, mods: CONTROL, rep: false, ch: 'c' });
});

test('keydown: keys the server always denies, and the Windows key, stay with the browser', () => {
  for (const code of ['F1', 'F5', 'F11', 'F12', 'ContextMenu', 'Insert']) {
    assert.deepEqual(classifyKeydown(key(code, code), win), { action: 'ignore' }, code);
    assert.deepEqual(classifyKeydown(key(code, code, 'C'), win), { action: 'ignore' }, code);
  }
  assert.deepEqual(classifyKeydown(key('KeyD', 'd', 'M'), win), { action: 'ignore' });
  assert.deepEqual(classifyKeydown(key('', 'BrowserBack'), win), { action: 'ignore' });
});

// ---- OrderedSender ------------------------------------------------------------------------

function pacer(opts = {}) {
  const sent = [];
  const st = { now: 0, timers: [] };
  const o = new OrderedSender({
    send: (m) => sent.push(m),
    now: () => st.now,
    setTimer: (cb, ms) => { st.timers.push({ cb, at: st.now + ms }); return st.timers.length; },
    clearTimer: () => { st.timers = []; },
    ...opts,
  });
  const advance = (ms) => {
    st.now += ms;
    const due = st.timers.filter((t) => t.at <= st.now);
    st.timers = st.timers.filter((t) => t.at > st.now);
    for (const t of due) t.cb();
  };
  return { o, sent, st, advance };
}

test('paced text: short text goes out at once, in order with keys', () => {
  const { o, sent } = pacer();
  o.text('hello');
  o.key(msg.k({ vk: 36, down: true }));
  o.text('你好');
  assert.deepEqual(sent.map((m) => m.t === 'text' ? m.s : `k${m.vk}`), ['hello', 'k36', '你好']);
  assert.equal(o.pending, 0);
});

test('paced text: a long paste stays below 2000 units and 30 messages per second, order kept', () => {
  const { o, sent, advance } = pacer();
  const long = 'x'.repeat(4000);
  o.text(long);
  o.key(msg.k({ vk: 36, down: true })); // Enter after the paste must not overtake it
  assert.deepEqual(sent.map((m) => m.s.length), [900, 900]);
  assert.ok(o.pending > 0);
  advance(999);
  assert.equal(sent.length, 2);
  advance(1);
  assert.deepEqual(sent.map((m) => (m.t === 'text' ? m.s.length : 'k')), [900, 900, 900, 900]);
  advance(1000);
  assert.deepEqual(sent.map((m) => (m.t === 'text' ? m.s.length : 'k')), [900, 900, 900, 900, 400, 'k']);
  assert.equal(sent.filter((m) => m.t === 'text').map((m) => m.s).join(''), long);
  assert.equal(o.pending, 0);
});

test('paced text: at most 20 text messages per second, what waits is merged; clear() drops what is queued', () => {
  const { o, sent, advance } = pacer();
  for (let i = 0; i < 25; i++) o.text('a');
  assert.equal(sent.length, 20);
  assert.equal(o.pending, 1, 'the five that wait are one piece');
  advance(1000);
  assert.equal(sent.length, 21);
  assert.equal(sent[20].s, 'aaaaa');
  assert.equal(sent.map((m) => m.s).join(''), 'a'.repeat(25));
  // Text is merged only into the last queued item: a key between two texts keeps its place.
  const q = pacer();
  for (let i = 0; i < 20; i++) q.o.text('a');
  q.o.text('b');
  q.o.text('c');
  q.o.key({ t: 'k', vk: 36, down: true });
  q.o.text('d');
  q.o.text('e');
  assert.equal(q.o.pending, 3);
  q.advance(1000);
  assert.deepEqual(q.sent.slice(20).map((m) => m.s ?? `k${m.vk}`), ['bc', 'k36', 'de']);
  // A merged piece never exceeds the chunk size and never splits a surrogate pair.
  const r = pacer();
  for (let i = 0; i < 20; i++) r.o.text('a');
  r.o.text('x'.repeat(899));
  r.o.text('😀😀');
  assert.deepEqual(r.o.queue.map((item) => item.units), [899, 4]);
  const p = pacer();
  p.o.text('y'.repeat(3000));
  p.o.clear();
  p.advance(5000);
  assert.equal(p.sent.length, 2);
  assert.equal(p.o.pending, 0);
});

test('paced text: pieces never split a surrogate pair', () => {
  const { o, sent, advance } = pacer();
  const s = '😀'.repeat(1000); // 2000 units
  o.text(s);
  advance(1000);
  advance(1000);
  assert.equal(sent.map((m) => m.s).join(''), s);
  for (const m of sent) assert.equal(/[\ud800-\udbff]$/.test(m.s), false);
});

// ---- InputController over a fake DOM ------------------------------------------------------

function rig({ enabled = true, caps = {}, isMac = false, geom = 5, upload = true } = {}) {
  const w = new FakeWindow();
  const canvas = new FakeElement({ left: 100, top: 50, width: 800, height: 400 });
  const ime = new FakeElement();
  ime.ownerWindow = w;
  const surface = new FakeElement({ left: 0, top: 40, width: 1000, height: 600 });
  surface.clientWidth = 1000;
  surface.clientHeight = 600;
  const sent = [];
  const hints = [];
  const files = []; // [files, gesture] per call of onFiles
  const st = { buffered: 0, geom };
  const input = new InputController({
    canvas, ime, surface, win: w, isMac,
    send: (m) => sent.push(m),
    bufferedAmount: () => st.buffered,
    getGeomId: () => st.geom,
    onHint: (h) => hints.push(h),
    onFiles: (list, gesture) => {
      files.push([list, gesture]);
      return upload; // false: this server takes no uploads
    },
  });
  input.setCaps(caps);
  input.setEnabled(enabled);
  input.lastUA = Infinity; // keep `ua` out of the way unless a test asks for it
  input.attach();
  const of = (t) => sent.filter((m) => m.t === t);
  return { w, canvas, ime, surface, sent, hints, files, st, input, of };
}
const P = (o) => ({ pointerId: 1, button: 0, buttons: 1, ...o });

test('preview pointer never turns a drag, capture loss or blur into a click', () => {
  for (const cancel of ['pointermove', 'pointercancel', 'blur']) {
    const r = rig();
    r.input.detach();
    r.input.attach({ pointerOnly: true });
    r.canvas.fire('pointerdown', P({ clientX: 300, clientY: 150 }));
    if (cancel === 'blur') r.w.fire('blur', {});
    else r.canvas.fire(cancel, P({ clientX: 340, clientY: 150 }));
    r.canvas.fire('pointerup', P({ clientX: 300, clientY: 150, buttons: 0 }));
    assert.deepEqual(r.of('b').map(b => b.down), [true], cancel);
    assert.deepEqual(r.of('act').at(-1), { t: 'act', a: 'release' });
    r.ime.fire('keydown', { key: 'x', code: 'KeyX' });
    assert.equal(r.of('k').length + r.of('text').length, 0);
  }
});

test('pointer: down, drag and up with exact normalised coordinates', () => {
  const r = rig();
  const down = r.canvas.fire('pointerdown', P({ clientX: 300, clientY: 150, timeStamp: 1000 }));
  assert.equal(down.defaultPrevented, true);
  assert.deepEqual(r.sent, [{ t: 'b', g: 5, x: 0.25, y: 0.25, btn: 0, down: true, n: 1, mods: 0 }]);
  assert.ok(r.canvas.captured.has(1));
  assert.equal(r.w.document.activeElement, r.ime); // the IME field holds focus after a click

  // two moves in one animation frame are coalesced into the newest
  r.canvas.fire('pointermove', P({ clientX: 400, clientY: 150 }));
  r.canvas.fire('pointermove', P({ clientX: 500, clientY: 250 }));
  assert.equal(r.of('m').length, 0);
  r.w.frame();
  assert.deepEqual(r.of('m'), [{ t: 'm', g: 5, x: 0.5, y: 0.5, b: 1, mods: 0 }]);

  r.canvas.fire('pointerup', P({ clientX: 700, clientY: 350, buttons: 0 }));
  assert.deepEqual(r.sent.at(-1), { t: 'b', g: 5, x: 0.75, y: 0.75, btn: 0, down: false, n: 1, mods: 0 });
  assert.equal(r.canvas.captured.size, 0);
  // the browser's implicit lostpointercapture after the up adds nothing
  r.canvas.fire('lostpointercapture', P({}));
  assert.equal(r.of('b').length, 2);
});

test('pointer: a down outside the picture is discarded', () => {
  const r = rig();
  // exactly on the right/bottom edge is outside: 0 <= n < 1
  r.canvas.fire('pointerdown', P({ clientX: 900, clientY: 150 }));
  r.canvas.fire('pointerdown', P({ clientX: 300, clientY: 450 }));
  r.canvas.fire('pointerdown', P({ clientX: 99.9, clientY: 150 }));
  r.canvas.fire('pointerup', P({ clientX: 300, clientY: 150, buttons: 0 }));
  assert.deepEqual(r.of('b'), []); // no down, so no up either
  // the top-left corner itself is inside
  r.canvas.fire('pointerdown', P({ clientX: 100, clientY: 50 }));
  assert.deepEqual(r.of('b'), [{ t: 'b', g: 5, x: 0, y: 0, btn: 0, down: true, n: 1, mods: 0 }]);
});

test('pointer: release outside the canvas is clamped and always sent', () => {
  const r = rig();
  r.canvas.fire('pointerdown', P({ clientX: 300, clientY: 150 }));
  r.canvas.fire('pointermove', P({ clientX: 2000, clientY: -500 }));
  r.w.frame();
  assert.deepEqual(r.of('m'), [{ t: 'm', g: 5, x: NORM_MAX, y: 0, b: 1, mods: 0 }]);
  r.canvas.fire('pointerup', P({ clientX: -40, clientY: 9999, buttons: 0 }));
  assert.deepEqual(r.sent.at(-1), { t: 'b', g: 5, x: 0, y: NORM_MAX, btn: 0, down: false, n: 1, mods: 0 });
});

test('pointer: click counts 1, 2, 3 and reset by distance or time', () => {
  const r = rig();
  const click = (x, y, t) => {
    r.canvas.fire('pointerdown', P({ clientX: x, clientY: y, timeStamp: t }));
    r.canvas.fire('pointerup', P({ clientX: x, clientY: y, timeStamp: t + 30, buttons: 0 }));
  };
  click(300, 150, 1000);
  click(301, 151, 1200);
  click(302, 150, 1400);
  click(302, 150, 1600);
  click(302, 150, 2200); // 600 ms later
  click(320, 150, 2300); // 18 px away
  assert.deepEqual(r.of('b').filter((m) => m.down).map((m) => m.n), [1, 2, 3, 3, 1, 1]);
  // the up carries the count of its down
  assert.deepEqual(r.of('b').filter((m) => !m.down).map((m) => m.n), [1, 2, 3, 3, 1, 1]);
});

test('pointer: pointercancel and lost capture send a synthetic up at the last position', () => {
  const r = rig();
  r.canvas.fire('pointerdown', P({ clientX: 300, clientY: 150 }));
  r.canvas.fire('pointermove', P({ clientX: 500, clientY: 250 }));
  r.canvas.fire('pointercancel', P({}));
  assert.deepEqual(r.sent.at(-1), { t: 'b', g: 5, x: 0.5, y: 0.5, btn: 0, down: false, n: 1, mods: 0 });
  r.w.frame();
  assert.equal(r.of('m').length, 0); // the pending move died with the grab

  r.canvas.fire('pointerdown', P({ clientX: 300, clientY: 150, timeStamp: 9000 }));
  r.canvas.fire('lostpointercapture', P({}));
  assert.deepEqual(r.of('b').map((m) => m.down), [true, false, true, false]);
});

test('pointer: a stationary double click stays on the original frame point across a refit', () => {
  const r = rig();
  const pointer = { clientX: 300, clientY: 150, screenX: 750, screenY: 510 };
  r.canvas.fire('pointerdown', P({ ...pointer, timeStamp: 1000 }));
  r.st.geom = 6;
  r.canvas.rect = { left: 100, top: 20, width: 800, height: 800 };
  // The host window moved, but the mouse stayed at the same desktop coordinates.
  pointer.clientY = 130;
  r.canvas.fire('pointermove', P(pointer));
  r.w.frame();
  r.canvas.fire('pointerup', P({ ...pointer, buttons: 0 }));
  r.canvas.fire('pointerdown', P({ ...pointer, timeStamp: 1170 }));
  r.st.geom = 7;
  r.canvas.fire('pointerup', P({ ...pointer, buttons: 0 }));
  assert.deepEqual(r.of('m'), []);
  assert.deepEqual(r.of('b').map(({g, x, y, down, n}) => [g, x, y, down, n]), [
    [5, 0.25, 0.25, true, 1], [5, 0.25, 0.25, false, 1],
    [5, 0.25, 0.25, true, 2], [5, 0.25, 0.25, false, 2],
  ]);
});

test('pointer: a queued drag and a stationary release keep the frame of the last actual motion', () => {
  const r = rig();
  r.canvas.fire('pointerdown', P({ clientX: 300, clientY: 150 }));
  r.canvas.fire('pointermove', P({ clientX: 500, clientY: 250 }));
  r.st.geom = 6;
  r.canvas.rect.height = 800;
  r.w.frame();
  r.canvas.fire('pointerup', P({ clientX: 500, clientY: 250, buttons: 0 }));
  assert.deepEqual(r.sent.map(({t, g, x, y}) => [t, g, x, y]), [
    ['b', 5, 0.25, 0.25], ['m', 5, 0.5, 0.5], ['b', 5, 0.5, 0.5],
  ]);
});

test('pointer: a button released while another stays down still produces the up', () => {
  const r = rig({ caps: { rightClick: true } });
  r.canvas.fire('pointerdown', P({ clientX: 300, clientY: 150, button: 0, buttons: 1 }));
  // right goes down as a chord: browsers report it as pointermove, and the protocol has one grab
  r.canvas.fire('pointermove', P({ clientX: 300, clientY: 150, button: 2, buttons: 3 }));
  // left is released, right still held: no pointerup is fired by the browser
  r.canvas.fire('pointermove', P({ clientX: 500, clientY: 250, button: 0, buttons: 2 }));
  assert.deepEqual(r.of('b'), [
    { t: 'b', g: 5, x: 0.25, y: 0.25, btn: 0, down: true, n: 1, mods: 0 },
    { t: 'b', g: 5, x: 0.5, y: 0.5, btn: 0, down: false, n: 1, mods: 0 },
  ]);
});

test('pointer: middle/back/forward are swallowed; right click needs the capability', () => {
  const r = rig();
  for (const button of [1, 3, 4]) {
    const e = r.canvas.fire('pointerdown', P({ clientX: 300, clientY: 150, button, buttons: 4 }));
    assert.equal(e.defaultPrevented, true);
  }
  for (const type of ['mousedown', 'mouseup', 'auxclick', 'contextmenu']) {
    assert.equal(r.canvas.fire(type, { button: 1 }).defaultPrevented, true, type);
  }
  r.canvas.fire('pointerdown', P({ clientX: 300, clientY: 150, button: 2, buttons: 2 }));
  assert.deepEqual(r.sent, []);
  assert.deepEqual(r.hints, ['right_click_off']);

  const rc = rig({ caps: { rightClick: true } });
  rc.canvas.fire('pointerdown', P({ clientX: 300, clientY: 150, button: 2, buttons: 2 }));
  rc.canvas.fire('pointermove', P({ clientX: 500, clientY: 250, button: -1, buttons: 2 }));
  rc.w.frame();
  rc.canvas.fire('pointerup', P({ clientX: 500, clientY: 250, button: 2, buttons: 0 }));
  assert.deepEqual(rc.sent.map((m) => [m.t, m.btn ?? m.b, m.down]), [['b', 2, true], ['m', 2, undefined], ['b', 2, false]]);
});

test('pointer: moves are sent only while a button is held, unless caps.hover', () => {
  const r = rig();
  r.canvas.fire('pointermove', P({ clientX: 300, clientY: 150, buttons: 0 }));
  assert.equal(r.w.frame(), 0);
  assert.deepEqual(r.sent, []);
  const h = rig({ caps: { hover: true } });
  h.canvas.fire('pointermove', P({ clientX: 300, clientY: 150, buttons: 0 }));
  h.canvas.fire('pointermove', P({ clientX: 950, clientY: 150, buttons: 0 })); // outside: discarded, the earlier one stays
  h.w.frame();
  assert.deepEqual(h.sent, [{ t: 'm', g: 5, x: 0.25, y: 0.25, b: 0, mods: 0 }]);
  h.canvas.fire('pointermove', P({ clientX: 450, clientY: 150, buttons: 0 }));
  h.input.setCaps({ hover: false });
  h.w.frame();
  assert.equal(h.of('m').length, 1, 'switching back to background discards a pending hover');
});

test('pointer: m is dropped while the socket is backed up; b never is', () => {
  const r = rig();
  r.st.buffered = 65537;
  r.canvas.fire('pointerdown', P({ clientX: 300, clientY: 150 }));
  r.canvas.fire('pointermove', P({ clientX: 500, clientY: 250 }));
  r.w.frame();
  r.canvas.fire('pointerup', P({ clientX: 500, clientY: 250, buttons: 0 }));
  assert.deepEqual(r.sent.map((m) => m.t), ['b', 'b']);
  r.st.buffered = 65536;
  r.canvas.fire('pointerdown', P({ clientX: 300, clientY: 150, timeStamp: 5000 }));
  r.canvas.fire('pointermove', P({ clientX: 500, clientY: 250 }));
  r.w.frame();
  assert.equal(r.of('m').length, 1);
});

test('pointer: modifiers are advisory bits with the generic swap on non-Mac clients', () => {
  const r = rig();
  r.canvas.fire('pointerdown', P({ clientX: 300, clientY: 150, ctrlKey: true, shiftKey: true }));
  assert.equal(r.sent[0].mods, COMMAND | SHIFT);
  const m = rig({ isMac: true });
  m.canvas.fire('pointerdown', P({ clientX: 300, clientY: 150, ctrlKey: true, metaKey: true }));
  assert.equal(m.sent[0].mods, CONTROL | COMMAND);
});

test('pointer: nothing is sent when input is off or no frame of this connection is on screen', () => {
  const off = rig({ enabled: false });
  const e = off.canvas.fire('pointerdown', P({ clientX: 300, clientY: 150 }));
  assert.equal(e.defaultPrevented, true);
  off.canvas.fire('pointerup', P({ clientX: 300, clientY: 150, buttons: 0 }));
  assert.equal(off.canvas.fire('wheel', { clientX: 300, clientY: 150, deltaX: 0, deltaY: 100, deltaMode: 0 }).defaultPrevented, true);
  off.w.frame();
  assert.deepEqual(off.sent, []);

  const nog = rig({ geom: null });
  nog.canvas.fire('pointerdown', P({ clientX: 300, clientY: 150 }));
  nog.canvas.fire('wheel', { clientX: 300, clientY: 150, deltaX: 0, deltaY: 100, deltaMode: 0 });
  nog.w.frame();
  assert.deepEqual(nog.sent, []);
});

test('pointer: the geometry id is the one of the frame on screen when each event is sent', () => {
  const r = rig();
  r.canvas.fire('pointerdown', P({ clientX: 300, clientY: 150 }));
  r.st.geom = 6; // a frame with a new geometry was drawn mid-drag
  r.canvas.fire('pointermove', P({ clientX: 500, clientY: 250 }));
  r.w.frame();
  r.canvas.fire('pointerup', P({ clientX: 500, clientY: 250, buttons: 0 }));
  assert.deepEqual(r.sent.map((m) => m.g), [5, 6, 6]);
});

test('wheel: sends the first whole pixel immediately, paces bursts and carries remainders', () => {
  const r = rig();
  assert.deepEqual(r.canvas.listenerOptions('wheel'), [{ passive: false }]);
  const W = (o) => r.canvas.fire('wheel', { clientX: 500, clientY: 250, deltaX: 0, deltaY: 0, deltaMode: 0, ...o });
  assert.equal(W({ deltaY: 0.6, ctrlKey: true }).defaultPrevented, true); // Ctrl+wheel must not zoom the page
  assert.deepEqual(r.of('w'), []); // 0.6 px: nothing yet
  W({ deltaY: 0.6 });
  assert.deepEqual(r.of('w'), [{ t: 'w', g: 5, x: 0.5, y: 0.5, dx: 0, dy: 1, mods: 0 }]);
  W({ deltaY: 10.3 });
  r.w.advance(16);
  assert.equal(r.of('w').length, 1);
  r.w.advance(1);
  assert.equal(r.of('w').at(-1).dy, 10); // 11.5 px so far, 0.5 carried
  W({ deltaY: 0.5, deltaX: -3 });
  r.w.advance(17);
  assert.deepEqual(r.of('w').at(-1), { t: 'w', g: 5, x: 0.5, y: 0.5, dx: -3, dy: 1, mods: 0 });
  W({ deltaY: 3, deltaMode: 1 }); // lines
  r.w.advance(17);
  assert.equal(r.of('w').at(-1).dy, 48);
  W({ deltaY: 1, deltaMode: 2 }); // pages: canvas height
  r.w.advance(17);
  assert.equal(r.of('w').at(-1).dy, 400);
  W({ deltaY: 99999 });
  r.w.advance(17);
  assert.equal(r.of('w').at(-1).dy, 2000);
  // outside the picture: prevented, not sent
  const n = r.of('w').length;
  assert.equal(r.canvas.fire('wheel', { clientX: 950, clientY: 250, deltaX: 0, deltaY: 50, deltaMode: 0 }).defaultPrevented, true);
  r.w.advance(17);
  assert.equal(r.of('w').length, n);
  // Shift already turned into a horizontal delta by the browser
  W({ deltaX: 40, deltaY: 0, shiftKey: true });
  assert.deepEqual(r.of('w').at(-1), { t: 'w', g: 5, x: 0.5, y: 0.5, dx: 40, dy: 0, mods: 0 });
});

test('wheel: rate limit holds under high refresh and a disconnect clears the trailing send', () => {
  const r = rig();
  const wheel = () => r.canvas.fire('wheel', { clientX: 500, clientY: 250, deltaX: 0, deltaY: 3, deltaMode: 0 });
  for (let i = 0; i < 250; i++) {
    wheel();
    r.w.frame();
    r.w.advance(4);
  }
  assert.ok(r.of('w').length <= 60);
  r.w.advance(17);
  assert.equal(r.of('w').reduce((total, m) => total + m.dy, 0), 750);
  wheel();
  wheel();
  const sent = r.of('w').length;
  r.input.connectionLost();
  r.w.advance(5000);
  assert.equal(r.of('w').length, sent);
});

test('keyboard: down and up for tracked keys, both at once for Command chords', () => {
  const r = rig({ isMac: true });
  const d = r.ime.fire('keydown', key('Enter', 'Enter'));
  assert.equal(d.defaultPrevented, true);
  r.ime.fire('keydown', key('Enter', 'Enter', '', { repeat: true }));
  r.ime.fire('keyup', key('Enter', 'Enter'));
  assert.deepEqual(r.of('k'), [
    { t: 'k', vk: 36, down: true, mods: 0, rep: false },
    { t: 'k', vk: 36, down: true, mods: 0, rep: true },
    { t: 'k', vk: 36, down: false, mods: 0, rep: false },
  ]);
  r.sent.length = 0;
  // Cmd+A: browsers on macOS never deliver the keyup while Command is held
  r.ime.fire('keydown', key('KeyA', 'a', 'M'));
  assert.deepEqual(r.of('k'), [
    { t: 'k', vk: 0, down: true, mods: COMMAND, rep: false, ch: 'a' },
    { t: 'k', vk: 0, down: false, mods: COMMAND, rep: false, ch: 'a' },
  ]);
  r.ime.fire('keyup', key('KeyA', 'a', 'M'));
  assert.equal(r.of('k').length, 2);
});

test('keyboard: text keys are left to the IME field; hints and paste send nothing', () => {
  const r = rig();
  assert.equal(r.ime.fire('keydown', key('KeyA', 'a')).defaultPrevented, false);
  assert.equal(r.ime.fire('keydown', key('KeyV', 'v', 'C')).defaultPrevented, false);
  assert.equal(r.ime.fire('keydown', key('KeyC', 'c', 'C')).defaultPrevented, false);
  assert.equal(r.ime.fire('keydown', key('F5', 'F5')).defaultPrevented, false);
  r.ime.fire('keyup', key('KeyA', 'a'));
  assert.deepEqual(r.sent, []);
  assert.deepEqual(r.hints, ['copy_off']);
});

test('keyboard: when input is off, keys are swallowed locally and nothing is sent', () => {
  const r = rig({ enabled: false });
  assert.equal(r.ime.fire('keydown', key('Enter', 'Enter')).defaultPrevented, true);
  r.ime.fire('keyup', key('Enter', 'Enter'));
  r.ime.value = 'abc';
  r.ime.fire('input', { isComposing: false });
  assert.equal(r.ime.value, '');
  assert.deepEqual(r.sent, []);
});

test('IME: a geometry expansion preserves the clicked remote point; reconnect resets the anchor', () => {
  const r = rig();
  r.input.layoutChanged({ ox: 0, oy: 0, w: 800, h: 400 });
  assert.deepEqual([r.ime.style.left, r.ime.style.top], ['100px', '10px']); // no click yet
  r.canvas.fire('pointerdown', P({ clientX: 300, clientY: 150 }));
  r.canvas.fire('pointerup', P({ clientX: 300, clientY: 150, buttons: 0 }));
  r.canvas.rect.left = 0;
  r.canvas.rect.width = 1000;
  r.input.layoutChanged({ ox: -100, oy: 0, w: 1000, h: 400 });
  assert.deepEqual([r.ime.style.left, r.ime.style.top], ['300px', '110px']);
  r.input.connectionLost();
  r.input.layoutChanged({ ox: 0, oy: 0, w: 800, h: 400 });
  assert.deepEqual([r.ime.style.left, r.ime.style.top], ['0px', '10px']);
});

test('IME: Chrome event order commits exactly once', () => {
  const r = rig();
  r.canvas.fire('pointerdown', P({ clientX: 300, clientY: 150 }));
  r.canvas.fire('pointerup', P({ clientX: 300, clientY: 150, buttons: 0 }));
  r.sent.length = 0;
  // keydown 229, compositionstart, compositionupdate, input(isComposing) ..., compositionend
  assert.equal(r.ime.fire('keydown', key('KeyN', 'Process', '', { keyCode: 229 })).defaultPrevented, false);
  r.ime.fire('compositionstart', { data: '' });
  assert.equal(r.ime.classes.has('composing'), true);
  assert.deepEqual([r.ime.style.left, r.ime.style.top], ['300px', '110px']); // last click, relative to the surface
  r.ime.value = 'ni';
  r.ime.fire('compositionupdate', { data: 'ni' });
  r.ime.fire('input', { isComposing: true });
  r.ime.fire('keydown', key('KeyH', 'Process', '', { keyCode: 229, isComposing: true }));
  r.ime.value = '你好';
  r.ime.fire('compositionupdate', { data: '你好' });
  r.ime.fire('input', { isComposing: true });
  r.ime.fire('compositionend', { data: '你好' });
  assert.deepEqual(r.sent, [{ t: 'text', s: '你好' }]);
  assert.equal(r.ime.value, '');
  assert.equal(r.ime.classes.has('composing'), false);
  r.w.runTimers(); // the 0 ms timer clears the swallow flag
  // ordinary typing afterwards still works
  r.ime.value = 'a';
  r.ime.fire('input', { isComposing: false });
  assert.deepEqual(r.sent, [{ t: 'text', s: '你好' }, { t: 'text', s: 'a' }]);
});

test('IME: Firefox trailing input after compositionend is swallowed', () => {
  const r = rig();
  r.ime.fire('compositionstart', { data: '' });
  r.ime.value = 'かな';
  r.ime.fire('compositionupdate', { data: 'かな' });
  r.ime.fire('compositionend', { data: 'かな' });
  r.ime.value = 'かな'; // Firefox leaves the committed text in the field and fires `input` once more
  r.ime.fire('input', { isComposing: false });
  assert.deepEqual(r.sent, [{ t: 'text', s: 'かな' }]);
  assert.equal(r.ime.value, '');
  // the flag is single-use: the next input is real
  r.ime.value = 'b';
  r.ime.fire('input', { isComposing: false });
  assert.deepEqual(r.sent.map((m) => m.s), ['かな', 'b']);
});

test('IME: a cancelled composition sends nothing; an empty text is never sent', () => {
  const r = rig();
  r.ime.fire('compositionstart', { data: '' });
  r.ime.value = 'x';
  r.ime.fire('compositionupdate', { data: 'x' });
  r.ime.value = '';
  r.ime.fire('compositionend', { data: '' });
  r.w.runTimers();
  r.ime.fire('input', { isComposing: false });
  assert.deepEqual(r.sent, []);
});

test('IME: back-to-back compositions (Korean style) commit each syllable once', () => {
  const r = rig();
  for (const syl of ['한', '글']) {
    r.ime.fire('compositionstart', { data: '' });
    r.ime.value = syl;
    r.ime.fire('compositionupdate', { data: syl });
    r.ime.fire('input', { isComposing: true });
    r.ime.fire('compositionend', { data: syl });
  }
  assert.deepEqual(r.sent.map((m) => m.s), ['한', '글']);
});

test('paste: this PC\'s clipboard travels as text; long text is cut at the server limit', () => {
  const r = rig();
  const e = r.ime.fire('paste', { clipboardData: { getData: (t) => (t === 'text/plain' ? 'pasted text' : '') } });
  assert.equal(e.defaultPrevented, true);
  assert.deepEqual(r.sent, [{ t: 'text', s: 'pasted text' }]);
  // without clipboardData the browser inserts into the field and `input` carries it
  r.sent.length = 0;
  assert.equal(r.ime.fire('paste', {}).defaultPrevented, false);
  r.ime.value = 'via input';
  r.ime.fire('input', { isComposing: false });
  assert.deepEqual(r.sent, [{ t: 'text', s: 'via input' }]);
  // empty clipboard: nothing
  r.sent.length = 0;
  r.ime.fire('paste', { clipboardData: { getData: () => '' } });
  assert.deepEqual(r.sent, []);

  const big = rig();
  big.input.setMaxText(100);
  big.ime.fire('paste', { clipboardData: { getData: () => 'z'.repeat(250) } });
  assert.equal(big.sent.map((m) => m.s).join('').length, 100);
  assert.deepEqual(big.hints, ['text_truncated']);
});

test('paste: files and pictures go to the upload path, text that is not their names stays text', () => {
  const clip = (text, files) => ({ clipboardData: { getData: (t) => (t === 'text/plain' ? text : ''), files } });
  const png = { name: 'image.png', type: 'image/png', size: 9 };
  const pdf = { name: 'report.pdf', type: 'application/pdf', size: 9 };

  // a screenshot: no text
  let r = rig();
  let e = r.ime.fire('paste', clip('', [png]));
  assert.equal(e.defaultPrevented, true);
  assert.deepEqual(r.files, [[[png], 'paste']]);
  assert.deepEqual(r.sent, []);
  // files copied in a file manager: the text is their names and is not typed
  r = rig();
  r.ime.fire('paste', clip('report.pdf\nimage.png', [pdf, png]));
  assert.deepEqual(r.files, [[[pdf, png], 'paste']]);
  assert.deepEqual(r.sent, []);
  // a spreadsheet cell: text plus a picture of it -> the text, no upload
  r = rig();
  r.ime.fire('paste', clip('42', [png]));
  assert.deepEqual(r.files, []);
  assert.deepEqual(r.sent, [{ t: 'text', s: '42' }]);
  // an array-like FileList works too
  r = rig();
  r.ime.fire('paste', clip('', { 0: pdf, length: 1 }));
  assert.deepEqual(r.files, [[[pdf], 'paste']]);
  // a clipboard without a file list keeps the text path
  r = rig();
  r.ime.fire('paste', { clipboardData: { getData: () => 'just text' } });
  assert.deepEqual(r.files, []);
  assert.deepEqual(r.sent, [{ t: 'text', s: 'just text' }]);

  // uploads off on this server: the hint is the callback's business, and text that came along is typed
  r = rig({ upload: false });
  r.ime.fire('paste', clip('some words', [pdf]));
  assert.deepEqual(r.files, [[[pdf], 'paste']]);
  assert.deepEqual(r.sent, [{ t: 'text', s: 'some words' }]);
  r = rig({ upload: false });
  e = r.ime.fire('paste', clip('', [png]));
  assert.equal(e.defaultPrevented, true);
  assert.deepEqual(r.sent, []);

  // not in control: the files are still handed over (the transfer side says why nothing is sent)
  r = rig({ enabled: false });
  r.ime.fire('paste', clip('', [png]));
  assert.deepEqual(r.files, [[[png], 'paste']]);
  assert.deepEqual(r.sent, []);
});

test('release: blur sends act release once per burst of input; a hidden page always does', () => {
  const r = rig();
  r.ime.fire('blur', {});
  assert.deepEqual(r.sent, []); // nothing was sent, nothing to release
  r.ime.fire('keydown', key('Enter', 'Enter'));
  r.ime.fire('blur', {});
  r.w.fire('blur', {});
  assert.deepEqual(r.sent.map((m) => m.t), ['k', 'act']);
  assert.deepEqual(r.sent.at(-1), { t: 'act', a: 'release' });
  // the held key was forgotten: its late keyup sends nothing
  r.ime.fire('keyup', key('Enter', 'Enter'));
  assert.equal(r.of('k').length, 1);
  // a held button gets its synthetic up before the release
  r.sent.length = 0;
  r.canvas.fire('pointerdown', P({ clientX: 300, clientY: 150 }));
  r.w.fire('pagehide', {});
  assert.deepEqual(r.sent.map((m) => [m.t, m.down ?? m.a]), [['b', true], ['b', false], ['act', 'release']]);
  r.sent.length = 0;
  r.input.releaseAll(true); // visibilitychange -> hidden
  assert.deepEqual(r.sent, [{ t: 'act', a: 'release' }]);
});

test('ua: real gestures send at most one per 30 s; synthetic events none', () => {
  const r = rig();
  r.input.lastUA = -Infinity;
  r.canvas.fire('pointerdown', P({ clientX: 300, clientY: 150 }));
  r.canvas.fire('pointerup', P({ clientX: 300, clientY: 150, buttons: 0 }));
  r.ime.fire('keydown', key('Enter', 'Enter'));
  r.canvas.fire('wheel', { clientX: 300, clientY: 150, deltaX: 0, deltaY: 30, deltaMode: 0 });
  assert.equal(r.of('ua').length, 1);
  assert.equal(r.sent[0].t, 'ua');
  const s = rig();
  s.input.lastUA = -Infinity;
  s.canvas.fire('pointerdown', P({ clientX: 300, clientY: 150, isTrusted: false }));
  assert.equal(s.of('ua').length, 0);
  // a viewer's gestures still count as "a human touched this page"
  const v = rig({ enabled: false });
  v.input.lastUA = -Infinity;
  v.canvas.fire('pointerdown', P({ clientX: 300, clientY: 150 }));
  assert.deepEqual(v.sent, [{ t: 'ua' }]);
});

test('detach removes every listener', () => {
  const r = rig();
  r.input.detach();
  r.canvas.fire('pointerdown', P({ clientX: 300, clientY: 150 }));
  r.ime.fire('keydown', key('Enter', 'Enter'));
  assert.deepEqual(r.sent, []);
});

// Browsers throw "Illegal invocation" when setTimeout / clearTimeout are called with an object as
// `this`. The default timers are stored on the instance, so they must not be the bare globals.
test('default timers are not invoked as methods of the paced sender', () => {
  const realSet = globalThis.setTimeout;
  const realClear = globalThis.clearTimeout;
  const strict = (real) => function (...a) {
    if (this !== undefined && this !== globalThis) throw new TypeError('Illegal invocation');
    return real(...a);
  };
  globalThis.setTimeout = strict(realSet);
  globalThis.clearTimeout = strict(realClear);
  try {
    const sent = [];
    const o = new OrderedSender({ send: (m) => sent.push(m), now: () => 0 });
    o.text('a'.repeat(4000)); // more than one second's budget: a timer is armed
    assert.ok(sent.length >= 1 && o.pending > 0);
    o.clear();
    assert.equal(o.pending, 0);
  } finally {
    globalThis.setTimeout = realSet;
    globalThis.clearTimeout = realClear;
  }
});
