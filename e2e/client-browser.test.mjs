// The real page in headless Chrome against the scripted fake server (e2e/lib/fakeserver.mjs):
// CSP, both codecs, layout, pointer/wheel/keyboard/IME capture at device scale factors 1, 1.25
// and 2, reconnect, locale. It needs a browser, so it only runs on request:
//
//   KEYHOLE_BROWSER=1 node --test e2e/
//
// Nothing here touches the real server, a real application or the user's browser profile:
// Chrome runs headless with a throwaway profile and is driven through the DevTools protocol.
import test, { before, after } from 'node:test';
import assert from 'node:assert/strict';
import { DEFAULT_STATE, startFakeServer } from './lib/fakeserver.mjs';
import { launchChrome, findChrome } from './lib/cdp.mjs';
import { FrameType, FrameFlag } from '../Web/proto.js';

const enabled = process.env.KEYHOLE_BROWSER === '1';
const skip = !enabled ? 'set KEYHOLE_BROWSER=1 to run the browser tests' : !findChrome() ? 'no Chrome/Chromium found' : false;
const opts = { skip, timeout: 60000 };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const NORM_MAX = 1 - 1e-6;
const CDP = { ALT: 1, CTRL: 2, META: 4, SHIFT: 8 };
const near = (a, b, eps = 1e-6) => assert.ok(Math.abs(a - b) <= eps, `${a} is not within ${eps} of ${b}`);

let srv;
let chrome;
before(async () => {
  if (skip) return;
  srv = await startFakeServer();
  chrome = await launchChrome();
});
after(async () => {
  if (chrome) await chrome.close();
  if (srv) await srv.close();
});

// ---- helpers ------------------------------------------------------------------------------

async function newPage({ dsf = 1, width = 1280, height = 900, ua, platform, lang = 'en-US' } = {}) {
  const page = await chrome.newPage();
  await page.send('Emulation.setDeviceMetricsOverride', { width, height, deviceScaleFactor: dsf, mobile: false });
  if (ua || lang) {
    const current = await page.eval('navigator.userAgent');
    await page.send('Emulation.setUserAgentOverride', { userAgent: ua || current, ...(platform ? { platform } : {}), ...(lang ? { acceptLanguage: lang } : {}) });
  }
  await page.send('Page.addScriptToEvaluateOnNewDocument', {
    source: `window.__csp = []; document.addEventListener('securitypolicyviolation', (e) => window.__csp.push(e.violatedDirective + ' ' + e.blockedURI));`,
  });
  return page;
}

// Loads the app page and plays the server's opening (hello + state). Returns the server-side client.
async function open(page, { query = '?codec=jpeg', hello = {}, state = {}, server = srv } = {}) {
  const next = server.nextClient();
  await page.navigate(server.url(`/${query}`));
  const c = await next;
  c.hello = await c.waitFor('hello', { includePast: true });
  c.greet(hello, state);
  await page.waitFor(`document.getElementById('badge-role').hidden === false`);
  return c;
}

test('quality control uses host state and writes only when the controller chooses', opts, async () => {
  const page = await newPage();
  const hidden = "document.getElementById('quality-control').hidden";
  const value = "document.getElementById('quality').value";
  try {
    const client = await open(page);
    assert.equal(await page.eval(hidden), true); // an older host has no quality field
    client.sendJSON({ ...DEFAULT_STATE, quality: 'custom' });
    await page.waitFor(`!${hidden} && ${value} === 'custom'`);
    assert.deepEqual(client.of('set').filter((m) => m.quality), []);
    const selecting = client.waitFor((m) => m.t === 'set' && m.quality === 'saver');
    await page.eval("const el = document.getElementById('quality'); el.value = 'saver'; el.dispatchEvent(new Event('change'))");
    assert.equal((await selecting).quality, 'saver');
    assert.equal(await page.eval(value), 'custom'); // confirmed value until the host responds
    client.sendJSON({ ...DEFAULT_STATE, quality: 'saver' });
    await page.waitFor(`${value} === 'saver'`);
    client.sendJSON({ ...DEFAULT_STATE, quality: 'saver', controller: false });
    await page.waitFor(hidden);
    client.sendJSON({ ...DEFAULT_STATE, quality: 'saver', input: 'view_only' });
    await page.waitFor("window.__keyhole.app.state.input === 'view_only'");
    assert.equal(await page.eval(hidden), true);
    client.sendJSON({ ...DEFAULT_STATE, quality: 'detail' });
    await page.waitFor(`!${hidden} && ${value} === 'detail'`);
    assert.deepEqual(client.of('set').filter((m) => m.quality).map((m) => m.quality), ['saver']);
  } finally {
    await page.close();
  }
});

test('Mac window sizing is a controller gesture on a drawn frame, independent of local fit or viewport changes', opts, async () => {
  const page = await newPage({ dsf: 2 });
  try {
    const c = await open(page);
    const button = "document.getElementById('btn-window-size')";
    assert.equal(await page.eval(`${button}.hidden`), true);
    c.sendJSON({ ...DEFAULT_STATE, windowMatched: false });
    await page.waitFor(`!${button}.hidden && ${button}.disabled`);
    await showJpeg(page, c);
    await page.waitFor(`!${button}.disabled`);
    await page.eval("document.getElementById('btn-fit').click(); window.dispatchEvent(new Event('resize'))");
    await c.waitFor((m) => m.t === 'set' && m.vw > 0, { includePast: true });
    assert.equal(c.of('resize').length, 0);
    const size = await page.eval("[document.getElementById('viewport').offsetWidth, document.getElementById('viewport').offsetHeight]");
    const match = c.waitFor('resize');
    await page.eval(`${button}.click()`);
    assert.deepEqual(await match, { t: 'resize', a: 'match', g: 1, w: size[0], h: size[1] });
    c.sendJSON({ ...DEFAULT_STATE, windowMatched: true });
    await page.waitFor(`${button}.textContent === 'Restore Mac size'`);
    const restore = c.waitFor('resize');
    await page.eval(`${button}.click()`);
    assert.deepEqual(await restore, { t: 'resize', a: 'restore' });
    c.sendJSON({ ...DEFAULT_STATE, windowMatched: false, controller: false });
    await page.waitFor(`${button}.hidden`);
  } finally {
    await page.close();
  }
});

test('follow coalesces viewer edge changes, retries the final size and stops when the Mac owner edits', opts, async () => {
  const page = await newPage();
  try {
    const c = await open(page, { state: { windowMatched: false, windowFollowing: false } });
    await showJpeg(page, c);
    const button = "document.getElementById('btn-window-follow')";
    const start = c.waitFor((m) => m.t === 'resize' && m.a === 'follow');
    await page.eval(`${button}.click()`);
    assert.equal((await start).g, 1);
    c.sendJSON({ ...DEFAULT_STATE, windowMatched: true, windowFollowing: true });
    c.sendJSON({ t: 'resizeResult', a: 'follow' });
    const viewport = (width, height) => page.send('Emulation.setDeviceMetricsOverride', { width, height, deviceScaleFactor: 1, mobile: false });
    const first = c.waitFor((m) => m.t === 'resize' && m.a === 'update');
    await viewport(900, 650);
    await viewport(830, 600);
    assert.equal((await first).w, 830);
    await viewport(760, 510);
    const retry = c.waitFor((m) => m.t === 'resize' && m.a === 'update');
    c.sendJSON({ t: 'resizeResult', a: 'update', why: 'rate' });
    assert.equal((await retry).w, 760);
    const fresh = c.waitFor((m) => m.t === 'resize' && m.a === 'update');
    c.sendJSON({ t: 'resizeResult', a: 'update', why: 'stale_geom' });
    await showJpeg(page, c, { g: 3, epoch: 2, w: 400 });
    assert.equal((await fresh).g, 3);
    c.sendJSON({ t: 'resizeResult', a: 'update' });
    c.sendJSON({ ...DEFAULT_STATE, windowMatched: false, windowFollowing: false });
    await page.waitFor("window.__keyhole.app.windowFollow === null");
    await viewport(880, 590);
    await sleep(1250);
    assert.deepEqual(c.of('resize').map((m) => m.a), ['follow', 'update', 'update', 'update']);
  } finally { await page.close(); }
});

test('the real canvas follows takeover cursor changes and resets when control is lost', opts, async () => {
  const page = await newPage();
  try {
    const client = await open(page);
    const style = "getComputedStyle(document.getElementById('screen')).cursor";
    for (const [state, expected] of [[{ mode: 'takeover', cursor: 'text' }, 'text'],
      [{ mode: 'takeover', cursor: 'pointer' }, 'pointer'], [{ mode: 'takeover' }, 'default'],
      [{ mode: 'takeover', cursor: 'crosshair' }, 'crosshair'], [{ mode: 'takeover', cursor: 'pointer', controller: false }, 'default']]) {
      client.sendJSON({ ...DEFAULT_STATE, ...state });
      await page.waitFor(`${style} === '${expected}'`);
    }
  } finally {
    await page.close();
  }
});

test('attention reaches the viewer as an event with no message content', opts, async () => {
  const page = await newPage();
  try {
    const client = await open(page);
    await page.eval(`window.addEventListener('keyhole-attention', e => { window.__attention = { type: e.type, hasBody: 'detail' in e }; });`);
    client.sendJSON({ t: 'attention' });
    await page.waitFor('window.__attention !== undefined');
    assert.deepEqual(await page.eval('window.__attention'), { type: 'keyhole-attention', hasBody: false });
  } finally {
    await page.close();
  }
});

const jpegInPage = (page, w, h, color) => page.eval(`(async () => {
  const c = new OffscreenCanvas(${w}, ${h});
  const x = c.getContext('2d');
  x.fillStyle = ${JSON.stringify(color)};
  x.fillRect(0, 0, ${w}, ${h});
  const buf = new Uint8Array(await (await c.convertToBlob({ type: 'image/jpeg', quality: 0.95 })).arrayBuffer());
  let s = '';
  for (const b of buf) s += String.fromCharCode(b);
  return btoa(s);
})()`);

// Puts one JPEG picture on screen: config (epoch 1), geom and a frame. px = stage points * k.
async function showJpeg(page, c, { w = 320, h = 200, k = 2, g = 1, ox = 0, oy = 0, color = '#c00000', epoch = 1, config = true, flags = 0 } = {}) {
  const jpg = Buffer.from(await jpegInPage(page, w * k, h * k, color), 'base64');
  if (config) c.sendJSON({ t: 'config', epoch, codec: 'jpeg', w: w * k, h: h * k });
  c.sendJSON({ t: 'geom', g, w, h, k, ox, oy });
  const seq = c.sendFrame({ type: FrameType.JPEG, flags, epoch, geomId: g, payload: jpg });
  await page.waitFor(`window.__keyhole.geomId === ${g} && window.__keyhole.stats.drawn > 0`);
  await c.waitFor((m) => m.t === 'ack' && m.seq === seq, { includePast: true });
  return seq;
}

const rectOf = (page, id = 'screen') => page.eval(`(() => { const r = document.getElementById(${JSON.stringify(id)}).getBoundingClientRect(); return { left: r.left, top: r.top, width: r.width, height: r.height }; })()`);
const pixel = (page, x, y) => page.eval(`Array.from(document.getElementById('screen').getContext('2d').getImageData(${x}, ${y}, 1, 1).data)`);
const text = (page, id) => page.eval(`document.getElementById(${JSON.stringify(id)}).textContent`);
const banners = (page) => page.eval(`Array.from(document.querySelectorAll('#banners .banner')).map((b) => b.dataset.banner)`);
const input = (c) => c.messages.filter((m) => ['m', 'b', 'w', 'k', 'text', 'act', 'ctl'].includes(m.t));
// Lets the page run its event handlers and one animation frame, then gives the socket time to deliver.
async function settle(page) {
  await page.frames(2);
  await sleep(40);
}

// ---- tests --------------------------------------------------------------------------------

test('page boots under the CSP, says hello and shows the connection state', opts, async () => {
  const page = await newPage();
  const c = await open(page, { query: '' });
  assert.equal(c.hello.v, 1);
  assert.equal(c.hello.role, 'control');
  assert.equal(c.hello.dpr, 1);
  assert.equal(c.hello.vw, 1280);
  assert.ok(c.hello.vh > 700 && c.hello.vh < 900);
  // 127.0.0.1 is a secure context: H.264 when this browser can decode it
  const env = await page.eval('({ secure: isSecureContext, vd: typeof VideoDecoder })');
  assert.equal(env.secure, true);
  assert.equal(c.hello.codec, env.vd === 'function' ? 'h264' : 'jpeg');
  assert.equal(await text(page, 'status-text'), 'Connected · waiting for video');
  assert.equal(await text(page, 'badge-role'), 'In control');
  assert.equal(await text(page, 'target-name'), 'Fixture');
  assert.equal(await page.eval('document.title'), 'Fixture · Keyhole');
  await c.waitFor('ping', { includePast: true });
  assert.deepEqual(await page.eval('window.__csp'), []);
  assert.deepEqual(page.exceptions, []);
  assert.deepEqual(page.console.filter((m) => m.type === 'error'), []);
  // the WebSocket handshake carried the page's own origin
  assert.equal(srv.requests.findLast((r) => r.upgrade).origin, srv.origin);
  await page.close();
});

test('JPEG path: picture, backing store, layout, ack and latency', opts, async () => {
  const page = await newPage();
  const c = await open(page);
  assert.equal(c.hello.codec, 'jpeg');
  assert.equal(await page.eval(`document.getElementById('placeholder').hidden`), false);
  assert.equal(await page.eval('window.__keyhole.geomId'), null);
  await showJpeg(page, c, { w: 320, h: 200, k: 2, color: '#c00000' });
  assert.deepEqual(await page.eval(`[document.getElementById('screen').width, document.getElementById('screen').height]`), [640, 400]);
  const px = await pixel(page, 320, 200);
  assert.ok(px[0] > 170 && px[1] < 40 && px[2] < 40, `pixel ${px}`);
  // 320x200 pt at 1 CSS px per point, centred in the viewport
  const r = await rectOf(page);
  const v = await rectOf(page, 'viewport');
  assert.deepEqual([r.width, r.height], [320, 200]);
  assert.equal(r.left - v.left, Math.floor((v.width - 320) / 2));
  assert.equal(r.top - v.top, Math.floor((v.height - 200) / 2));
  assert.equal(await page.eval(`document.getElementById('placeholder').hidden`), true);
  assert.equal(await text(page, 'status-text'), 'Connected');
  assert.equal(await text(page, 'badge-codec'), 'JPEG');
  assert.deepEqual(c.of('ack').map((m) => m.seq), [1]);

  // a larger stage for a menu: the picture extends, what was there does not move
  await showJpeg(page, c, { w: 400, h: 260, k: 2, g: 2, ox: -40, oy: 0, color: '#0000c0', config: false });
  const r2 = await rectOf(page);
  assert.deepEqual([r2.width, r2.height], [400, 260]);
  assert.equal(r2.left, r.left - 40);
  assert.equal(r2.top, r.top);
  const px2 = await pixel(page, 400, 260);
  assert.ok(px2[2] > 170 && px2[0] < 40, `pixel ${px2}`);
  assert.deepEqual(c.of('ack').map((m) => m.seq), [1, 2]);

  // latency is computed on the server's clock (the fake server's clock is 50 s ahead of the page)
  await c.waitFor('ping', { includePast: true });
  await sleep(1300);
  c.sendFrame({ type: FrameType.JPEG, epoch: 1, geomId: 2, payload: Buffer.from(await jpegInPage(page, 800, 520, '#00c000'), 'base64') });
  await page.waitFor(`window.__keyhole.stats.drawn >= 3`);
  const lat = await page.eval('window.__keyhole.app.player.latencyMs()');
  assert.ok(lat !== null && lat > -5 && lat < 500, `latency ${lat}`);
  await page.waitFor(`/Round trip \\d+ ms.*Capture to draw ≈\\d+ ms/.test(document.getElementById('stats').textContent)`, { ms: 4000 });
  assert.deepEqual(await page.eval('window.__csp'), []);
  await page.close();
});

test('MASKED frames show the blocked-window notice; state banners follow the server', opts, async () => {
  const page = await newPage();
  const c = await open(page);
  await showJpeg(page, c, { flags: FrameFlag.MASKED });
  await page.waitFor(`document.querySelector('#banners [data-banner="masked"]') !== null`);
  await showJpeg(page, c, { config: false, color: '#00c000' });
  await page.waitFor(`document.querySelector('#banners [data-banner="masked"]') === null`);

  c.sendJSON({ t: 'state', target: 'no_window', session: 'ok', perm: { capture: true, input: true }, capture: 'running', input: 'on', mode: 'background', controller: true, viewers: 0 });
  await page.waitFor(`document.querySelector('#banners [data-banner="target"] button') !== null`);
  assert.match(await page.eval(`document.querySelector('#banners [data-banner="target"]').textContent`), /No visible window/);
  await page.eval(`document.querySelector('#banners [data-banner="target"] button').click()`);
  assert.deepEqual(await c.waitFor('act', { includePast: true }), { t: 'act', a: 'restore' });

  c.sendJSON({ t: 'state', target: 'visible', session: 'locked', perm: { capture: true, input: true }, capture: 'paused', input: 'on', mode: 'background', controller: true, viewers: 0 });
  await page.waitFor(`document.querySelector('#banners [data-banner="session"]') !== null`);
  assert.deepEqual(await banners(page), ['session']);

  c.sendJSON({ t: 'note', kind: 'key', why: 'policy_chord', n: 1 });
  await page.waitFor(`document.querySelector('#toasts .toast') !== null`);
  assert.equal(await page.eval(`document.querySelector('#toasts .toast').textContent`), 'That shortcut is not allowed.');
  await page.close();
});

test('browser picture-in-picture mirrors decoded frames and releases the hidden stream when closed', opts, async t => {
  const page = await newPage({ lang: 'en-US' });
  try {
    const client = await open(page);
    if (!await page.eval('!!window.documentPictureInPicture')) {
      t.skip('Document Picture-in-Picture unavailable in this browser');
      return;
    }
    await showJpeg(page, client, { w: 240, h: 160, k: 1, color: '#cc0000' });
    await page.clickOn('#btn-pip');
    await page.waitFor('!!window.__keyhole.app.pip');
    const pixels = 'window.__keyhole.app.pip.context.getImageData(120,80,1,1).data';
    assert.ok(await page.eval(pixels + '[0] > 170'));
    await page.eval("Object.defineProperty(document,'hidden',{configurable:true,get:()=>true});document.dispatchEvent(new Event('visibilitychange'))");
    await settle(page);
    assert.equal(client.of('set').at(-1).paused, false);
    await showJpeg(page, client, { w: 240, h: 160, k: 1, color: '#0000cc', config: false });
    assert.ok(await page.eval(pixels + '[2] > 170'));
    const paused = client.waitFor(m => m.t === 'set' && m.paused === true);
    await page.eval('window.__keyhole.app.pip.window.close()');
    await paused;
    await page.waitFor('window.__keyhole.app.pip === null');
    assert.deepEqual(page.exceptions, []);
  } finally {
    await page.close();
  }
});

for (const dsf of [1, 1.25, 2]) {
  test(`pointer capture at device scale factor ${dsf}: exact coordinates, click counts, release outside`, opts, async () => {
    const page = await newPage({ dsf });
    const c = await open(page);
    assert.equal(c.hello.dpr, dsf);
    await showJpeg(page, c, { w: 640, h: 400, k: 1 });
    const r = await rectOf(page);
    assert.deepEqual([r.width, r.height], [640, 400]);
    const at = (nx, ny) => [r.left + nx * r.width, r.top + ny * r.height];

    // click at (0.25, 0.5)
    let [x, y] = at(0.25, 0.5);
    await page.click(x, y);
    await settle(page);
    let b = c.of('b');
    assert.equal(b.length, 2);
    assert.deepEqual([b[0].down, b[0].btn, b[0].n, b[0].g, b[0].mods], [true, 0, 1, 1, 0]);
    near(b[0].x, 0.25, 1 / (640 * dsf));
    near(b[0].y, 0.5, 1 / (400 * dsf));
    assert.deepEqual([b[1].down, b[1].n], [false, 1]);
    assert.equal(await page.eval(`document.activeElement.id`), 'ime');

    // second and third click at the same place: counts 2 and 3; a click elsewhere starts over
    await page.click(x, y);
    await page.click(x, y);
    [x, y] = at(0.75, 0.25);
    await page.click(x, y);
    await settle(page);
    b = c.of('b');
    assert.deepEqual(b.filter((m) => m.down).map((m) => m.n), [1, 2, 3, 1]);
    near(b.at(-1).x, 0.75, 1 / (640 * dsf));
    near(b.at(-1).y, 0.25, 1 / (400 * dsf));

    // the very first pixel is inside, the first pixel past the right edge is not
    c.messages.length = 0;
    await page.click(r.left + 0.5 / dsf, r.top + 0.5 / dsf);
    await page.click(r.left + r.width + 0.5, r.top + 10);
    await settle(page);
    b = c.of('b');
    assert.equal(b.length, 2);
    assert.ok(b[0].x >= 0 && b[0].x < 2 / (640 * dsf) && b[0].y >= 0 && b[0].y < 2 / (400 * dsf));

    // drag: moves while held, release far outside is clamped and always sent
    c.messages.length = 0;
    [x, y] = at(0.5, 0.5);
    await page.mouse('mousePressed', x, y, { button: 'left', buttons: 1, clickCount: 1 });
    await page.mouse('mouseMoved', x + 64, y + 40, { button: 'left', buttons: 1 });
    await settle(page);
    await page.mouse('mouseMoved', r.left + r.width + 300, r.top - 200, { button: 'left', buttons: 1 });
    await settle(page);
    await page.mouse('mouseReleased', r.left + r.width + 300, r.top - 200, { button: 'left', buttons: 0, clickCount: 1 });
    await settle(page);
    const seq = input(c);
    assert.deepEqual(seq.map((m) => m.t), ['b', 'm', 'm', 'b']);
    near(seq[1].x, 0.6, 1 / (640 * dsf));
    near(seq[1].y, 0.6, 1 / (400 * dsf));
    assert.equal(seq[1].b, 1);
    assert.deepEqual([seq[2].x, seq[2].y], [NORM_MAX, 0]);
    assert.deepEqual([seq[3].down, seq[3].x, seq[3].y], [false, NORM_MAX, 0]);

    // a move with no button held is not sent (caps.hover is off)
    c.messages.length = 0;
    await page.mouse('mouseMoved', x, y);
    await settle(page);
    assert.deepEqual(input(c), []);
    assert.deepEqual(page.exceptions, []);
    await page.close();
  });
}

test('stationary double click keeps its target when a popup enlarges the streamed stage', opts, async () => {
  const page = await newPage();
  try {
    const c = await open(page);
    await showJpeg(page, c, { w: 400, h: 300, k: 1 });
    const rect = await rectOf(page);
    const x = rect.left + 200, y = rect.top + 150;
    await page.mouse('mousePressed', x, y, { button: 'left', buttons: 1, clickCount: 1 });
    // Expand above the main window as a transient menu could. Do not move the desktop mouse.
    await showJpeg(page, c, { w: 400, h: 400, k: 1, g: 2, oy: -100, config: false });
    await page.mouse('mouseMoved', x, y, { button: 'left', buttons: 1 });
    await page.frames(2);
    await page.mouse('mouseReleased', x, y, { button: 'left', buttons: 0, clickCount: 1 });
    await page.click(x, y);
    await settle(page);
    assert.deepEqual(c.of('m'), []);
    assert.deepEqual(c.of('b').map(({ g, x, y, down, n }) => [g, x, y, down, n]), [
      [1, 0.5, 0.5, true, 1], [1, 0.5, 0.5, false, 1],
      [1, 0.5, 0.5, true, 2], [1, 0.5, 0.5, false, 2],
    ]);
  } finally {
    await page.close();
  }
});

test('buttons: right click needs the capability; middle click is swallowed', opts, async () => {
  const page = await newPage();
  let c = await open(page);
  await showJpeg(page, c, { w: 640, h: 400, k: 1 });
  const r = await rectOf(page);
  const [x, y] = [r.left + 320, r.top + 200];
  await page.click(x, y, { button: 'right' });
  await page.click(x, y, { button: 'middle' });
  await settle(page);
  assert.deepEqual(input(c), []);
  assert.equal(await page.eval(`document.querySelector('#toasts .toast').textContent`), 'Right click is turned off.');

  c = await open(page, { hello: { caps: { rightClick: true } } });
  await showJpeg(page, c, { w: 640, h: 400, k: 1 });
  await page.click(x, y, { button: 'right', modifiers: CDP.SHIFT });
  await settle(page);
  assert.deepEqual(c.of('b').map((m) => [m.btn, m.down, m.mods]), [[2, true, 1], [2, false, 1]]);
  await page.close();
});

test('wheel: non-zooming, integer deltas with carried remainder, Shift folded into dx', opts, async () => {
  const page = await newPage();
  const c = await open(page);
  await showJpeg(page, c, { w: 640, h: 400, k: 1 });
  const r = await rectOf(page);
  const [x, y] = [r.left + 160, r.top + 300];
  for (let i = 0; i < 4; i++) {
    await page.wheel(x, y, 0, 2.5);
    await settle(page);
  }
  let w = c.of('w');
  assert.ok(w.length >= 2);
  assert.equal(w.reduce((a, m) => a + m.dy, 0), 10); // 4 x 2.5: nothing lost to truncation
  for (const m of w) {
    assert.ok(Number.isInteger(m.dy) && m.dx === 0);
    near(m.x, 0.25, 1 / 640);
    near(m.y, 0.75, 1 / 400);
    assert.equal(m.g, 1);
  }
  // Ctrl+wheel is sent as Command (the generic swap) on a non-Mac client and never zooms the page;
  // on a Mac client it is a trackpad pinch and is not sent at all.
  c.messages.length = 0;
  const isMac = await page.eval(`/Mac/.test(navigator.platform)`);
  await page.wheel(x, y, 0, -120, { modifiers: CDP.CTRL });
  await settle(page);
  assert.equal(await page.eval('window.visualViewport.scale'), 1);
  assert.equal(await page.eval('window.devicePixelRatio'), 1);
  if (isMac) assert.deepEqual(c.of('w'), []);
  else assert.deepEqual(c.of('w').map((m) => [m.dy, m.mods]), [[-120, 8]]);
  // outside the picture: nothing
  c.messages.length = 0;
  await page.wheel(r.left - 20, y, 0, 50);
  await settle(page);
  assert.deepEqual(c.of('w'), []);
  await page.close();
});

test('keyboard on this platform: named keys, chords with ch, typed text', opts, async () => {
  const page = await newPage();
  const c = await open(page);
  await showJpeg(page, c, { w: 640, h: 400, k: 1 });
  const r = await rectOf(page);
  await page.click(r.left + 100, r.top + 100);
  await settle(page);
  c.messages.length = 0;
  const isMac = await page.eval(`/Mac/.test(navigator.platform)`);

  await page.key('Enter', 'Enter', { windowsVirtualKeyCode: 13 });
  await settle(page);
  assert.deepEqual(c.of('k'), [
    { t: 'k', vk: 36, down: true, mods: 0, rep: false },
    { t: 'k', vk: 36, down: false, mods: 0, rep: false },
  ]);
  assert.equal(await page.eval(`document.getElementById('ime').value`), ''); // Enter did not land in the field

  // the platform's command chord: Cmd+A on a Mac, Ctrl+A elsewhere -> Command + "a", down and up together
  c.messages.length = 0;
  await page.key('a', 'KeyA', { modifiers: isMac ? CDP.META : CDP.CTRL, windowsVirtualKeyCode: 65 });
  await settle(page);
  assert.deepEqual(c.of('k'), [
    { t: 'k', vk: 0, down: true, mods: 8, rep: false, ch: 'a' },
    { t: 'k', vk: 0, down: false, mods: 8, rep: false, ch: 'a' },
  ]);

  // Shift+Tab, Escape, arrows
  c.messages.length = 0;
  await page.key('Tab', 'Tab', { modifiers: CDP.SHIFT, windowsVirtualKeyCode: 9 });
  await page.key('Escape', 'Escape', { windowsVirtualKeyCode: 27 });
  await page.key('ArrowLeft', 'ArrowLeft', { windowsVirtualKeyCode: 37 });
  await settle(page);
  assert.deepEqual(c.of('k').filter((m) => m.down).map((m) => [m.vk, m.mods]), [[48, 1], [53, 0], [123, 0]]);
  assert.equal(await page.eval(`document.activeElement.id`), 'ime'); // Tab did not move focus

  // a printable key is text, not a key event
  c.messages.length = 0;
  await page.key('b', 'KeyB', { text: 'b', windowsVirtualKeyCode: 66 });
  await page.key('B', 'KeyB', { text: 'B', modifiers: CDP.SHIFT, windowsVirtualKeyCode: 66 });
  await settle(page);
  assert.deepEqual(input(c), [{ t: 'text', s: 'b' }, { t: 'text', s: 'B' }]);
  assert.equal(await page.eval(`document.getElementById('ime').value`), '');

  // copy is off by default: a hint, nothing on the wire
  c.messages.length = 0;
  await page.key('c', 'KeyC', { modifiers: isMac ? CDP.META : CDP.CTRL, windowsVirtualKeyCode: 67 });
  await settle(page);
  assert.deepEqual(input(c), []);
  assert.match(await page.eval(`Array.from(document.querySelectorAll('#toasts .toast')).map((t) => t.textContent).join('|')`), /Copy and cut are turned off/);

  // F5 is left to the browser (the server always denies F-keys)
  await page.key('F5', 'F5', { windowsVirtualKeyCode: 116 });
  await settle(page);
  assert.deepEqual(input(c), []);
  assert.deepEqual(page.exceptions, []);
  await page.close();
});

test('keyboard as a Windows client: translation table and layout chords', opts, async () => {
  const page = await newPage({ ua: 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36', platform: 'Win32' });
  const c = await open(page);
  assert.equal(await page.eval('navigator.platform'), 'Win32');
  await showJpeg(page, c, { w: 640, h: 400, k: 1 });
  const r = await rectOf(page);
  await page.click(r.left + 100, r.top + 100);
  await settle(page);
  c.messages.length = 0;
  const downs = async () => {
    await settle(page);
    const d = c.of('k').filter((m) => m.down).map((m) => (m.ch === undefined ? [m.vk, m.mods] : [m.vk, m.mods, m.ch]));
    c.messages.length = 0;
    return d;
  };
  const C = CDP.CTRL;
  const S = CDP.SHIFT;
  await page.key('Home', 'Home', { windowsVirtualKeyCode: 36 });
  await page.key('End', 'End', { modifiers: S, windowsVirtualKeyCode: 35 });
  assert.deepEqual(await downs(), [[123, 8], [124, 9]]); // Cmd+Left, Cmd+Shift+Right
  await page.key('Home', 'Home', { modifiers: C, windowsVirtualKeyCode: 36 });
  await page.key('End', 'End', { modifiers: C | S, windowsVirtualKeyCode: 35 });
  assert.deepEqual(await downs(), [[126, 8], [125, 9]]); // Cmd+Up, Cmd+Shift+Down
  await page.key('ArrowLeft', 'ArrowLeft', { modifiers: C, windowsVirtualKeyCode: 37 });
  await page.key('ArrowRight', 'ArrowRight', { modifiers: C | S, windowsVirtualKeyCode: 39 });
  assert.deepEqual(await downs(), [[123, 4], [124, 5]]); // Opt+Left, Opt+Shift+Right
  await page.key('Backspace', 'Backspace', { modifiers: C, windowsVirtualKeyCode: 8 });
  await page.key('Delete', 'Delete', { modifiers: C, windowsVirtualKeyCode: 46 });
  assert.deepEqual(await downs(), [[51, 4], [117, 4]]); // Opt+Backspace, Opt+Delete
  await page.key('y', 'KeyY', { modifiers: C, windowsVirtualKeyCode: 89 });
  assert.deepEqual(await downs(), [[6, 9, 'z']]); // Cmd+Shift+Z
  await page.key('Enter', 'Enter', { modifiers: C, windowsVirtualKeyCode: 13 });
  await page.key('z', 'KeyZ', { modifiers: C, windowsVirtualKeyCode: 90 });
  assert.deepEqual(await downs(), [[36, 8], [6, 8, 'z']]); // Cmd+Return, Cmd+Z
  await page.key('ArrowLeft', 'ArrowLeft', { modifiers: CDP.ALT, windowsVirtualKeyCode: 37 });
  assert.deepEqual(await downs(), [[123, 4]]); // Alt -> Option
  // AZERTY: Ctrl + the key that types "a" (US Q position) is Cmd+"a"
  await page.key('a', 'KeyQ', { modifiers: C, windowsVirtualKeyCode: 65 });
  assert.deepEqual(await downs(), [[12, 8, 'a']]);
  // the Windows key is never sent
  await page.key('d', 'KeyD', { modifiers: CDP.META, windowsVirtualKeyCode: 68 });
  assert.deepEqual(await downs(), []);
  // Ctrl+V pastes this PC's clipboard as text instead of sending a key
  await page.key('v', 'KeyV', { modifiers: C, windowsVirtualKeyCode: 86 });
  assert.deepEqual(await downs(), []);
  // Ctrl+click travels as Command (advisory; the server rebuilds the flags)
  await page.click(r.left + 100, r.top + 100, { modifiers: C });
  await settle(page);
  assert.equal(c.of('b')[0].mods, 8);
  await page.close();
});

test('IME composition commits exactly once; paste travels as text', opts, async () => {
  const page = await newPage();
  const c = await open(page);
  await showJpeg(page, c, { w: 640, h: 400, k: 1 });
  const r = await rectOf(page);
  await page.click(r.left + 200, r.top + 120);
  await settle(page);
  c.messages.length = 0;
  await page.eval(`(() => { window.__ev = []; const i = document.getElementById('ime');
    for (const t of ['compositionstart', 'compositionupdate', 'compositionend', 'input']) i.addEventListener(t, (e) => window.__ev.push(t + (t === 'input' ? ':' + e.isComposing : '')), true); })()`);

  await page.send('Input.imeSetComposition', { text: 'n', selectionStart: 1, selectionEnd: 1 });
  await page.send('Input.imeSetComposition', { text: 'ni', selectionStart: 2, selectionEnd: 2 });
  await settle(page);
  assert.deepEqual(input(c), []); // nothing travels while composing
  // the field shows the uncommitted string at the last click
  const ime = await page.eval(`(() => { const i = document.getElementById('ime'); const s = getComputedStyle(i); const r = i.getBoundingClientRect();
    return { value: i.value, opacity: s.opacity, composing: i.classList.contains('composing'), left: r.left, top: r.top, width: r.width }; })()`);
  assert.equal(ime.value, 'ni');
  assert.equal(ime.opacity, '1');
  assert.equal(ime.composing, true);
  near(ime.left, r.left + 200, 1);
  near(ime.top, r.top + 120, 1);
  assert.ok(ime.width >= 30);

  await page.send('Input.insertText', { text: '你好' });
  await settle(page);
  assert.deepEqual(input(c), [{ t: 'text', s: '你好' }]);
  const ev = await page.eval('window.__ev');
  assert.ok(ev.includes('compositionstart') && ev.includes('compositionend'), ev.join(','));
  const after = await page.eval(`(() => { const i = document.getElementById('ime'); return { value: i.value, opacity: getComputedStyle(i).opacity, composing: i.classList.contains('composing') }; })()`);
  assert.deepEqual(after, { value: '', opacity: '0', composing: false });

  // a second composition, then plain typing: one message each
  await page.send('Input.imeSetComposition', { text: 'shi', selectionStart: 3, selectionEnd: 3 });
  await page.send('Input.insertText', { text: '世界' });
  await settle(page);
  await page.key('x', 'KeyX', { text: 'x', windowsVirtualKeyCode: 88 });
  await settle(page);
  assert.deepEqual(input(c), [{ t: 'text', s: '你好' }, { t: 'text', s: '世界' }, { t: 'text', s: 'x' }]);

  // a cancelled composition sends nothing
  c.messages.length = 0;
  await page.send('Input.imeSetComposition', { text: 'abc', selectionStart: 3, selectionEnd: 3 });
  await page.send('Input.imeSetComposition', { text: '', selectionStart: 0, selectionEnd: 0 });
  await settle(page);
  assert.deepEqual(input(c), []);

  // the browser's own paste: this PC's clipboard as a text message
  await page.eval(`(() => { const dt = new DataTransfer(); dt.setData('text/plain', 'from the clipboard');
    document.getElementById('ime').dispatchEvent(new ClipboardEvent('paste', { clipboardData: dt, bubbles: true, cancelable: true })); })()`);
  await settle(page);
  assert.deepEqual(input(c), [{ t: 'text', s: 'from the clipboard' }]);
  assert.equal(await page.eval(`document.getElementById('ime').value`), '');
  assert.deepEqual(page.exceptions, []);
  await page.close();
});

test('IME preedit follows the picture across resize, stays inside the viewport and commits once', opts, async () => {
  const page = await newPage({ width: 1000, height: 750 });
  try {
    const c = await open(page);
    await showJpeg(page, c, { w: 800, h: 530, k: 1 });
    const before = await rectOf(page);
    const nx = .62, ny = .55;
    await page.click(before.left + before.width * nx, before.top + before.height * ny);
    await page.send('Emulation.setDeviceMetricsOverride', { width: 480, height: 400, deviceScaleFactor: 1.25, mobile: false });
    await page.waitFor('document.getElementById("screen").getBoundingClientRect().width < 500');
    c.messages.length = 0;
    await page.send('Input.imeSetComposition', { text: 'zhong', selectionStart: 5, selectionEnd: 5 });
    const picture = await rectOf(page), field = await rectOf(page, 'ime');
    near(field.left, picture.left + picture.width * nx, 1);
    near(field.top, picture.top + picture.height * ny, 1);
    await page.send('Input.insertText', { text: '中' });
    await c.waitFor(m => m.t === 'text', { includePast: true });
    assert.deepEqual(input(c), [{ t: 'text', s: '中' }]);

    await page.click(picture.left + picture.width - 1, picture.top + picture.height - 1);
    c.messages.length = 0;
    const long = 'chang'.repeat(32);
    await page.send('Input.imeSetComposition', { text: long, selectionStart: long.length, selectionEnd: long.length });
    const longField = await rectOf(page, 'ime'), viewport = await rectOf(page, 'viewport');
    assert.ok(longField.left >= viewport.left - 1 && longField.left + longField.width <= viewport.left + viewport.width + 1);
    assert.ok(longField.top >= viewport.top - 1 && longField.top + longField.height <= viewport.top + viewport.height + 1);
    assert.deepEqual(await page.eval('[(document.getElementById("viewport")).scrollLeft, (document.getElementById("viewport")).scrollTop]'), [0, 0]);
    assert.deepEqual(input(c), []);

    // Manual 1:1 zoom can scroll past the clicked point. Keep the local field visible
    // without scrolling the picture back, and restore its anchor when the user scrolls back.
    await page.send('Input.imeSetComposition', { text: '', selectionStart: 0, selectionEnd: 0 });
    await page.eval('document.getElementById("btn-actual").click()');
    const actual = await rectOf(page);
    await page.click(actual.left + 100, actual.top + 74);
    await page.eval('document.getElementById("viewport").scrollTo(250, 120)');
    await page.waitFor('Math.abs(document.getElementById("ime").getBoundingClientRect().left - document.getElementById("viewport").getBoundingClientRect().left) < 1');
    await page.send('Input.imeSetComposition', { text: 'ni', selectionStart: 2, selectionEnd: 2 });
    const scroll = () => page.eval('[(document.getElementById("viewport")).scrollLeft, (document.getElementById("viewport")).scrollTop]');
    assert.deepEqual(await scroll(), [250, 120]);
    near((await rectOf(page, 'ime')).top, viewport.top, 1);
    await page.eval('document.getElementById("viewport").scrollTo(0, 0)');
    await page.waitFor(`Math.abs(document.getElementById("ime").getBoundingClientRect().left - ${actual.left + 100}) < 1`);
    near((await rectOf(page, 'ime')).top, actual.top + 74, 1);
  } finally {
    await page.close();
  }
});

test('view-only server and watching clients send no input; take control asks first', opts, async () => {
  const page = await newPage();
  let c = await open(page, { hello: { caps: { input: false } }, state: { input: 'view_only', controller: false } });
  await showJpeg(page, c, { w: 640, h: 400, k: 1 });
  let r = await rectOf(page);
  assert.equal(await text(page, 'badge-role'), 'View only');
  assert.equal(await page.eval(`document.getElementById('btn-control').hidden`), true);
  await page.click(r.left + 100, r.top + 100);
  await page.key('Enter', 'Enter', { windowsVirtualKeyCode: 13 });
  await page.key('b', 'KeyB', { text: 'b', windowsVirtualKeyCode: 66 });
  await page.wheel(r.left + 100, r.top + 100, 0, 100);
  await settle(page);
  assert.deepEqual(input(c), []);
  assert.deepEqual(await banners(page), ['input']);

  // another browser controls: watching, with a Take control button behind a confirm dialog
  c = await open(page, { hello: { role: 'view' }, state: { controller: false } });
  await showJpeg(page, c, { w: 640, h: 400, k: 1 });
  r = await rectOf(page);
  assert.equal(await text(page, 'badge-role'), 'Watching');
  assert.equal(await text(page, 'btn-control'), 'Take control');
  await page.click(r.left + 100, r.top + 100);
  await settle(page);
  assert.deepEqual(input(c), []);
  await page.eval(`document.getElementById('btn-control').click()`);
  await page.waitFor(`document.getElementById('dlg-take').open`);
  await page.eval(`document.querySelector('#dlg-take button[value="cancel"]').click()`);
  await settle(page);
  assert.deepEqual(input(c), []);
  await page.eval(`document.getElementById('btn-control').click()`);
  await page.waitFor(`document.getElementById('dlg-take').open`);
  await page.eval(`document.querySelector('#dlg-take button[value="take"]').click()`);
  assert.deepEqual(await c.waitFor('ctl', { includePast: true }), { t: 'ctl', a: 'take' });
  // the server grants it
  c.sendJSON({ t: 'state', target: 'visible', session: 'ok', perm: { capture: true, input: true }, capture: 'running', input: 'on', mode: 'background', controller: true, viewers: 1 });
  await page.waitFor(`document.getElementById('badge-role').textContent === 'In control'`);
  c.messages.length = 0;
  await page.click(r.left + 100, r.top + 100);
  await settle(page);
  assert.equal(c.of('b').length, 2);
  // and another browser takes it back
  c.sendJSON({ t: 'note', kind: 'control', why: 'control_taken', n: 1, by: 's9' });
  await page.waitFor(`document.getElementById('badge-role').textContent === 'Watching'`);
  await page.close();
});

test('hidden tab: act release and paused; browser resize: new viewport', opts, async () => {
  const page = await newPage();
  const c = await open(page);
  await showJpeg(page, c, { w: 640, h: 400, k: 1 });
  c.messages.length = 0;
  await page.eval(`(() => { Object.defineProperty(document, 'hidden', { configurable: true, get: () => true }); document.dispatchEvent(new Event('visibilitychange')); })()`);
  await c.waitFor((m) => m.t === 'set' && m.paused === true, { includePast: true });
  assert.deepEqual(c.messages.filter((m) => m.t === 'act' || m.t === 'set'), [{ t: 'act', a: 'release' }, { t: 'set', paused: true }]);
  c.messages.length = 0;
  await page.eval(`(() => { Object.defineProperty(document, 'hidden', { configurable: true, get: () => false }); document.dispatchEvent(new Event('visibilitychange')); })()`);
  assert.deepEqual(await c.waitFor((m) => m.t === 'set', { includePast: true }), { t: 'set', paused: false });
  c.messages.length = 0;

  const before = await rectOf(page);
  await page.send('Emulation.setDeviceMetricsOverride', { width: 600, height: 500, deviceScaleFactor: 2, mobile: false });
  const set = await c.waitFor((m) => m.t === 'set' && m.vw !== undefined, { includePast: true });
  assert.equal(set.vw, 600);
  assert.equal(set.dpr, 2);
  assert.ok(set.vh > 380 && set.vh < 500);
  // 640 pt no longer fit into 600 px: refitted
  const r = await rectOf(page);
  assert.ok(r.width < before.width && r.width <= 600);
  near(r.width / r.height, 1.6, 1e-6);
  // Fit and 1:1 buttons
  await page.eval(`document.getElementById('btn-actual').click()`);
  assert.deepEqual((({ width, height }) => [width, height])(await rectOf(page)), [640, 400]);
  await page.eval(`document.getElementById('btn-fit').click()`);
  assert.equal((await rectOf(page)).width, r.width);
  await page.close();
});

test('H.264 path: WebCodecs decode, epochs, a lone frame acknowledged at once and then every 2nd', opts, async (t) => {
  const page = await newPage();
  const c = await open(page, { query: '' });
  if (c.hello.codec !== 'h264') {
    t.skip('this browser offers no H.264 VideoDecoder');
    await page.close();
    return;
  }
  // The stream is made in the page itself with VideoEncoder (AVCC, description = avcC).
  const encode = (w, h, colors) => page.eval(`(async () => {
    const out = { chunks: [], desc: null, codec: null, error: null };
    const b64 = (u8) => { let s = ''; for (const b of u8) s += String.fromCharCode(b); return btoa(s); };
    if (typeof VideoEncoder === 'undefined') return { error: 'no VideoEncoder' };
    const cfg = { codec: 'avc1.42E01F', width: ${w}, height: ${h}, bitrate: 2000000, framerate: 30, latencyMode: 'realtime', avc: { format: 'avc' } };
    // Some Windows hardware encoders produce a short test GOP that decoders buffer
    // until end-of-stream. Make a low-delay fixture while still using the normal
    // platform decoder, exactly as the live page does.
    if ((await VideoEncoder.isConfigSupported({ ...cfg, hardwareAcceleration: 'prefer-software' })).supported) {
      cfg.hardwareAcceleration = 'prefer-software';
    }
    if (!(await VideoEncoder.isConfigSupported(cfg)).supported) return { error: 'H.264 encode unsupported' };
    const enc = new VideoEncoder({
      output: (chunk, meta) => {
        if (meta && meta.decoderConfig) {
          if (meta.decoderConfig.description) out.desc = b64(new Uint8Array(meta.decoderConfig.description));
          out.codec = meta.decoderConfig.codec;
        }
        const buf = new Uint8Array(chunk.byteLength);
        chunk.copyTo(buf);
        out.chunks.push({ key: chunk.type === 'key', data: b64(buf) });
      },
      error: (e) => { out.error = String(e); },
    });
    enc.configure(cfg);
    const colors = ${JSON.stringify(colors)};
    for (let i = 0; i < colors.length; i++) {
      const cv = new OffscreenCanvas(${w}, ${h});
      const x = cv.getContext('2d');
      x.fillStyle = colors[i];
      x.fillRect(0, 0, ${w}, ${h});
      const f = new VideoFrame(cv, { timestamp: i * 33333 });
      enc.encode(f, { keyFrame: i === 0 });
      f.close();
    }
    await enc.flush();
    enc.close();
    return out;
  })()`);
  const a = await encode(640, 400, ['#c00000', '#c00000', '#c00000', '#c00000', '#0000c0']);
  if (a.error || !a.desc || !/^avc1\.[0-9A-Fa-f]{6}$/.test(a.codec || '')) {
    t.skip(`cannot make an H.264 test stream in this browser: ${a.error || a.codec}`);
    await page.close();
    return;
  }
  assert.equal(a.chunks.length, 5);
  assert.equal(a.chunks[0].key, true);

  c.sendJSON({ t: 'config', epoch: 1, codec: a.codec, w: 640, h: 400, desc: a.desc });
  c.sendJSON({ t: 'geom', g: 1, w: 320, h: 200, k: 2, ox: 0, oy: 0 });
  for (const ch of a.chunks) c.sendFrame({ type: FrameType.H264, flags: ch.key ? FrameFlag.KEY : 0, epoch: 1, geomId: 1, payload: Buffer.from(ch.data, 'base64') });
  await page.waitFor(`window.__keyhole.stats.decoded >= 5 && window.__keyhole.stats.drawn >= 1 && window.__keyhole.geomId === 1`, { ms: 8000 });
  await page.frames(3);
  assert.equal(await page.eval('window.__keyhole.stats.errors'), 0, await page.eval('window.__keyhole.stats.lastError'));
  assert.deepEqual(await page.eval(`[document.getElementById('screen').width, document.getElementById('screen').height]`), [640, 400]);
  const px = await pixel(page, 320, 200);
  assert.ok(px[2] > 150 && px[0] < 60, `last frame should be blue, got ${px}`);
  assert.equal(await text(page, 'badge-codec'), 'H.264');
  const r = await rectOf(page);
  assert.deepEqual([r.width, r.height], [320, 200]);
  // Cumulative acks for five frames that arrive together: the first at once (no ack is younger
  // than 100 ms, and the server reads the age of an ack as path delay), then every 2nd frame.
  await c.waitFor((m) => m.t === 'ack' && m.seq === 5, { includePast: true });
  assert.deepEqual(c.of('ack').map((m) => m.seq), [1, 3, 5]);
  assert.deepEqual(c.of('idr'), []);

  // new epoch with another size: the old picture and its geometry stay until the first new frame is drawn
  const b = await encode(800, 480, ['#00c000', '#00c000']);
  c.sendJSON({ t: 'config', epoch: 2, codec: b.codec, w: 800, h: 480, desc: b.desc });
  c.sendJSON({ t: 'geom', g: 2, w: 400, h: 240, k: 2, ox: 0, oy: 0 });
  await sleep(150);
  assert.deepEqual(await page.eval(`[document.getElementById('screen').width, window.__keyhole.geomId]`), [640, 1]);
  // a delta before the keyframe of the new epoch is skipped and a keyframe is requested
  c.sendFrame({ type: FrameType.H264, flags: 0, epoch: 2, geomId: 2, payload: Buffer.from(b.chunks[1].data, 'base64') });
  assert.deepEqual(await c.waitFor('idr', { includePast: true }), { t: 'idr' });
  for (const ch of b.chunks) c.sendFrame({ type: FrameType.H264, flags: ch.key ? FrameFlag.KEY : 0, epoch: 2, geomId: 2, payload: Buffer.from(ch.data, 'base64') });
  await page.waitFor(`window.__keyhole.geomId === 2`, { ms: 8000 });
  assert.deepEqual(await page.eval(`[document.getElementById('screen').width, document.getElementById('screen').height]`), [800, 480]);
  const px2 = await pixel(page, 400, 240);
  assert.ok(px2[1] > 150 && px2[0] < 60 && px2[2] < 60, `epoch 2 should be green, got ${px2}`);
  assert.deepEqual((({ width, height }) => [width, height])(await rectOf(page)), [400, 240]);
  assert.equal(await page.eval('window.__keyhole.stats.errors'), 0);

  // garbage instead of a keyframe: decoder error -> idr; three errors within 10 s -> set codec jpeg
  for (let i = 0; i < 3; i++) {
    c.sendFrame({ type: FrameType.H264, flags: FrameFlag.KEY, epoch: 2, geomId: 2, payload: Buffer.from([0, 0, 0, 4, 0x65, 0xff, 0xff, 0xff]) });
    await page.waitFor(`window.__keyhole.stats.errors >= ${i + 1}`, { ms: 5000 });
  }
  assert.deepEqual(await c.waitFor((m) => m.t === 'set' && m.codec, { includePast: true }), { t: 'set', codec: 'jpeg' });
  await page.waitFor(`document.querySelector('#banners [data-banner="jpeg_fallback"]') !== null`);
  assert.deepEqual(await page.eval('window.__csp'), []);
  await page.close();
});

test('reconnect: abnormal close probes /api/status and reconnects; 401 opens the sign-in page', opts, async () => {
  const page = await newPage({ lang: 'en-US' });
  const c1 = await open(page);
  await showJpeg(page, c1, { w: 640, h: 400, k: 1 });
  const probesBefore = srv.requests.filter((r) => r.url === '/api/status').length;
  const next = srv.nextClient();
  c1.drop(); // the browser sees 1006
  const c2 = await next;
  const hello2 = await c2.waitFor('hello', { includePast: true });
  assert.equal(hello2.codec, 'jpeg');
  assert.equal(srv.requests.filter((r) => r.url === '/api/status').length, probesBefore + 1);
  // the old picture stays, but it maps to no geometry of the new connection: no input until a new frame
  assert.equal(await page.eval('window.__keyhole.geomId'), null);
  c2.greet();
  const r = await rectOf(page);
  await page.click(r.left + 50, r.top + 50);
  await settle(page);
  assert.deepEqual(input(c2), []);
  await showJpeg(page, c2, { w: 640, h: 400, k: 1 });
  await page.click(r.left + 50, r.top + 50);
  await settle(page);
  assert.equal(c2.of('b').length, 2);
  assert.equal(await text(page, 'status-text'), 'Connected');

  // session expired: bye + 4001, the probe answers 401 -> /login
  srv.statusCode = 401;
  c2.sendJSON({ t: 'bye', why: 'expired' });
  c2.close(4001);
  await page.waitFor(`location.pathname === '/login'`, { ms: 5000 });
  srv.statusCode = 200;
  assert.equal(await page.eval(`document.querySelector('form[action="/login"] input[name="password"]') !== null`), true);
  await page.close();
});

test('remembered sign-in: only proven timeout or shutdown after hello and a 401 may renew', opts, async () => {
  const page = await newPage();
  try {
    for (const [bye, code, reason, expected, lostControl] of [
      ['expired', 4001, 'session_timeout', true],
      ['shutdown', 4003, 'shutdown', true],
      ['expired', 4001, 'evicted', false],
      ['expired', 4001, 'expired', false],
      ['password_changed', 4001, 'password_changed', false],
      ['logout', 4001, 'logout', false],
      [null, 1006, '', false],
      ['expired', 4001, 'session_timeout', false, true],
    ]) {
      const c = await open(page);
      await page.eval('window.__keyhole.app.goToLogin = (renew = false) => { window.__renew = renew; }');
      srv.statusCode = 401;
      if (lostControl) c.sendJSON({ t: 'note', kind: 'control', why: 'control_taken' });
      if (bye) c.sendJSON({ t: 'bye', why: bye });
      if (code === 1006) c.drop();
      else c.close(code, reason);
      await page.waitFor('typeof window.__renew === "boolean"');
      assert.equal(await page.eval('window.__renew'), expected, String(bye));
    }
    const next = srv.nextClient();
    await page.navigate(srv.url('/?codec=jpeg'));
    const c = await next;
    await c.waitFor('hello', { includePast: true }); // no server hello
    await page.eval('window.__keyhole.app.goToLogin = renew => { window.__renew = renew; }');
    c.sendJSON({ t: 'bye', why: 'expired' });
    c.close(4001, 'session_timeout');
    await page.waitFor('window.__renew === false');
  } finally {
    srv.statusCode = 200;
    await page.close();
  }
});

test('reconnect: 503 shows "too many"; 4004 stops; logout bye goes to sign-in without a probe', opts, async () => {
  const page = await newPage({ lang: 'en-US' });
  let c = await open(page);
  srv.statusCode = 503;
  c.drop();
  await page.waitFor(`/Too many browsers/.test(document.getElementById('status-text').textContent)`, { ms: 5000 });
  assert.equal(await page.eval(`document.getElementById('status').dataset.state`), 'down');
  srv.statusCode = 200;

  c = await open(page);
  const clients = srv.clients.length;
  const probes = srv.requests.filter((r) => r.url === '/api/status').length;
  c.close(4004);
  await page.waitFor(`/out of date/.test(document.getElementById('status-text').textContent)`, { ms: 5000 });
  await sleep(800);
  assert.equal(srv.clients.length, clients); // no reconnect
  assert.equal(srv.requests.filter((r) => r.url === '/api/status').length, probes);
  assert.equal(await page.eval(`document.getElementById('btn-reload').hidden`), false);

  c = await open(page);
  const probes2 = srv.requests.filter((r) => r.url === '/api/status').length;
  c.sendJSON({ t: 'bye', why: 'logout' });
  c.close(4001);
  await page.waitFor(`location.pathname === '/login'`, { ms: 5000 });
  assert.equal(srv.requests.filter((r) => r.url === '/api/status').length, probes2);
  await page.close();
});

test('reconnect: a refused upgrade with a valid session backs off instead of spinning', opts, async () => {
  const page = await newPage();
  const c = await open(page);
  srv.refuseWs = 503;
  const upgrades = () => srv.requests.filter((r) => r.upgrade).length;
  const n0 = upgrades();
  c.drop();
  await sleep(2600);
  srv.refuseWs = 0;
  const tries = upgrades() - n0;
  // immediate retry, then 0.5 s, 1 s (+ jitter): a handful, not hundreds
  assert.ok(tries >= 2 && tries <= 5, `${tries} upgrade attempts in 2.6 s`);
  const next = await srv.nextClient(12000);
  assert.ok(await next.waitFor('hello', { includePast: true }));
  await page.close();
});

test('zh-CN strings are selected by navigator.language', opts, async () => {
  const page = await newPage({ lang: 'zh-CN' });
  const c = await open(page);
  assert.equal(await page.eval('navigator.language'), 'zh-CN');
  assert.equal(await page.eval('document.documentElement.lang'), 'zh-CN');
  assert.equal(await text(page, 'status-text'), '已连接，等待画面');
  await showJpeg(page, c, { w: 320, h: 200, k: 1 });
  assert.equal(await text(page, 'status-text'), '已连接');
  assert.equal(await text(page, 'badge-role'), '控制中');
  assert.equal(await text(page, 'btn-fit'), '适应窗口');
  c.sendJSON({ t: 'note', kind: 'pointer', why: 'blocked_window', n: 1 });
  await page.waitFor(`document.querySelector('#toasts .toast') !== null`);
  assert.equal(await page.eval(`document.querySelector('#toasts .toast').textContent`), '此窗口已禁止输入，按 Esc 关闭它。');
  await page.close();
});

test('opening or restoring the viewer never presents an old input warning as a new gesture', opts, async () => {
  const page = await newPage({ lang: 'zh-CN' });
  try {
    const c = await open(page);
    const warning = { t: 'note', kind: 'pointer', why: 'side_effect', n: 1 };
    c.sendJSON(warning);
    await page.waitFor("!document.querySelector('#btn-input-limits').hidden");
    assert.equal(await page.eval("document.querySelectorAll('#toasts .toast').length"), 0);
    await page.clickOn('#btn-input-limits');
    assert.match(await text(page, 'input-limits-description'), /此前报告.*鼠标操作.*没有提供原因/);
    assert.deepEqual(c.of('b'), []);
    await page.clickOn('#dlg-input-limits button');
    await showJpeg(page, c, { w: 320, h: 200, k: 1 });
    const rect = await rectOf(page);
    await page.click(rect.left + 80, rect.top + 80);
    await c.waitFor('b', { includePast: true });
    c.sendJSON(warning);
    await page.waitFor("!!document.querySelector('#toasts .toast')");
    await page.eval("Object.defineProperty(document,'hidden',{configurable:true,get:()=>true});document.dispatchEvent(new Event('visibilitychange'))");
    c.sendJSON(warning);
    await settle(page);
    await page.eval("delete document.hidden;document.dispatchEvent(new Event('visibilitychange'))");
    assert.equal(await page.eval("document.querySelectorAll('#toasts .toast').length"), 0);
    c.sendJSON({ t: 'state', target: 'visible', session: 'ok', perm: { capture: true, input: true }, capture: 'running',
      input: 'on', mode: 'background', controller: true, viewers: 0,
      backgroundInputOff: { pointer: 'background_focus_changed', wheel: 'background_focus_changed', text: 'background_profile_off' } });
    await page.waitFor("document.querySelector('#input-limits-description').textContent.includes('重启 Mac')");
    const status = await text(page, 'input-limits-description');
    assert.match(status, /前台应用切换.*滚动/);
    assert.match(status, /应用的配置未启用文字输入/);
    assert.doesNotMatch(status, /没有提供原因/);
    await page.click(rect.left + 80, rect.top + 80);
    await settle(page);
    await page.eval("document.getElementById('toolbar').hidden = true");
    c.sendJSON({ t: 'note', kind: 'pointer', why: 'background_focus_changed', n: 1 });
    await page.waitFor("!!document.querySelector('#toasts .toast button')");
    const clicksBeforeRecovery = c.of('b').length;
    await page.clickOn('#toasts .toast button');
    await page.waitFor("document.querySelector('#dlg-input-limits').open");
    assert.equal(c.of('b').length, clicksBeforeRecovery, 'opening local recovery options must not click the Mac');
  } finally {
    await page.close();
  }
});

test('unencrypted connection: permanent banner, and view-only state', opts, async () => {
  const page = await newPage();
  await open(page, { hello: { conn: 'cleartext', caps: { input: false } }, state: { input: 'cleartext_view_only', controller: false } });
  assert.deepEqual(await banners(page), ['cleartext', 'input']);
  assert.match(await page.eval(`document.querySelector('#banners [data-banner="cleartext"]').textContent`), /Unencrypted connection/);
  await page.close();
});

test('insecure origin: no WebCodecs, JPEG is chosen', opts, async () => {
  // http://keyhole.test is not a secure context; the name is mapped to 127.0.0.1 inside this browser only.
  const s2 = await startFakeServer({ hostName: 'keyhole.test' });
  const b2 = await launchChrome({ args: ['--host-resolver-rules=MAP keyhole.test 127.0.0.1'] });
  try {
    const page = await b2.newPage();
    await page.send('Page.addScriptToEvaluateOnNewDocument', { source: `window.__csp = []; document.addEventListener('securitypolicyviolation', (e) => window.__csp.push(e.violatedDirective + ' ' + e.blockedURI));` });
    const next = s2.nextClient();
    await page.navigate(s2.url('/'));
    const c = await next;
    const hello = await c.waitFor('hello', { includePast: true });
    assert.deepEqual(await page.eval('({ secure: isSecureContext, vd: typeof VideoDecoder, host: location.host })'), { secure: false, vd: 'undefined', host: `keyhole.test:${s2.port}` });
    assert.equal(hello.codec, 'jpeg');
    assert.deepEqual(await page.eval('window.__csp'), []); // ws://keyhole.test:<port> is allowed by connect-src
    assert.equal(s2.requests.findLast((r) => r.upgrade).origin, `http://keyhole.test:${s2.port}`);
  } finally {
    await b2.close();
    await s2.close();
  }
});

test('sign-in page: script-less form, notice variants chosen by the server', opts, async () => {
  const page = await newPage();
  const shown = () => page.eval(`Object.fromEntries(['n-cleartext', 'n-wrong', 'n-limited', 'n-no-lan'].map((c) => [c, getComputedStyle(document.querySelector('.' + c)).display !== 'none']))`);
  await page.navigate(srv.url('/login'));
  assert.deepEqual(await shown(), { 'n-cleartext': false, 'n-wrong': false, 'n-limited': false, 'n-no-lan': false });
  assert.equal(await page.eval('document.scripts.length'), 0);
  assert.deepEqual(await page.eval(`(() => { const f = document.querySelector('form'); const i = f.querySelector('input');
    return { method: f.method, action: new URL(f.action).pathname, name: i.name, type: i.type, ac: i.autocomplete, focused: document.activeElement === i }; })()`),
    { method: 'post', action: '/login', name: 'password', type: 'password', ac: 'off', focused: true });
  srv.loginClass = 's-cleartext s-wrong';
  await page.navigate(srv.url('/login'));
  assert.deepEqual(await shown(), { 'n-cleartext': true, 'n-wrong': true, 'n-limited': false, 'n-no-lan': false });
  srv.loginClass = 's-no-lan';
  await page.navigate(srv.url('/login'));
  assert.equal((await shown())['n-no-lan'], true);
  assert.equal(await page.eval(`getComputedStyle(document.querySelector('form')).display`), 'none');
  srv.loginClass = 's-limited';
  await page.navigate(srv.url('/login'));
  assert.equal((await shown())['n-limited'], true);
  srv.loginClass = '';
  assert.deepEqual(await page.eval('window.__csp'), []);
  // submitting the real form posts to /login (the fake server answers 303 /)
  await page.navigate(srv.url('/login'));
  await page.eval(`document.getElementById('password').value = 'correct horse battery'; document.querySelector('form').requestSubmit(); true`);
  await page.waitFor(`location.pathname === '/'`, { ms: 5000 });
  assert.ok(srv.requests.some((r) => r.method === 'POST' && r.url === '/login'));
  await page.close();
});
