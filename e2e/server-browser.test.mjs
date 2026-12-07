// The real page in headless Chrome against the real `keyhole` binary: sign in through the form,
// see the test pattern on the canvas, send input, sign out, session expiry. Opt-in, because it
// needs a browser:
//
//   swift build && KEYHOLE_BROWSER=1 node --test e2e/
//
// The server streams its built-in test pattern (`--test-pattern`) and records input in memory
// (`--test-hooks`): no screen is captured and nothing is sent to any application. Chrome runs
// headless with a throwaway profile on a random DevTools port. One screenshot of the page showing
// the test pattern is written to e2e/artifacts/ (git-ignored).
import test, { before, after } from 'node:test';
import assert from 'node:assert/strict';
import { mkdirSync, writeFileSync, statSync, rmSync } from 'node:fs';
import path from 'node:path';
import { launchChrome, findChrome } from './lib/cdp.mjs';
import { findBinary, startServer, http, advanceClock, repoRoot, PASSWORD } from './lib/server.mjs';

const enabled = process.env.KEYHOLE_BROWSER === '1';
const skip = !enabled ? 'set KEYHOLE_BROWSER=1 to run the browser tests'
  : !findChrome() ? 'no Chrome/Chromium found'
  : !findBinary() ? 'keyhole binary not found: run "swift build" first' : false;
const opts = { skip, timeout: 60000 };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// The test pattern (Sources/KeyholeHost/Encode/TestPatternSource.swift): 640 x 400, four quadrants
// of 320 x 192 and a 16 px strip at the bottom.
const PATTERN = { width: 640, height: 400 };
const QUADRANTS = [
  ['top left', 160, 96, [255, 0, 0]],
  ['top right', 480, 96, [0, 255, 0]],
  ['bottom left', 160, 288, [0, 0, 255]],
  ['bottom right', 480, 288, [255, 255, 255]],
];

let srv;
let chrome;
before(async () => {
  if (skip) return;
  srv = await startServer({ args: ['--idle-timeout-min', '1'] });
  chrome = await launchChrome();
});
after(async () => {
  if (chrome) await chrome.close();
  if (srv) await srv.stop();
});

// A page in a browser without cookies: every test signs in by itself.
async function newPage() {
  const page = await chrome.newPage();
  await page.send('Network.clearBrowserCookies');
  await page.send('Emulation.setDeviceMetricsOverride', { width: 1280, height: 900, deviceScaleFactor: 1, mobile: false });
  await page.send('Page.addScriptToEvaluateOnNewDocument', {
    source: `window.__csp = []; document.addEventListener('securitypolicyviolation', (e) => window.__csp.push(e.violatedDirective + ' ' + e.blockedURI));`,
  });
  return page;
}

// Types the password into the sign-in form and presses Enter, as a person would.
async function submitPassword(page, password) {
  await page.waitFor(`location.pathname === '/login' && !!document.querySelector('input[name=password]')`);
  await page.eval(`document.querySelector('input[name=password]').focus()`);
  await page.send('Input.insertText', { text: password });
  const loaded = new Promise((resolve) => page.on('Page.loadEventFired', resolve));
  await page.key('Enter', 'Enter', { text: '\r', windowsVirtualKeyCode: 13 });
  await Promise.race([loaded, sleep(10000)]);
}

async function signInThroughThePage(page) {
  await page.navigate(`${srv.origin}/`);
  await submitPassword(page, PASSWORD);
  await page.waitFor(`location.pathname === '/'`, { ms: 10000 });
  await page.waitFor(`!!(window.__keyhole && window.__keyhole.connected)`, { ms: 10000 });
}

const canvasPixel = (page, x, y) => page.eval(
  `Array.from(document.getElementById('screen').getContext('2d').getImageData(${x}, ${y}, 1, 1).data.slice(0, 3))`);

function assertNear(actual, expected, tolerance, what) {
  const ok = actual.every((v, i) => Math.abs(v - expected[i]) <= tolerance);
  assert.ok(ok, `${what}: got rgb(${actual}), expected about rgb(${expected})`);
}

test('an unauthenticated visit lands on the sign-in page; a wrong password says so', opts, async () => {
  const page = await newPage();
  try {
    await page.navigate(`${srv.origin}/`);
    assert.equal(await page.eval('location.pathname'), '/login');
    assert.equal(await page.eval(`document.body.className`), 'login');
    assert.equal(await page.eval(`document.scripts.length`), 0, 'the sign-in page runs no script');
    await submitPassword(page, 'this is not the password');
    await page.waitFor(`document.body.classList.contains('s-wrong')`);
    assert.equal(await page.eval('location.pathname'), '/login');
    assert.equal(await page.eval(`document.cookie`), '', 'no cookie is readable by script');
    assert.deepEqual(await page.eval('window.__csp'), []);
  } finally {
    await page.close();
  }
});

test('sign in through the page and the canvas shows the test pattern', opts, async () => {
  const page = await newPage();
  try {
    await signInThroughThePage(page);
    assert.equal(await page.eval(`document.cookie`), '', 'the session cookie is HttpOnly');
    await page.waitFor(`window.__keyhole.codec === 'jpeg' && window.__keyhole.stats.drawn >= 3`, { ms: 10000 });

    const size = await page.eval(`(() => { const c = document.getElementById('screen'); return { w: c.width, h: c.height }; })()`);
    assert.deepEqual(size, { w: PATTERN.width, h: PATTERN.height });
    for (const [name, x, y, rgb] of QUADRANTS) {
      assertNear(await canvasPixel(page, x, y), rgb, 16, name);
    }
    // The strip at the bottom is dark except for the yellow block, which moves from frame to frame.
    const strip = await page.eval(`(() => {
      const d = document.getElementById('screen').getContext('2d').getImageData(0, ${PATTERN.height - 8}, ${PATTERN.width}, 1).data;
      let yellow = 0, dark = 0;
      for (let i = 0; i < d.length; i += 4) {
        if (d[i] > 200 && d[i + 1] > 200 && d[i + 2] < 80) yellow++;
        else if (d[i] < 70 && d[i + 1] < 70 && d[i + 2] < 70) dark++;
      }
      return { yellow, dark };
    })()`);
    assert.ok(strip.yellow >= 24 && strip.yellow <= 40, `a 32 px block: ${strip.yellow}`);
    assert.ok(strip.dark >= 580, `the rest of the strip is dark: ${strip.dark}`);

    // The picture is live: frames keep arriving and are acknowledged.
    const drawn = await page.eval('window.__keyhole.stats.drawn');
    await page.waitFor(`window.__keyhole.stats.drawn >= ${drawn + 5}`, { ms: 10000 });

    // The canvas is laid out with the picture's aspect ratio.
    const rect = await page.eval(`(() => { const r = document.getElementById('screen').getBoundingClientRect(); return { w: r.width, h: r.height }; })()`);
    assert.ok(Math.abs(rect.w / rect.h - PATTERN.width / PATTERN.height) < 0.01, `aspect ratio ${rect.w}x${rect.h}`);

    const dir = path.join(repoRoot, 'e2e', 'artifacts');
    mkdirSync(dir, { recursive: true });
    const shot = await page.send('Page.captureScreenshot', { format: 'png' });
    const file = path.join(dir, 'test-pattern.png');
    writeFileSync(file, Buffer.from(shot.data, 'base64'));
    assert.ok(statSync(file).size > 2000);

    assert.deepEqual(await page.eval('window.__csp'), [], 'no CSP violation');
    assert.deepEqual(page.exceptions, [], 'no uncaught exception in the page');
  } finally {
    await page.close();
  }
});

test('a click, typed text and a key in the page reach the server as validated input', opts, async () => {
  const page = await newPage();
  try {
    await signInThroughThePage(page);
    await page.waitFor(`window.__keyhole.stats.drawn >= 2 && window.__keyhole.geomId === 1`, { ms: 10000 });
    await page.waitFor(`window.__keyhole.app.isController === true`, { ms: 5000 });
    await http(srv, { method: 'POST', path: '/api/test/input-log?clear=1', body: '' });

    const rect = await page.eval(`(() => { const r = document.getElementById('screen').getBoundingClientRect(); return { x: r.left, y: r.top, w: r.width, h: r.height }; })()`);
    const x = rect.x + rect.w * 0.25;
    const y = rect.y + rect.h * 0.75;
    await page.mouse('mouseMoved', x, y);
    await page.click(x, y);
    // A drag: moves are sent while a button is held (this server announces no hover support).
    const dx = rect.x + rect.w * 0.5;
    const dy = rect.y + rect.h * 0.5;
    await page.mouse('mousePressed', dx, dy, { button: 'left', buttons: 1, clickCount: 1 });
    await page.mouse('mouseMoved', dx + rect.w * 0.1, dy, { button: 'left', buttons: 1 });
    await page.mouse('mouseReleased', dx + rect.w * 0.1, dy, { button: 'left', buttons: 0, clickCount: 1 });
    // A printable key travels as text, a named key as a key event with the Mac virtual key code.
    await page.key('a', 'KeyA', { text: 'a', windowsVirtualKeyCode: 65 });
    await page.key('ArrowLeft', 'ArrowLeft', { windowsVirtualKeyCode: 37 });

    let events = [];
    for (let i = 0; i < 40; i++) {
      events = JSON.parse((await http(srv, { path: '/api/test/input-log' })).text).events;
      if (events.filter((e) => e.kind === 'key').length >= 2) break;
      await sleep(50);
    }
    const near = (e, nx, ny) => Math.abs(e.x - nx) < 0.01 && Math.abs(e.y - ny) < 0.01;
    const buttons = events.filter((e) => e.kind === 'button');
    assert.deepEqual(buttons.map((e) => [e.button, e.down]), [[0, true], [0, false], [0, true], [0, false]]);
    assert.ok(near(buttons[0], 0.25, 0.75) && near(buttons[1], 0.25, 0.75), `click at ${buttons[0].x}, ${buttons[0].y}`);
    assert.ok(near(buttons[2], 0.5, 0.5) && near(buttons[3], 0.6, 0.5), `drag from ${buttons[2].x} to ${buttons[3].x}`);
    for (const b of buttons) assert.equal(b.g, 1, 'the geometry the click was made against');
    const moves = events.filter((e) => e.kind === 'move');
    assert.ok(moves.length >= 1 && moves.every((e) => e.buttons === 1), 'moves only while dragging');
    assert.ok(near(moves[moves.length - 1], 0.6, 0.5));
    assert.deepEqual(events.filter((e) => e.kind === 'text').map((e) => e.s), ['a']);
    assert.deepEqual(events.filter((e) => e.kind === 'key').map((e) => [e.vk, e.down]), [[123, true], [123, false]]);
    assert.deepEqual(page.exceptions, []);
  } finally {
    await page.close();
  }
});

test('signing out through the page ends the session', opts, async () => {
  const page = await newPage();
  try {
    await signInThroughThePage(page);
    const loaded = new Promise((resolve) => page.on('Page.loadEventFired', resolve));
    await page.eval(`document.querySelector('form[action="/logout"] button').click()`);
    await Promise.race([loaded, sleep(10000)]);
    await page.waitFor(`location.pathname === '/login'`);
    await page.navigate(`${srv.origin}/`);
    assert.equal(await page.eval('location.pathname'), '/login', 'the cookie no longer opens the app');
  } finally {
    await page.close();
  }
});

test('when the session expires the page returns to the sign-in page', opts, async () => {
  const page = await newPage();
  try {
    await signInThroughThePage(page);
    // A hidden page sends no activity marks; one minute without any ends the session.
    await page.send('Emulation.setIdleOverride', { isUserActive: false, isScreenUnlocked: true }).catch(() => {});
    await advanceClock(srv, 70, () => sleep(50));
    await page.waitFor(`location.pathname === '/login'`, { ms: 15000 });
  } finally {
    await page.close();
  }
});

test('after a server restart the page finds its session gone and returns to the sign-in page', opts, async () => {
  // Sessions live in memory only: a restart signs everyone out.
  let own = await startServer();
  const page = await newPage();
  try {
    await page.navigate(`${own.origin}/`);
    await submitPassword(page, PASSWORD);
    await page.waitFor(`location.pathname === '/' && !!(window.__keyhole && window.__keyhole.connected)`, { ms: 10000 });
    const { port, stateDir } = own;
    const exit = await new Promise((resolve) => {
      own.exited.then(resolve);
      own.signal('SIGTERM');
    });
    assert.equal(exit.code, 0);
    await page.waitFor(`window.__keyhole.connected === false`, { ms: 5000 });
    assert.equal(await page.eval('location.pathname'), '/', 'the page waits while the server is away');
    own = await startServer({ stateDir, port, password: null });
    await page.waitFor(`location.pathname === '/login'`, { ms: 20000 });
  } finally {
    await page.close();
    const dir = own.stateDir;
    await own.stop();
    rmSync(dir, { recursive: true, force: true });
  }
});
