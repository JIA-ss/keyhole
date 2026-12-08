// Client-protocol review: tests that fail on the defects found while comparing Web/ with the Swift
// side (KeyholeCore/Wire, KeyholeHost/Session/Hub.swift). Each test states the user-visible failure
// in its name and the reason in its comment. Pure Node: no server, no browser.
//
// They were written as reproductions that failed until Web/input.js and Web/proto.js were fixed, and
// stay as regression tests; nothing here is a style preference. The real-browser and real-server counterparts are in review-client-browser.test.mjs
// and review-ackdelay.test.mjs.
import test from 'node:test';
import assert from 'node:assert/strict';
import { classifyKeydown, OrderedSender, InputController } from '../Web/input.js';
import { singleScalarLower } from '../Web/proto.js';
import { FakeElement, FakeWindow } from './lib/fakedom.mjs';

function rig({ enabled = true, caps = {}, isMac = false, geom = 5 } = {}) {
  const w = new FakeWindow();
  const canvas = new FakeElement({ left: 100, top: 50, width: 800, height: 400 });
  const ime = new FakeElement();
  ime.ownerWindow = w;
  const surface = new FakeElement({ left: 0, top: 40, width: 1000, height: 600 });
  const sent = [];
  const input = new InputController({
    canvas, ime, surface, win: w, isMac,
    send: (m) => sent.push(m),
    bufferedAmount: () => 0,
    getGeomId: () => geom,
    onHint: () => {},
  });
  input.setCaps(caps);
  input.setEnabled(enabled);
  input.lastUA = Infinity; // keep `ua` out of the way
  input.attach();
  return { w, canvas, ime, sent, input, of: (t) => sent.filter((m) => m.t === t) };
}
const P = (o) => ({ pointerId: 1, button: 0, buttons: 1, ...o });

// ---- IME: a character typed right behind a commit is lost ----------------------------------
//
// onCompositionEnd() sets swallowNextInput and clears it on a 0 ms timer; the flag exists for
// Firefox, which fires one more `input` for the committed text. Chrome and Safari fire no such
// event, so the flag is still set when the next real `input` arrives, and browsers run input
// events before timers. An IME that ends a composition because a space, digit or punctuation key
// was pressed (Korean after every word, pinyin with punctuation) delivers the commit and that
// character back to back: the character is swallowed. Headless Chrome 158 loses it 20 times out
// of 20 when the two events are sent without a pause (review-client-browser.test.mjs).
test('IME: a character typed in the same turn as the commit is sent (Chrome order: no trailing input)', () => {
  const r = rig();
  r.ime.fire('compositionstart', { data: '' });
  r.ime.value = '한';
  r.ime.fire('compositionupdate', { data: '한' });
  r.ime.fire('input', { isComposing: true, inputType: 'insertCompositionText', data: '한' });
  r.ime.fire('compositionend', { data: '한' });
  // The key that ended the composition: an ordinary insertion, before any timer has run.
  r.ime.fire('keydown', { code: 'Period', key: '.', keyCode: 190, isComposing: false, repeat: false });
  r.ime.value = '.';
  r.ime.fire('input', { isComposing: false, inputType: 'insertText', data: '.' });
  r.w.runTimers();
  assert.deepEqual(r.of('text').map((m) => m.s), ['한', '.']);
});

// ---- text pacing: a held key keeps typing after it is released ------------------------------
//
// Every printable keystroke is one `input` event and therefore one `text` message of one unit.
// OrderedSender limits text to 20 MESSAGES per second and never merges what is waiting, so a key
// repeating faster than 20 times a second (Windows default: about 30/s; macOS fastest setting: one
// per 30 ms) builds a queue of 10 to 13 characters for every second it is held. The characters
// keep arriving on the Mac for seconds after the key is up, and any key pressed meanwhile waits
// behind them. 150 characters are 150 UTF-16 units: far below the server's 2000 units per second.
test('paced text: a key repeating every 30 ms is delivered while it is held, not seconds later', () => {
  const sent = [];
  const st = { now: 0, timers: [] };
  const o = new OrderedSender({
    send: (m) => sent.push({ at: st.now, m }),
    now: () => st.now,
    setTimer: (cb, ms) => { const t = { cb, at: st.now + ms }; st.timers.push(t); return t; },
    clearTimer: (t) => { st.timers = st.timers.filter((x) => x !== t); },
  });
  const advanceTo = (ms) => {
    for (;;) {
      const due = st.timers.filter((t) => t.at <= ms).sort((a, b) => a.at - b.at)[0];
      if (!due) break;
      st.timers = st.timers.filter((t) => t !== due);
      st.now = Math.max(st.now, due.at);
      due.cb();
    }
    st.now = ms;
  };
  const HELD_MS = 4500;
  let typed = 0;
  for (let t = 0; t < HELD_MS; t += 30) {
    advanceTo(t);
    o.text('-');
    typed += 1;
  }
  advanceTo(HELD_MS + 300); // the key is up; 300 ms is ample for whatever was being merged
  const delivered = sent.filter((x) => x.m.t === 'text').reduce((n, x) => n + x.m.s.length, 0);
  assert.equal(typed, 150);
  assert.equal(delivered, typed, `${typed - delivered} of ${typed} characters are still queued 300 ms after the key was released`);
  assert.equal(o.pending, 0);
  // and the fix must stay inside the server's own limits (WireLimits: 30 text messages and 2000 units per second)
  for (const a of sent) {
    const window = sent.filter((b) => b.at >= a.at && b.at < a.at + 1000);
    assert.ok(window.length <= 30, `${window.length} text messages within one second`);
    assert.ok(window.reduce((n, b) => n + b.m.s.length, 0) <= 2000);
  }
});

// ---- hello.caps.drag is never read ----------------------------------------------------------
//
// The server says `caps.drag: false` for Chromium and Qt targets and refuses every `m` that arrives
// between a down and an up with `note drag_unsupported` (BackgroundBackend.drag). The client sends
// `m` whenever a button is held, whatever the capability says, so an ordinary click during which
// the mouse moved by one pixel shows "Dragging is not supported for this app." Checked against the
// real server in dry-input mode with --target-kind chromium: down, one `m`, up -> that note.
test('pointer: with caps.drag off, a click that jitters by one pixel sends no move', () => {
  const r = rig({ caps: { drag: false } });
  r.canvas.fire('pointerdown', P({ clientX: 300, clientY: 150, timeStamp: 1000 }));
  r.canvas.fire('pointermove', P({ clientX: 301, clientY: 150 }));
  r.w.frame();
  r.canvas.fire('pointerup', P({ clientX: 301, clientY: 150, buttons: 0 }));
  r.w.frame();
  assert.deepEqual(r.of('m'), [], 'the server answers this move with note drag_unsupported');
  assert.deepEqual(r.of('b').map((m) => m.down), [true, false]); // the click itself is unchanged
});

// ---- k.ch values the server rejects ---------------------------------------------------------
//
// ClientMessage.swift (KeyCharacterRules.isAcceptable) answers `bad_msg` for a `ch` in U+F700-F8FF,
// U+2028/2029, U+FFF9-FFFB, U+FFFD and the non-characters; three `bad_msg` in ten seconds close
// the socket with 1008. singleScalarLower() only filters C0/C1 controls and surrogates. On a Mac
// keyboard Option+Shift+K is U+F8FF (the Apple logo), so Cmd+Option+Shift+K is sent as a `k` pair
// (down and up at once, because Command is held) with ch U+F8FF: two strikes per press, and the
// second press drops the connection.
const SERVER_REJECTS = [0xf700, 0xf8ff, 0x2028, 0x2029, 0xfff9, 0xfffb, 0xfffd, 0xfdd0, 0xfdef, 0xfffe, 0xffff, 0x1fffe, 0x10ffff];

test('k.ch: a character the server answers with bad_msg is never offered as ch', () => {
  for (const cp of SERVER_REJECTS) {
    const s = String.fromCodePoint(cp);
    assert.equal(singleScalarLower(s), undefined, `U+${cp.toString(16).toUpperCase()} would be sent as ch`);
  }
});

test('k.ch: Cmd+Option+Shift+K on a Mac keyboard goes by key code, without the private-use character', () => {
  const d = classifyKeydown(
    { code: 'KeyK', key: '', keyCode: 75, isComposing: false, repeat: false, shiftKey: true, ctrlKey: false, altKey: true, metaKey: true, altGraph: false },
    { isMac: true, caps: {}, pasteMode: 'local' });
  assert.equal(d.action, 'send');
  assert.equal(d.vk, 40);
  assert.equal(d.ch, undefined, 'the server rejects ch U+F8FF with bad_msg (two strikes per press)');
});
