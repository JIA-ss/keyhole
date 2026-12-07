// Helpers for the capture tests (tier 2): a stream client that records what the server sends, an
// Annex B writer, and pixel checks through ffmpeg. Dependency-free; ffmpeg and ffprobe are looked
// up on the PATH and in the usual Homebrew places, and tests that need them skip when missing.
import { spawn } from 'node:child_process';
import { existsSync } from 'node:fs';
import path from 'node:path';
import { frameHeader } from './server.mjs';
import { wsConnect } from './wsclient.mjs';
import { parseAvcC, splitAvcc } from './decode.mjs';

export const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

export const Flags = Object.freeze({ KEY: 1, REFRESH: 2, MASKED: 4 });
export const FrameType = Object.freeze({ H264: 1, JPEG: 2 });

export function findTool(name) {
  const dirs = [...(process.env.PATH || '').split(':'), '/opt/homebrew/bin', '/usr/local/bin'];
  for (const dir of dirs) {
    if (dir && existsSync(path.join(dir, name))) return path.join(dir, name);
  }
  return null;
}

// Runs a tool to completion: { code, stdout (Buffer), stderr (string) }.
export function run(file, args, { input = null, ms = 60000 } = {}) {
  return new Promise((resolve, reject) => {
    const child = spawn(file, args, { stdio: ['pipe', 'pipe', 'pipe'] });
    const out = [];
    let stderr = '';
    child.stdout.on('data', (d) => out.push(d));
    child.stderr.on('data', (d) => { stderr += d; });
    const timer = setTimeout(() => child.kill('SIGKILL'), ms);
    child.on('error', reject);
    child.on('close', (code) => {
      clearTimeout(timer);
      resolve({ code, stdout: Buffer.concat(out), stderr });
    });
    child.stdin.on('error', () => {});
    child.stdin.end(input ?? undefined);
  });
}

// One connection to /ws that keeps everything it is sent: `config` by epoch, `geom` by id, `state`
// messages and every frame with its arrival time. Frames are acknowledged on arrival unless
// `autoAck` is false.
export class StreamClient {
  static async open(server, cookie, hello = {}, { autoAck = true, port = server.port, ackDelayMs = 0 } = {}) {
    const ws = await wsConnect({ port, cookie, hostHeader: server.host, origin: server.origin });
    if (!ws.open) throw new Error(`/ws refused: ${ws.status}`);
    const c = new StreamClient(ws, autoAck, ackDelayMs);
    ws.send({ t: 'hello', v: 1, codec: 'h264', role: 'view', dpr: 2, vw: 1600, vh: 1000, ...hello });
    c.hello = await c.waitJson('hello', 5000);
    return c;
  }

  constructor(ws, autoAck, ackDelayMs) {
    this.ws = ws;
    this.autoAck = autoAck;
    this.ackDelayMs = ackDelayMs;
    this.configs = new Map();
    this.geoms = new Map();
    this.states = [];
    this.json = [];
    this.frames = [];
    this.firstGeom = null;
    this.offset = null; // server monotonic ms minus performance.now()
    this.waiters = [];
    ws.onMessage = (m) => {
      const at = performance.now();
      if (m.json) {
        const j = m.json;
        if (j.t === 'config') this.configs.set(j.epoch, { ...j, description: j.desc ? Buffer.from(j.desc, 'base64') : null });
        else if (j.t === 'geom') {
          this.geoms.set(j.g, j);
          if (!this.firstGeom) this.firstGeom = j;
        } else if (j.t === 'state') this.states.push(j);
        this.json.push({ at, ...j });
      } else if (m.binary) {
        const h = frameHeader(m.binary);
        const frame = { ...h, at, key: (h.flags & Flags.KEY) !== 0, refresh: (h.flags & Flags.REFRESH) !== 0, masked: (h.flags & Flags.MASKED) !== 0 };
        this.frames.push(frame);
        if (this.autoAck) {
          if (this.ackDelayMs > 0) setTimeout(() => this.ack(frame.seq), this.ackDelayMs);
          else this.ack(frame.seq);
        }
      } else {
        return false;
      }
      for (const w of this.waiters.slice()) w();
      return true;
    };
  }

  send(message) { this.ws.send(message); }
  ack(seq) { this.ws.send({ t: 'ack', seq }); }
  close() { this.ws.destroy(); }

  // Resolves with the first truthy value of `probe()`, which is tried after every message.
  until(probe, ms = 5000, what = 'a condition') {
    return new Promise((resolve, reject) => {
      const first = probe();
      if (first) { resolve(first); return; }
      const check = () => {
        const value = probe();
        if (!value) return;
        clearTimeout(timer);
        this.waiters.splice(this.waiters.indexOf(check), 1);
        resolve(value);
      };
      const timer = setTimeout(() => {
        this.waiters.splice(this.waiters.indexOf(check), 1);
        reject(new Error(`stream: timed out waiting for ${what}`));
      }, ms);
      this.waiters.push(check);
    });
  }

  // The first JSON message of this type that arrived at or after index `from` of `json`.
  waitJson(type, ms = 5000, from = 0, pred = () => true) {
    return this.until(() => this.json.slice(from).find((j) => j.t === type && pred(j)), ms, `'${type}'`);
  }

  // The first frame at or after index `from` that satisfies `pred`.
  waitFrame(pred = () => true, ms = 5000, from = this.frames.length, what = 'a frame') {
    return this.until(() => this.frames.slice(from).find(pred), ms, what);
  }

  // Waits until no frame arrived for `quietMs`.
  async quiet(quietMs = 400, ms = 8000) {
    const end = performance.now() + ms;
    for (;;) {
      const last = this.frames.length ? this.frames[this.frames.length - 1].at : 0;
      const since = performance.now() - last;
      if (since >= quietMs) return;
      if (performance.now() > end) throw new Error('stream: never became quiet');
      await sleep(Math.min(quietMs - since + 5, 100));
    }
  }

  // Measures the offset between the server's monotonic clock and this process's: the best of a
  // few ping round trips.
  async sync(rounds = 5) {
    let best = null;
    for (let i = 0; i < rounds; i++) {
      const c = performance.now();
      const from = this.json.length;
      this.send({ t: 'ping', c });
      const pong = await this.waitJson('pong', 3000, from);
      const rtt = pong.at - c;
      if (!best || rtt < best.rtt) best = { rtt, offset: pong.s - (c + pong.at) / 2 };
    }
    this.offset = best.offset;
    return best;
  }

  // Milliseconds from the capture of a frame's content to its arrival here. Needs `sync()`.
  latency(frame) {
    return frame.at + this.offset - frame.captureTsMs;
  }

  geomOf(frame) { return this.geoms.get(frame.geomId); }
  configOf(frame) { return this.configs.get(frame.epoch); }
}

// H.264 frames as sent (AVCC) -> one Annex B elementary stream. The parameter sets of a frame's
// `config` are written before every keyframe and whenever the epoch changes.
export function toAnnexB(client, frames) {
  const start = Buffer.from([0, 0, 0, 1]);
  const parts = [];
  let epoch = null;
  for (const f of frames) {
    if (f.type !== FrameType.H264) throw new Error('toAnnexB: not an H.264 frame');
    const config = client.configs.get(f.epoch);
    if (!config || !config.description) throw new Error(`toAnnexB: no config for epoch ${f.epoch}`);
    const avcc = parseAvcC(config.description);
    if (f.key || f.epoch !== epoch) {
      for (const set of [...avcc.sps, ...avcc.pps]) parts.push(start, Buffer.from(set));
    }
    epoch = f.epoch;
    for (const nal of splitAvcc(f.payload, avcc.lengthSize)) parts.push(start, Buffer.from(nal.data));
  }
  return Buffer.concat(parts);
}

// ffprobe's view of the first video stream of a file: { codec_name, profile, width, height, pix_fmt, ... }.
export async function probe(file, { countFrames = false } = {}) {
  const tool = findTool('ffprobe');
  const r = await run(tool, ['-v', 'error', '-select_streams', 'v:0', ...(countFrames ? ['-count_frames'] : []),
    '-show_entries', 'stream=codec_name,profile,width,height,pix_fmt,color_range,color_space,color_primaries,color_transfer,has_b_frames,nb_read_frames',
    '-of', 'json', file]);
  if (r.code !== 0) throw new Error(`ffprobe failed: ${r.stderr}`);
  return { ...JSON.parse(r.stdout.toString('utf8')).streams[0], stderr: r.stderr };
}

// Decodes the frames with the given indices (in stream order) to RGB: [{ width, height, rgb }].
// All of them must have the size width x height.
export async function decodeFrames(file, indices, width, height) {
  const tool = findTool('ffmpeg');
  const select = indices.map((n) => `eq(n\\,${n})`).join('+');
  const r = await run(tool, ['-v', 'error', '-i', file, '-vf', `select=${select}`, '-fps_mode', 'passthrough',
    '-f', 'rawvideo', '-pix_fmt', 'rgb24', 'pipe:1']);
  if (r.code !== 0) throw new Error(`ffmpeg failed: ${r.stderr}`);
  const size = width * height * 3;
  if (r.stdout.length !== size * indices.length) {
    throw new Error(`ffmpeg returned ${r.stdout.length} bytes for ${indices.length} frames of ${width}x${height}; ${r.stderr}`);
  }
  return indices.map((_, i) => ({ width, height, rgb: r.stdout.subarray(i * size, (i + 1) * size), stderr: r.stderr }));
}

// Decodes a whole file without keeping the pictures: { frames, errors } where `errors` is what the
// decoder complained about (empty when clean).
export async function decodeAll(file) {
  const tool = findTool('ffmpeg');
  const r = await run(tool, ['-v', 'error', '-err_detect', 'explode', '-i', file, '-f', 'null', '-progress', 'pipe:1', '-nostats', '-']);
  const counts = [...r.stdout.toString('utf8').matchAll(/^frame=(\d+)/gm)].map((m) => Number(m[1]));
  return { code: r.code, frames: counts.length ? counts[counts.length - 1] : 0, errors: r.stderr.trim() };
}

// The mean colour of one region of every frame of a file: [[r, g, b], ...]. `rect` is in pixels.
export async function regionSeries(file, rect) {
  const tool = findTool('ffmpeg');
  const [x, y, w, h] = rect.map(Math.round);
  const r = await run(tool, ['-v', 'error', '-i', file, '-vf', `crop=${w}:${h}:${x}:${y},scale=1:1:flags=area`, '-fps_mode', 'passthrough',
    '-f', 'rawvideo', '-pix_fmt', 'rgb24', 'pipe:1']);
  if (r.code !== 0) throw new Error(`ffmpeg failed: ${r.stderr}`);
  const out = [];
  for (let i = 0; i + 3 <= r.stdout.length; i += 3) out.push([r.stdout[i], r.stdout[i + 1], r.stdout[i + 2]]);
  return out;
}

// A JPEG -> { width, height, rgb }.
export async function decodeJpeg(data, width, height) {
  const tool = findTool('ffmpeg');
  const r = await run(tool, ['-v', 'error', '-f', 'mjpeg', '-i', 'pipe:0', '-frames:v', '1', '-f', 'rawvideo', '-pix_fmt', 'rgb24', 'pipe:1'], { input: data });
  if (r.code !== 0) throw new Error(`ffmpeg failed: ${r.stderr}`);
  if (r.stdout.length !== width * height * 3) throw new Error(`jpeg decoded to ${r.stdout.length} bytes, expected ${width}x${height}`);
  return { width, height, rgb: r.stdout };
}

// Writes an RGB picture as PNG (evidence under e2e/artifacts/).
export async function writePng(picture, file) {
  const tool = findTool('ffmpeg');
  const r = await run(tool, ['-v', 'error', '-y', '-f', 'rawvideo', '-pix_fmt', 'rgb24', '-s', `${picture.width}x${picture.height}`, '-i', 'pipe:0',
    '-frames:v', '1', '-update', '1', file], { input: picture.rgb });
  if (r.code !== 0) throw new Error(`ffmpeg failed: ${r.stderr}`);
}

// Mean and largest deviation of the pixels in `rect` ([x, y, w, h], pixels) of a decoded picture.
export function regionStats(picture, rect) {
  const x0 = Math.max(0, Math.round(rect[0])), y0 = Math.max(0, Math.round(rect[1]));
  const x1 = Math.min(picture.width, Math.round(rect[0] + rect[2])), y1 = Math.min(picture.height, Math.round(rect[1] + rect[3]));
  const sum = [0, 0, 0];
  let n = 0;
  for (let y = y0; y < y1; y++) {
    for (let x = x0; x < x1; x++) {
      const i = (y * picture.width + x) * 3;
      sum[0] += picture.rgb[i]; sum[1] += picture.rgb[i + 1]; sum[2] += picture.rgb[i + 2];
      n++;
    }
  }
  if (n === 0) throw new Error(`regionStats: empty region ${rect} in ${picture.width}x${picture.height}`);
  return { mean: sum.map((v) => Math.round(v / n)), pixels: n };
}

// How many pixels of the whole picture are within `tolerance` of `rgb`.
export function countColour(picture, rgb, tolerance = 24) {
  let n = 0;
  for (let i = 0; i < picture.rgb.length; i += 3) {
    if (Math.abs(picture.rgb[i] - rgb[0]) <= tolerance && Math.abs(picture.rgb[i + 1] - rgb[1]) <= tolerance
      && Math.abs(picture.rgb[i + 2] - rgb[2]) <= tolerance) n++;
  }
  return n;
}

// Mean absolute difference between horizontally adjacent pixels inside `rect`: larger for a
// sharper picture of the same content.
export function edgeEnergy(picture, rect) {
  const x0 = Math.max(0, Math.round(rect[0])), y0 = Math.max(0, Math.round(rect[1]));
  const x1 = Math.min(picture.width, Math.round(rect[0] + rect[2])), y1 = Math.min(picture.height, Math.round(rect[1] + rect[3]));
  let sum = 0, n = 0;
  for (let y = y0; y < y1; y++) {
    for (let x = x0; x < x1 - 1; x++) {
      const i = (y * picture.width + x) * 3;
      sum += Math.abs(picture.rgb[i] - picture.rgb[i + 3]) + Math.abs(picture.rgb[i + 1] - picture.rgb[i + 4]) + Math.abs(picture.rgb[i + 2] - picture.rgb[i + 5]);
      n++;
    }
  }
  return n ? sum / n : 0;
}

// Mean absolute error between two pictures of the same size inside `rect`.
export function meanAbsError(a, b, rect) {
  const x0 = Math.max(0, Math.round(rect[0])), y0 = Math.max(0, Math.round(rect[1]));
  const x1 = Math.min(a.width, Math.round(rect[0] + rect[2])), y1 = Math.min(a.height, Math.round(rect[1] + rect[3]));
  let sum = 0, n = 0;
  for (let y = y0; y < y1; y++) {
    for (let x = x0; x < x1; x++) {
      const i = (y * a.width + x) * 3;
      sum += Math.abs(a.rgb[i] - b.rgb[i]) + Math.abs(a.rgb[i + 1] - b.rgb[i + 1]) + Math.abs(a.rgb[i + 2] - b.rgb[i + 2]);
      n += 3;
    }
  }
  return n ? sum / n : 0;
}

// Where a fixture window's named regions are in a frame: { name: { rect: [x, y, w, h] px, rgb } }.
// `window` is the fixture's frame in global points, `stageOrigin` the stage's, `scaleX/Y` output
// pixels per point. Each region is shrunk by `inset` points so that edges do not count.
export function regionsInFrame(regions, window, stageOrigin, scaleX, scaleY, inset = 4) {
  const out = {};
  for (const [name, [x, y, w, h, r, g, b]] of Object.entries(regions)) {
    const i = Math.min(inset, w / 4, h / 4);
    out[name] = {
      rect: [(window[0] - stageOrigin[0] + x + i) * scaleX, (window[1] - stageOrigin[1] + y + i) * scaleY, (w - 2 * i) * scaleX, (h - 2 * i) * scaleY],
      rgb: [r, g, b],
    };
  }
  return out;
}

export function near(actual, expected, tolerance) {
  return actual.every((v, i) => Math.abs(v - expected[i]) <= tolerance);
}

export function percentile(values, p) {
  if (!values.length) return NaN;
  const sorted = [...values].sort((a, b) => a - b);
  return sorted[Math.min(sorted.length - 1, Math.floor((p / 100) * sorted.length))];
}
