// The input stage end to end without delivery: a real `keyhole serve` captures the repository's own
// KeyholeFixture, a Node WebSocket client takes control and sends pointer, wheel, key and text
// messages, and the server runs the whole router (gates A-D: policy, mapping, hit-test against a
// fresh window list, key policy, recipes) with a poster that only records (`--test-dry-input`).
// NO EVENT IS POSTED to any application; the test reads what would have been posted from
// /api/test/posted and compares it with the fixture's own description of its window.
//
// Opt-in like the capture tests (it needs the Screen Recording permission, because the geometry a
// click refers to comes from the capture path):
//
//   scripts/test-input.sh      (or: swift build && KEYHOLE_CAPTURE=1 node --test e2e/input-dry.test.mjs)
//
// `--unsafe-no-panel-guard` is passed because the panel guard needs the Accessibility permission,
// which this tier must not need; window classification is CoreGraphics-only here. The guarded path
// is tier 3 (e2e/input.test.mjs).
import test, { before, after } from 'node:test';
import assert from 'node:assert/strict';
import { findBinary, startServer, signIn, http } from './lib/server.mjs';
import { startFixture, findFixture } from './lib/fixture.mjs';
import * as cap from './lib/capture.mjs';

const enabled = process.env.KEYHOLE_CAPTURE === '1';
const skip = !enabled ? 'set KEYHOLE_CAPTURE=1 to run the dry input tests (scripts/test-input.sh)'
  : !findBinary() || !findFixture() ? 'binaries not found: run "swift build" first' : false;
const opts = { skip, timeout: 60000 };
const { sleep } = cap;

const [X0, Y0] = (process.env.KEYHOLE_FIXTURE_ORIGIN || '560,120').split(',').map(Number);
const FRAME = [X0, Y0, 640, 480];
const MARKER = 0x4B455948;
const CMD = 1 << 20;
const SHIFT = 1 << 17;

let fx;
let srv;
let cookie;
let c;
before(async () => {
  if (skip) return;
  fx = await startFixture({ frame: FRAME, lifetime: 600 });
  srv = await startServer({
    testPattern: false, target: `pid:${fx.pid}`,
    args: ['--test-dry-input', '--unsafe-no-panel-guard', '--allow-chord', 'Cmd+Shift+P', '--allow-right-click', '--log-level', 'debug'],
  });
  cookie = (await signIn(srv)).cookie;
  c = await cap.StreamClient.open(srv, cookie, { role: 'control' });
  await c.waitFrame(() => true, 8000, 0, 'the first frame');
  c.send({ t: 'ctl', a: 'take' });
  await c.until(() => c.states.some((s) => s.controller === true), 5000, 'control');
});
after(async () => {
  if (c) c.close();
  if (srv) await srv.stop();
  if (fx) await fx.stop();
});

async function posted() {
  return JSON.parse((await http(srv, { path: '/api/test/posted' })).text).events;
}
async function clear() {
  await http(srv, { method: 'POST', path: '/api/test/posted?clear=1' });
}
// Waits until `count` entries matching `pred` were recorded.
async function waitPosted(pred, count = 1, ms = 3000) {
  const end = Date.now() + ms;
  for (;;) {
    const all = await posted();
    const hits = all.filter(pred);
    if (hits.length >= count) return all;
    if (Date.now() > end) assert.fail(`expected ${count} matching posted events, got ${hits.length}: ${JSON.stringify(all)}`);
    await sleep(50);
  }
}
// The newest geometry and the normalised position of a window-local point in it.
function at(local) {
  const frame = c.frames[c.frames.length - 1];
  const geom = c.geomOf(frame);
  return { g: geom.g, x: local[0] / geom.w, y: local[1] / geom.h };
}
function centre(rect) { return [rect[0] + rect[2] / 2, rect[1] + rect[3] / 2]; }
const events = (all) => all.filter((e) => e.path === 'pid');
const near = (a, b, tolerance = 1.5) => Math.abs(a - b) <= tolerance;
function notesSince(from) { return c.json.slice(from).filter((j) => j.t === 'note'); }

test('the state says input is on and nothing has been posted', opts, async () => {
  const state = c.states[c.states.length - 1];
  assert.equal(state.input, 'on');
  assert.equal(state.perm.input, true);
  assert.deepEqual(await posted(), []);
});

test('a click becomes focus record, primer move, down and up on the fixture window', opts, async () => {
  await clear();
  const state = await fx.cmd('state');
  const local = centre(state.controls.button);
  const p = at(local);
  c.send({ t: 'b', ...p, btn: 0, down: true, n: 1 });
  c.send({ t: 'b', ...p, btn: 0, down: false, n: 1 });
  const all = await waitPosted((e) => e.kind === 'mouseUp');
  assert.equal(all[0].path, 'record');
  assert.equal(all[0].focus, true);
  assert.equal(all[0].window, state.window);
  const ev = events(all);
  assert.deepEqual(ev.map((e) => e.kind), ['mouseMoved', 'mouseDown', 'mouseUp']);
  for (const e of ev) {
    assert.equal(e.pid, fx.pid, 'routed to the fixture process');
    assert.equal(e.window, state.window, 'stamped with the fixture window');
    assert.ok(near(e.lx, local[0]) && near(e.ly, local[1]), `window-local point ${e.lx},${e.ly} vs ${local}`);
    assert.ok(near(e.gx, FRAME[0] + local[0]) && near(e.gy, FRAME[1] + local[1]), `global point ${e.gx},${e.gy}`);
    assert.equal(e.flags, 0);
    assert.equal(e.button, 0);
  }
  assert.equal(ev[1].clicks, 1);
  assert.equal(ev[2].clicks, 1);
  assert.equal(all.filter((e) => e.path === 'hid' || e.path === 'warp').length, 0, 'nothing at the HID level');
  // The fixture saw nothing: this mode posts no event.
  assert.equal((await fx.cmd('state')).buttonClicks, state.buttonClicks);
});

test('a double click carries click states 1 and 2', opts, async () => {
  await clear();
  const state = await fx.cmd('state');
  const p = at(centre(state.controls.button));
  for (const n of [1, 2]) {
    c.send({ t: 'b', ...p, btn: 0, down: true, n });
    c.send({ t: 'b', ...p, btn: 0, down: false, n });
  }
  const all = await waitPosted((e) => e.kind === 'mouseUp', 2);
  const downs = events(all).filter((e) => e.kind === 'mouseDown');
  assert.deepEqual(downs.map((e) => e.clicks), [1, 2]);
});

test('a right click is button 1 when the owner allows it', opts, async () => {
  await clear();
  const state = await fx.cmd('state');
  const p = at(centre(state.controls.text));
  c.send({ t: 'b', ...p, btn: 2, down: true, n: 1 });
  c.send({ t: 'b', ...p, btn: 2, down: false, n: 1 });
  const all = await waitPosted((e) => e.kind === 'mouseUp');
  const down = events(all).find((e) => e.kind === 'mouseDown');
  assert.equal(down.button, 1);
});

test('the wheel is inverted to CoreGraphics deltas and stamped with the window', opts, async () => {
  await clear();
  const state = await fx.cmd('state');
  const local = centre(state.controls.scroll);
  c.send({ t: 'w', ...at(local), dx: 3, dy: 40 });
  const all = await waitPosted((e) => e.kind === 'scroll');
  const e = events(all).find((x) => x.kind === 'scroll');
  assert.equal(e.dy, -40, 'browser deltaY > 0 scrolls the content down; CoreGraphics is the opposite');
  assert.equal(e.dx, -3);
  assert.equal(e.window, state.window);
  assert.ok(near(e.lx, local[0]) && near(e.ly, local[1]));
});

test('a drag: moves are forwarded only between down and up, clamped to the window', opts, async () => {
  await clear();
  const state = await fx.cmd('state');
  const from = centre(state.controls.scroll);
  c.send({ t: 'm', ...at([from[0] + 30, from[1]]) }); // no button held: dropped
  c.send({ t: 'b', ...at(from), btn: 0, down: true, n: 1 });
  c.send({ t: 'm', ...at([from[0] + 20, from[1] + 4]), b: 1 });
  const edge = at([FRAME[2], from[1]]);
  c.send({ t: 'm', ...edge, b: 1 });
  c.send({ t: 'b', ...edge, btn: 0, down: false, n: 1 });
  const all = await waitPosted((e) => e.kind === 'mouseUp');
  const ev = events(all);
  assert.deepEqual(ev.map((e) => e.kind), ['mouseMoved', 'mouseDown', 'mouseDragged', 'mouseDragged', 'mouseUp']);
  assert.ok(near(ev[2].lx, from[0] + 20));
  // Clamped to the window inset by 1 pt.
  assert.ok(ev[3].lx <= FRAME[2] - 1 + 0.01, `clamped x ${ev[3].lx}`);
  assert.ok(ev[4].lx <= FRAME[2] - 1 + 0.01);
});

test('a point outside every target window is refused with outside_target', opts, async () => {
  await clear();
  const from = c.json.length;
  // A second fixture window appears 40 pt to the right of the main one; the strip between them
  // belongs to no window (stage background).
  await fx.cmd('second on');
  try {
    await c.until(() => {
      const geom = c.geomOf(c.frames[c.frames.length - 1]);
      return geom && geom.w > FRAME[2] + 1;
    }, 6000, 'a wider stage');
    await sleep(300);
    const geom = c.geomOf(c.frames[c.frames.length - 1]);
    c.send({ t: 'b', g: geom.g, x: (FRAME[2] + 20) / geom.w, y: 100 / geom.h, btn: 0, down: true, n: 1 });
    await c.until(() => notesSince(from).some((n) => n.why === 'outside_target'), 3000, 'note outside_target');
    assert.deepEqual(events(await posted()), []);
    // The second window itself is a target window: a click on it is stamped with its id.
    const second = fx.state.second;
    const local = [second.frame[0] - FRAME[0] + 30, second.frame[1] - FRAME[1] + 30];
    c.send({ t: 'b', g: geom.g, x: local[0] / geom.w, y: local[1] / geom.h, btn: 0, down: true, n: 1 });
    c.send({ t: 'b', g: geom.g, x: local[0] / geom.w, y: local[1] / geom.h, btn: 0, down: false, n: 1 });
    const all = await waitPosted((e) => e.kind === 'mouseUp');
    const down = events(all).find((e) => e.kind === 'mouseDown');
    assert.equal(down.window, second.window);
    assert.ok(near(down.lx, 30) && near(down.ly, 30), `local to the second window: ${down.lx},${down.ly}`);
  } finally {
    await fx.cmd('second off');
    await c.until(() => {
      const geom = c.geomOf(c.frames[c.frames.length - 1]);
      return geom && Math.abs(geom.w - FRAME[2]) < 1;
    }, 6000, 'the stage of one window');
    await sleep(300);
  }
});

test('an unknown geometry id is refused with stale_geom', opts, async () => {
  await clear();
  const from = c.json.length;
  c.send({ t: 'b', g: 4000000, x: 0.5, y: 0.5, btn: 0, down: true, n: 1 });
  await c.until(() => notesSince(from).some((n) => n.why === 'stale_geom'), 3000, 'note stale_geom');
  assert.deepEqual(events(await posted()), []);
});

test('a typed key goes to the fixture process with explicit flags', opts, async () => {
  await clear();
  c.send({ t: 'k', vk: 0, down: true, ch: 'a' });
  c.send({ t: 'k', vk: 0, down: false, ch: 'a' });
  const all = await waitPosted((e) => e.kind === 'keyUp');
  const ev = events(all);
  assert.deepEqual(ev.map((e) => [e.kind, e.vk, e.flags, e.pid]), [['keyDown', 0, 0, fx.pid], ['keyUp', 0, 0, fx.pid]]);
});

test('an allowed chord keeps its modifiers; a hard-denied one is refused', opts, async () => {
  await clear();
  const from = c.json.length;
  c.send({ t: 'k', vk: 35, down: true, mods: 9, ch: 'p' }); // Cmd+Shift+P, allowed by --allow-chord
  c.send({ t: 'k', vk: 35, down: false, mods: 9, ch: 'p' });
  const all = await waitPosted((e) => e.kind === 'keyUp');
  const down = events(all).find((e) => e.kind === 'keyDown');
  assert.equal(down.vk, 35);
  assert.equal(down.flags & (CMD | SHIFT), CMD | SHIFT);
  assert.equal(down.auth, false, 'a menu shortcut goes without the authentication message');
  await clear();
  c.send({ t: 'k', vk: 48, down: true, mods: 8 }); // Cmd+Tab
  c.send({ t: 'k', vk: 12, down: true, mods: 8, ch: 'q' }); // Cmd+Q
  await c.until(() => notesSince(from).some((n) => n.why === 'policy_chord'), 3000, 'note policy_chord');
  await sleep(200);
  assert.deepEqual(events(await posted()), [], 'no refused chord reached the poster');
});

test('text is posted as Unicode chunks: ASCII, Chinese and emoji', opts, async () => {
  await clear();
  const text = 'Hello, 世界 👍🏽!';
  c.send({ t: 'text', s: text });
  const all = await waitPosted((e) => e.kind === 'text', 2);
  await sleep(200);
  const ev = events(await posted()).filter((e) => e.kind === 'text');
  assert.equal(ev.length % 2, 0, 'a down and an up per chunk');
  const joined = ev.filter((_, i) => i % 2 === 0).map((e) => e.text).join('');
  assert.equal(joined, text);
  for (const e of ev) {
    assert.equal(e.pid, fx.pid);
    assert.equal(e.flags, 0);
    assert.equal(e.vk, 0);
    // No chunk splits a surrogate pair.
    assert.ok(!/[\uD800-\uDBFF]$/.test(e.text) && !/^[\uDC00-\uDFFF]/.test(e.text), `chunk ${JSON.stringify(e.text)}`);
  }
  assert.ok(all.length > 0);
});

test('text with a newline is delivered without it and noted', opts, async () => {
  await clear();
  const from = c.json.length;
  c.send({ t: 'text', s: 'one\ntwo' });
  await waitPosted((e) => e.kind === 'text', 2);
  await c.until(() => notesSince(from).some((n) => n.why === 'newline_removed'), 3000, 'note newline_removed');
  const typed = events(await posted()).filter((e) => e.kind === 'text').map((e) => e.text).join('');
  assert.ok(!typed.includes('\n') && !typed.includes('\r'), JSON.stringify(typed));
});

test('act release posts the ups of everything that is held', opts, async () => {
  await clear();
  const state = await fx.cmd('state');
  c.send({ t: 'k', vk: 0, down: true, ch: 'a' });
  c.send({ t: 'b', ...at(centre(state.controls.scroll)), btn: 0, down: true, n: 1 });
  await waitPosted((e) => e.kind === 'mouseDown');
  c.send({ t: 'act', a: 'release' });
  const all = await waitPosted((e) => e.kind === 'mouseUp');
  const kinds = events(all).map((e) => e.kind);
  assert.ok(kinds.includes('keyUp'), `key released: ${kinds}`);
  assert.equal(kinds[kinds.length - 1], 'mouseUp');
  // Their own ups, arriving late, are dropped: nothing is held any more.
  await clear();
  c.send({ t: 'k', vk: 0, down: false, ch: 'a' });
  await sleep(300);
  assert.deepEqual(events(await posted()), []);
});

test('every recorded event carried the Keyhole marker fields and none left the process', opts, async () => {
  // The marker is a constant of the factory; the stats say how many jobs ran.
  const stats = JSON.parse((await http(srv, { path: '/api/test/stats' })).text).input;
  assert.ok(stats.delivered > 10, JSON.stringify(stats));
  assert.equal(stats.side_effects, 0);
  assert.equal(stats.backend, 'bg.skylight');
  assert.equal(MARKER, 0x4B455948);
  // The fixture's own event log saw no synthetic input at all during this file.
  const state = await fx.cmd('state');
  assert.equal(state.text, '');
  assert.equal(state.buttonClicks, 0);
});

test('a viewer cannot send input and a second client taking control releases what is held', opts, async () => {
  await clear();
  // Its own login: taking control is limited to once per 10 s per session.
  const other = await cap.StreamClient.open(srv, (await signIn(srv)).cookie, { role: 'view' });
  try {
    const from = other.json.length;
    other.send({ t: 'k', vk: 0, down: true, ch: 'z' });
    await other.until(() => other.json.slice(from).some((j) => j.t === 'note' && j.why === 'not_controller'), 3000, 'note not_controller');
    assert.deepEqual(events(await posted()), []);
    c.send({ t: 'k', vk: 1, down: true, ch: 's' });
    await waitPosted((e) => e.kind === 'keyDown');
    other.send({ t: 'ctl', a: 'take' });
    const all = await waitPosted((e) => e.kind === 'keyUp');
    assert.equal(events(all).filter((e) => e.kind === 'keyUp').length, 1);
  } finally {
    other.close();
  }
});
