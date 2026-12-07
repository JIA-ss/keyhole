// RFC 6455 framing shared by the raw test client and the fake server. Dependency-free.
import crypto from 'node:crypto';

export const WS_GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';
export const Op = Object.freeze({ CONT: 0, TEXT: 1, BINARY: 2, CLOSE: 8, PING: 9, PONG: 10 });

export function acceptKey(key) {
  return crypto.createHash('sha1').update(key + WS_GUID).digest('base64');
}

// One frame. `rsv` (0..7) and `fin` exist so tests can build frames a real client never sends.
export function encodeWsFrame(opcode, payload = Buffer.alloc(0), { mask = false, fin = true, rsv = 0 } = {}) {
  const body = Buffer.isBuffer(payload) ? payload : Buffer.from(payload);
  const n = body.length;
  let head;
  if (n < 126) {
    head = Buffer.from([0, n]);
  } else if (n < 65536) {
    head = Buffer.alloc(4);
    head[1] = 126;
    head.writeUInt16BE(n, 2);
  } else {
    head = Buffer.alloc(10);
    head[1] = 127;
    head.writeBigUInt64BE(BigInt(n), 2);
  }
  head[0] = (fin ? 0x80 : 0) | ((rsv & 7) << 4) | (opcode & 0x0f);
  if (!mask) return Buffer.concat([head, body]);
  head[1] |= 0x80;
  const key = crypto.randomBytes(4);
  const masked = Buffer.from(body);
  for (let i = 0; i < n; i++) masked[i] ^= key[i & 3];
  return Buffer.concat([head, key, masked]);
}

export function closePayload(code, reason = '') {
  const b = Buffer.alloc(2 + Buffer.byteLength(reason));
  b.writeUInt16BE(code, 0);
  b.write(reason, 2);
  return b;
}

// Incremental parser. push(chunk) returns the frames completed by that chunk:
// { fin, rsv, opcode, masked, payload } with the payload already unmasked.
export class WsFrameParser {
  constructor() {
    this.buf = Buffer.alloc(0);
  }
  push(chunk) {
    this.buf = this.buf.length ? Buffer.concat([this.buf, chunk]) : chunk;
    const out = [];
    for (;;) {
      const b = this.buf;
      if (b.length < 2) break;
      let n = b[1] & 0x7f;
      let off = 2;
      if (n === 126) {
        if (b.length < 4) break;
        n = b.readUInt16BE(2);
        off = 4;
      } else if (n === 127) {
        if (b.length < 10) break;
        n = Number(b.readBigUInt64BE(2));
        off = 10;
      }
      const masked = (b[1] & 0x80) !== 0;
      const need = off + (masked ? 4 : 0) + n;
      if (b.length < need) break;
      let payload = b.subarray(need - n, need);
      if (masked) {
        const key = b.subarray(off, off + 4);
        payload = Buffer.from(payload);
        for (let i = 0; i < n; i++) payload[i] ^= key[i & 3];
      }
      out.push({ fin: (b[0] & 0x80) !== 0, rsv: (b[0] >> 4) & 7, opcode: b[0] & 0x0f, masked, payload });
      this.buf = b.subarray(need);
    }
    return out;
  }
}

// Reassembles fragmented messages. feed(frame) returns { opcode, payload } for a complete data
// message or a control frame, else null.
export class WsMessageAssembler {
  constructor() {
    this.parts = null;
    this.opcode = 0;
  }
  feed(frame) {
    if (frame.opcode >= 8) return { opcode: frame.opcode, payload: frame.payload };
    if (frame.opcode !== Op.CONT) {
      this.opcode = frame.opcode;
      this.parts = [];
    }
    if (!this.parts) return null;
    this.parts.push(frame.payload);
    if (!frame.fin) return null;
    const payload = Buffer.concat(this.parts);
    this.parts = null;
    return { opcode: this.opcode, payload };
  }
}
