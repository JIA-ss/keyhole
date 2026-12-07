// Tier 2 (docs/design.md section 16): the real capture path seen through the real page in
// headless Chrome. KeyholeFixture is captured by `keyhole`, the page signs in through the form and
// shows the stream on its canvas; the tests read canvas pixels and compare them with the colours
// the fixture says it draws. Opt-in, because it needs the Screen Recording permission, a browser
// and puts the fixture's window on the screen:
//
//   scripts/test-capture.sh        (or: swift build && KEYHOLE_CAPTURE=1 KEYHOLE_BROWSER=1 node --test e2e/browser.test.mjs)
//
// What is captured: only the fixture (`--target pid:<fixture pid>`). The server listens on
// 127.0.0.1 and posts no event anywhere; the page sends no input. Chrome runs headless with a
// throwaway profile; `keyhole.test` is mapped to 127.0.0.1 inside that browser only, to load the
// page in a context that is not secure. Evidence (page screenshots showing the fixture, and
// measurements) goes to e2e/artifacts/, which is git-ignored.
import test, { before, after } from 'node:test';
import assert from 'node:assert/strict';
import { mkdirSync, writeFileSync, statSync } from 'node:fs';
import path from 'node:path';
import { launchChrome, findChrome } from './lib/cdp.mjs';
import { findBinary, startServer, http, repoRoot, freePort, copyBinary, PASSWORD } from './lib/server.mjs';
import { startFixture, findFixture } from './lib/fixture.mjs';
import * as cap from './lib/capture.mjs';

const enabled = process.env.KEYHOLE_CAPTURE === '1' && process.env.KEYHOLE_BROWSER === '1';
const skip = !enabled ? 'set KEYHOLE_CAPTURE=1 and KEYHOLE_BROWSER=1 to run the capture tests in a browser (scripts/test-capture.sh)'
  : !findChrome() ? 'no Chrome/Chromium found'
  : !findBinary() || !findFixture() ? 'binaries not found: run "swift build" first' : false;
const opts = { skip, timeout: 90000 };
const { sleep } = cap;

const [X0, Y0] = (process.env.KEYHOLE_FIXTURE_ORIGIN || '560,120').split(',').map(Number);
const FRAME = [X0, Y0, 640, 480];
const TOLERANCE = 16;
const INSECURE_HOST = 'keyhole.test';
const artifacts = path.join(repoRoot, 'e2e', 'artifacts');
const artifact = (name) => path.join(artifacts, name);
const measurements = {};

let fx;
let srv;
let chrome;
let copy;
before(async () => {
  if (skip) return;
  mkdirSync(artifacts, { recursive: true });
  fx = await startFixture({ frame: FRAME, lifetime: 600, log: artifact('fixture-events-browser.jsonl') });
  const port = await freePort();
  // From a copy: another keyhole (the stream tests' server) may still be running; lib/server.mjs.
  copy = copyBinary();
  srv = await startServer({
    testPattern: false, target: `pid:${fx.pid}`, port, bin: copy.bin,
    args: ['--allowed-host', `${INSECURE_HOST}:${port}`, '--max-clients', '4', '--log-level', 'debug'],
  });
  chrome = await launchChrome({ args: [`--host-resolver-rules=MAP ${INSECURE_HOST} 127.0.0.1`] });
});
after(async () => {
  if (Object.keys(measurements).length) writeFileSync(artifact('measurements-browser.json'), `${JSON.stringify(measurements, null, 2)}\n`);
  if (chrome) await chrome.close();
  if (srv) await srv.stop();
  if (fx) await fx.stop();
  if (copy) copy.remove();
});

async function stats() {
  const all = JSON.parse((await http(srv, { path: '/api/test/stats' })).text);
  return { ...all.source, clients: all.clients };
}

// The fixture as every test expects it, and no client left from the test before.
async function reset() {
  for (const c of ['anim off', 'heavy off', 'detail off', 'popup off', 'second off', 'overlay off', `frame ${FRAME.join(' ')}`, 'patch 255 255 255', 'orderfront']) {
    await fx.cmd(c);
  }
  const end = Date.now() + 8000;
  for (;;) {
    const s = await stats();
    if (s.clients === 0 && s.capture !== 'running') return;
    if (Date.now() > end) assert.fail(`the server did not become idle: ${JSON.stringify({ clients: s.clients, capture: s.capture })}`);
    await sleep(100);
  }
}

async function newPage() {
  const page = await chrome.newPage();
  await page.send('Network.clearBrowserCookies');
  await page.send('Emulation.setDeviceMetricsOverride', { width: 1400, height: 1100, deviceScaleFactor: 1, mobile: false });
  await page.send('Page.addScriptToEvaluateOnNewDocument', {
    source: `window.__csp = []; document.addEventListener('securitypolicyviolation', (e) => window.__csp.push(e.violatedDirective + ' ' + e.blockedURI));`,
  });
  return page;
}

// Signs in through the form, as a person would, and waits for the stream's first picture.
async function openPage(page, { origin = srv.origin, query = '' } = {}) {
  await page.navigate(`${origin}/`);
  await page.waitFor(`location.pathname === '/login' && !!document.querySelector('input[name=password]')`);
  await page.eval(`document.querySelector('input[name=password]').focus()`);
  await page.send('Input.insertText', { text: PASSWORD });
  const loaded = new Promise((resolve) => page.on('Page.loadEventFired', resolve));
  await page.key('Enter', 'Enter', { text: '\r', windowsVirtualKeyCode: 13 });
  await Promise.race([loaded, sleep(10000)]);
  await page.waitFor(`location.pathname === '/'`, { ms: 10000 });
  // The sign-in page returns to "/" without the query.
  if (query) await page.navigate(`${origin}/${query}`);
  await page.waitFor(`!!(window.__keyhole && window.__keyhole.connected)`, { ms: 10000 });
  try {
    await page.waitFor(`window.__keyhole.stats.drawn > 0`, { ms: 12000 });
  } catch (error) {
    const seen = await page.eval(`JSON.stringify({ codec: window.__keyhole.codec, stats: window.__keyhole.stats })`);
    throw new Error(`no picture reached the canvas: ${seen}; server ${JSON.stringify(await stats())}`);
  }
}

// Mean colour of a canvas rectangle (canvas pixels).
const canvasMean = (page, rect) => page.eval(`(() => {
  const [x, y, w, h] = ${JSON.stringify(rect.map(Math.round))};
  const d = document.getElementById('screen').getContext('2d').getImageData(x, y, Math.max(1, w), Math.max(1, h)).data;
  const sum = [0, 0, 0];
  for (let i = 0; i < d.length; i += 4) { sum[0] += d[i]; sum[1] += d[i + 1]; sum[2] += d[i + 2]; }
  return sum.map((v) => Math.round(v / (d.length / 4)));
})()`);

const canvasSize = (page) => page.eval(`(() => { const c = document.getElementById('screen'); return [c.width, c.height]; })()`);

// The fixture's regions in canvas pixels. One window, so the stage is the window.
function regionsOnCanvas(state, size) {
  const sx = size[0] / state.frame[2], sy = size[1] / state.frame[3];
  return cap.regionsInFrame(state.regions, state.frame, [state.frame[0], state.frame[1]], sx, sy);
}

// Waits until every named region of the fixture shows its colour on the canvas.
async function expectFixtureOnCanvas(page, state, { names = null, what = '', ms = 6000 } = {}) {
  const end = Date.now() + ms;
  let problems = [];
  let size = null;
  for (;;) {
    size = await canvasSize(page);
    problems = [];
    if (size[0] !== state.frame[2] * 2 || size[1] !== state.frame[3] * 2) {
      problems.push(`canvas is ${size.join('x')}, expected ${state.frame[2] * 2}x${state.frame[3] * 2}`);
    } else {
      const regions = regionsOnCanvas(state, size);
      for (const name of names || []) assert.ok(regions[name], `the fixture has no region "${name}"`);
      for (const [name, region] of Object.entries(regions)) {
        if (names && !names.includes(name)) continue;
        const got = await canvasMean(page, region.rect);
        if (!cap.near(got, region.rgb, TOLERANCE)) problems.push(`${name}: rgb(${got}), expected about rgb(${region.rgb})`);
      }
    }
    if (!problems.length) return size;
    if (Date.now() > end) assert.fail(`${what}: ${problems.join('; ')}`);
    await sleep(150);
  }
}

async function screenshot(page, name) {
  const shot = await page.send('Page.captureScreenshot', { format: 'png' });
  writeFileSync(artifact(name), Buffer.from(shot.data, 'base64'));
  assert.ok(statSync(artifact(name)).size > 2000);
}

async function pageIsClean(page) {
  const s = await page.eval(`JSON.stringify(window.__keyhole.stats)`);
  assert.equal(JSON.parse(s).errors, 0, `no decode error in the page: ${s}`);
  assert.deepEqual(await page.eval('window.__csp'), [], 'no CSP violation');
  assert.deepEqual(page.exceptions, [], 'no uncaught exception in the page');
}

const QUADRANTS = ['red', 'green', 'blue', 'yellow'];

test('H.264 through WebCodecs on http://127.0.0.1: the fixture\'s colours are on the canvas', opts, async () => {
  await reset();
  const page = await newPage();
  try {
    await openPage(page);
    assert.equal(await page.eval('window.isSecureContext'), true, 'loopback over http is a secure context');
    assert.equal(await page.eval('window.__keyhole.codec'), 'h264');
    await expectFixtureOnCanvas(page, fx.state, { what: 'H.264 canvas' });
    const s = JSON.parse(await page.eval('JSON.stringify(window.__keyhole.stats)'));
    assert.ok(s.decoded >= 1 && s.keys >= 1, `WebCodecs decoded the stream: ${JSON.stringify(s)}`);
    // A change in the fixture reaches the canvas.
    await fx.cmd('patch 0 0 0');
    await expectFixtureOnCanvas(page, fx.state, { names: ['patch'], what: 'black patch' });
    await fx.cmd('patch 255 255 255');
    await expectFixtureOnCanvas(page, fx.state, { names: ['patch'], what: 'white patch' });
    await screenshot(page, 'browser-h264.png');
    await pageIsClean(page);
  } finally {
    await page.close();
  }
});

test('JPEG forced with ?codec=jpeg: the same colours through the fallback path', opts, async () => {
  await reset();
  const page = await newPage();
  try {
    await openPage(page, { query: '?codec=jpeg' });
    assert.equal(await page.eval('window.__keyhole.codec'), 'jpeg');
    await expectFixtureOnCanvas(page, fx.state, { what: 'JPEG canvas' });
    await fx.cmd('patch 0 0 0');
    await expectFixtureOnCanvas(page, fx.state, { names: ['patch'], what: 'black patch' });
    await fx.cmd('patch 255 255 255');
    await screenshot(page, 'browser-jpeg.png');
    await pageIsClean(page);
  } finally {
    await page.close();
  }
});

test('a context that is not secure (plain http, not loopback by name) falls back to JPEG by itself', opts, async () => {
  await reset();
  const page = await newPage();
  try {
    await openPage(page, { origin: `http://${INSECURE_HOST}:${srv.port}` });
    assert.equal(await page.eval('window.isSecureContext'), false);
    assert.equal(await page.eval('typeof VideoDecoder'), 'undefined', 'WebCodecs is not offered here');
    assert.equal(await page.eval('window.__keyhole.codec'), 'jpeg');
    await expectFixtureOnCanvas(page, fx.state, { what: 'JPEG canvas in an insecure context' });
    await pageIsClean(page);
  } finally {
    await page.close();
  }
});

test('a window resize and move of the fixture reach the canvas (H.264, new size, same colours)', opts, async () => {
  await reset();
  const page = await newPage();
  try {
    await openPage(page);
    await expectFixtureOnCanvas(page, fx.state, { what: 'before the resize' });
    const before = await page.eval('window.__keyhole.geomId');
    await fx.cmd(`frame ${X0 + 60} ${Y0 + 40} 480 360`);
    const size = await expectFixtureOnCanvas(page, fx.state, { what: 'after the resize', ms: 8000 });
    assert.deepEqual(size, [960, 720]);
    assert.ok(await page.eval('window.__keyhole.geomId') > before, 'a new geometry is on screen');
    await fx.cmd(`frame ${FRAME.join(' ')}`);
    await expectFixtureOnCanvas(page, fx.state, { what: 'back to the first size', ms: 8000 });
    await pageIsClean(page);
  } finally {
    await page.close();
  }
});

test('a hidden tab pauses the stream; showing it again resumes with a keyframe of the current content', opts, async () => {
  await reset();
  const page = await newPage();
  const read = () => page.eval('JSON.stringify(window.__keyhole.stats)').then(JSON.parse);
  const setHidden = (hidden) => page.eval(`(() => {
    Object.defineProperty(document, 'hidden', { configurable: true, get: () => ${hidden} });
    Object.defineProperty(document, 'visibilityState', { configurable: true, get: () => ${hidden ? "'hidden'" : "'visible'"} });
    document.dispatchEvent(new Event('visibilitychange'));
  })()`);
  try {
    await openPage(page);
    await expectFixtureOnCanvas(page, fx.state, { what: 'before hiding' });
    await fx.cmd('anim on 30');
    await sleep(600);
    await setHidden(true);
    await sleep(500); // frames already on their way
    const a = await read();
    await sleep(1500);
    const b = await read();
    assert.ok(b.frames - a.frames <= 1, `no frames for a hidden tab while the window animates: ${b.frames - a.frames} in 1.5 s`);
    await fx.cmd('anim off');
    await fx.cmd('patch 0 0 0');
    await setHidden(false);
    await page.waitFor(`window.__keyhole.stats.keys > ${b.keys}`, { ms: 6000 });
    await expectFixtureOnCanvas(page, fx.state, { names: ['patch', ...QUADRANTS], what: 'after showing the tab again' });
    await pageIsClean(page);
  } finally {
    await fx.cmd('anim off');
    await page.close();
  }
});

// End to end as the eye sees it: from the command that changes the fixture's patch to the animation
// frame in which the canvas shows the new colour. Both clocks are this machine's wall clock.
async function flipLatency(page, rounds = 12) {
  const size = await canvasSize(page);
  const patch = regionsOnCanvas(fx.state, size).patch.rect.map(Math.round);
  await page.eval(`(() => {
    const [x, y, w, h] = ${JSON.stringify(patch)};
    const ctx = document.getElementById('screen').getContext('2d');
    window.__flip = { want: null, at: null, frames: 0 };
    const tick = () => {
      const f = window.__flip;
      f.frames += 1;
      if (f.want !== null && f.at === null) {
        const d = ctx.getImageData(x + (w >> 1), y + (h >> 1), 1, 1).data;
        const bright = d[0] + d[1] + d[2] > 384;
        if (bright === f.want) f.at = performance.timeOrigin + performance.now();
      }
      requestAnimationFrame(tick);
    };
    requestAnimationFrame(tick);
  })()`);
  const samples = [];
  for (let i = 0; i < rounds; i++) {
    const white = i % 2 === 1; // starts with black: the patch is white after reset()
    await page.eval(`window.__flip.want = ${white}; window.__flip.at = null; 0`);
    const sent = Date.now();
    await fx.cmd(white ? 'patch 255 255 255' : 'patch 0 0 0');
    try {
      await page.waitFor('window.__flip.at !== null', { ms: 3000, step: 10 });
      samples.push(await page.eval('window.__flip.at') - sent);
    } catch { /* counted as missing */ }
    await sleep(250);
  }
  await page.eval('window.__flip.want = null; 0');
  return samples;
}

async function drawnPerSecond(page, ms) {
  const read = () => page.eval('JSON.stringify([window.__keyhole.stats.drawn, window.__keyhole.stats.frames, window.__keyhole.stats.bytes, performance.now()])').then(JSON.parse);
  const a = await read();
  await sleep(ms);
  const b = await read();
  const seconds = (b[3] - a[3]) / 1000;
  return {
    drawnFps: Number(((b[0] - a[0]) / seconds).toFixed(1)), receivedFps: Number(((b[1] - a[1]) / seconds).toFixed(1)),
    kbps: Math.round((b[2] - a[2]) * 8 / seconds / 1000),
  };
}

test('measurements in the browser: command-to-canvas latency and frame rate, idle and animating, both codecs', opts, async () => {
  const out = {};
  for (const codec of ['h264', 'jpeg']) {
    await reset();
    const page = await newPage();
    try {
      await openPage(page, { query: codec === 'jpeg' ? '?codec=jpeg' : '' });
      await expectFixtureOnCanvas(page, fx.state, { what: `${codec} canvas` });
      await sleep(1200);
      const idle = await drawnPerSecond(page, 3000);
      const flips = await flipLatency(page);
      await fx.cmd('anim on 30');
      await sleep(800);
      const animating = await drawnPerSecond(page, 4000);
      await fx.cmd('anim off');
      const s = JSON.parse(await page.eval('JSON.stringify(window.__keyhole.stats)'));
      out[codec] = {
        idle, animating,
        commandToCanvasMs: flips.length ? {
          samples: flips.length, p50: Math.round(cap.percentile(flips, 50)), min: Math.round(Math.min(...flips)), max: Math.round(Math.max(...flips)),
        } : null,
        decodeErrors: s.errors, skipped: s.skipped, maxDecodeQueue: s.maxQueue,
      };
      assert.ok(flips.length >= 10, `${codec}: the patch flips reached the canvas: ${flips.length} of 12`);
      assert.equal(s.errors, 0, `${codec}: no decode error`);
      await pageIsClean(page);
    } finally {
      await fx.cmd('anim off');
      await page.close();
    }
  }
  measurements.browser = { note: 'headless Chrome on the same Mac, loopback; canvas sampled once per animation frame', ...out };
  // Loose bounds: this is a measurement. An idle fixture sends nothing; an animating one is shown.
  assert.ok(out.h264.idle.receivedFps <= 1, `an idle window costs no frames: ${JSON.stringify(out.h264.idle)}`);
  assert.ok(out.h264.animating.drawnFps >= 15, `H.264 animation is shown: ${JSON.stringify(out.h264.animating)}`);
  assert.ok(out.jpeg.animating.drawnFps >= 6, `JPEG animation is shown: ${JSON.stringify(out.jpeg.animating)}`);
  assert.ok(out.h264.commandToCanvasMs.p50 < 400, `H.264 command to canvas p50 ${out.h264.commandToCanvasMs.p50} ms`);
});
