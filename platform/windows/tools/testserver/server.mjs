// A stand-in for `keyhole serve`, for trying KeyholeClient.exe without a Mac. It serves the real
// web client from the repository's Web/ directory with the real response headers, asks for a
// password, sets a session cookie like the real server's loopback class, streams a test picture
// (H.264 when the page asks for it and media/pattern.h264 exists, JPEG otherwise) and records
// every input message the page sends. It binds 127.0.0.1 only and injects nothing anywhere.
//
//   node tools/testserver/server.mjs [--port 8787] [--repo <keyhole checkout>] [--password <pw>] [--icon <png path>]
//
// Test-only routes (not part of Keyhole): GET /__test/events, POST /__test/reset, POST /__test/attention,
// GET /__test/download (an attachment, to see that downloads are refused).
import http from 'node:http';
import crypto from 'node:crypto';
import { readFile } from 'node:fs/promises';
import https from 'node:https';
import { existsSync, readFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const arg = (name, fallback) => {
  const i = process.argv.indexOf(`--${name}`);
  return i > 0 && process.argv[i + 1] ? process.argv[i + 1] : fallback;
};
const PORT = Number(arg('port', '8787'));
const REPO = path.resolve(arg('repo', path.join(here, '..', '..', '..', '..')));
const PASSWORD = arg('password', 'keyhole-test-password');
const WEB = path.join(REPO, 'Web');
const iconFile = arg('icon', '');
const appIcon = iconFile ? await readFile(iconFile) : null;

const { Op, acceptKey, encodeWsFrame, closePayload, WsFrameParser, WsMessageAssembler } =
  await import(pathToFileURL(path.join(REPO, 'e2e', 'lib', 'wsframe.mjs')).href);
const { encodeFrame } = await import(pathToFileURL(path.join(WEB, 'proto.js')).href);

const TYPES = { '.html': 'text/html; charset=utf-8', '.css': 'text/css; charset=utf-8', '.js': 'text/javascript; charset=utf-8', '.svg': 'image/svg+xml' };
const STATIC = ['login.css', 'app.css', 'app.js', 'proto.js', 'video.js', 'layout.js', 'input.js', 'keymap.js', 'winkeys.js', 'ui.js', 'transfer.js', 'favicon.svg'];
const PFX = arg('tls-pfx', '');          // HTTPS like a proxied deployment: cookie "__Host-kh", Secure
const PFXPASS = arg('tls-pass', '');
const SCHEME = PFX ? 'https' : 'http';
const HOST = `${arg('host', PFX ? 'localhost' : '127.0.0.1')}:${PORT}`;
const COOKIE = PFX ? '__Host-kh' : 'kh';
const COOKIE_ATTRS = `HttpOnly; SameSite=Strict; Path=/${PFX ? '; Secure' : ''}`;
const OTHER = `http://${arg('other-host', 'localhost')}:${PORT + 1}`; // "another site", for the lock-down tests
const headersFor = () => ({
  'Cache-Control': 'no-store',
  'Content-Security-Policy': `default-src 'self'; connect-src 'self' ws://${HOST} wss://${HOST}; img-src 'self'; object-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'`,
  'X-Content-Type-Options': 'nosniff',
  'X-Frame-Options': 'DENY',
  'Referrer-Policy': 'same-origin',
  'Cross-Origin-Resource-Policy': 'same-origin',
  'Permissions-Policy': 'camera=(), microphone=(), geolocation=()',
});

// ---- media --------------------------------------------------------------------------------

const W = 1280;
const H = 800;
const jpegFile = path.join(here, 'media', 'pattern.jpg');
const h264File = path.join(here, 'media', 'pattern.h264');
const jpeg = existsSync(jpegFile) ? readFileSync(jpegFile) : null;

// Annex B -> access units of AVCC NALs, plus the avcC description, for the page's VideoDecoder.
function loadH264(file) {
  if (!existsSync(file)) return null;
  const b = readFileSync(file);
  const nals = [];
  let i = 0;
  let start = -1;
  while (i + 3 <= b.length) {
    const three = b[i] === 0 && b[i + 1] === 0 && b[i + 2] === 1;
    if (three) {
      if (start >= 0) nals.push(b.subarray(start, i > 0 && b[i - 1] === 0 ? i - 1 : i));
      start = i + 3;
      i += 3;
    } else {
      i += 1;
    }
  }
  if (start >= 0) nals.push(b.subarray(start));
  let sps = null;
  let pps = null;
  const units = [];
  let current = null;
  for (const nal of nals) {
    const type = nal[0] & 0x1f;
    if (type === 7) { sps = sps || nal; continue; }
    if (type === 8) { pps = pps || nal; continue; }
    if (type !== 1 && type !== 5) continue; // SEI, AUD: not needed
    const firstMbZero = (nal[1] & 0x80) !== 0; // first_mb_in_slice == 0 -> a new picture
    if (!current || firstMbZero) {
      current = { key: type === 5, parts: [] };
      units.push(current);
    }
    const len = Buffer.alloc(4);
    len.writeUInt32BE(nal.length);
    current.parts.push(len, nal);
  }
  if (!sps || !pps || units.length === 0 || !units[0].key) return null;
  const desc = Buffer.concat([
    Buffer.from([1, sps[1], sps[2], sps[3], 0xff, 0xe1, sps.length >> 8, sps.length & 0xff]), sps,
    Buffer.from([1, pps.length >> 8, pps.length & 0xff]), pps,
  ]);
  const hex = (v) => v.toString(16).padStart(2, '0').toUpperCase();
  return {
    codec: `avc1.${hex(sps[1])}${hex(sps[2])}${hex(sps[3])}`,
    desc: desc.toString('base64'),
    units: units.map((u) => ({ key: u.key, data: Buffer.concat(u.parts) })),
  };
}
const h264 = loadH264(h264File);

// ---- state for the tests ------------------------------------------------------------------

const sessions = new Set();
const test = { events: [], requests: [], reports: [], otherHits: [], wsConnections: 0, logins: { ok: 0, wrong: 0 } };
const viewers = new Set();
const record = (m) => {
  if (m.t === 'ping' || m.t === 'ack' || m.t === 'ua') return;
  test.events.push({ at: Date.now(), ...m });
  if (test.events.length > 5000) test.events.shift();
};

function sessionOf(req) {
  const m = new RegExp(`(?:^|;\\s*)${COOKIE}=([^;]+)`).exec(req.headers.cookie || '');
  return m && sessions.has(m[1]) ? m[1] : null;
}
function readBody(req, limit = 8192) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let n = 0;
    req.on('data', (d) => {
      n += d.length;
      if (n > limit) reject(new Error('too large'));
      else chunks.push(d);
    });
    req.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
    req.on('error', reject);
  });
}

// ---- HTTP ---------------------------------------------------------------------------------

const handler = async (req, res) => {
  const url = new URL(req.url, 'http://x');
  test.requests.push({ at: Date.now(), method: req.method, path: url.pathname });
  if (test.requests.length > 5000) test.requests.shift();
  const send = (status, type, body, extra = {}) => {
    res.writeHead(status, { ...headersFor(), 'Content-Type': type, 'Content-Length': Buffer.byteLength(body), ...extra });
    res.end(req.method === 'HEAD' ? undefined : body);
  };
  const loginPage = async (status, cls) => {
    let body = await readFile(path.join(WEB, 'login.html'), 'utf8');
    if (cls) body = body.replace('<body class="login">', `<body class="login ${cls}">`);
    send(status, TYPES['.html'], body);
  };
  try {
    const p = url.pathname;
    if (p === '/healthz') return send(200, 'text/plain', 'ok');
    if (p === '/__test/events') return send(200, 'application/json', JSON.stringify(test));
    if (p === '/__test/attention' && req.method === 'POST') {
      for (const emit of viewers) emit({ t: 'attention' });
      return send(200, 'application/json', JSON.stringify({ viewers: viewers.size }));
    }
    if (p === '/__test/reset' && req.method === 'POST') {
      test.events = [];
      test.requests = [];
      test.reports = [];
      test.otherHits = [];
      return send(200, 'text/plain', 'ok');
    }
    if (p === '/__test/download') {
      return send(200, 'application/octet-stream', 'this file must never reach the disk\n', { 'Content-Disposition': 'attachment; filename="keyhole-test-download.bin"' });
    }
    if (p === '/__test/report' && req.method === 'POST') {
      test.reports.push({ at: Date.now(), ...JSON.parse(await readBody(req)) });
      return send(200, 'text/plain', 'ok');
    }
    if (p === '/__test/redirect') return send(302, 'text/plain', '', { Location: `${OTHER}/redirected` });
    if (p === '/__test/links') {
      // A page that tries to leave the origin in every way; its CSP is open on purpose so
      // that what stops it is the host program, not the policy.
      return send(200, TYPES['.html'], `<!doctype html><meta charset="utf-8"><title>lock-down test</title>
<body style="background:#123;color:#fff;font:20px sans-serif"><h1>LOCK-DOWN TEST PAGE</h1><pre id="out"></pre>
<a id="ext" href="${OTHER}/link">external link</a>
<script src="/__test/links.js" data-other="${OTHER}"></script>`, { 'Content-Security-Policy': "default-src * 'unsafe-inline' data: blob: ws: wss:" });
    }
    if (p === '/__test/links.js') return send(200, TYPES['.js'], await readFile(path.join(here, 'links.js')));
    if (p === '/login' && req.method === 'POST') {
      const form = new URLSearchParams(await readBody(req));
      if (form.get('password') !== PASSWORD) {
        test.logins.wrong += 1;
        return loginPage(401, 's-wrong');
      }
      test.logins.ok += 1;
      const token = crypto.randomBytes(32).toString('base64url');
      sessions.add(token);
      // Like the real loopback class: a session cookie, no Max-Age.
      return send(303, 'text/plain', '', { Location: '/', 'Set-Cookie': `${COOKIE}=${token}; ${COOKIE_ATTRS}` });
    }
    if (p === '/logout' && req.method === 'POST') {
      const s = sessionOf(req);
      if (s) sessions.delete(s);
      return send(303, 'text/plain', '', { Location: '/login', 'Set-Cookie': `${COOKIE}=; ${COOKIE_ATTRS}; Max-Age=0` });
    }
    if (req.method !== 'GET' && req.method !== 'HEAD') return send(405, 'text/plain', 'method not allowed');
    if (p === '/login') return loginPage(200, '');
    if (p === '/') {
      if (!sessionOf(req)) return send(303, 'text/plain', '', { Location: '/login' });
      return send(200, TYPES['.html'], await readFile(path.join(WEB, 'index.html')));
    }
    if (p === '/api/status') {
      if (!sessionOf(req)) return send(401, 'application/json', '{}');
      return send(200, 'application/json', '{"state":{},"clients":0}');
    }
    if (p === '/api/app-icon.png') {
      if (req.method !== 'GET' && req.method !== 'HEAD') return send(405, 'text/plain', 'method not allowed', { Allow: 'GET, HEAD' });
      if (!sessionOf(req)) return send(401, 'text/plain', 'sign in first');
      if (!appIcon) return send(404, 'text/plain', 'app icon unavailable');
      return send(200, 'image/png', appIcon);
    }
    if (STATIC.includes(p.slice(1))) return send(200, TYPES[path.extname(p)], await readFile(path.join(WEB, p.slice(1))));
    return send(404, 'text/plain', 'not found');
  } catch (e) {
    return send(500, 'text/plain', String(e && e.message));
  }
};
const server = PFX
  ? https.createServer({ pfx: readFileSync(PFX), passphrase: PFXPASS }, handler)
  : http.createServer(handler);

// "Another site": every request that gets here left the configured origin.
http.createServer((req, res) => {
  test.otherHits.push({ at: Date.now(), method: req.method, path: req.url, upgrade: false });
  res.writeHead(200, { 'Content-Type': 'text/html', 'Access-Control-Allow-Origin': '*' });
  res.end('<h1>OTHER SITE - this must never be shown</h1>');
}).on('upgrade', (req, socket) => {
  test.otherHits.push({ at: Date.now(), method: 'WS', path: req.url, upgrade: true });
  socket.end('HTTP/1.1 403 Refused\r\nContent-Length: 0\r\nConnection: close\r\n\r\n');
}).listen(PORT + 1, '127.0.0.1');

// ---- WebSocket ----------------------------------------------------------------------------

const HELLO = {
  t: 'hello', v: 1, server: 'keyholeclient-testserver', role: 'control', target: { name: 'Test pattern', bundle: 'dev.keyhole.testserver' }, conn: 'loopback',
  caps: { input: true, rightClick: true, hover: true, takeover: false, drag: true, pointerMods: true, paste: false, copy: false },
  limits: { maxText: 4096, maxFps: 30, maxKbps: 12000, maxScale: 2 }, chords: [],
};
const STATE = {
  t: 'state', target: 'visible', session: 'ok', perm: { capture: true, input: true }, capture: 'running', input: 'on',
  mode: 'background', controller: true, viewers: 0, windowMatched: false, windowFollowing: false,
};

server.on('upgrade', (req, socket) => {
  const refuse = (status) => socket.end(`HTTP/1.1 ${status} Refused\r\nContent-Length: 0\r\nConnection: close\r\n\r\n`);
  const key = req.headers['sec-websocket-key'];
  if (new URL(req.url, 'http://x').pathname !== '/ws' || !key) return refuse(404);
  if (!sessionOf(req)) return refuse(401);
  if (req.headers.origin !== `${SCHEME}://${HOST}`) return refuse(403);
  socket.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${acceptKey(key)}\r\n\r\n`);
  socket.setNoDelay(true);
  test.wsConnections += 1;

  const parser = new WsFrameParser();
  const assembler = new WsMessageAssembler();
  let seq = 0;
  let timer = null;
  let following = false;
  const write = (opcode, payload) => { if (!socket.destroyed) socket.write(encodeWsFrame(opcode, payload)); };
  const json = (o) => write(Op.TEXT, Buffer.from(JSON.stringify(o)));
  const frame = (type, flags, payload) => {
    seq += 1;
    write(Op.BINARY, Buffer.from(encodeFrame({ type, flags, epoch: 1, seq, captureTsMs: performance.now(), geomId: 1, payload })));
  };

  const start = (codec) => {
    viewers.add(json);
    const useH264 = codec === 'h264' && h264;
    json({ ...HELLO, codec: useH264 ? 'h264' : 'jpeg' });
    json(STATE);
    json({ t: 'geom', g: 1, w: W, h: H, k: 1, ox: 0, oy: 0 });
    if (useH264) {
      json({ t: 'config', epoch: 1, codec: h264.codec, w: W, h: H, desc: h264.desc });
      let i = 0;
      timer = setInterval(() => {
        if (socket.writableLength > 4 * 1024 * 1024) return; // the page is not reading
        const u = h264.units[i];
        frame(1, u.key ? 1 : 0, u.data);
        i = (i + 1) % h264.units.length;
        // The clip starts with an IDR, so the loop restarts cleanly.
      }, 33);
    } else if (jpeg) {
      json({ t: 'config', epoch: 1, codec: 'jpeg', w: W, h: H });
      frame(2, 1, jpeg);
      timer = setInterval(() => frame(2, 1 | 2, jpeg), 1000);
    }
  };

  socket.on('data', (d) => {
    for (const f of parser.push(d)) {
      const m = assembler.feed(f);
      if (!m) continue;
      if (m.opcode === Op.PING) write(Op.PONG, m.payload);
      else if (m.opcode === Op.CLOSE) {
        write(Op.CLOSE, m.payload.subarray(0, 2));
        socket.end();
      } else if (m.opcode === Op.TEXT) {
        let o;
        try { o = JSON.parse(m.payload.toString('utf8')); } catch { continue; }
        record(o);
        if (o.t === 'hello') start(o.codec);
        else if (o.t === 'ping') json({ t: 'pong', c: o.c, s: performance.now() });
        else if (o.t === 'resize' && ['follow', 'update', 'restore'].includes(o.a)) {
          if (o.a === 'follow') following = true;
          if (o.a === 'restore') following = false;
          json({ ...STATE, windowMatched: following, windowFollowing: following });
          json({ t: 'resizeResult', a: o.a });
        }
      }
    }
  });
  const stop = () => { viewers.delete(json); if (timer) clearInterval(timer); timer = null; };
  socket.on('close', stop);
  socket.on('error', stop);
  void closePayload;
});

server.listen(PORT, '127.0.0.1', () => {
  console.log(`keyhole test server on ${SCHEME}://${HOST}`);
  console.log(`web client from ${WEB}; h264 clip: ${h264 ? `${h264.units.length} frames, ${h264.codec}` : 'none'}; jpeg: ${jpeg ? 'yes' : 'none'}`);
});
