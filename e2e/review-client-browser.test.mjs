// Client-protocol review, real page in headless Chrome against the scripted fake server. These
// tests were written as reproductions that failed until Web/app.js and Web/input.js were fixed (the
// comment on each describes the defect as it was); they stay as regression tests.
// Opt-in like the other browser tests:
//
//   KEYHOLE_BROWSER=1 node --test e2e/review-client-browser.test.mjs
//
// Nothing here touches the real server, a real application or the user's browser profile.
import test, { before, after } from 'node:test';
import assert from 'node:assert/strict';
import { startFakeServer } from './lib/fakeserver.mjs';
import { launchChrome, findChrome } from './lib/cdp.mjs';
import { FrameType } from '../Web/proto.js';

const enabled = process.env.KEYHOLE_BROWSER === '1';
const skip = !enabled ? 'set KEYHOLE_BROWSER=1 to run the browser tests' : !findChrome() ? 'no Chrome/Chromium found' : false;
const opts = { skip, timeout: 60000 };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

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

async function open(page, query = '?codec=jpeg') {
  const next = srv.nextClient();
  await page.navigate(srv.url(`/${query}`));
  const c = await next;
  c.hello = await c.waitFor('hello', { includePast: true });
  c.greet();
  await page.waitFor(`document.getElementById('badge-role').hidden === false`);
  return c;
}

// ---- the liveness check closes a healthy connection when its own timer is late ---------------
//
// app.js pings every 2 s from setInterval and, in the same callback, declares the connection dead
// when nothing was received for 20 s. In a hidden tab the stream is paused, so the only messages
// the page receives are the pongs to its own pings (the server's keep-alive is a WebSocket ping
// frame, which never reaches JavaScript). Chrome wakes the timers of a tab hidden for more than
// 5 minutes once a minute: the callback runs 60 s after the last pong and closes a connection
// that is perfectly alive, the page reconnects, and this repeats every minute for as long as the
// tab stays hidden. Each round is a full detach on the server: control is dropped, held input is
// flushed, the capture restarts for the new `hello`, and the audit log gets a close and an open.
//
// Seen for real in Chrome 158 with --enable-features=IntensiveWakeUpThrottling:grace_period_seconds/5
// (the documented switch that shortens the 5 minute grace period): pings stopped after 60 s and the
// socket was closed and reopened at 130 s. This test reproduces the same condition in two seconds
// by taking over the page's 2 s interval and its clock: one tick that is 61 s late, on a
// connection whose every ping was answered.
test('a ping timer that fires a minute late does not drop a connection that answered every ping', opts, async () => {
  const page = await chrome.newPage();
  await page.send('Page.addScriptToEvaluateOnNewDocument', { source: `(() => {
    let skew = 0;
    const realNow = performance.now.bind(performance);
    performance.now = () => realNow() + skew;
    const realSetInterval = window.setInterval.bind(window);
    const ticks = [];
    window.setInterval = (fn, ms, ...rest) => {
      if (ms !== 2000) return realSetInterval(fn, ms, ...rest);
      ticks.push(fn); // the ping timer: driven by the test, as a throttled tab drives it
      return realSetInterval(() => {}, 1e9);
    };
    // The newest ping timer fires once, \`lateMs\` after it should have.
    window.__lateTick = (lateMs) => { skew += lateMs; ticks[ticks.length - 1](); return ticks.length; };
  })();` });
  const c = await open(page);
  await c.waitFor('ping', { includePast: true }); // sent at open and answered by the fake server
  await sleep(150);
  assert.equal(await page.eval('window.__keyhole.connected'), true);
  const pingsBefore = c.of('ping').length;
  const clientsBefore = srv.clients.length;

  await page.eval('window.__lateTick(61000)');
  await sleep(700); // a wrongly closed socket would have probed /api/status and reconnected by now

  assert.equal(c.closed, false, 'the page closed a WebSocket on which every ping had been answered');
  assert.equal(srv.clients.length, clientsBefore, 'the page opened a second WebSocket');
  assert.equal(c.of('ping').length, pingsBefore + 1, 'the late tick sends its ping');
  assert.equal(await page.eval('window.__keyhole.connected'), true);

  // The check must keep working for a connection that really is dead: a ping that stays
  // unanswered for a minute ends it.
  srv.autoPong = false;
  await page.eval('window.__lateTick(2000)');
  await sleep(100);
  await page.eval('window.__lateTick(61000)');
  await page.waitFor('window.__keyhole.connected === false', { ms: 3000 });
  srv.autoPong = true;
  await page.close();
});

// ---- IME: the character that ends a composition is lost --------------------------------------
//
// See review-client.test.mjs for the mechanism (swallowNextInput is cleared by a 0 ms timer, and
// Chrome runs the next input event before that timer). Here the real page gets what an IME sends
// when a punctuation key ends the composition: the commit and the key back to back.
test('IME: a key pressed right behind a commit arrives as text too (Chrome)', opts, async () => {
  const page = await chrome.newPage();
  await page.send('Emulation.setDeviceMetricsOverride', { width: 1280, height: 900, deviceScaleFactor: 1, mobile: false });
  const c = await open(page);
  const jpg = Buffer.from(await page.eval(`(async () => {
    const cv = new OffscreenCanvas(640, 400);
    const x = cv.getContext('2d');
    x.fillStyle = '#c00000';
    x.fillRect(0, 0, 640, 400);
    const buf = new Uint8Array(await (await cv.convertToBlob({ type: 'image/jpeg', quality: 0.9 })).arrayBuffer());
    let s = '';
    for (const b of buf) s += String.fromCharCode(b);
    return btoa(s);
  })()`), 'base64');
  c.sendJSON({ t: 'config', epoch: 1, codec: 'jpeg', w: 640, h: 400 });
  c.sendJSON({ t: 'geom', g: 1, w: 640, h: 400, k: 1, ox: 0, oy: 0 });
  c.sendFrame({ type: FrameType.JPEG, epoch: 1, geomId: 1, payload: jpg });
  await page.waitFor('window.__keyhole.geomId === 1 && window.__keyhole.stats.drawn > 0');
  const r = await page.eval(`(() => { const b = document.getElementById('screen').getBoundingClientRect(); return { left: b.left, top: b.top }; })()`);
  await page.click(r.left + 200, r.top + 120); // the IME field takes the keyboard
  await sleep(100);

  const lost = [];
  const ROUNDS = 5;
  for (let i = 0; i < ROUNDS; i++) {
    c.messages.length = 0;
    await page.send('Input.imeSetComposition', { text: 'han', selectionStart: 3, selectionEnd: 3 });
    // not awaited one by one: the three commands reach the page back to back
    await Promise.all([
      page.send('Input.insertText', { text: '한' }),
      page.send('Input.dispatchKeyEvent', { type: 'keyDown', key: '.', code: 'Period', text: '.', unmodifiedText: '.', windowsVirtualKeyCode: 190 }),
      page.send('Input.dispatchKeyEvent', { type: 'keyUp', key: '.', code: 'Period', windowsVirtualKeyCode: 190 }),
    ]);
    await sleep(150);
    const got = c.of('text').map((m) => m.s).join('|');
    if (got !== '한|.') lost.push(got);
  }
  assert.deepEqual(lost, [], `${lost.length} of ${ROUNDS} rounds lost the character typed behind the commit`);
  assert.deepEqual(page.exceptions, []);
  await page.close();
});
