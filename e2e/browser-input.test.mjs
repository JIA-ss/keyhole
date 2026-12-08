// Tier 3 (docs/design.md section 16), through a real browser: the page of `keyhole serve` in
// headless Chrome, driven by CDP input events (mouse, wheel, keyboard, IME-style text commit), and
// the result checked in the repository's own KeyholeFixture application.
//
//   scripts/test-input.sh        (or: swift build && KEYHOLE_INPUT=1 node e2e/browser-input.test.mjs)
//
// SAFETY. Chrome is headless and receives only CDP events on its own page; the server's only
// target is the KeyholeFixture this file starts (`--target pid:<fixture pid>`), every delivered
// event is pid-routed to that process, and takeover is not enabled. The server listens on
// 127.0.0.1 on a random port.
//
// Needs the Accessibility and event-posting permissions (and Screen Recording). Without them, and
// with KEYHOLE_INPUT=1, this file prints "SKIPPED: Accessibility not granted" and exits with 77;
// without KEYHOLE_INPUT=1 every test is skipped. NOT RUN on the development host of this stage
// (no Accessibility grant there): everything below the gate is unverified.
import test, { before, after } from 'node:test';
import assert from 'node:assert/strict';
import { mkdirSync, readFileSync } from 'node:fs';
import path from 'node:path';
import { launchChrome, findChrome } from './lib/cdp.mjs';
import { startServer, http, repoRoot, copyBinary, PASSWORD } from './lib/server.mjs';
import { startFixture } from './lib/fixture.mjs';
import { execFileSync } from 'node:child_process';
import { inputGate, fixtureEvents, systemFrontPid } from './lib/inputgate.mjs';
import { sleep } from './lib/capture.mjs';

const skip = await inputGate({ needsChrome: true, findChrome });
const opts = { skip, timeout: 90000 };

const [X0, Y0] = (process.env.KEYHOLE_FIXTURE_ORIGIN || '560,120').split(',').map(Number);
const FRAME = [X0, Y0, 640, 480];
const artifacts = path.join(repoRoot, 'e2e', 'artifacts');
const logFile = path.join(artifacts, 'fixture-events-browser-input.jsonl');

let fx;
let srv;
let copy;
let chrome;
let page;
before(async () => {
  if (skip) return;
  mkdirSync(artifacts, { recursive: true });
  fx = await startFixture({ frame: FRAME, lifetime: 600, log: logFile });
  copy = copyBinary();
  srv = await startServer({
    testPattern: false, target: `pid:${fx.pid}`, bin: copy.bin,
    args: ['--test-deliver-input', '--allow-chord', 'Cmd+Shift+P', '--log-level', 'debug'],
  });
  chrome = await launchChrome();
  page = await chrome.newPage();
  await page.send('Network.clearBrowserCookies');
  await page.send('Emulation.setDeviceMetricsOverride', { width: 1400, height: 1100, deviceScaleFactor: 1, mobile: false });
  await page.navigate(`${srv.origin}/`);
  await page.waitFor(`location.pathname === '/login' && !!document.querySelector('input[name=password]')`);
  await page.eval(`document.querySelector('input[name=password]').focus()`);
  await page.send('Input.insertText', { text: PASSWORD });
  const loaded = new Promise((resolve) => page.on('Page.loadEventFired', resolve));
  await page.key('Enter', 'Enter', { text: '\r', windowsVirtualKeyCode: 13 });
  await Promise.race([loaded, sleep(10000)]);
  await page.waitFor(`location.pathname === '/'`, { ms: 10000 });
  await page.waitFor(`!!(window.__keyhole && window.__keyhole.connected)`, { ms: 10000 });
  await page.waitFor(`window.__keyhole.stats.drawn > 0`, { ms: 12000 });
  // The first control client is the controller.
  await page.waitFor(`window.__keyhole.app.isController === true`, { ms: 5000 });
});
after(async () => {
  if (chrome) await chrome.close();
  if (srv) await srv.stop();
  if (fx) await fx.stop();
  if (copy) copy.remove();
});

const logged = (type) => fixtureEvents(readFileSync, logFile, type);
async function until(probe, what, ms = 4000) {
  const end = Date.now() + ms;
  for (;;) {
    const value = await probe();
    if (value) return value;
    if (Date.now() > end) {
      const sent = await page.eval(`JSON.stringify(window.__keyhole.sent || null)`);
      assert.fail(`timed out waiting for ${what}; page sent ${sent}`);
    }
    await sleep(50);
  }
}
// Page coordinates of a point given in points from the fixture window's top-left corner (one
// window, so the stage is the window).
async function onPage(local) {
  const r = await page.eval(`(() => { const b = document.getElementById('screen').getBoundingClientRect(); return [b.left, b.top, b.width, b.height]; })()`);
  return [r[0] + (local[0] / FRAME[2]) * r[2], r[1] + (local[1] / FRAME[3]) * r[3]];
}
const centre = (rect) => [rect[0] + rect[2] / 2, rect[1] + rect[3] / 2];

test('a click on the canvas presses the fixture button', opts, async () => {
  const before = await fx.cmd('state');
  const [x, y] = await onPage(centre(before.controls.button));
  await page.click(x, y);
  await until(async () => (await fx.cmd('state')).buttonClicks === before.buttonClicks + 1, 'the button click');
  assert.notEqual(systemFrontPid(execFileSync), (await fx.cmd('state')).pid, 'the fixture did not become the system front application');
});

test('a double click on the canvas arrives with click count 2', opts, async () => {
  const state = await fx.cmd('state');
  const before = logged('leftMouseDown').filter((e) => e.clicks === 2).length;
  const [x, y] = await onPage(centre(state.controls.scroll));
  for (const clickCount of [1, 2]) {
    await page.mouse('mousePressed', x, y, { button: 'left', buttons: 1, clickCount });
    await page.mouse('mouseReleased', x, y, { button: 'left', buttons: 0, clickCount });
  }
  await until(() => logged('leftMouseDown').filter((e) => e.clicks === 2).length > before, 'a mouse down with clicks = 2');
});

test('the wheel over the canvas scrolls the fixture', opts, async () => {
  const state = await fx.cmd('state');
  const before = logged('scrollWheel').length;
  const [x, y] = await onPage(centre(state.controls.scroll));
  for (let i = 0; i < 4; i++) {
    await page.wheel(x, y, 0, 40);
    await sleep(30);
  }
  await until(() => logged('scrollWheel').length > before, 'a scroll event');
});

test('keys typed in the page reach the focused text field', opts, async () => {
  await fx.cmd('clear');
  await fx.cmd('focus text');
  const [x, y] = await onPage([320, 200]);
  await page.mouse('mouseMoved', x, y);
  await page.eval(`document.getElementById('ime').focus()`);
  await page.key('k', 'KeyK', { text: 'k', windowsVirtualKeyCode: 75 });
  await page.key('h', 'KeyH', { text: 'h', windowsVirtualKeyCode: 72 });
  await until(async () => (await fx.cmd('state')).text === 'kh', 'the text "kh"');
});

test('committed text (Chinese and emoji) is injected exactly once', opts, async () => {
  await fx.cmd('clear');
  await fx.cmd('focus text');
  await page.eval(`document.getElementById('ime').focus()`);
  const sample = '你好，世界 👍🏽';
  await page.send('Input.insertText', { text: sample });
  await until(async () => (await fx.cmd('state')).text === sample, `the text ${JSON.stringify(sample)}`, 6000);
  await sleep(500);
  assert.equal((await fx.cmd('state')).text, sample, 'not doubled by a late event');
});

test('the background path caused no side effect on the Mac', opts, async () => {
  const stats = JSON.parse((await http(srv, { path: '/api/test/stats' })).text).input;
  assert.ok(stats.delivered > 0, JSON.stringify(stats));
  assert.equal(stats.side_effects, 0);
  assert.notEqual(systemFrontPid(execFileSync), (await fx.cmd('state')).pid, 'the system front application is not the fixture');
});
