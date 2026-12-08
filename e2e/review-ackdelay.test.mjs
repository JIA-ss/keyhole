// Client-protocol review, tier 2 (real capture of the repository's own KeyholeFixture, real server,
// a Node WebSocket client that acknowledges with the browser's own code). Written as a reproduction
// that failed; it passes since a lone frame is acknowledged at once (Web/video.js) and the server
// adapts on the delay above the path's own baseline (RateAdapt.swift). Opt-in, and run it
// alone (it starts its own fixture and server at the usual fixture position):
//
//   swift build && KEYHOLE_CAPTURE=1 node --test e2e/review-ackdelay.test.mjs
//
// The defect, as it was. The page acknowledges H.264 frames "every 2nd frame and within 100 ms of any unacked
// frame" (H264Acker, design 5.4). The server reads `now - sentAt[N]` of every ack as the delay of
// the link (Hub.received -> AckDelayEstimator) and RateAdapt cuts the bitrate by 30% every 500 ms
// while that estimate is above 300 ms, then halves the frame rate down to 5. When frames arrive one
// at a time (typing, a blinking caret, the five settle refreshes after every change: all 200 ms or
// more apart) every ack waits for the 100 ms timer, so the estimate is the round trip PLUS 100 ms.
// On a healthy link with a 240 ms round trip that is 340 ms: the stream drops to 300 kbit/s and
// 5 fps within about four seconds and stays there, because 240 ms is never below the 150 ms needed
// to recover. e2e/stream.test.mjs never sees this: its client acknowledges every frame at once.
//
// What is captured: only the fixture; the server listens on 127.0.0.1 and posts no event.
import test, { before, after } from 'node:test';
import assert from 'node:assert/strict';
import { findBinary, startServer, signIn, http, freePort } from './lib/server.mjs';
import { startFixture, findFixture } from './lib/fixture.mjs';
import { startProxy } from './lib/proxy.mjs';
import * as cap from './lib/capture.mjs';
import { H264Acker } from '../Web/video.js';

const enabled = process.env.KEYHOLE_CAPTURE === '1';
const skip = !enabled ? 'set KEYHOLE_CAPTURE=1 to run the capture tests'
  : !findBinary() || !findFixture() ? 'binaries not found: run "swift build" first' : false;
const opts = { skip, timeout: 120000 };
const { sleep } = cap;

const [X0, Y0] = (process.env.KEYHOLE_FIXTURE_ORIGIN || '560,120').split(',').map(Number);
const ONE_WAY_MS = 120; // a 240 ms round trip and no bandwidth limit: a long but healthy path

let fx;
let srv;
let proxy;
let cookie;
before(async () => {
  if (skip) return;
  fx = await startFixture({ frame: [X0, Y0, 640, 480], lifetime: 300 });
  const port = await freePort();
  proxy = await startProxy({ targetPort: port, proto: 'http', latencyMs: ONE_WAY_MS });
  srv = await startServer({ testPattern: false, target: `pid:${fx.pid}`, port, args: ['--allowed-host', `127.0.0.1:${proxy.port}`, '--log-level', 'debug'] });
  cookie = (await signIn(srv)).cookie;
});
after(async () => {
  if (srv) await srv.stop();
  if (proxy) await proxy.close();
  if (fx) await fx.stop();
});

const source = async () => JSON.parse((await http(srv, { path: '/api/test/stats' })).text).source;
const steps = () => srv.stderr().split('\n').filter((l) => /rate adapted/.test(l)).map((l) => /kbps=(\d+) fps=(\d+)/.exec(l).slice(1, 3).join('/'));

// One client through the delayed link while the fixture changes a small patch every 600 ms: each
// change is one frame followed by settle refreshes, so frames arrive singly.
async function watch(ackWith, seconds) {
  const via = { ...srv, host: `127.0.0.1:${proxy.port}`, origin: proxy.origin };
  const c = await cap.StreamClient.open(via, cookie, { codec: 'h264', role: 'control' }, { port: proxy.port, autoAck: false });
  const inner = c.ws.onMessage;
  c.ws.onMessage = (m) => {
    const handled = inner(m);
    if (m.binary) ackWith(c, c.frames[c.frames.length - 1].seq);
    return handled;
  };
  try {
    await c.waitFrame(() => true, 8000, 0, 'the first frame through the delayed link');
    const from = c.frames.length;
    for (let i = 0; i * 600 < seconds * 1000; i++) {
      await fx.cmd(`patch ${(i * 37) % 256} ${(i * 91) % 256} ${(i * 13) % 256}`);
      await sleep(600);
    }
    return { frames: c.frames.length - from, ...(await source()) };
  } finally {
    c.close();
    await sleep(500);
  }
}

test('a 240 ms round trip with no loss: the browser\'s ack timing is not read as congestion', opts, async () => {
  // Control: the same link and content with every frame acknowledged on arrival. The estimate is
  // the round trip, 240 ms, which is under the 300 ms threshold: nothing is adapted.
  const stepsBefore = steps().length;
  const direct = await watch((c, seq) => c.ack(seq), 6);
  assert.equal(steps().length, stepsBefore, `the link alone must not look congested, or this test proves nothing: ${steps().join(' ')}`);
  assert.ok(direct.frames >= 10, `the content produced frames (${direct.frames})`);

  // The same again, acknowledged exactly as the page does it.
  let acker = null;
  const page = await watch((c, seq) => {
    if (!acker) acker = new H264Acker({ send: (n) => c.ack(n) });
    acker.received(seq);
  }, 10);
  const adapted = steps().slice(stepsBefore);
  assert.deepEqual(adapted, [], `rate adaptation ran on a healthy link (kbit/s / fps after each step): ${adapted.join(' ')}`);
  assert.equal(page.deliveredFps, direct.deliveredFps, 'the frame rate was cut');
  assert.equal(page.kbps, direct.kbps, 'the bitrate was cut');
});
