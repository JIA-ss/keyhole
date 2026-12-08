// A scripted stand-in for `keyhole serve`, for testing the browser client alone: it serves Web/
// with the response headers of docs/design.md 5.1 (including the Content-Security-Policy) and
// speaks the WebSocket protocol of section 5 under the test's control. It binds 127.0.0.1 only,
// checks no password, captures nothing and injects nothing. Dependency-free.
//
// It also implements the HTTP contract of docs/transfer.md T4.1 (`srv.transfer`): POST
// /transfer/put records what arrived and stores nothing; GET /transfer/get/<token> serves bytes a
// test registered, once, with the headers of the real route. There are no sessions here, so the
// session, controller and quota checks are scripted by the test (`transfer.refuse`).
import http from 'node:http';
import { createHash, randomBytes } from 'node:crypto';
import { readFile } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { Op, acceptKey, encodeWsFrame, closePayload, WsFrameParser, WsMessageAssembler } from './wsframe.mjs';
import { encodeFrame } from '../../Web/proto.js';

export const WEB_ROOT = path.join(path.dirname(fileURLToPath(import.meta.url)), '..', '..', 'Web');

const TYPES = { '.html': 'text/html; charset=utf-8', '.css': 'text/css; charset=utf-8', '.js': 'text/javascript; charset=utf-8', '.svg': 'image/svg+xml' };
const STATIC = ['login.css', 'app.css', 'app.js', 'proto.js', 'video.js', 'layout.js', 'input.js', 'keymap.js', 'winkeys.js', 'ui.js', 'transfer.js', 'favicon.svg'];

const PNG_SIGNATURE = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
const MAX_IMAGE = 33554432;

// The Content-Disposition of a download (docs/transfer.md T4.1): an ASCII fallback in which every
// byte outside [A-Za-z0-9._ -] is "_", and the UTF-8 name with everything outside RFC 5987
// attr-char percent-encoded.
export function contentDisposition(name) {
  const bytes = Buffer.from(name, 'utf8');
  let ascii = '';
  let star = '';
  for (const b of bytes) {
    const ch = String.fromCharCode(b);
    ascii += /[A-Za-z0-9._ -]/.test(ch) ? ch : '_';
    star += /[A-Za-z0-9!#$&+.^_`|~-]/.test(ch) ? ch : `%${b.toString(16).toUpperCase().padStart(2, '0')}`;
  }
  return `attachment; filename="${ascii}"; filename*=UTF-8''${star}`;
}

// The raw query as [key, undecoded value] pairs: URLSearchParams would repair invalid escapes.
function rawQuery(search) {
  return search.replace(/^\?/, '').split('&').filter(Boolean).map((part) => {
    const i = part.indexOf('=');
    return i < 0 ? [part, ''] : [part.slice(0, i), part.slice(i + 1)];
  });
}

// The decoded `name` of an upload, or null: valid percent-encoded UTF-8 of 1 to 255 bytes.
function uploadName(raw) {
  if (raw === undefined) return null;
  let name;
  try {
    name = decodeURIComponent(raw);
  } catch {
    return null;
  }
  const n = Buffer.byteLength(name, 'utf8');
  return n >= 1 && n <= 255 ? name : null;
}

export function securityHeaders(hostText) {
  return {
    'Cache-Control': 'no-store',
    'Content-Security-Policy': `default-src 'self'; connect-src 'self' ws://${hostText} wss://${hostText}; img-src 'self'; object-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'`,
    'X-Content-Type-Options': 'nosniff',
    'X-Frame-Options': 'DENY',
    'Referrer-Policy': 'same-origin',
    'Cross-Origin-Resource-Policy': 'same-origin',
    'Permissions-Policy': 'camera=(), microphone=(), geolocation=()',
  };
}

export const DEFAULT_HELLO = Object.freeze({
  t: 'hello', v: 1, server: 'fake', role: 'control', target: { name: 'Fixture', bundle: 'dev.keyhole.fixture' }, conn: 'loopback',
  caps: { input: true, rightClick: false, hover: false, takeover: false, drag: true, pointerMods: false, paste: false, copy: false, clipOut: false, upload: false },
  limits: { maxText: 4096, maxFps: 30, maxKbps: 12000, maxScale: 2, maxTransfer: 104857600 }, chords: [],
});
export const DEFAULT_STATE = Object.freeze({
  t: 'state', target: 'visible', session: 'ok', perm: { capture: true, input: true }, capture: 'running', input: 'on',
  mode: 'background', controller: true, viewers: 0,
});

class FakeClient {
  constructor(socket, server) {
    this.socket = socket;
    this.server = server;
    this.messages = []; // parsed client messages, in order
    this.waiters = [];
    this.seq = 0;
    this.closed = false;
    this.closeCode = null;
    const parser = new WsFrameParser();
    const assembler = new WsMessageAssembler();
    socket.on('data', (d) => {
      for (const frame of parser.push(d)) {
        const m = assembler.feed(frame);
        if (!m) continue;
        if (m.opcode === Op.TEXT) this.onText(m.payload.toString('utf8'));
        else if (m.opcode === Op.PING) this.write(Op.PONG, m.payload);
        else if (m.opcode === Op.CLOSE) {
          this.closeCode = m.payload.length >= 2 ? m.payload.readUInt16BE(0) : 1005;
          this.write(Op.CLOSE, m.payload.subarray(0, 2));
          socket.end();
        }
      }
    });
    socket.on('close', () => { this.closed = true; });
    socket.on('error', () => {});
  }
  write(opcode, payload) {
    if (!this.socket.destroyed) this.socket.write(encodeWsFrame(opcode, payload));
  }
  onText(text) {
    let m;
    try { m = JSON.parse(text); } catch { return; }
    this.messages.push(m);
    if (m.t === 'ping' && this.server.autoPong) this.sendJSON({ t: 'pong', c: m.c, s: performance.now() + this.server.clockOffsetMs });
    for (const w of [...this.waiters]) {
      if (w.pred(m)) {
        this.waiters.splice(this.waiters.indexOf(w), 1);
        clearTimeout(w.timer);
        w.resolve(m);
      }
    }
  }
  of(t) {
    return this.messages.filter((m) => m.t === t);
  }
  // Resolves with the first message matching `pred` that arrives from now on (or already arrived
  // when `includePast` is set).
  waitFor(pred, { ms = 3000, includePast = false } = {}) {
    if (typeof pred === 'string') {
      const t = pred;
      pred = (m) => m.t === t;
    }
    if (includePast) {
      const hit = this.messages.find(pred);
      if (hit) return Promise.resolve(hit);
    }
    return new Promise((resolve, reject) => {
      const w = { pred, resolve, timer: setTimeout(() => {
        this.waiters.splice(this.waiters.indexOf(w), 1);
        reject(new Error(`fakeserver: no matching client message within ${ms} ms; got ${JSON.stringify(this.messages.slice(-5))}`));
      }, ms) };
      this.waiters.push(w);
    });
  }
  sendJSON(obj) {
    this.write(Op.TEXT, Buffer.from(JSON.stringify(obj)));
  }
  sendText(text) {
    this.write(Op.TEXT, Buffer.from(text));
  }
  // Sends one video frame; `seq` continues per connection from 1 unless given. Returns the seq.
  sendFrame({ type, flags = 0, epoch = 1, geomId = 1, captureTsMs = performance.now() + this.server.clockOffsetMs, payload, seq }) {
    this.seq = seq === undefined ? this.seq + 1 : seq;
    this.write(Op.BINARY, Buffer.from(encodeFrame({ type, flags, epoch, seq: this.seq, captureTsMs, geomId, payload })));
    return this.seq;
  }
  // The usual opening: hello and state (overridable).
  greet(hello = {}, state = {}) {
    this.sendJSON({ ...DEFAULT_HELLO, ...hello, caps: { ...DEFAULT_HELLO.caps, ...(hello.caps || {}) } });
    this.sendJSON({ ...DEFAULT_STATE, ...state });
  }
  close(code = 1000, reason = '') {
    this.write(Op.CLOSE, closePayload(code, reason));
    this.socket.end();
  }
  // Abrupt TCP close: the browser reports 1006.
  drop() {
    this.socket.destroy();
  }
}

// Options: webRoot, hostName (the host part of the CSP's <H> and of `origin`; the listener is
// always on 127.0.0.1), autoPong.
export async function startFakeServer({ webRoot = WEB_ROOT, hostName = '127.0.0.1', autoPong = true } = {}) {
  const sockets = new Set();
  const srv = {
    port: 0,
    origin: '',
    autoPong,
    clockOffsetMs: 50000, // the "server clock" is deliberately far from the page's
    statusCode: 200, // answer of GET /api/status
    refuseWs: 0, // when set, /ws answers this status instead of upgrading
    loginClass: '', // extra body classes for /login, as the real server would add
    clients: [],
    requests: [], // { method, url, headers }
    connections: 0, // TCP connections accepted so far
    clientWaiters: [],
    transfer: {
      upload: true, // the routes exist (--allow-upload / --allow-clipboard-out)
      clipOut: true,
      maxTransfer: 104857600,
      puts: [], // one per POST /transfer/put: { method, kind, name, query, headers, length, sha256, status, error?, id?, aborted? }
      gets: [], // one per GET /transfer/get/...: { method, status, site }
      busyGets: 0, // valid downloads to answer with 429 before consuming their token
      refuse: null, // (put) => ({ status, error }) for the checks this server cannot make, or null
      delayMs: 0, // wait this long before answering an accepted upload
      offers: new Map(), // token -> { kind: 'image' | 'files', name, bytes, used }
      // Registers what GET /transfer/get/<token> sends, once.
      offer(token, { kind = 'files', name = 'image.png', bytes }) {
        srv.transfer.offers.set(token, { kind, name: kind === 'image' ? 'image.png' : name, bytes: Buffer.from(bytes), used: false });
      },
    },
    // Resolves with the next WebSocket client that connects from now on.
    nextClient(ms = 5000) {
      return new Promise((resolve, reject) => {
        const w = { resolve, timer: setTimeout(() => {
          srv.clientWaiters.splice(srv.clientWaiters.indexOf(w), 1);
          reject(new Error(`fakeserver: no WebSocket client within ${ms} ms`));
        }, ms) };
        srv.clientWaiters.push(w);
      });
    },
    url(p = '/') {
      return srv.origin + p;
    },
    async close() {
      for (const s of sockets) s.destroy();
      await new Promise((r) => server.close(r));
    },
  };

  const server = http.createServer(async (req, res) => {
    const url = new URL(req.url, 'http://x');
    srv.requests.push({ method: req.method, url: req.url, headers: req.headers });
    const headers = securityHeaders(`${hostName}:${srv.port}`);
    const send = (status, type, body, extra = {}) => {
      res.writeHead(status, { ...headers, 'Content-Type': type, 'Content-Length': Buffer.byteLength(body), ...extra });
      res.end(req.method === 'HEAD' ? undefined : body);
    };
    try {
      if (url.pathname === '/healthz') return send(200, 'text/plain', 'ok');
      if (url.pathname === '/api/status') {
        return send(srv.statusCode, 'application/json', srv.statusCode === 200 ? '{"state":{},"clients":[]}' : '{}');
      }
      if (url.pathname === '/logout' && req.method === 'POST') return send(303, 'text/plain', '', { Location: '/login' });
      if (url.pathname === '/login' && req.method === 'POST') return send(303, 'text/plain', '', { Location: '/' });
      if (url.pathname === '/ws') return send(srv.refuseWs || 426, 'text/plain', '');
      if (url.pathname === '/transfer/put') return put(req, res, url, send);
      if (url.pathname.startsWith('/transfer/get/')) return get(req, url, send);
      let file = null;
      if (url.pathname === '/') file = 'index.html';
      else if (url.pathname === '/login') file = 'login.html';
      else if (STATIC.includes(url.pathname.slice(1))) file = url.pathname.slice(1);
      if (!file || (req.method !== 'GET' && req.method !== 'HEAD')) return send(404, 'text/plain', 'not found');
      let body = await readFile(path.join(webRoot, file));
      if (file === 'login.html' && srv.loginClass) {
        body = Buffer.from(body.toString('utf8').replace('<body class="login">', `<body class="login ${srv.loginClass}">`));
      }
      return send(200, TYPES[path.extname(file)], body);
    } catch (e) {
      return send(500, 'text/plain', String(e && e.message));
    }
  });
  // POST /transfer/put: the checks of T4.1 that need no session, in the order of the real route.
  function put(req, res, url, send) {
    const tr = srv.transfer;
    if (!tr.upload) return send(404, 'text/plain', 'not found');
    const query = rawQuery(url.search);
    const kind = (query.find(([k]) => k === 'kind') || [])[1];
    const name = uploadName((query.find(([k]) => k === 'name') || [])[1]);
    const rec = { method: req.method, kind, name, query: url.search, headers: req.headers, length: 0, sha256: null, status: 0 };
    tr.puts.push(rec);
    const fail = (status, error, extra = {}) => {
      rec.status = status;
      rec.error = error;
      // Decide from the headers, then discard a bounded amount before Node closes the
      // connection. Closing immediately can turn the JSON refusal into an XHR error on Windows.
      let answered = false, discarded = 0;
      const reply = () => {
        if (answered) return;
        answered = true;
        clearTimeout(timer);
        if (!res.destroyed) send(status, 'application/json', JSON.stringify({ error }), { Connection: 'close', ...extra });
      };
      const timer = setTimeout(reply, 1000);
      req.on('data', (chunk) => { if ((discarded += chunk.length) >= 1024 * 1024) reply(); });
      req.once('end', reply);
      req.once('aborted', () => clearTimeout(timer));
      req.resume();
      if (req.readableEnded) reply();
    };
    if (req.method !== 'POST') return fail(405, 'method');
    if (req.headers.origin !== undefined && req.headers.origin !== srv.origin) return fail(403, 'origin');
    const scripted = tr.refuse ? tr.refuse(rec) : null;
    if (scripted && [401, 403].includes(scripted.status)) return fail(scripted.status, scripted.error);
    const lengthText = req.headers['content-length'];
    if (lengthText === undefined) return fail(411, 'length_required');
    const length = /^[0-9]{1,9}$/.test(lengthText) ? Number(lengthText) : -1;
    const params = query.map(([k]) => k);
    const known = params.every((k) => k === 'kind' || k === 'name') && new Set(params).size === params.length;
    const named = name !== null || (kind === 'image' && !params.includes('name')); // ignored for an image, but never malformed
    if (length < 1 || !known || (kind !== 'file' && kind !== 'image') || !named) return fail(400, 'bad_request');
    if (length > tr.maxTransfer || (kind === 'image' && length > MAX_IMAGE)) return fail(413, 'too_large');
    if (scripted) return fail(scripted.status, scripted.error, scripted.status === 429 ? { 'Retry-After': '2' } : {});
    const hash = createHash('sha256');
    let head = Buffer.alloc(0);
    req.on('data', (d) => {
      rec.length += d.length;
      hash.update(d);
      if (head.length < PNG_SIGNATURE.length) head = Buffer.concat([head, d]).subarray(0, PNG_SIGNATURE.length);
    });
    req.on('close', () => {
      if (!req.complete) rec.aborted = true;
    });
    req.on('end', () => {
      rec.sha256 = hash.digest('hex');
      if (rec.length !== length) return fail(400, 'bad_request');
      if (kind === 'image' && !head.equals(PNG_SIGNATURE)) return fail(400, 'bad_request');
      const answer = () => {
        if (res.destroyed) return;
        rec.status = 200;
        rec.id = randomBytes(16).toString('base64url');
        send(200, 'application/json', JSON.stringify({ id: rec.id, size: rec.length }));
      };
      if (tr.delayMs > 0) setTimeout(answer, tr.delayMs);
      else answer();
      return undefined;
    });
    return undefined;
  }

  // GET /transfer/get/<token>: single use; every token failure is the same 404.
  function get(req, url, send) {
    const tr = srv.transfer;
    const rec = { method: req.method, status: 0, site: req.headers['sec-fetch-site'] };
    tr.gets.push(rec);
    const done = (status, type, body, extra) => {
      rec.status = status;
      return send(status, type, body, extra);
    };
    const m = /^\/transfer\/get\/([A-Za-z0-9_-]{43})$/.exec(url.pathname);
    if (!tr.clipOut || !m || url.search) return done(404, 'text/plain', 'not found');
    if (req.method !== 'GET') return done(405, 'text/plain', 'method not allowed');
    if (rec.site !== undefined && rec.site !== 'same-origin') return done(403, 'text/plain', 'forbidden');
    const offer = tr.offers.get(m[1]);
    if (!offer || offer.used) return done(404, 'text/plain', 'not found');
    if (tr.busyGets > 0) {
      tr.busyGets -= 1;
      return done(429, 'application/json', JSON.stringify({ error: 'busy' }), { 'Retry-After': '2' });
    }
    offer.used = true; // consumed when the response starts
    return done(200, offer.kind === 'image' ? 'image/png' : 'application/octet-stream', offer.bytes,
      { 'Content-Disposition': contentDisposition(offer.name) });
  }

  server.on('connection', (s) => {
    srv.connections += 1;
    sockets.add(s);
    s.on('close', () => sockets.delete(s));
  });
  server.on('upgrade', (req, socket) => {
    srv.requests.push({ method: 'GET', url: req.url, upgrade: true, origin: req.headers.origin, host: req.headers.host, headers: req.headers });
    const key = req.headers['sec-websocket-key'];
    if (srv.refuseWs || new URL(req.url, 'http://x').pathname !== '/ws' || !key) {
      socket.end(`HTTP/1.1 ${srv.refuseWs || 404} Refused\r\nContent-Length: 0\r\nConnection: close\r\n\r\n`);
      return;
    }
    // Extensions and subprotocols are never echoed, like the real server.
    socket.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${acceptKey(key)}\r\n\r\n`);
    socket.setNoDelay(true);
    const client = new FakeClient(socket, srv);
    srv.clients.push(client);
    const w = srv.clientWaiters.shift();
    if (w) {
      clearTimeout(w.timer);
      w.resolve(client);
    }
  });
  await new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(0, '127.0.0.1', resolve);
  });
  srv.port = server.address().port;
  srv.origin = `http://${hostName}:${srv.port}`;
  return srv;
}
