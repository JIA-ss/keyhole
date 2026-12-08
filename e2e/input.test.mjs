// Tier 3 (docs/design.md section 16): real input delivery, end to end, from a Node WebSocket client
// through `keyhole serve` into the repository's own KeyholeFixture application.
//
//   scripts/test-input.sh        (or: swift build && KEYHOLE_INPUT=1 node e2e/input.test.mjs)
//
// SAFETY. The only process any event is sent to is the KeyholeFixture this file starts: the server
// is started with `--target pid:<fixture pid>`, every event is pid-routed to it, and takeover (the
// only mode that uses the real pointer) is not enabled. Nothing is typed into, clicked in or
// captured from any other application. The server listens on 127.0.0.1 on a random port.
//
// Needs the Accessibility and event-posting permissions (and Screen Recording). Without them, and
// with KEYHOLE_INPUT=1, this file prints "SKIPPED: Accessibility not granted" and exits with 77;
// without KEYHOLE_INPUT=1 every test is skipped. NOT RUN on the development host of this stage
// (no Accessibility grant there): everything below the gate is unverified.
import test, { before, after } from 'node:test';
import assert from 'node:assert/strict';
import { mkdirSync, readFileSync } from 'node:fs';
import path from 'node:path';
import { startServer, signIn, http, repoRoot, copyBinary } from './lib/server.mjs';
import { startFixture } from './lib/fixture.mjs';
import { execFileSync } from 'node:child_process';
import { inputGate, fixtureEvents, systemFrontPid } from './lib/inputgate.mjs';
import * as cap from './lib/capture.mjs';

const skip = await inputGate();
const opts = { skip, timeout: 60000 };
const { sleep } = cap;

const [X0, Y0] = (process.env.KEYHOLE_FIXTURE_ORIGIN || '560,120').split(',').map(Number);
const FRAME = [X0, Y0, 640, 480];
const artifacts = path.join(repoRoot, 'e2e', 'artifacts');
const logFile = path.join(artifacts, 'fixture-events-input.jsonl');

let fx;
let srv;
let copy;
let c;
before(async () => {
  if (skip) return;
  mkdirSync(artifacts, { recursive: true });
  fx = await startFixture({ frame: FRAME, lifetime: 600, log: logFile });
  copy = copyBinary();
  srv = await startServer({
    testPattern: false, target: `pid:${fx.pid}`, bin: copy.bin,
    args: ['--test-deliver-input', '--allow-chord', 'Cmd+Shift+P', '--allow-right-click', '--log-level', 'debug'],
  });
  const cookie = (await signIn(srv)).cookie;
  c = await cap.StreamClient.open(srv, cookie, { role: 'control' });
  await c.waitFrame(() => true, 8000, 0, 'the first frame');
  c.send({ t: 'ctl', a: 'take' });
  await c.until(() => c.states.some((s) => s.controller === true), 5000, 'control');
});
after(async () => {
  if (c) c.close();
  if (srv) await srv.stop();
  if (fx) await fx.stop();
  if (copy) copy.remove();
});

const logged = (type) => fixtureEvents(readFileSync, logFile, type);
function at(local) {
  const geom = c.geomOf(c.frames[c.frames.length - 1]);
  return { g: geom.g, x: local[0] / geom.w, y: local[1] / geom.h };
}
const centre = (rect) => [rect[0] + rect[2] / 2, rect[1] + rect[3] / 2];
function notesSince(from) { return c.json.slice(from).filter((j) => j.t === 'note'); }
async function until(probe, what, ms = 3000) {
  const end = Date.now() + ms;
  for (;;) {
    const value = await probe();
    if (value) return value;
    if (Date.now() > end) assert.fail(`timed out waiting for ${what}; notes ${JSON.stringify(notesSince(0).slice(-5))}`);
    await sleep(50);
  }
}
async function click(local, { n = 1, btn = 0 } = {}) {
  const p = at(local);
  for (let i = 1; i <= n; i++) {
    c.send({ t: 'b', ...p, btn, down: true, n: i });
    c.send({ t: 'b', ...p, btn, down: false, n: i });
    await sleep(60);
  }
}
async function typeKey(vk, ch, mods = 0) {
  c.send({ t: 'k', vk, down: true, mods, ...(ch ? { ch } : {}) });
  c.send({ t: 'k', vk, down: false, mods, ...(ch ? { ch } : {}) });
}
async function inputStats() {
  return JSON.parse((await http(srv, { path: '/api/test/stats' })).text).input;
}

test('the server reports input on, in background mode', opts, async () => {
  const state = c.states[c.states.length - 1];
  assert.equal(state.input, 'on');
  assert.equal(state.perm.input, true);
  assert.equal(state.mode, 'background');
});

test('a click reaches the button without activating the fixture', opts, async () => {
  const before = await fx.cmd('state');
  await click(centre(before.controls.button));
  await until(async () => (await fx.cmd('state')).buttonClicks === before.buttonClicks + 1, 'the button click');
  const after = await fx.cmd('state');
  assert.notEqual(systemFrontPid(execFileSync), after.pid, 'the fixture did not become the system front application');
});

test('a double click arrives with click count 2', opts, async () => {
  const state = await fx.cmd('state');
  const before = logged('leftMouseDown').filter((e) => e.clicks === 2).length;
  await click(centre(state.controls.scroll), { n: 2 });
  await until(() => logged('leftMouseDown').filter((e) => e.clicks === 2).length > before, 'a mouse down with clicks = 2');
});

test('a right click arrives as rightMouseDown', opts, async () => {
  const state = await fx.cmd('state');
  const before = logged('rightMouseDown').length;
  await click(centre(state.controls.scroll), { btn: 2 });
  await until(() => logged('rightMouseDown').length > before, 'a right mouse down');
  // Close the context menu, if one opened, without touching anything else.
  await typeKey(53, null);
  await sleep(200);
});

test('the wheel scrolls the scroll view in the browser direction', opts, async () => {
  const state = await fx.cmd('state');
  const before = logged('scrollWheel').length;
  const p = at(centre(state.controls.scroll));
  for (let i = 0; i < 5; i++) c.send({ t: 'w', ...p, dx: 0, dy: 30 });
  await until(() => logged('scrollWheel').length > before, 'a scroll event');
  const after = await fx.cmd('state');
  assert.ok(after.scrollOffset >= state.scrollOffset, `positive deltaY scrolls the content down: ${state.scrollOffset} -> ${after.scrollOffset}`);
});

test('typed keys reach the focused text field', opts, async () => {
  await fx.cmd('clear');
  await fx.cmd('focus text');
  await typeKey(0, 'a');
  await typeKey(11, 'b');
  await until(async () => (await fx.cmd('state')).text === 'ab', 'the text "ab"');
});

test('an allowed chord reaches the menu; a denied chord does not', opts, async () => {
  const before = logged('menuItem').length;
  await typeKey(35, 'p', 9); // Cmd+Shift+P -> the fixture's "Ping" menu item
  await until(() => logged('menuItem').length > before, 'the Ping menu item');
  const from = c.json.length;
  const keys = logged('keyDown').length;
  await typeKey(12, 'q', 8); // Cmd+Q: hard-denied
  await c.until(() => notesSince(from).some((n) => n.why === 'policy_chord'), 3000, 'note policy_chord');
  await sleep(300);
  assert.equal(logged('keyDown').length, keys, 'no key reached the fixture');
  assert.ok((await fx.cmd('state')).pid === fx.pid, 'the fixture is still running');
});

for (const [name, sample] of [['ASCII', 'Hello, Keyhole'], ['Chinese', '你好，世界'], ['emoji', '👍🏽🎉 ok']]) {
  test(`text injection: ${name}`, opts, async () => {
    await fx.cmd('clear');
    await fx.cmd('focus text');
    c.send({ t: 'text', s: sample });
    await until(async () => (await fx.cmd('state')).text === sample, `the text ${JSON.stringify(sample)}`, 5000);
  });
}

test('an open panel takes no pointer input and only Escape', opts, async () => {
  await fx.cmd('clear');
  const state = await fx.cmd('openpanel');
  try {
    await until(async () => (await fx.cmd('state')).panel !== null, 'the open panel', 5000);
    await sleep(800);
    const panel = (await fx.cmd('state')).panel;
    const from = c.json.length;
    const downs = logged('leftMouseDown').length;
    // A point inside the panel window, in stage coordinates of the newest geometry.
    const geom = c.geomOf(c.frames[c.frames.length - 1]);
    const stageX = Math.min(FRAME[0], panel.frame[0]);
    const stageY = Math.min(FRAME[1], panel.frame[1]);
    const px = panel.frame[0] + panel.frame[2] / 2 - stageX;
    const py = panel.frame[1] + panel.frame[3] / 2 - stageY;
    c.send({ t: 'b', g: geom.g, x: Math.min(1, px / geom.w), y: Math.min(1, py / geom.h), btn: 0, down: true, n: 1 });
    c.send({ t: 'b', g: geom.g, x: Math.min(1, px / geom.w), y: Math.min(1, py / geom.h), btn: 0, down: false, n: 1 });
    await typeKey(0, 'a');
    c.send({ t: 'text', s: '/etc' });
    await c.until(() => notesSince(from).some((n) => ['blocked_window', 'stale_geom', 'outside_target'].includes(n.why)), 4000, 'a refusal');
    await sleep(400);
    assert.equal(logged('leftMouseDown').length, downs, 'no click reached the fixture while the panel was open');
    assert.ok(notesSince(from).some((n) => n.why === 'blocked_window'), `blocked_window among ${JSON.stringify(notesSince(from))}`);
    assert.equal(state.text, '');
    assert.equal((await fx.cmd('state')).text, '', 'nothing was typed');
  } finally {
    await fx.cmd('closepanel');
    // The panel guard keeps the window blocked until the sheet has really gone.
    await until(async () => (await fx.cmd('state')).panel === null, 'the panel to close', 5000);
    await sleep(2000);
  }
});

test('the background path moved neither the real cursor nor the front application', opts, async () => {
  const stats = await inputStats();
  assert.ok(stats.delivered > 0, JSON.stringify(stats));
  assert.equal(stats.side_effects, 0, 'the side-effect monitor saw no cursor move and no front-process change');
  assert.notEqual(systemFrontPid(execFileSync), (await fx.cmd('state')).pid, 'the system front application is not the fixture');
});

test('act release leaves nothing held', opts, async () => {
  await fx.cmd('clear');
  await fx.cmd('focus text');
  const ups = logged('keyUp').length;
  const downs = logged('keyDown').length;
  c.send({ t: 'k', vk: 0, down: true, ch: 'a' });
  await until(() => logged('keyDown').length > downs, 'the key down');
  c.send({ t: 'act', a: 'release' });
  await until(() => logged('keyUp').length > ups, 'the key up posted by the release');
});
