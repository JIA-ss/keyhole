// Raw HTTP and WebSocket client over node:net for protocol tests: it can send what a browser
// never would (wrong Origin or Host, unmasked or oversized frames, slow headers) and it sees the
// exact status line and headers of a refused upgrade. Dependency-free.
import net from 'node:net';
import crypto from 'node:crypto';
import { Op, acceptKey, encodeWsFrame, closePayload, WsFrameParser, WsMessageAssembler } from './wsframe.mjs';

function parseHead(text) {
  const lines = text.split('\r\n');
  const [version, status, ...reason] = lines[0].split(' ');
  const headers = {};
  for (const line of lines.slice(1)) {
    const i = line.indexOf(':');
    if (i < 0) continue;
    const k = line.slice(0, i).trim().toLowerCase();
    const v = line.slice(i + 1).trim();
    headers[k] = k in headers ? [].concat(headers[k], v) : v;
  }
  return { version, status: Number(status), reason: reason.join(' '), headers };
}

// Sends raw bytes and resolves with what came back until the peer closed or `ms` passed:
// { status, headers, body, raw, closed }. `request` is a string or Buffer, or an array of
// [chunk, delayMs] pairs for slow-sender tests.
export function rawRequest({ port, host = '127.0.0.1', request, ms = 3000 }) {
  return new Promise((resolve) => {
    const s = net.connect(port, host);
    let raw = Buffer.alloc(0);
    let closed = false;
    const timers = [];
    const done = () => {
      for (const t of timers) clearTimeout(t);
      s.destroy();
      const i = raw.indexOf('\r\n\r\n');
      const head = i >= 0 ? parseHead(raw.subarray(0, i).toString('latin1')) : { status: 0, headers: {} };
      resolve({ ...head, body: i >= 0 ? raw.subarray(i + 4) : Buffer.alloc(0), raw, closed });
    };
    timers.push(setTimeout(done, ms));
    s.on('connect', () => {
      if (Array.isArray(request)) {
        let at = 0;
        for (const [chunk, delay] of request) {
          at += delay;
          timers.push(setTimeout(() => { if (!s.destroyed) s.write(chunk); }, at));
        }
      } else {
        s.write(request);
      }
    });
    s.on('data', (d) => { raw = Buffer.concat([raw, d]); });
    s.on('close', () => { closed = true; done(); });
    s.on('error', () => {});
  });
}

// Opens /ws with full control over the handshake. Resolves after the response head arrived:
// { status, headers, acceptOk, open } plus, when open:
//   messages   every received message { text } | { binary } | { close: { code, reason } } | { ping } | { pong }
//   next(pred, ms), send(text), sendBinary(buf), sendFrame(opcode, payload, opts), close(code), destroy()
export function wsConnect({ port, host = '127.0.0.1', path = '/ws', headers = {}, origin, cookie, hostHeader, autoPong = true }) {
  return new Promise((resolve, reject) => {
    const s = net.connect(port, host);
    const key = crypto.randomBytes(16).toString('base64');
    const parser = new WsFrameParser();
    const assembler = new WsMessageAssembler();
    const waiters = [];
    let buf = Buffer.alloc(0);
    let upgraded = false;
    const api = {
      socket: s, status: 0, headers: {}, acceptOk: false, open: false, closed: false, messages: [],
      // Resolves with the first message (already received or future) matching `pred`.
      next(pred = () => true, ms = 3000) {
        return new Promise((res, rej) => {
          const i = api.messages.findIndex((m) => !m.taken && pred(m));
          if (i >= 0) {
            api.messages[i].taken = true;
            res(api.messages[i]);
            return;
          }
          const w = { pred, res, timer: setTimeout(() => {
            waiters.splice(waiters.indexOf(w), 1);
            rej(new Error('wsclient: timeout waiting for a message'));
          }, ms) };
          waiters.push(w);
        });
      },
      nextJson(type, ms) {
        return api.next((m) => m.json && m.json.t === type, ms).then((m) => m.json);
      },
      sendFrame(opcode, payload, opts = {}) {
        if (!s.destroyed) s.write(encodeWsFrame(opcode, payload, { mask: true, ...opts }));
      },
      send(text) {
        api.sendFrame(Op.TEXT, Buffer.from(typeof text === 'string' ? text : JSON.stringify(text)));
      },
      sendBinary(b) {
        api.sendFrame(Op.BINARY, b);
      },
      close(code = 1000, reason = '') {
        api.sendFrame(Op.CLOSE, closePayload(code, reason));
      },
      destroy() {
        s.destroy();
      },
      // Resolves when the TCP connection has ended.
      ended: null,
    };
    api.ended = new Promise((res) => s.on('close', () => { api.closed = true; res(); }));
    const deliver = (m) => {
      // `onMessage` sees every message first; returning true keeps it out of `messages`, so a
      // long-running stream test does not hold every frame twice.
      if (api.onMessage && api.onMessage(m) === true) return;
      api.messages.push(m);
      const i = waiters.findIndex((w) => w.pred(m));
      if (i >= 0) {
        const [w] = waiters.splice(i, 1);
        clearTimeout(w.timer);
        m.taken = true;
        w.res(m);
      }
    };
    s.on('connect', () => {
      const h = {
        Host: hostHeader ?? `${host}:${port}`,
        Upgrade: 'websocket',
        Connection: 'keep-alive, Upgrade',
        'Sec-WebSocket-Key': key,
        'Sec-WebSocket-Version': '13',
        ...(origin === null ? {} : { Origin: origin ?? `http://${host}:${port}` }),
        ...(cookie ? { Cookie: cookie } : {}),
        ...headers,
      };
      const lines = Object.entries(h).filter(([, v]) => v !== undefined && v !== null).map(([k, v]) => `${k}: ${v}`);
      s.write(`GET ${path} HTTP/1.1\r\n${lines.join('\r\n')}\r\n\r\n`);
    });
    s.on('data', (d) => {
      if (!upgraded) {
        buf = Buffer.concat([buf, d]);
        const i = buf.indexOf('\r\n\r\n');
        if (i < 0) return;
        const head = parseHead(buf.subarray(0, i).toString('latin1'));
        d = buf.subarray(i + 4);
        upgraded = true;
        api.status = head.status;
        api.headers = head.headers;
        api.acceptOk = head.headers['sec-websocket-accept'] === acceptKey(key);
        api.open = head.status === 101;
        api.body = api.open ? Buffer.alloc(0) : d;
        resolve(api);
        if (!api.open) return;
      }
      for (const frame of parser.push(d)) {
        const m = assembler.feed(frame);
        if (!m) continue;
        if (m.opcode === Op.TEXT) {
          const text = m.payload.toString('utf8');
          let json = null;
          try { json = JSON.parse(text); } catch { /* not JSON */ }
          deliver({ text, json });
        } else if (m.opcode === Op.BINARY) {
          deliver({ binary: m.payload });
        } else if (m.opcode === Op.CLOSE) {
          deliver({ close: { code: m.payload.length >= 2 ? m.payload.readUInt16BE(0) : 1005, reason: m.payload.subarray(2).toString('utf8') } });
        } else if (m.opcode === Op.PING) {
          if (autoPong) api.sendFrame(Op.PONG, m.payload);
          deliver({ ping: m.payload });
        } else if (m.opcode === Op.PONG) {
          deliver({ pong: m.payload });
        }
      }
    });
    s.on('error', (e) => { if (!upgraded) reject(e); });
    s.on('close', () => { if (!upgraded) reject(new Error('wsclient: closed before the response head')); });
  });
}

// POST /login with a urlencoded password; returns { status, cookies: ['name=value', ...], headers }.
export async function login({ port, host = '127.0.0.1', password, headers = {} }) {
  const body = `password=${encodeURIComponent(password)}`;
  const r = await rawRequest({
    port, host,
    request: `POST /login HTTP/1.1\r\nHost: ${host}:${port}\r\nOrigin: http://${host}:${port}\r\nContent-Type: application/x-www-form-urlencoded\r\n` +
      `Content-Length: ${Buffer.byteLength(body)}\r\nConnection: close\r\n${Object.entries(headers).map(([k, v]) => `${k}: ${v}\r\n`).join('')}\r\n${body}`,
  });
  const set = [].concat(r.headers['set-cookie'] || []);
  return { status: r.status, headers: r.headers, cookies: set.map((c) => c.split(';')[0]), setCookie: set };
}
