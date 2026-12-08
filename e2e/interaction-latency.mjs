// node e2e/interaction-latency.mjs [Web directory]
// Local WebSocket fixture: each wheel gesture gets one prerecorded 128x80 H.264 IDR
// in response. Measures browser scheduling through canvas.drawImage, excluding Mac
// capture, app handling, WAN transit and physical display scanout.
import { launchChrome } from './lib/cdp.mjs';
import { startFakeServer } from './lib/fakeserver.mjs';
import { FrameType, FrameFlag } from '../Web/proto.js';

// x264 baseline, one solid red frame, SPS/PPS in avcC and length-prefixed IDR.
const desc = 'AULAH//hABdnQsAf2gguwEQAAAMABAAAAwDyPGDKgAEABGjOD8g=';
const payload = Buffer.from('AAAANmWIhAS///8EUUAARLfHAAEfWOAALCEnJycnJycnXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXgA==', 'base64');
const server = await startFakeServer({ webRoot: process.argv[2] });
let browser;
try {
  browser = await launchChrome();
  const page = await browser.newPage();
  const connection = server.nextClient();
  await page.navigate(server.url('/?codec=h264'));
  const client = await connection;
  await client.waitFor('hello', { includePast: true });
  client.greet();
  client.sendJSON({ t: 'geom', g: 1, w: 128, h: 80, k: 1, ox: 0, oy: 0 });
  client.sendJSON({ t: 'config', epoch: 1, w: 128, h: 80, codec: 'avc1.42c01f', desc });
  const reply = () => client.sendFrame({ type: FrameType.H264, flags: FrameFlag.KEY, payload });
  reply();
  await page.waitFor('window.__keyhole.stats.drawn === 1');
  await page.eval(`(() => {
    const { player, input } = window.__keyhole.app;
    const send = input.sendRaw, decoded = player.onDecoded, draw = player.onDraw;
    let started, sent, ready, finish;
    input.sendRaw = function(m) {
      if (m.t === 'w') sent = performance.now();
      return send.call(this, m);
    };
    player.onDecoded = function(...args) {
      ready = performance.now();
      return decoded.apply(this, args);
    };
    player.onDraw = function(...args) {
      const end = performance.now();
      finish({ wheelToSend: sent - started, decodedToDraw: end - ready, wheelToCanvas: end - started });
      return draw.apply(this, args);
    };
    window.sampleWheel = delay => new Promise((resolve, reject) => {
      const timeout = setTimeout(() => reject(new Error('no decoded response to synthetic wheel')), 5000);
      finish = sample => { clearTimeout(timeout); resolve(sample); };
      requestAnimationFrame(() => setTimeout(() => {
        const canvas = document.getElementById('screen'), r = canvas.getBoundingClientRect();
        started = performance.now();
        canvas.dispatchEvent(new WheelEvent('wheel', { cancelable: true, deltaY: 12, clientX: r.left + 2, clientY: r.top + 2 }));
      }, delay));
    });
  })()`);
  const samples = [];
  for (let i = 0; i < 66; i++) {
    const echo = client.waitFor('w').then(reply);
    const [sample] = await Promise.all([page.eval(`window.sampleWheel(${(i * 7) % 16})`), echo]);
    if (i >= 2) samples.push(sample);
  }
  const metrics = {};
  for (const key of Object.keys(samples[0])) {
    const sorted = samples.map(s => s[key]).sort((a, b) => a - b);
    const percentile = q => Number(sorted[Math.ceil(q * sorted.length) - 1].toFixed(1));
    metrics[key] = { p50: percentile(0.5), p90: percentile(0.9) };
  }
  console.log(JSON.stringify({ samples: samples.length, milliseconds: metrics }));
} finally {
  try { if (browser) await browser.close(); } finally { await server.close(); }
}
