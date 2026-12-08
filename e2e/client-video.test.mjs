// Web/video.js: codec choice, ack rules, decoder epochs and the JPEG path, with fake decoders
// (docs/design.md 7.4). No server and no browser.
import test from 'node:test';
import assert from 'node:assert/strict';
import { chooseCodec, H264Acker, JpegAcker, FrameMeta, RateGate, ErrorWindow, VideoPlayer } from '../Web/video.js';
import { encodeFrame, FrameType, FrameFlag, ClockSync } from '../Web/proto.js';
import { FakeElement, FakeWindow } from './lib/fakedom.mjs';

const tick = () => new Promise((r) => setImmediate(r));

// ---- codec choice -------------------------------------------------------------------------

test('codec choice: jpeg without a secure context or without VideoDecoder', async () => {
  const VD = { isConfigSupported: async () => ({ supported: true }) };
  assert.equal(await chooseCodec({ isSecureContext: false, VideoDecoder: VD, location: { search: '' } }), 'jpeg');
  assert.equal(await chooseCodec({ isSecureContext: true, location: { search: '' } }), 'jpeg');
  assert.equal(await chooseCodec({ isSecureContext: true, VideoDecoder: VD, location: { search: '' } }), 'h264');
  assert.equal(await chooseCodec({ isSecureContext: true, VideoDecoder: { isConfigSupported: async () => ({ supported: false }) }, location: { search: '' } }), 'jpeg');
  assert.equal(await chooseCodec({ isSecureContext: true, VideoDecoder: { isConfigSupported: async () => { throw new Error('x'); } }, location: { search: '' } }), 'jpeg');
});

test('codec choice: ?codec= override', async () => {
  const yes = { isConfigSupported: async () => ({ supported: true }) };
  const no = { isConfigSupported: async () => ({ supported: false }) };
  assert.equal(await chooseCodec({ isSecureContext: true, VideoDecoder: yes, location: { search: '?codec=jpeg' } }), 'jpeg');
  assert.equal(await chooseCodec({ isSecureContext: true, VideoDecoder: no, location: { search: '?x=1&codec=h264' } }), 'h264');
  // the override cannot conjure a decoder on an insecure origin
  assert.equal(await chooseCodec({ isSecureContext: false, location: { search: '?codec=h264' } }), 'jpeg');
  assert.equal(await chooseCodec({ isSecureContext: true, VideoDecoder: yes, location: { search: '?codec=av1' } }), 'h264');
});

// ---- acks ---------------------------------------------------------------------------------

test('H.264 acks: a lone frame at once, every 2nd frame under load, and within 100 ms of any unacked frame', () => {
  const acks = [];
  const timers = [];
  let clock = 1000;
  const a = new H264Acker({
    send: (s) => acks.push(s), now: () => clock,
    setTimer: (cb, ms) => { timers.push({ cb, ms }); return timers.length; }, clearTimer: (id) => { timers[id - 1] = null; },
  });
  a.received(1); // nothing was acknowledged before: no reason to hold it
  assert.deepEqual(acks, [1]);
  assert.equal(timers.length, 0);
  clock += 10;
  a.received(2); // 10 ms after an ack: load, wait for the next frame or for the rest of the 100 ms
  assert.deepEqual(acks, [1]);
  assert.equal(timers[0].ms, 90);
  clock += 10;
  a.received(3);
  assert.deepEqual(acks, [1, 3]);
  assert.equal(timers[0], null); // timer cancelled by the ack
  clock += 30;
  a.received(4);
  assert.equal(timers[1].ms, 70);
  clock += 70;
  timers[1].cb(); // 100 ms after the last ack with frame 4 unacked
  assert.deepEqual(acks, [1, 3, 4]);
  for (const seq of [5, 6, 7, 8]) { clock += 16; a.received(seq); }
  assert.deepEqual(acks, [1, 3, 4, 6, 8]);
  a.flush();
  assert.deepEqual(acks, [1, 3, 4, 6, 8]); // nothing unacked
  clock += 600;
  a.received(9); // a caret blink, a settle refresh: alone again, acknowledged on arrival
  assert.deepEqual(acks, [1, 3, 4, 6, 8, 9]);
  clock += 5;
  a.received(0xffffffff);
  a.received(0); // wraps
  assert.equal(acks.at(-1), 0);
  a.reset();
  a.received(1);
  assert.equal(acks.at(-1), 1, 'after a reset the first frame is a lone frame again');
});

test('JPEG acks: cumulative, only when finished, never above a frame still decoding', () => {
  const acks = [];
  const a = new JpegAcker({ send: (s) => acks.push(s) });
  a.start(1);
  a.finish(1);
  assert.deepEqual(acks, [1]);
  // 2 decoding, 3 waiting, 4 arrives and replaces 3 (discarded)
  a.start(2);
  a.finish(3);
  assert.deepEqual(acks, [1]); // acking 3 would also acknowledge 2
  a.finish(2);
  assert.deepEqual(acks, [1, 3]);
  a.start(4);
  a.finish(4);
  assert.deepEqual(acks, [1, 3, 4]);
  // frames discarded while nothing decodes are acked at once
  a.finish(5);
  assert.deepEqual(acks, [1, 3, 4, 5]);
  // never backwards, never twice
  a.finish(5);
  a.finish(2);
  assert.deepEqual(acks, [1, 3, 4, 5]);
});

test('JPEG acks: first frame of a connection still decoding when a later one is discarded', () => {
  const acks = [];
  const a = new JpegAcker({ send: (s) => acks.push(s) });
  a.start(1);
  a.finish(2); // discarded
  assert.deepEqual(acks, []); // seq 0 was never sent; nothing to acknowledge yet
  a.finish(1);
  assert.deepEqual(acks, [2]);
  const w = new JpegAcker({ send: (s) => acks.push(s) });
  w.start(0xffffffff);
  w.finish(0xffffffff);
  w.start(0);
  w.finish(0);
  assert.deepEqual(acks.slice(1), [0xffffffff, 0]);
});

test('frame facts: local counter timestamps, pruned to entries above the last output', () => {
  const m = new FrameMeta();
  assert.equal(m.add({ seq: 10 }), 1);
  assert.equal(m.add({ seq: 11 }), 2);
  assert.equal(m.add({ seq: 12 }), 3);
  assert.equal(m.add({ seq: 13 }), 4);
  assert.deepEqual(m.take(3), { seq: 12 }); // 1 and 2 were skipped by the decoder
  assert.equal(m.size, 1);
  assert.equal(m.take(2), undefined);
  assert.deepEqual(m.take(4), { seq: 13 });
  assert.equal(m.size, 0);
  assert.equal(m.add({ seq: 14 }), 5); // the counter never restarts within one decoder
});

test('idr gate and decoder error window', () => {
  const g = new RateGate(1000);
  assert.equal(g.pass(0), true);
  assert.equal(g.pass(999), false);
  assert.equal(g.pass(1000), true);
  const e = new ErrorWindow(3, 10000);
  assert.equal(e.hit(0), false);
  assert.equal(e.hit(5000), false);
  assert.equal(e.hit(10000), true); // three within 10 s
  const f = new ErrorWindow(3, 10000);
  f.hit(0);
  f.hit(1);
  assert.equal(f.hit(10002), false); // the first two aged out
});

// ---- player -------------------------------------------------------------------------------

function world({ codec = 'h264', supported = true } = {}) {
  const win = new FakeWindow();
  const st = { now: 1000, decoders: [], bitmaps: [], bitmapGate: null };
  class Decoder {
    static isConfigSupported() {
      return Promise.resolve({ supported: st.supported });
    }
    constructor(init) {
      this.init = init;
      this.state = 'unconfigured';
      this.decodeQueueSize = 0;
      this.chunks = [];
      st.decoders.push(this);
    }
    configure(cfg) {
      this.cfg = cfg;
      this.state = 'configured';
    }
    decode(chunk) {
      if (this.failNext) {
        this.failNext = false;
        throw new Error('decode failed');
      }
      this.chunks.push(chunk);
    }
    close() {
      this.state = 'closed';
    }
    emit(ts, w = 640, h = 400) {
      const frame = { timestamp: ts, displayWidth: w, displayHeight: h, closed: false, close() { this.closed = true; } };
      this.init.output(frame);
      return frame;
    }
  }
  st.supported = supported;
  class Chunk {
    constructor(init) {
      Object.assign(this, init);
    }
  }
  win.VideoDecoder = Decoder;
  win.EncodedVideoChunk = Chunk;
  win.performance = { now: () => st.now };
  win.createImageBitmap = async (blob) => {
    if (st.bitmapGate) await st.bitmapGate;
    if (st.bitmapFail) throw new Error('bad jpeg');
    const bmp = { width: st.jpegSize ? st.jpegSize[0] : 320, height: st.jpegSize ? st.jpegSize[1] : 200, size: blob.size, closed: false, close() { this.closed = true; } };
    st.bitmaps.push(bmp);
    return bmp;
  };
  const canvas = new FakeElement();
  canvas.width = 2;
  canvas.height = 2;
  const drawn = [];
  canvas.getContext = () => ({ drawImage: (src) => drawn.push({ src, w: canvas.width, h: canvas.height }) });
  const sent = [];
  const draws = [];
  const codecs = [];
  const clock = new ClockSync();
  const player = new VideoPlayer({
    canvas, clock, codec, env: win,
    send: (m) => sent.push(m),
    onDraw: (d) => draws.push(d),
    onCodec: (c, why) => codecs.push([c, why]),
  });
  const of = (t) => sent.filter((m) => m.t === t);
  return { win, st, canvas, drawn, sent, draws, codecs, clock, player, of };
}
const h264 = (seq, { key = false, epoch = 1, geomId = 1, ts = seq * 10, flags = 0, size = 5 } = {}) =>
  encodeFrame({ type: FrameType.H264, flags: (key ? FrameFlag.KEY : 0) | flags, epoch, seq, captureTsMs: ts, geomId, payload: new Uint8Array(size).fill(seq & 0xff) });
const jpeg = (seq, { epoch = 1, geomId = 1, ts = seq * 10, flags = 0 } = {}) =>
  encodeFrame({ type: FrameType.JPEG, flags, epoch, seq, captureTsMs: ts, geomId, payload: Uint8Array.of(0xff, 0xd8, seq & 0xff, 0xff, 0xd9) });
const config = (epoch, w = 640, h = 400) => ({ t: 'config', epoch, codec: 'avc1.640028', w, h, desc: 'AWQAKP/h' });
const geom = (g, w = 320, h = 200, ox = 0, oy = 0) => ({ t: 'geom', g, w, h, k: 2, ox, oy });

test('H.264: each config creates a decoder configured with the avcC description', async () => {
  const x = world();
  x.player.onConfig(config(1));
  await tick();
  assert.equal(x.st.decoders.length, 1);
  const cfg = x.st.decoders[0].cfg;
  assert.equal(cfg.codec, 'avc1.640028');
  assert.equal(cfg.codedWidth, 640);
  assert.equal(cfg.codedHeight, 400);
  assert.equal(cfg.optimizeForLatency, true);
  assert.deepEqual([...cfg.description], [0x01, 0x64, 0x00, 0x28, 0xff, 0xe1]);
  assert.deepEqual(x.codecs, [['h264', undefined]]);
  assert.deepEqual(x.sent, []); // supported: no fallback
});

test('H.264: chunks carry a local counter; the canvas and geomId change only when a frame is drawn', async () => {
  const x = world();
  x.player.onGeom(geom(1));
  x.player.onConfig(config(1));
  assert.equal(x.player.currentGeomId, null);
  // deltas before the first keyframe are skipped and a keyframe is requested once
  x.player.onBinary(h264(1));
  x.player.onBinary(h264(2));
  assert.equal(x.st.decoders[0].chunks.length, 0);
  assert.deepEqual(x.of('idr'), [{ t: 'idr' }]);
  x.player.onBinary(h264(3, { key: true }));
  x.player.onBinary(h264(4));
  const d = x.st.decoders[0];
  assert.deepEqual(d.chunks.map((c) => [c.type, c.timestamp, c.data.byteLength]), [['key', 1, 5], ['delta', 2, 5]]);
  // Nothing changes while the decoder still owns the chunk. Its first output
  // after idle updates both the canvas and geometry in this callback.
  assert.deepEqual([x.canvas.width, x.canvas.height], [2, 2]);
  assert.equal(x.player.currentGeomId, null);
  const f1 = d.emit(1);
  assert.equal(x.drawn.length, 1);
  assert.deepEqual([x.canvas.width, x.canvas.height], [640, 400]);
  assert.equal(x.player.currentGeomId, 1);
  assert.equal(f1.closed, true);
  assert.deepEqual(x.draws[0], { geomId: 1, geom: geom(1), masked: false, newEpoch: true, seq: 3 });
  // two outputs before one animation frame: the newest wins, the older is closed undrawn
  x.player.onBinary(h264(5));
  const f2 = d.emit(2);
  const f3 = d.emit(3);
  assert.equal(f2.closed, true);
  x.win.frame();
  assert.equal(x.drawn.length, 2);
  assert.equal(x.drawn[1].src, f3);
  assert.equal(x.draws[1].seq, 5);
  assert.equal(x.draws[1].newEpoch, false);
});

test('H.264: a new config retires the old decoder; old picture, size and geomId stay until the first new frame', async () => {
  const x = world();
  x.player.onGeom(geom(1));
  x.player.onConfig(config(1));
  x.player.onBinary(h264(1, { key: true }));
  const d1 = x.st.decoders[0];
  d1.emit(1);
  x.win.frame();
  assert.deepEqual([x.canvas.width, x.player.currentGeomId], [640, 1]);

  x.player.onBinary(h264(2));
  x.player.onGeom(geom(2, 400, 300));
  x.player.onConfig(config(2, 800, 600));
  assert.equal(d1.state, 'closed');
  assert.equal(x.st.decoders.length, 2);
  // between config and the first frame of epoch 2 everything visible is still epoch 1
  assert.deepEqual([x.canvas.width, x.canvas.height, x.player.currentGeomId], [640, 400, 1]);
  // a late output of the retired decoder closes its frame and is not drawn
  const late = d1.emit(2);
  assert.equal(late.closed, true);
  x.win.frame();
  assert.equal(x.drawn.length, 1);
  // frames of the old epoch are not fed to the new decoder
  x.player.onBinary(h264(3, { epoch: 1, key: true }));
  assert.equal(x.st.decoders[1].chunks.length, 0);

  x.player.onBinary(h264(4, { epoch: 2, key: true, geomId: 2 }));
  const d2 = x.st.decoders[1];
  assert.deepEqual(d2.chunks.map((c) => c.timestamp), [1]); // the counter is per decoder
  d2.emit(1, 800, 600);
  assert.deepEqual([x.canvas.width, x.canvas.height, x.player.currentGeomId], [800, 600, 2]);
  assert.equal(x.draws.at(-1).newEpoch, true);
  assert.deepEqual(x.draws.at(-1).geom, geom(2, 400, 300));
});

test('H.264: a decoder that falls behind skips deltas and asks for a keyframe, at most once per second', () => {
  const x = world();
  x.player.onConfig(config(1));
  x.player.onBinary(h264(1, { key: true }));
  const d = x.st.decoders[0];
  d.decodeQueueSize = 5;
  x.player.onBinary(h264(2));
  x.player.onBinary(h264(3));
  assert.equal(d.chunks.length, 1);
  assert.equal(x.of('idr').length, 1);
  x.st.now += 1000;
  x.player.onBinary(h264(4));
  assert.equal(x.of('idr').length, 2);
  d.decodeQueueSize = 0;
  x.player.onBinary(h264(5, { key: true }));
  x.player.onBinary(h264(6));
  assert.deepEqual(d.chunks.map((c) => c.type), ['key', 'key', 'delta']);
  assert.equal(x.player.stats.skipped, 3);
});

test('H.264: a decoder error reopens on the next keyframe; three errors in 10 s switch to JPEG', async () => {
  const x = world();
  x.player.onConfig(config(1));
  await tick();
  x.player.onBinary(h264(1, { key: true }));
  x.st.decoders[0].init.error(new Error('boom'));
  assert.equal(x.st.decoders[0].state, 'closed');
  assert.equal(x.of('idr').length, 1);
  x.player.onBinary(h264(2)); // delta: still waiting
  assert.equal(x.st.decoders.length, 1);
  x.player.onBinary(h264(3, { key: true }));
  assert.equal(x.st.decoders.length, 2);
  assert.deepEqual(x.st.decoders[1].chunks.map((c) => [c.type, c.timestamp]), [['key', 1]]);
  x.st.now += 2000;
  x.st.decoders[1].failNext = true;
  x.player.onBinary(h264(4)); // decode() throws
  assert.equal(x.of('set').length, 0);
  x.st.now += 2000;
  x.player.onBinary(h264(5, { key: true }));
  x.st.decoders[2].init.error(new Error('boom'));
  assert.deepEqual(x.of('set'), [{ t: 'set', codec: 'jpeg' }]);
  assert.equal(x.player.codec, 'jpeg');
  assert.equal(x.codecs.at(-1)[0], 'jpeg');
  // H.264 frames that still arrive are dropped without opening another decoder
  x.player.onBinary(h264(6, { key: true }));
  assert.equal(x.st.decoders.length, 3);
});

test('H.264: an unsupported config falls back to JPEG after the re-check', async () => {
  const x = world({ supported: false });
  x.player.onConfig(config(1));
  await tick();
  assert.deepEqual(x.of('set'), [{ t: 'set', codec: 'jpeg' }]);
  const y = world();
  delete y.win.VideoDecoder;
  y.player.onConfig(config(1));
  assert.deepEqual(y.of('set'), [{ t: 'set', codec: 'jpeg' }]);
});

test('H.264: cumulative ack for a lone frame at once, then on every 2nd received frame, whether decoded or skipped', () => {
  const x = world();
  x.player.onConfig(config(1));
  for (let s = 1; s <= 6; s++) x.player.onBinary(h264(s, { key: s === 1 }));
  // Frame 1 arrives alone (nothing was acknowledged before); the burst behind it is batched.
  assert.deepEqual(x.of('ack').map((m) => m.seq), [1, 3, 5]);
  x.player.h264Ack.flush(); // what the timer does within 100 ms
  assert.deepEqual(x.of('ack').map((m) => m.seq), [1, 3, 5, 6]);
  x.player.reset();
});

test('JPEG: one decode in flight, the newest waiting frame wins, acks follow finished frames', async () => {
  const x = world({ codec: 'jpeg' });
  x.player.onGeom(geom(1));
  x.player.onConfig({ t: 'config', epoch: 1, codec: 'jpeg', w: 320, h: 200 });
  assert.deepEqual(x.codecs, [['jpeg', undefined]]);
  let release;
  x.st.bitmapGate = new Promise((r) => { release = r; });
  x.player.onBinary(jpeg(1));
  x.player.onBinary(jpeg(2));
  x.player.onBinary(jpeg(3)); // replaces 2
  assert.deepEqual(x.of('ack'), []);
  release();
  x.st.bitmapGate = null;
  await tick();
  await tick();
  // 1 drawn, 2 discarded, 3 drawn
  assert.equal(x.drawn.length, 2);
  assert.deepEqual(x.draws.map((d) => d.seq), [1, 3]);
  assert.deepEqual(x.of('ack').map((m) => m.seq), [2, 3]);
  assert.deepEqual([x.canvas.width, x.canvas.height], [320, 200]);
  assert.equal(x.player.currentGeomId, 1);
  assert.ok(x.st.bitmaps.every((b) => b.closed));
  assert.equal(x.st.bitmaps[0].size, 5); // the blob holds the payload without the 20-byte header
  assert.equal(x.player.stats.skipped, 1);
});

test('JPEG: drawn without waiting for an animation frame; a broken image is still acknowledged', async () => {
  const x = world({ codec: 'jpeg' });
  x.player.onConfig({ t: 'config', epoch: 1, codec: 'jpeg', w: 320, h: 200 });
  x.player.setVisible(false); // hidden tabs get no animation frames
  x.player.onBinary(jpeg(1));
  await tick();
  assert.equal(x.drawn.length, 1);
  x.st.bitmapFail = true;
  x.player.onBinary(jpeg(2));
  await tick();
  assert.equal(x.drawn.length, 1);
  assert.equal(x.player.stats.errors, 1);
  assert.deepEqual(x.of('ack').map((m) => m.seq), [1, 2]);
  // a frame for an epoch without config is discarded and acknowledged
  x.st.bitmapFail = false;
  x.player.onBinary(jpeg(3, { epoch: 9 }));
  assert.deepEqual(x.of('ack').map((m) => m.seq), [1, 2, 3]);
  // the size cap changed: the backing store follows the image
  x.st.jpegSize = [160, 100];
  x.player.onBinary(jpeg(4));
  await tick();
  assert.deepEqual([x.canvas.width, x.canvas.height], [160, 100]);
});

test('MASKED and latency are reported with the drawn frame', async () => {
  const x = world({ codec: 'jpeg' });
  x.clock.sample(1020, 1000, 51010); // server clock = local + 50000
  x.player.onConfig({ t: 'config', epoch: 1, codec: 'jpeg', w: 320, h: 200 });
  x.st.now = 2000;
  x.player.onBinary(jpeg(1, { flags: FrameFlag.MASKED, ts: 51960 }));
  await tick();
  assert.equal(x.draws[0].masked, true);
  assert.equal(x.player.masked, true);
  assert.equal(x.player.latencyMs(), 40); // 52000 - 51960
  x.player.onBinary(jpeg(2, { ts: 51990 }));
  await tick();
  assert.equal(x.player.masked, false);
  x.player.reset();
  assert.equal(x.player.latencyMs(), null, 'a new connection awaits its own capture timestamps');
});

test('codec switch and reconnect: acks never go backwards; reset detaches the picture from any geometry', async () => {
  const x = world();
  x.player.onGeom(geom(1));
  x.player.onConfig(config(1));
  x.player.onBinary(h264(1, { key: true })); // unacked, timer pending
  x.player.onConfig({ t: 'config', epoch: 2, codec: 'jpeg', w: 320, h: 200 });
  assert.equal(x.st.decoders[0].state, 'closed');
  assert.deepEqual(x.of('ack').map((m) => m.seq), [1]); // flushed at the switch
  x.player.onBinary(jpeg(2, { epoch: 2 }));
  await tick();
  assert.deepEqual(x.of('ack').map((m) => m.seq), [1, 2]);
  assert.equal(x.player.currentGeomId, 1);
  x.player.sendAck(1);
  assert.equal(x.of('ack').length, 2);

  x.player.reset();
  assert.equal(x.player.currentGeomId, null);
  assert.equal(x.player.geom(1), undefined);
  // a new connection starts its sequence at 1 again
  x.player.onConfig({ t: 'config', epoch: 1, codec: 'jpeg', w: 320, h: 200 });
  x.player.onBinary(jpeg(1));
  await tick();
  assert.equal(x.of('ack').at(-1).seq, 1);
  assert.equal(x.of('ack').length, 3);
});

test('a JPEG decode that finishes after a reconnect is dropped silently', async () => {
  const x = world({ codec: 'jpeg' });
  x.player.onConfig({ t: 'config', epoch: 1, codec: 'jpeg', w: 320, h: 200 });
  let release;
  x.st.bitmapGate = new Promise((r) => { release = r; });
  x.player.onBinary(jpeg(7));
  x.player.reset();
  release();
  await tick();
  await tick();
  assert.equal(x.drawn.length, 0);
  assert.deepEqual(x.sent, []);
  assert.equal(x.st.bitmaps[0].closed, true);
});

test('hidden page: decoded frames wait; showing the page draws the newest at once', () => {
  const x = world();
  x.player.onConfig(config(1));
  x.player.onBinary(h264(1, { key: true }));
  x.player.setVisible(false);
  const f = x.st.decoders[0].emit(1);
  assert.equal(x.win.frame(), 0);
  assert.equal(x.drawn.length, 0);
  x.player.setVisible(true);
  assert.equal(x.drawn.length, 1);
  assert.equal(f.closed, true);
});

test('garbage binary messages are counted, not thrown', () => {
  const x = world();
  x.player.onBinary(new Uint8Array(3));
  x.player.onBinary(new Uint8Array(40)); // type 0
  assert.equal(x.player.stats.errors, 2);
  assert.deepEqual(x.sent, []);
});

test('geometry history is bounded to 64 entries', () => {
  const x = world();
  for (let g = 1; g <= 70; g++) x.player.onGeom(geom(g));
  assert.equal(x.player.geom(6), undefined);
  assert.deepEqual(x.player.geom(7), geom(7));
  assert.deepEqual(x.player.geom(70), geom(70));
});

// Browsers throw "Illegal invocation" when setTimeout / clearTimeout are called with an object as
// `this`. The default timers are stored on the instance, so they must not be the bare globals.
test('default timers are not invoked as methods of the acker', () => {
  const realSet = globalThis.setTimeout;
  const realClear = globalThis.clearTimeout;
  const strict = (real) => function (...a) {
    if (this !== undefined && this !== globalThis) throw new TypeError('Illegal invocation');
    return real(...a);
  };
  globalThis.setTimeout = strict(realSet);
  globalThis.clearTimeout = strict(realClear);
  try {
    const acks = [];
    const a = new H264Acker({ send: (n) => acks.push(n) });
    a.received(1); // alone: acknowledged at once
    a.received(2); // arms the timer
    a.received(3); // clears it and acks
    a.received(4); // arms it again
    a.reset(); // and clears it
    assert.deepEqual(acks, [1, 3]);
  } finally {
    globalThis.setTimeout = realSet;
    globalThis.clearTimeout = realClear;
  }
});
