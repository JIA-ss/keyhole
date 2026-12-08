// Keyhole wire protocol, version 1 (docs/design.md section 5).
// Pure module: no DOM, no globals beyond atob/JSON, so it also runs under Node for tests.

export const PROTOCOL_VERSION = 1;

// ---- 5.3 binary video frame -------------------------------------------------------------

export const HEADER_SIZE = 20;
export const FrameType = Object.freeze({ H264: 0x01, JPEG: 0x02 });
export const FrameFlag = Object.freeze({ KEY: 0x01, REFRESH: 0x02, MASKED: 0x04 });
const KNOWN_FLAGS = 0x07;

export class ProtoError extends Error {
  constructor(code, detail) {
    super(detail ? `${code}: ${detail}` : code);
    this.name = 'ProtoError';
    this.code = code;
  }
}

function asBytes(data) {
  if (data instanceof Uint8Array) return data;
  if (ArrayBuffer.isView(data)) return new Uint8Array(data.buffer, data.byteOffset, data.byteLength);
  if (data instanceof ArrayBuffer) return new Uint8Array(data);
  throw new ProtoError('bad_frame', 'not binary');
}

// Decodes the 20-byte little-endian header. `payload` is a view into the same buffer (no copy).
export function decodeFrame(data) {
  const u8 = asBytes(data);
  if (u8.byteLength < HEADER_SIZE) throw new ProtoError('short_frame', `${u8.byteLength} bytes`);
  const dv = new DataView(u8.buffer, u8.byteOffset, u8.byteLength);
  const type = dv.getUint8(0);
  if (type !== FrameType.H264 && type !== FrameType.JPEG) throw new ProtoError('bad_type', String(type));
  const flags = dv.getUint8(1);
  const captureTsMs = dv.getFloat64(8, true);
  if (!Number.isFinite(captureTsMs)) throw new ProtoError('bad_ts');
  return {
    type,
    flags: flags & KNOWN_FLAGS,
    reserved: flags & ~KNOWN_FLAGS & 0xff, // must be zero in version 1; ignored when not
    key: (flags & FrameFlag.KEY) !== 0,
    refresh: (flags & FrameFlag.REFRESH) !== 0,
    masked: (flags & FrameFlag.MASKED) !== 0,
    epoch: dv.getUint16(2, true),
    seq: dv.getUint32(4, true),
    captureTsMs,
    geomId: dv.getUint32(16, true),
    payload: u8.subarray(HEADER_SIZE),
  };
}

// The encoder exists for tests and the e2e fake server; the browser never sends binary.
export function encodeFrame({ type, flags = 0, epoch = 0, seq = 0, captureTsMs = 0, geomId = 0, payload = new Uint8Array(0) }) {
  const body = asBytes(payload);
  const out = new Uint8Array(HEADER_SIZE + body.byteLength);
  const dv = new DataView(out.buffer);
  dv.setUint8(0, type);
  dv.setUint8(1, flags & KNOWN_FLAGS);
  dv.setUint16(2, epoch & 0xffff, true);
  dv.setUint32(4, seq >>> 0, true);
  dv.setFloat64(8, captureTsMs, true);
  dv.setUint32(16, geomId >>> 0, true);
  out.set(body, HEADER_SIZE);
  return out;
}

// Sequence numbers are u32 and wrap. seqDiff(a, b) > 0 means "a is after b".
export function seqDiff(a, b) {
  return ((a >>> 0) - (b >>> 0)) | 0;
}
export function seqNext(a) {
  return (a + 1) >>> 0;
}

// ---- 5.4 client -> server text messages -------------------------------------------------

export const Mods = Object.freeze({ SHIFT: 1, CONTROL: 2, OPTION: 4, COMMAND: 8 });
const MODS_MASK = 15; // bits 16 and 32 are reserved: CapsLock and Fn never travel

export const Limits = Object.freeze({
  maxClientMessage: 16384,
  maxText: 4096,
  wheelMax: 2000,
  geomHistory: 64,
  maxVk: 127,
  fpsMin: 5,
  fpsMax: 60,
  kbpsMin: 200,
  kbpsMax: 20000,
  pasteIds: 16, // uploads per `paste` message (docs/transfer.md T4.4)
  clipFiles: 16, // files per `clip` offer
});

// Transfer identifiers (docs/transfer.md T4.1): an upload id is 16 random bytes and a download
// token 32, both base64url without padding.
const UPLOAD_ID = /^[A-Za-z0-9_-]{22}$/;
const CLIP_TOKEN = /^[A-Za-z0-9_-]{43}$/;
export const isUploadId = (v) => typeof v === 'string' && UPLOAD_ID.test(v);
export const isClipToken = (v) => typeof v === 'string' && CLIP_TOKEN.test(v);

export const CloseCode = Object.freeze({
  SESSION_ENDED: 4001, // expired, revoked or password changed
  SHUTDOWN: 4003,
  VERSION_UNSUPPORTED: 4004,
});

function num(v, name) {
  if (typeof v !== 'number' || !Number.isFinite(v)) throw new ProtoError('bad_field', name);
  return v;
}
function clamp(v, lo, hi) {
  return v < lo ? lo : v > hi ? hi : v;
}
function unit(v, name) {
  return clamp(num(v, name), 0, 1);
}
function u32(v, name) {
  num(v, name);
  if (!Number.isInteger(v) || v < 0 || v > 0xffffffff) throw new ProtoError('bad_field', name);
  return v;
}
function wheelInt(v, name) {
  return clamp(Math.trunc(num(v, name)), -Limits.wheelMax, Limits.wheelMax) || 0; // "|| 0" folds -0
}
function modBits(m) {
  return (Number(m) || 0) & MODS_MASK;
}
function codecName(c) {
  if (c !== 'h264' && c !== 'jpeg') throw new ProtoError('bad_field', 'codec');
  return c;
}

// The single lower-case Unicode scalar that `ch` may carry, or undefined when `key` is not one
// printable character (named keys such as "Enter", or characters whose lower case is longer).
export function singleScalarLower(key) {
  if (typeof key !== 'string' || key.length === 0 || key.length > 2) return undefined;
  const cp = key.codePointAt(0);
  if (String.fromCodePoint(cp) !== key) return undefined; // two BMP characters
  if (cp >= 0xd800 && cp <= 0xdfff) return undefined; // lone surrogate
  if (!isKeyCharacter(cp)) return undefined;
  const lower = key.toLowerCase();
  if ([...lower].length !== 1) return undefined;
  if (!isKeyCharacter(lower.codePointAt(0))) return undefined;
  return lower;
}

// The code points the server accepts in `k.ch`: the same set as KeyCharacterRules.isAcceptable in
// Sources/KeyholeCore/Wire/ClientMessage.swift (a character outside it is answered with bad_msg,
// and three of those close the connection). Not accepted: controls, line and paragraph
// separators, AppKit's function-key code points (U+F700-U+F8FF: on a Mac keyboard Option+Shift+K
// is U+F8FF), interlinear annotation marks, the replacement character and the non-characters.
// e2e/proto.test.mjs holds the vector both sides are checked against.
export function isKeyCharacter(cp) {
  if (!Number.isInteger(cp) || cp < 0x20 || cp > 0x10ffff) return false;
  if (cp >= 0x7f && cp <= 0x9f) return false;
  if (cp >= 0xd800 && cp <= 0xdfff) return false;
  if (cp === 0x2028 || cp === 0x2029) return false;
  if (cp >= 0xf700 && cp <= 0xf8ff) return false;
  if ((cp >= 0xfff9 && cp <= 0xfffb) || cp === 0xfffd) return false;
  if (cp >= 0xfdd0 && cp <= 0xfdef) return false;
  return (cp & 0xfffe) !== 0xfffe;
}

// Splits text into pieces of at most `maxUnits` UTF-16 units without cutting a surrogate pair.
export function splitText(s, maxUnits = Limits.maxText) {
  if (!(maxUnits >= 2)) throw new ProtoError('bad_field', 'maxUnits');
  const out = [];
  let i = 0;
  while (i < s.length) {
    let end = Math.min(i + maxUnits, s.length);
    if (end < s.length) {
      const last = s.charCodeAt(end - 1);
      if (last >= 0xd800 && last <= 0xdbff) end -= 1; // keep the pair together in the next piece
    }
    out.push(s.slice(i, end));
    i = end;
  }
  return out;
}

// Builders return plain objects with a fixed key order; `encode` turns one into the wire string.
// Values are clamped into the documented ranges; non-finite numbers throw.
export const msg = Object.freeze({
  hello({ codec, role = 'control', dpr = 1, vw, vh }) {
    if (role !== 'control' && role !== 'view') throw new ProtoError('bad_field', 'role');
    return {
      t: 'hello',
      v: PROTOCOL_VERSION,
      codec: codecName(codec),
      role,
      dpr: num(dpr, 'dpr'),
      vw: Math.round(num(vw, 'vw')),
      vh: Math.round(num(vh, 'vh')),
    };
  },
  // Only the fields that are present are sent.
  set(o) {
    const m = { t: 'set' };
    if (o.codec !== undefined) m.codec = codecName(o.codec);
    if (o.vw !== undefined) m.vw = Math.round(num(o.vw, 'vw'));
    if (o.vh !== undefined) m.vh = Math.round(num(o.vh, 'vh'));
    if (o.dpr !== undefined) m.dpr = num(o.dpr, 'dpr');
    if (o.paused !== undefined) m.paused = !!o.paused;
    if (o.audio !== undefined) {
      m.audio = !!o.audio;
      if (m.audio) {
        m.audioId = u32(o.audioId, 'audioId');
        if (!m.audioId) throw new ProtoError('bad_field', 'audioId');
      }
    }
    if (o.fps !== undefined) m.fps = clamp(Math.round(num(o.fps, 'fps')), Limits.fpsMin, Limits.fpsMax);
    if (o.scale !== undefined) {
      if (o.scale !== 0 && o.scale !== 1 && o.scale !== 2) throw new ProtoError('bad_field', 'scale');
      m.scale = o.scale;
    }
    if (o.kbps !== undefined) m.kbps = clamp(Math.round(num(o.kbps, 'kbps')), Limits.kbpsMin, Limits.kbpsMax);
    if (o.quality !== undefined) {
      if (!['host', 'saver', 'detail'].includes(o.quality) || o.fps !== undefined || o.kbps !== undefined || o.scale !== undefined) {
        throw new ProtoError('bad_field', 'quality');
      }
      m.quality = o.quality;
    }
    if (o.mode !== undefined) {
      if (o.mode !== 'background' && o.mode !== 'takeover') throw new ProtoError('bad_field', 'mode');
      m.mode = o.mode;
    }
    return m;
  },
  idr() {
    return { t: 'idr' };
  },
  resizeWindow(a, g, w, h) {
    if (a === 'restore') return { t: 'resize', a };
    if (a !== 'match') throw new ProtoError('bad_field', 'a');
    return { t: 'resize', a, g: u32(g, 'g'), w: clamp(Math.round(num(w, 'w')), 320, 3840),
             h: clamp(Math.round(num(h, 'h')), 180, 2160) };
  },
  ack(seq) {
    return { t: 'ack', seq: u32(seq, 'seq') };
  },
  ping(c) {
    return { t: 'ping', c: num(c, 'c') };
  },
  ua() {
    return { t: 'ua' };
  },
  m({ g, x, y, b = 0, mods = 0 }) {
    return { t: 'm', g: u32(g, 'g'), x: unit(x, 'x'), y: unit(y, 'y'), b: (Number(b) || 0) & 3, mods: modBits(mods) };
  },
  b({ g, x, y, btn = 0, down, n = 1, mods = 0 }) {
    if (btn !== 0 && btn !== 2) throw new ProtoError('bad_field', 'btn');
    return {
      t: 'b',
      g: u32(g, 'g'),
      x: unit(x, 'x'),
      y: unit(y, 'y'),
      btn,
      down: !!down,
      n: clamp(Math.trunc(num(n, 'n')), 1, 3),
      mods: modBits(mods),
    };
  },
  // dx, dy: CSS pixels in the DOM wheel convention (positive dy scrolls the content down).
  w({ g, x, y, dx = 0, dy = 0, mods = 0 }) {
    return {
      t: 'w',
      g: u32(g, 'g'),
      x: unit(x, 'x'),
      y: unit(y, 'y'),
      dx: wheelInt(dx, 'dx'),
      dy: wheelInt(dy, 'dy'),
      mods: modBits(mods),
    };
  },
  k({ vk, down, mods = 0, rep = false, ch }) {
    num(vk, 'vk');
    if (!Number.isInteger(vk) || vk < 0 || vk > Limits.maxVk) throw new ProtoError('bad_field', 'vk');
    const m = { t: 'k', vk, down: !!down, mods: modBits(mods), rep: !!rep };
    if (ch !== undefined) {
      if (singleScalarLower(ch) !== ch) throw new ProtoError('bad_field', 'ch');
      m.ch = ch;
    }
    return m;
  },
  text(s) {
    if (typeof s !== 'string' || s.length < 1 || s.length > Limits.maxText) throw new ProtoError('bad_field', 's');
    return { t: 'text', s };
  },
  act(a) {
    if (a !== 'release' && a !== 'restore' && a !== 'windows') throw new ProtoError('bad_field', 'a');
    return { t: 'act', a };
  },
  ctl(a) {
    if (a !== 'take' && a !== 'release') throw new ProtoError('bad_field', 'a');
    return { t: 'ctl', a };
  },
  // Asks the server to paste uploads into the target (docs/transfer.md T4.2). `n` is echoed.
  paste({ n, ids }) {
    u32(n, 'n');
    if (!Array.isArray(ids) || ids.length < 1 || ids.length > Limits.pasteIds) throw new ProtoError('bad_field', 'ids');
    if (!ids.every(isUploadId) || new Set(ids).size !== ids.length) throw new ProtoError('bad_field', 'ids');
    return { t: 'paste', n, ids: [...ids] };
  },
});

export function encode(m) {
  const s = JSON.stringify(m);
  // Every builder stays far below the cap except `text`, whose escaped form can grow.
  if (s.length > Limits.maxClientMessage && utf8Length(s) > Limits.maxClientMessage) {
    throw new ProtoError('too_long', m.t);
  }
  return s;
}

export function utf8Length(s) {
  let n = 0;
  for (let i = 0; i < s.length; i++) {
    const c = s.charCodeAt(i);
    if (c < 0x80) n += 1;
    else if (c < 0x800) n += 2;
    else if (c >= 0xd800 && c <= 0xdbff && i + 1 < s.length) {
      n += 4;
      i++;
    } else n += 3;
  }
  return n;
}

// ---- 5.5 server -> client text messages -------------------------------------------------

const isNum = (v) => typeof v === 'number' && Number.isFinite(v);
const isStr = (v) => typeof v === 'string';
const isObj = (v) => v !== null && typeof v === 'object' && !Array.isArray(v);

const isSize = (v) => isNum(v) && v >= 0;
const isClipFile = (f) => isObj(f) && isStr(f.name) && isSize(f.size) && isClipToken(f.tok);
// docs/transfer.md T4.3: the members a `clip` offer needs, by kind.
const CLIP_KINDS = {
  text: (m) => isStr(m.s),
  image: (m) => isSize(m.size) && isClipToken(m.tok),
  files: (m) => Array.isArray(m.files) && m.files.length >= 1 && m.files.length <= Limits.clipFiles && m.files.every(isClipFile),
};

const SERVER_CHECKS = {
  hello: (m) => isNum(m.v),
  config: (m) =>
    isNum(m.epoch) && m.epoch >= 0 && m.epoch <= 0xffff && isStr(m.codec) && isNum(m.w) && isNum(m.h) && m.w > 0 && m.h > 0 &&
    (m.codec === 'jpeg' || (/^avc1\.[0-9A-Fa-f]{6}$/.test(m.codec) && isStr(m.desc))),
  geom: (m) => isNum(m.g) && isNum(m.w) && isNum(m.h) && m.w > 0 && m.h > 0 && isNum(m.k) && m.k > 0 && isNum(m.ox) && isNum(m.oy),
  state: (m) => isStr(m.target) && isStr(m.session),
  pong: (m) => isNum(m.c) && isNum(m.s),
  note: (m) => isStr(m.kind) && isStr(m.why),
  attention: () => true,
  windows: (m) => Array.isArray(m.items) && m.items.length <= 8 && m.items.every(i =>
    i && typeof i.token === 'string' && /^[a-f0-9]{32}$/.test(i.token) &&
    Number.isSafeInteger(i.w) && i.w > 0 && Number.isSafeInteger(i.h) && i.h > 0),
  bye: (m) => isStr(m.why),
  err: (m) => isStr(m.code),
  paste: (m) => isNum(m.n) && typeof m.ok === 'boolean',
  clip: (m) => isNum(m.id) && isStr(m.kind) && Object.hasOwn(CLIP_KINDS, m.kind) && CLIP_KINDS[m.kind](m),
};

// Returns the message object when it is a well-formed version-1 server message, else null.
// Unknown fields are kept; unknown `t` values are rejected.
export function parseServerMessage(text) {
  let m;
  try {
    m = JSON.parse(text);
  } catch {
    return null;
  }
  if (!isObj(m) || !isStr(m.t)) return null;
  const check = Object.hasOwn(SERVER_CHECKS, m.t) ? SERVER_CHECKS[m.t] : null;
  if (!check || !check(m)) return null;
  return m;
}

export function base64ToBytes(b64) {
  const bin = atob(b64);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

// ---- clock sync (ping / pong) -----------------------------------------------------------

// `c` is the client's clock at send, `s` the server's monotonic clock at reply. The estimate
// uses the sample with the smallest round trip among the most recent ones, so one slow pong
// does not move it and slow drift between the two clocks is still followed.
export class ClockSync {
  constructor(keep = 8) {
    this.keep = keep;
    this.samples = [];
    this.rtt = null; // of the newest sample, ms
    this.offset = null; // serverClock - clientClock, ms
  }
  sample(nowMs, c, s) {
    if (!isNum(nowMs) || !isNum(c) || !isNum(s)) return false;
    const rtt = nowMs - c;
    if (rtt < 0) return false; // a pong for a ping we cannot have sent
    this.samples.push({ rtt, offset: s - (c + rtt / 2) });
    if (this.samples.length > this.keep) this.samples.shift();
    let best = this.samples[0];
    for (const x of this.samples) if (x.rtt <= best.rtt) best = x;
    this.rtt = rtt;
    this.offset = best.offset;
    return true;
  }
  serverNow(nowMs) {
    return this.offset === null ? null : nowMs + this.offset;
  }
  reset() {
    this.samples = [];
    this.rtt = null;
    this.offset = null;
  }
}
