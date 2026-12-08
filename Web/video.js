// Video receive side (design 7.4): codec choice, H.264 through WebCodecs, JPEG fallback,
// decoder epochs, cumulative acks. The small classes at the top are pure and tested under Node.

import { decodeFrame, FrameType, msg, seqDiff, base64ToBytes, Limits } from './proto.js';

// ---- codec choice ------------------------------------------------------------------------

const PROBE_CONFIG = { codec: 'avc1.640028', codedWidth: 1920, codedHeight: 1080, optimizeForLatency: true };

// `?codec=` override; no secure context or no VideoDecoder -> jpeg (WebCodecs is [SecureContext],
// so on plain http://<lan address> VideoDecoder does not exist); else ask the decoder.
export async function chooseCodec(env = globalThis) {
  const search = (env.location && env.location.search) || '';
  const forced = new URLSearchParams(search).get('codec');
  if (forced === 'jpeg') return 'jpeg';
  if (!env.isSecureContext || typeof env.VideoDecoder === 'undefined') return 'jpeg';
  if (forced === 'h264') return 'h264';
  try {
    const r = await env.VideoDecoder.isConfigSupported(PROBE_CONFIG);
    return r && r.supported ? 'h264' : 'jpeg';
  } catch {
    return 'jpeg';
  }
}

// ---- acks --------------------------------------------------------------------------------

// H.264: cumulative ack on every 2nd frame and within 100 ms of any unacked frame. A frame that
// arrives alone (the previous ack is at least 100 ms old) is acknowledged at once: the server
// reads `now - sentAt` of every ack as the delay of the path, and a hold on a lone frame would be
// added to it. Batching is for load only, when the next frame is a few milliseconds away.
export class H264Acker {
  constructor({
    send, every = 2, maxDelayMs = 100,
    setTimer = (cb, ms) => setTimeout(cb, ms), clearTimer = (id) => clearTimeout(id),
    now = () => performance.now(),
  }) {
    this.send = send;
    this.every = every;
    this.maxDelayMs = maxDelayMs;
    this.setTimer = setTimer;
    this.clearTimer = clearTimer;
    this.now = now;
    this.reset();
  }
  reset() {
    if (this.timer != null) this.clearTimer(this.timer);
    this.timer = null;
    this.unacked = 0;
    this.last = null;
    this.lastAckAt = -Infinity;
  }
  received(seq) {
    this.last = seq;
    this.unacked += 1;
    const sinceAck = this.now() - this.lastAckAt;
    if (this.unacked >= this.every || !(sinceAck < this.maxDelayMs)) this.flush();
    else if (this.timer === null) {
      this.timer = this.setTimer(() => { this.timer = null; this.flush(); }, Math.max(0, this.maxDelayMs - sinceAck));
    }
  }
  flush() {
    if (this.timer !== null) {
      this.clearTimer(this.timer);
      this.timer = null;
    }
    if (this.unacked === 0) return;
    this.unacked = 0;
    this.lastAckAt = this.now();
    this.send(this.last);
  }
}

// JPEG: a frame is acknowledged when the client has finished with it, drawn or discarded.
// Acks are cumulative, so nothing above a frame still being decoded is acknowledged.
export class JpegAcker {
  constructor({ send }) {
    this.send = send;
    this.reset();
  }
  reset() {
    this.inflight = null;
    this.finishedMax = null;
    this.acked = null;
  }
  start(seq) {
    this.inflight = seq;
  }
  finish(seq) {
    if (this.inflight === seq) this.inflight = null;
    if (this.finishedMax === null || seqDiff(seq, this.finishedMax) > 0) this.finishedMax = seq;
    let upTo = this.finishedMax;
    if (this.inflight !== null && seqDiff(this.inflight, upTo) <= 0) {
      // A frame at or below the newest finished one is still decoding: stop just before it.
      if (this.acked === null) return; // it is the first JPEG frame; nothing below it is ours to ack
      upTo = (this.inflight - 1) >>> 0;
    }
    if (this.acked !== null && seqDiff(upTo, this.acked) <= 0) return;
    this.acked = upTo;
    this.send(upTo);
  }
}

// ---- H.264 bookkeeping -------------------------------------------------------------------

// EncodedVideoChunk.timestamp is a local counter (+1 per chunk fed to one decoder). The map
// counter -> frame facts is filled at feed time and pruned to entries above the last output,
// which also drops the entries of frames the decoder skipped.
export class FrameMeta {
  constructor() {
    this.counter = 0;
    this.map = new Map();
  }
  add(meta) {
    this.counter += 1;
    this.map.set(this.counter, meta);
    return this.counter;
  }
  take(ts) {
    const meta = this.map.get(ts);
    for (const k of this.map.keys()) {
      if (k > ts) break;
      this.map.delete(k);
    }
    return meta;
  }
  get size() {
    return this.map.size;
  }
}

// At most one pass per interval (the server accepts one `idr` per second).
export class RateGate {
  constructor(minIntervalMs) {
    this.minIntervalMs = minIntervalMs;
    this.last = -Infinity;
  }
  pass(nowMs) {
    if (nowMs - this.last < this.minIntervalMs) return false;
    this.last = nowMs;
    return true;
  }
}

// "3 decoder errors in 10 s" -> fall back to JPEG.
export class ErrorWindow {
  constructor(limit = 3, windowMs = 10000) {
    this.limit = limit;
    this.windowMs = windowMs;
    this.times = [];
  }
  hit(nowMs) {
    this.times.push(nowMs);
    while (this.times.length && nowMs - this.times[0] > this.windowMs) this.times.shift();
    return this.times.length >= this.limit;
  }
  reset() {
    this.times = [];
  }
}

// ---- player ------------------------------------------------------------------------------

const DECODE_QUEUE_LIMIT = 4;
const CONFIG_HISTORY = 4;
const LATENCY_SAMPLES = 120;

export class VideoPlayer {
  // opts: canvas, send(messageObject), clock (ClockSync), codec ('h264' | 'jpeg'),
  //       onDraw({ geomId, geom, masked, newEpoch, seq }), onCodec(name), env
  constructor(opts) {
    this.canvas = opts.canvas;
    this.send = opts.send;
    this.clock = opts.clock;
    this.codec = opts.codec || 'jpeg'; // what this client asks the server for
    this.onDraw = opts.onDraw || (() => {});
    this.onCodec = opts.onCodec || (() => {});
    this.env = opts.env || globalThis;
    this.refreshWindow = this.env;
    this.ctx = this.canvas.getContext('2d', { alpha: false, desynchronized: true });

    this.h264Ack = new H264Acker({ send: (seq) => this.sendAck(seq) });
    this.jpegAck = new JpegAcker({ send: (seq) => this.sendAck(seq) });
    this.lastAck = null;
    this.idrGate = new RateGate(1000);
    this.errors = new ErrorWindow();
    this.visible = true;
    this.generation = 0;
    this.stats = { frames: 0, bytes: 0, keys: 0, decoded: 0, drawn: 0, skipped: 0, errors: 0, configs: 0, maxQueue: 0, lastError: '' };
    this.clearState();
  }

  clearState() {
    this.latency = [];
    this.configs = new Map(); // epoch -> config
    this.geoms = new Map(); // g -> geom
    this.latestEpoch = null;
    this.h264 = null; // { epoch, decoder, waitKey, meta }
    this.pending = null; // { source, meta } newest decoded, not yet drawn
    this.raf = 0;
    this.jpegBusy = false;
    this.jpegNext = null;
    this.drawnEpoch = null;
    this.currentGeomId = null; // geomId of the frame on screen; null until a frame of this connection is drawn
    this.masked = false;
    this.activeCodec = null; // codec of the newest config
  }

  // New connection. The picture stays on screen, but it no longer maps to any geometry.
  reset() {
    this.generation += 1;
    this.closeDecoder();
    if (this.pending) closeSource(this.pending.source);
    this.h264Ack.reset();
    this.jpegAck.reset();
    this.lastAck = null;
    this.errors.reset();
    this.clearState();
  }

  // Both paths share one cumulative ack that never goes backwards, also across a codec switch.
  sendAck(seq) {
    if (this.lastAck !== null && seqDiff(seq, this.lastAck) <= 0) return;
    this.lastAck = seq;
    this.send(msg.ack(seq));
  }

  now() {
    return this.env.performance.now();
  }

  geom(g) {
    return this.geoms.get(g);
  }

  // ---- control messages ----

  onGeom(m) {
    this.geoms.delete(m.g);
    this.geoms.set(m.g, m);
    while (this.geoms.size > Limits.geomHistory) this.geoms.delete(this.geoms.keys().next().value);
  }

  onConfig(m) {
    this.stats.configs += 1;
    this.configs.set(m.epoch, m);
    while (this.configs.size > CONFIG_HISTORY) this.configs.delete(this.configs.keys().next().value);
    this.latestEpoch = m.epoch;
    this.closeDecoder(); // the previous epoch is retired; its late outputs close their frames
    this.h264Ack.flush();
    this.activeCodec = m.codec === 'jpeg' ? 'jpeg' : 'h264';
    this.onCodec(this.activeCodec);
    if (m.codec === 'jpeg') return;
    const VD = this.env.VideoDecoder;
    if (typeof VD === 'undefined') {
      this.fallbackToJpeg('no VideoDecoder');
      return;
    }
    const cfg = decoderConfig(m);
    this.openDecoder(m, cfg);
    const gen = this.generation;
    Promise.resolve()
      .then(() => VD.isConfigSupported(cfg))
      .then((r) => {
        if (gen === this.generation && this.latestEpoch === m.epoch && !(r && r.supported)) this.fallbackToJpeg('config unsupported');
      })
      .catch(() => {
        if (gen === this.generation && this.latestEpoch === m.epoch) this.fallbackToJpeg('config check failed');
      });
  }

  // ---- binary frames ----

  onBinary(data) {
    let f;
    try {
      f = decodeFrame(data);
    } catch (e) {
      this.stats.errors += 1;
      this.stats.lastError = String(e && e.message);
      return;
    }
    this.stats.frames += 1;
    this.stats.bytes += f.payload.byteLength + 20;
    if (f.key) this.stats.keys += 1;
    if (f.type === FrameType.H264) {
      this.h264Ack.received(f.seq);
      this.feedH264(f);
    } else {
      this.feedJpeg(f);
    }
  }

  metaOf(f) {
    return { seq: f.seq, geomId: f.geomId, captureTsMs: f.captureTsMs, epoch: f.epoch, masked: f.masked };
  }

  // ---- H.264 ----

  openDecoder(config, cfg) {
    const VD = this.env.VideoDecoder;
    const h = { epoch: config.epoch, decoder: null, waitKey: true, meta: new FrameMeta() };
    try {
      h.decoder = new VD({
        output: (frame) => this.onDecoded(h, frame),
        error: (e) => this.decoderFailed(h, e),
      });
      h.decoder.configure(cfg || decoderConfig(config));
    } catch (e) {
      this.h264 = h;
      this.decoderFailed(h, e);
      return null;
    }
    this.h264 = h;
    return h;
  }

  closeDecoder() {
    const h = this.h264;
    this.h264 = null;
    if (h && h.decoder && h.decoder.state !== 'closed') {
      try {
        h.decoder.close();
      } catch { /* closing a failed decoder */ }
    }
  }

  requestIdr() {
    if (this.idrGate.pass(this.now())) this.send(msg.idr());
  }

  feedH264(f) {
    const config = this.configs.get(f.epoch);
    if (!config || config.codec === 'jpeg' || f.epoch !== this.latestEpoch) {
      this.stats.skipped += 1;
      return;
    }
    let h = this.h264;
    if (!h || !h.decoder || h.decoder.state === 'closed') {
      if (this.codec !== 'h264' || typeof this.env.VideoDecoder === 'undefined') {
        this.stats.skipped += 1; // falling back: the server's next config will be JPEG
        return;
      }
      if (!f.key) {
        this.stats.skipped += 1;
        this.requestIdr();
        return;
      }
      h = this.openDecoder(config);
      if (!h) return;
    }
    const q = h.decoder.decodeQueueSize;
    if (q > this.stats.maxQueue) this.stats.maxQueue = q;
    if (q > DECODE_QUEUE_LIMIT && !h.waitKey) {
      h.waitKey = true; // the decoder is behind: skip deltas until the next keyframe
      this.requestIdr();
    }
    if (h.waitKey) {
      if (!f.key) {
        this.stats.skipped += 1;
        this.requestIdr();
        return;
      }
      h.waitKey = false;
    }
    const ts = h.meta.add(this.metaOf(f));
    try {
      h.decoder.decode(new this.env.EncodedVideoChunk({ type: f.key ? 'key' : 'delta', timestamp: ts, data: f.payload }));
    } catch (e) {
      this.decoderFailed(h, e);
    }
  }

  onDecoded(h, frame) {
    if (this.h264 !== h) {
      frame.close(); // output of a retired epoch
      return;
    }
    const meta = h.meta.take(frame.timestamp);
    if (!meta) {
      frame.close();
      return;
    }
    this.stats.decoded += 1;
    this.queueFrame(frame, meta);
    // A lone frame can be submitted to the desynchronized canvas straight away.
    // If the decoder delivers a burst, draw only its newest remaining output at refresh.
    if (this.visible && !this.raf) {
      this.drawNow();
      this.waitForRefresh();
    }
  }

  decoderFailed(h, e) {
    if (this.h264 !== h) return;
    this.stats.errors += 1;
    this.stats.lastError = String((e && e.message) || e);
    if (h.decoder && h.decoder.state !== 'closed') {
      try {
        h.decoder.close();
      } catch { /* already closed by the error */ }
    }
    h.decoder = null;
    h.waitKey = true;
    if (this.errors.hit(this.now())) this.fallbackToJpeg('decoder errors');
    else this.requestIdr();
  }

  fallbackToJpeg(why) {
    if (this.codec === 'jpeg') return;
    this.codec = 'jpeg';
    this.stats.lastError = why;
    this.closeDecoder();
    this.send(msg.set({ codec: 'jpeg' }));
    this.onCodec('jpeg', why);
  }

  // ---- JPEG ----

  feedJpeg(f) {
    if (!this.configs.has(f.epoch) || f.epoch !== this.latestEpoch) {
      this.stats.skipped += 1;
      this.jpegAck.finish(f.seq);
      return;
    }
    const job = { seq: f.seq, meta: this.metaOf(f), blob: new Blob([f.payload], { type: 'image/jpeg' }) };
    if (this.jpegBusy) {
      if (this.jpegNext) {
        this.stats.skipped += 1;
        this.jpegAck.finish(this.jpegNext.seq); // discarded: the newest frame wins
      }
      this.jpegNext = job;
    } else {
      this.decodeJpeg(job);
    }
  }

  async decodeJpeg(job) {
    this.jpegBusy = true;
    this.jpegAck.start(job.seq);
    const gen = this.generation;
    let bmp = null;
    try {
      bmp = await this.env.createImageBitmap(job.blob);
    } catch (e) {
      this.stats.errors += 1;
      this.stats.lastError = String((e && e.message) || e);
    }
    if (gen !== this.generation) {
      if (bmp) bmp.close(); // the connection this frame came from is gone
      return;
    }
    if (bmp) {
      this.stats.decoded += 1;
      this.queueFrame(bmp, job.meta);
      this.drawNow(); // 12 fps at most: no need to wait for an animation frame
    }
    this.jpegAck.finish(job.seq); // from the decode path, never from requestAnimationFrame
    this.jpegBusy = false;
    const next = this.jpegNext;
    this.jpegNext = null;
    if (next) this.decodeJpeg(next);
  }

  // ---- drawing ----

  queueFrame(source, meta) {
    if (this.pending) {
      closeSource(this.pending.source);
      this.stats.skipped += 1;
    }
    this.pending = { source, meta };
  }

  waitForRefresh() {
    const gen = this.generation;
    const target = this.refreshWindow;
    this.raf = target.requestAnimationFrame(() => {
      if (gen !== this.generation || target !== this.refreshWindow) return;
      this.raf = 0;
      if (!this.visible || !this.pending) return;
      this.drawNow();
      this.waitForRefresh();
    });
  }

  // A hidden opener's animation frames can stop while its picture-in-picture window is visible.
  useRefreshWindow(target) {
    target ||= this.env;
    if (target === this.refreshWindow) return;
    if (this.raf) this.refreshWindow.cancelAnimationFrame(this.raf);
    this.raf = 0;
    this.refreshWindow = target;
    if (this.visible && this.pending) this.waitForRefresh();
  }

  drawNow() {
    const p = this.pending;
    if (!p) return;
    this.pending = null;
    const { source, meta } = p;
    const w = source.displayWidth || source.width;
    const h = source.displayHeight || source.height;
    const newEpoch = meta.epoch !== this.drawnEpoch;
    // The backing store changes size only together with the first drawn frame of an epoch (or a
    // JPEG whose size cap changed), in the same step as currentGeomId, so pointer events always
    // map against the picture that is visible.
    if (this.canvas.width !== w || this.canvas.height !== h) {
      this.canvas.width = w;
      this.canvas.height = h;
    }
    this.ctx.drawImage(source, 0, 0);
    closeSource(source);
    this.drawnEpoch = meta.epoch;
    this.currentGeomId = meta.geomId;
    this.masked = meta.masked;
    this.stats.drawn += 1;
    const serverNow = this.clock ? this.clock.serverNow(this.now()) : null;
    if (serverNow !== null) {
      this.latency.push(serverNow - meta.captureTsMs);
      if (this.latency.length > LATENCY_SAMPLES) this.latency.shift();
    }
    this.onDraw({ geomId: meta.geomId, geom: this.geoms.get(meta.geomId), masked: meta.masked, newEpoch, seq: meta.seq });
  }

  // Hidden tabs get no animation frames; when the page shows again the newest frame is drawn at once.
  setVisible(visible) {
    this.visible = !!visible;
    if (this.visible) this.drawNow();
  }

  latencyMs() {
    if (!this.latency.length) return null;
    const s = [...this.latency].sort((a, b) => a - b);
    return s[s.length >> 1];
  }
}

function decoderConfig(m) {
  return {
    codec: m.codec,
    codedWidth: m.w,
    codedHeight: m.h,
    description: base64ToBytes(m.desc), // avcC: chunks are length-prefixed (AVCC)
    optimizeForLatency: true,
  };
}

function closeSource(source) {
  try {
    source.close();
  } catch { /* already closed */ }
}
