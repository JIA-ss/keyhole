// Protocol tests against the real `keyhole` binary (design section 16, tier 1b): HTTP rules, login,
// cookies, the WebSocket control protocol and test-pattern frames.
//
//   swift build && node --test e2e/
//
// Every server listens on 127.0.0.1 with a random port, keeps its state in a temporary directory
// and streams the built-in test pattern (`--test-pattern`); nothing is captured and no input is
// delivered to any application. Time-dependent rules are crossed with the `--test-hooks` clock.
import test, { before, after, describe } from 'node:test';
import assert from 'node:assert/strict';
import { cpSync, existsSync, mkdtempSync, readFileSync, rmSync, statSync, appendFileSync, readdirSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { rawRequest, wsConnect } from './lib/wsclient.mjs';
import { Op } from './lib/wsframe.mjs';
import { jpegInfo, jpegComplete } from './lib/decode.mjs';
import {
  findBinary, startServer, runCli, http, signIn, advanceClock, frameHeader, makeStateDir, freePort, repoRoot,
  PASSWORD, LAN_PASSWORD,
} from './lib/server.mjs';

const skip = findBinary() ? false : 'keyhole binary not found: run "swift build" first';
const opts = { skip, timeout: 60000 };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const HELLO = { t: 'hello', v: 1, codec: 'jpeg', role: 'control', dpr: 1, vw: 800, vh: 600 };

// Opens /ws with a session and completes the hello exchange.
async function openClient(server, cookie, { hello = {}, headers = {}, autoPong = true } = {}) {
  const ws = await wsConnect({ port: server.port, cookie, headers, autoPong });
  assert.equal(ws.status, 101, 'upgrade accepted');
  assert.ok(ws.acceptOk, 'Sec-WebSocket-Accept matches the key');
  ws.send({ ...HELLO, ...hello });
  ws.hello = await ws.nextJson('hello');
  return ws;
}

const nextBinary = (ws, ms) => ws.next((m) => m.binary, ms).then((m) => frameHeader(m.binary));
const nextClose = (ws, ms) => ws.next((m) => m.close, ms).then((m) => m.close);

function assertSecurityHeaders(r, what) {
  assert.equal(r.headers['cache-control'], 'no-store', `${what}: cache-control`);
  assert.equal(r.headers['x-content-type-options'], 'nosniff', `${what}: nosniff`);
  assert.equal(r.headers['x-frame-options'], 'DENY', `${what}: frame options`);
  assert.equal(r.headers['referrer-policy'], 'same-origin', `${what}: referrer policy`);
  const csp = r.headers['content-security-policy'] || '';
  assert.match(csp, /default-src 'self'/, `${what}: csp`);
  assert.match(csp, /frame-ancestors 'none'/, `${what}: csp`);
  assert.match(csp, /object-src 'none'/, `${what}: csp`);
  assert.doesNotMatch(csp, /unsafe-inline|unsafe-eval|\*/, `${what}: csp has no wildcards`);
}

// ---- HTTP ----------------------------------------------------------------------------------

describe('http', opts, () => {
  let srv;
  before(async () => { if (!skip) srv = await startServer(); });
  after(async () => { if (srv) await srv.stop(); });

  test('listens on loopback only and says so', opts, () => {
    assert.match(srv.stderr(), new RegExp(`listening on http://127\\.0\\.0\\.1:${srv.port}/`));
  });

  test('a foreign Host is 421 before routing, also with a matching Origin', opts, async () => {
    const upgrade = { Upgrade: 'websocket', Connection: 'Upgrade', 'Sec-WebSocket-Version': '13', 'Sec-WebSocket-Key': 'dGhlIHNhbXBsZSBub25jZQ==' };
    const cases = [
      { path: '/healthz', headers: { Host: 'evil.example.com' } },
      { path: '/login', headers: { Host: `evil.example.com:${srv.port}` } },
      { method: 'POST', path: '/login', body: `password=${encodeURIComponent(PASSWORD)}`, headers: { Host: 'evil.example.com', Origin: 'http://evil.example.com' } },
      { path: '/ws', headers: { Host: 'evil.example.com', Origin: 'http://evil.example.com', ...upgrade } },
      { path: '/', headers: { Host: `127.0.0.1:${srv.port + 1}` } },
      { path: '/', headers: { Host: `192.0.2.7:${srv.port}` } },
      { path: '/app.js', headers: { Host: `localhost.example.com:${srv.port}` } },
    ];
    for (const c of cases) {
      const r = await http(srv, c);
      assert.equal(r.status, 421, `${c.method || 'GET'} ${c.path} with Host ${c.headers.Host}`);
      assert.equal(r.headers.connection, 'close');
      assert.equal(r.setCookie.length, 0);
      assertSecurityHeaders(r, '421');
    }
    for (const host of [`localhost:${srv.port}`, `127.0.0.1:${srv.port}`, `LOCALHOST:${srv.port}`]) {
      assert.equal((await http(srv, { path: '/healthz', headers: { Host: host } })).status, 200, host);
    }
  });

  test('every response carries the security headers and no-store', opts, async () => {
    const { cookie } = await signIn(srv);
    const cases = [
      [{ path: '/healthz' }, 200], [{ path: '/login' }, 200], [{ path: '/' }, 303], [{ path: '/', headers: { Cookie: cookie } }, 200],
      [{ path: '/app.js' }, 200], [{ path: '/app.css' }, 200], [{ path: '/favicon.svg' }, 200], [{ path: '/missing' }, 404],
      [{ path: '/api/status' }, 401], [{ path: '/api/status', headers: { Cookie: cookie } }, 200], [{ path: '/ws' }, 401],
      [{ method: 'POST', path: '/healthz', body: '' }, 405],
    ];
    for (const [request, status] of cases) {
      const r = await http(srv, request);
      assert.equal(r.status, status, `${request.method || 'GET'} ${request.path}`);
      assertSecurityHeaders(r, request.path);
      assert.match(r.headers['content-security-policy'], new RegExp(`connect-src 'self' ws://127\\.0\\.0\\.1:${srv.port}`));
    }
  });

  test('pages and static files', opts, async () => {
    const login = await http(srv, { path: '/login' });
    assert.match(login.headers['content-type'], /^text\/html/);
    assert.match(login.text, /<body class="login">/);
    assert.match(login.text, /<form[^>]+method="post"/i);
    assert.doesNotMatch(login.text, /<script/i, 'the sign-in page has no script');

    assert.equal((await http(srv, { path: '/' })).headers.location, '/login');
    for (const name of ['app.js', 'proto.js', 'video.js', 'layout.js', 'input.js', 'keymap.js', 'winkeys.js', 'ui.js', 'transfer.js']) {
      const r = await http(srv, { path: `/${name}` });
      assert.equal(r.status, 200, name);
      assert.match(r.headers['content-type'], /^text\/javascript/, name);
      assert.deepEqual(r.body, readFileSync(path.join(repoRoot, 'Web', name)), `${name} is the file in Web/`);
    }
    assert.match((await http(srv, { path: '/app.css' })).headers['content-type'], /^text\/css/);
    for (const p of ['/index.html', '/login.html', '/../Package.swift', '/%2e%2e/Package.swift', '/app.js/', '/APP.JS', '/.git/config', '/api/test/nope']) {
      assert.equal((await http(srv, { path: p })).status, 404, p);
    }
    const head = await http(srv, { method: 'HEAD', path: '/login' });
    assert.equal(head.status, 200);
    assert.equal(head.body.length, 0);
    assert.equal(Number(head.headers['content-length']), login.body.length);
  });

  test('requests a proxy and the server could read differently are refused', opts, async () => {
    const host = `Host: ${srv.host}\r\n`;
    const shapes = [
      ['two Content-Length', `POST /login HTTP/1.1\r\n${host}Content-Length: 5\r\nContent-Length: 6\r\n\r\nhello`, 400],
      ['Content-Length and Transfer-Encoding', `POST /login HTTP/1.1\r\n${host}Content-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\nhello`, 400],
      ['Transfer-Encoding alone', `POST /login HTTP/1.1\r\n${host}Transfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n`, 400],
      ['two Host fields', `GET /healthz HTTP/1.1\r\n${host}${host}\r\n`, 400],
      ['no Host', 'GET /healthz HTTP/1.1\r\n\r\n', 421],
      ['folded header', `GET /healthz HTTP/1.1\r\n${host} continued: x\r\n\r\n`, 400],
      ['space before the colon', `GET /healthz HTTP/1.1\r\n${host}X-Thing : 1\r\n\r\n`, 400],
      ['bare LF line ends', `GET /healthz HTTP/1.1\n${host.replace('\r\n', '\n')}\n`, 400],
      ['absolute-form target', `GET http://${srv.host}/healthz HTTP/1.1\r\n${host}\r\n`, 400],
      ['HTTP/1.0', `GET /healthz HTTP/1.0\r\n${host}\r\n`, 400],
      ['unsupported method', `DELETE /healthz HTTP/1.1\r\n${host}\r\n`, 405],
      ['body too large', `POST /login HTTP/1.1\r\n${host}Content-Length: 100000\r\n\r\n`, 413],
      ['head too large', `GET /healthz HTTP/1.1\r\n${host}X-Pad: ${'a'.repeat(20000)}\r\n\r\n`, 431],
    ];
    for (const [name, request, status] of shapes) {
      const r = await rawRequest({ port: srv.port, request });
      assert.equal(r.status, status, name);
      assert.equal(r.headers.connection, 'close', name);
      assert.equal(r.headers['cache-control'], 'no-store', name);
      assert.ok(r.closed, `${name}: connection closed`);
    }
    // Nothing after a refused request is answered.
    const smuggled = await rawRequest({
      port: srv.port,
      request: `POST /login HTTP/1.1\r\n${host}Content-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\nGET /healthz HTTP/1.1\r\n${host}\r\n`,
    });
    assert.equal(smuggled.raw.toString('latin1').split('HTTP/1.1 ').length - 1, 1, 'exactly one response');
  });

  test('a request head that does not arrive within 5 s is answered with 408', { ...opts, timeout: 20000 }, async () => {
    const started = Date.now();
    const r = await rawRequest({ port: srv.port, request: [[`GET /healthz HTTP/1.1\r\nHost: ${srv.host}\r\n`, 0], ['X-Slow: 1\r\n', 2000], ['X-Slow: 2\r\n', 2000]], ms: 9000 });
    const took = Date.now() - started;
    assert.equal(r.status, 408);
    assert.ok(r.closed);
    assert.ok(took >= 4500 && took < 7500, `answered after ${took} ms; the deadline is absolute, not per byte`);
  });

  test('keep-alive serves several requests on one connection', opts, async () => {
    const one = `GET /healthz HTTP/1.1\r\nHost: ${srv.host}\r\n\r\n`;
    const r = await rawRequest({ port: srv.port, request: one + one + `GET /healthz HTTP/1.1\r\nHost: ${srv.host}\r\nConnection: close\r\n\r\n` });
    assert.equal(r.raw.toString('latin1').split('HTTP/1.1 200 OK').length - 1, 3);
    assert.ok(r.closed);
  });

  test('test routes exist only with --test-hooks', opts, async () => {
    assert.equal((await http(srv, { path: '/api/test/stats' })).status, 200);
    const plain = await startServer({ testHooks: false });
    try {
      assert.equal((await http(plain, { path: '/api/test/stats' })).status, 404);
      assert.equal((await http(plain, { method: 'POST', path: '/api/test/clock?advance=10', body: '' })).status, 404);
      assert.equal((await http(plain, { path: '/api/test/input-log' })).status, 404);
    } finally {
      await plain.stop();
    }
  });
});

// ---- login ---------------------------------------------------------------------------------

describe('login', opts, () => {
  let srv;
  before(async () => { if (!skip) srv = await startServer(); });
  after(async () => { if (srv) await srv.stop(); });

  test('the right password opens a session with a host-only HttpOnly SameSite=Strict cookie', opts, async () => {
    const r = await signIn(srv);
    assert.equal(r.status, 303);
    assert.equal(r.headers.location, '/');
    assert.equal(r.setCookie.length, 2);
    const session = r.setCookie.find((c) => c.startsWith('kh='));
    assert.ok(session, 'the loopback session cookie is called kh');
    const attributes = session.split('; ').slice(1);
    assert.deepEqual([...attributes].sort(), ['HttpOnly', 'Path=/', 'SameSite=Strict']);
    assert.match(session, /^kh=[A-Za-z0-9_-]{43};/, '32 random bytes, base64url');
    const device = r.setCookie.find((c) => c.startsWith('khd='));
    // Version 2: the marker names the request class it was earned on ("o" = loopback) under the MAC,
    // so that one earned with the LAN password cannot select a lane for the main password.
    assert.match(device, /^khd=v2\.[A-Za-z0-9_-]+\.\d+\.o\.[A-Za-z0-9_-]+; /);
    assert.match(device, /HttpOnly/);
    assert.match(device, /SameSite=Strict/);
    assert.match(device, /Max-Age=2592000/);
    assert.doesNotMatch(device, /Secure|Domain/);

    const page = await http(srv, { path: '/', headers: { Cookie: r.cookie } });
    assert.equal(page.status, 200);
    assert.match(page.text, /<canvas id="screen"/);
    const again = await signIn(srv);
    assert.notEqual(again.cookie, r.cookie, 'every login gets a new token');
  });

  test('a wrong password is 401 with the sign-in page and no cookie', opts, async () => {
    const r = await signIn(srv, { password: 'definitely not right' });
    assert.equal(r.status, 401);
    assert.match(r.text, /<body class="login s-wrong">/);
    assert.equal(r.setCookie.length, 0);
    assertSecurityHeaders(r, '401');
  });

  test('login needs the server\'s own Origin and a well-formed body', opts, async () => {
    assert.equal((await signIn(srv, { origin: 'http://evil.example.com' })).status, 403);
    assert.equal((await signIn(srv, { origin: `http://127.0.0.1:${srv.port + 1}` })).status, 403);
    assert.equal((await signIn(srv, { origin: `https://127.0.0.1:${srv.port}` })).status, 403);
    assert.equal((await signIn(srv, { origin: null })).status, 403, 'no Origin');
    assert.equal((await signIn(srv, { origin: 'null' })).status, 403, 'opaque origin');
    const form = { Origin: srv.origin, 'Content-Type': 'application/x-www-form-urlencoded' };
    assert.equal((await http(srv, { method: 'POST', path: '/login', body: 'user=x', headers: form })).status, 400);
    assert.equal((await http(srv, { method: 'POST', path: '/login', body: 'password=', headers: form })).status, 400);
    assert.equal((await http(srv, { method: 'POST', path: '/login', body: `password=${'a'.repeat(2000)}`, headers: form })).status, 400);
  });

  test('a made-up or foreign-class cookie opens nothing', opts, async () => {
    const { cookie } = await signIn(srv);
    const token = cookie.match(/kh=([^;]+)/)[1];
    // The token with its last character changed. (Not simply "...A": the last character of 32
    // bytes in base64url is one of 16, and one token in 16 already ends with A.)
    const altered = token.slice(0, 42) + (token.endsWith('A') ? 'E' : 'A');
    for (const c of ['kh=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA', 'kh=x', `khl=${token}`, `__Host-kh=${token}`, `kh=${altered}`]) {
      assert.equal((await http(srv, { path: '/api/status', headers: { Cookie: c } })).status, 401, c);
    }
    assert.equal((await http(srv, { path: '/api/status', headers: { Cookie: `other=1; kh=${token}` } })).status, 200);
  });

  test('logout ends the session, closes its WebSockets with bye and 4001', opts, async () => {
    const { cookie } = await signIn(srv);
    const ws = await openClient(srv, cookie);
    const bad = await http(srv, { method: 'POST', path: '/logout', body: '', headers: { Cookie: cookie, Origin: 'http://evil.example.com' } });
    assert.equal(bad.status, 403);
    assert.equal((await http(srv, { path: '/api/status', headers: { Cookie: cookie } })).status, 200, 'still signed in');

    const r = await http(srv, { method: 'POST', path: '/logout', body: '', headers: { Cookie: cookie, Origin: srv.origin } });
    assert.equal(r.status, 303);
    assert.equal(r.headers.location, '/login');
    assert.match(r.setCookie.join('\n'), /^kh=; .*Max-Age=0/m);
    assert.equal((await ws.nextJson('bye')).why, 'logout');
    assert.equal((await nextClose(ws)).code, 4001);
    assert.equal((await http(srv, { path: '/api/status', headers: { Cookie: cookie } })).status, 401);
    assert.equal((await wsConnect({ port: srv.port, cookie })).status, 401);
  });

  test('neither the password nor a session token reaches the logs', opts, async () => {
    const { cookie } = await signIn(srv);
    await signIn(srv, { password: 'a wrong secret phrase' });
    await sleep(200);
    const token = cookie.match(/kh=([^;]+)/)[1];
    const logs = readdirSync(srv.logDir).map((f) => readFileSync(path.join(srv.logDir, f), 'utf8')).join('\n') + srv.stderr();
    assert.match(logs, /login_ok/);
    assert.match(logs, /login_fail/);
    assert.ok(!logs.includes(token), 'token');
    assert.ok(!logs.includes(PASSWORD) && !logs.includes('a wrong secret phrase'), 'password');
    for (const f of readdirSync(srv.logDir)) {
      assert.equal(statSync(path.join(srv.logDir, f)).mode & 0o077, 0, `${f} is private`);
    }
  });
});

describe('login lockout', opts, () => {
  let srv;
  before(async () => { if (!skip) srv = await startServer(); });
  after(async () => { if (srv) await srv.stop(); });

  test('five failures lock the client out; a known device and the owner get through', { ...opts, timeout: 120000 }, async () => {
    // A browser that signed in before keeps a device cookie.
    const known = await signIn(srv);
    assert.equal(known.status, 303);
    const device = known.cookie.split('; ').find((c) => c.startsWith('khd='));

    const statuses = [];
    let locked;
    for (let i = 0; i < 8; i++) {
      locked = await signIn(srv, { password: 'not the password at all' });
      statuses.push(locked.status);
      if (locked.status === 429) break;
    }
    assert.deepEqual(statuses, [401, 401, 401, 401, 401, 429], 'the sixth attempt is refused without a check');
    assert.match(locked.text, /<body class="login s-limited">/);
    const retry = Number(locked.headers['retry-after']);
    assert.ok(retry >= 1 && retry <= 30, `Retry-After ${retry}`);
    assert.equal(locked.setCookie.length, 0);

    // The right password is refused too while the lock holds ...
    assert.equal((await signIn(srv)).status, 429);
    // ... but not for the browser with the device cookie, which has its own lane.
    assert.equal((await signIn(srv, { headers: { Cookie: device } })).status, 303);

    // The lock ends after its time; another failure then locks again at once, for longer.
    await advanceClock(srv, 31);
    const again = await signIn(srv, { password: 'not the password at all' });
    assert.equal(again.status, 401);
    const relocked = await signIn(srv);
    assert.equal(relocked.status, 429);
    assert.ok(Number(relocked.headers['retry-after']) > 30, 'the lock doubles');

    // The owner clears the locks on the Mac.
    const unlock = await runCli(['unlock-logins'], { stateDir: srv.stateDir });
    assert.equal(unlock.code, 0, unlock.stderr);
    let status = 0;
    for (let i = 0; i < 40 && status !== 303; i++) {
      await sleep(250);
      status = (await signIn(srv)).status;
    }
    assert.equal(status, 303, 'picked up by the running server');

    const audit = readFileSync(path.join(srv.logDir, 'audit.log'), 'utf8');
    assert.match(audit, /"ev":"login_locked"/);
  });
});

// ---- WebSocket -----------------------------------------------------------------------------

describe('websocket', opts, () => {
  let srv;
  let cookie;
  before(async () => {
    if (skip) return;
    srv = await startServer();
    cookie = (await signIn(srv)).cookie;
  });
  after(async () => { if (srv) await srv.stop(); });

  test('the upgrade needs a session, the server\'s own Origin and a valid handshake', opts, async () => {
    const none = await wsConnect({ port: srv.port });
    assert.equal(none.status, 401);
    assert.equal(none.headers['cache-control'], 'no-store');
    assert.equal((await wsConnect({ port: srv.port, cookie: 'kh=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA' })).status, 401);

    for (const origin of ['http://evil.example.com', `http://localhost.example.com:${srv.port}`, `https://127.0.0.1:${srv.port}`, 'null']) {
      assert.equal((await wsConnect({ port: srv.port, cookie, origin })).status, 403, origin);
    }
    assert.equal((await wsConnect({ port: srv.port, cookie, origin: null })).status, 403, 'no Origin');

    const old = await wsConnect({ port: srv.port, cookie, headers: { 'Sec-WebSocket-Version': '8' } });
    assert.equal(old.status, 426);
    assert.equal(old.headers['sec-websocket-version'], '13');
    assert.equal((await http(srv, { path: '/ws', headers: { Cookie: cookie, Origin: srv.origin } })).status, 426);
    assert.equal((await http(srv, { method: 'POST', path: '/ws', body: '', headers: { Cookie: cookie, Origin: srv.origin } })).status, 405);

    const ok = await wsConnect({ port: srv.port, cookie });
    assert.equal(ok.status, 101);
    assert.ok(ok.acceptOk);
    assert.equal(ok.headers['sec-websocket-extensions'], undefined, 'no extensions are negotiated');
    ok.close();
    await ok.ended;
  });

  test('hello is answered with hello and state; config and geom precede the first frame', opts, async () => {
    const ws = await openClient(srv, cookie);
    assert.equal(ws.hello.v, 1);
    assert.equal(ws.hello.role, 'control');
    assert.equal(ws.hello.conn, 'loopback');
    assert.deepEqual(ws.hello.target, { name: 'Test pattern', bundle: 'dev.keyhole.test-pattern' });
    assert.equal(ws.hello.caps.input, true);
    assert.equal(ws.hello.limits.maxFps, 30);

    const state = await ws.nextJson('state');
    assert.equal(state.controller, true);
    assert.equal(state.perm.capture, true);
    assert.equal(state.viewers, 0);

    const first = await nextBinary(ws);
    const order = ws.messages.map((m) => (m.json ? m.json.t : m.binary ? 'frame' : 'other'));
    const at = (t) => order.indexOf(t);
    assert.ok(at('hello') === 0, `hello first: ${order}`);
    assert.ok(at('config') > 0 && at('config') < at('frame'), `config before the first frame: ${order}`);
    assert.ok(at('geom') > 0 && at('geom') < at('frame'), `geom before the first frame: ${order}`);

    const config = ws.messages.find((m) => m.json && m.json.t === 'config').json;
    assert.deepEqual({ epoch: config.epoch, codec: config.codec, w: config.w, h: config.h }, { epoch: 1, codec: 'jpeg', w: 640, h: 400 });
    const geom = ws.messages.find((m) => m.json && m.json.t === 'geom').json;
    assert.deepEqual({ g: geom.g, w: geom.w, h: geom.h, k: geom.k, ox: geom.ox, oy: geom.oy }, { g: 1, w: 640, h: 400, k: 1, ox: 0, oy: 0 });

    assert.equal(first.type, 2, 'JPEG');
    assert.equal(first.flags & 1, 1, 'every JPEG is a keyframe');
    assert.equal(first.epoch, config.epoch);
    assert.equal(first.seq, 1);
    assert.equal(first.geomId, geom.g);
    assert.ok(first.captureTsMs > 0);
    ws.close();
    await ws.ended;
  });

  test('test-pattern frames are complete JPEGs of the announced size, in sequence', opts, async () => {
    const ws = await openClient(srv, cookie);
    const seqs = [];
    const sizes = new Set();
    for (let i = 0; i < 6; i++) {
      const f = await nextBinary(ws);
      seqs.push(f.seq);
      assert.ok(jpegComplete(f.payload), `frame ${f.seq} starts with SOI and ends with EOI`);
      const info = jpegInfo(f.payload);
      assert.deepEqual({ w: info.width, h: info.height, c: info.components }, { w: 640, h: 400, c: 3 });
      sizes.add(f.payload.length);
      ws.send({ t: 'ack', seq: f.seq });
    }
    assert.deepEqual(seqs, [1, 2, 3, 4, 5, 6]);
    assert.equal(ws.messages.filter((m) => m.json && m.json.t === 'config').length, 1, 'one config for one format');
    assert.equal(ws.messages.filter((m) => m.json && m.json.t === 'geom').length, 1, 'one geom for one geometry');
    ws.close();
    await ws.ended;
  });

  test('at most two JPEG frames are in flight without an ack', opts, async () => {
    const ws = await openClient(srv, cookie);
    await nextBinary(ws);
    await nextBinary(ws);
    await sleep(600);
    assert.equal(ws.messages.filter((m) => m.binary).length, 2, 'held at the ack window');
    ws.send({ t: 'ack', seq: 2 });
    assert.equal((await nextBinary(ws)).seq, 3);
    assert.equal((await nextBinary(ws)).seq, 4);
    await sleep(300);
    assert.equal(ws.messages.filter((m) => m.binary).length, 4);
    // An ack for a frame that was never sent is a protocol error.
    ws.send({ t: 'ack', seq: 99 });
    assert.equal((await ws.nextJson('err')).code, 'bad_msg');
    ws.close();
    await ws.ended;
  });

  test('pause stops the frames and resume starts with a fresh one', opts, async () => {
    const ws = await openClient(srv, cookie);
    const first = await nextBinary(ws);
    ws.send({ t: 'ack', seq: first.seq });
    ws.send({ t: 'set', paused: true });
    await sleep(300);
    const count = () => ws.messages.filter((m) => m.binary).length;
    const sent = count();
    // Everything that was in flight is acknowledged, so only the pause can hold frames back.
    ws.send({ t: 'ack', seq: sent });
    for (const m of ws.messages) if (m.binary) m.taken = true;
    await sleep(500);
    assert.equal(count(), sent, 'no frames while paused');
    assert.equal(ws.messages.filter((m) => m.json && m.json.t === 'err').length, 0);
    ws.send({ t: 'set', paused: false });
    assert.equal((await nextBinary(ws)).seq, sent + 1);
    ws.close();
    await ws.ended;
  });

  test('ping is answered with pong carrying the client time and the server clock', opts, async () => {
    const ws = await openClient(srv, cookie, { hello: { role: 'view' } });
    ws.send({ t: 'ping', c: 12345.5 });
    const a = await ws.nextJson('pong');
    assert.equal(a.c, 12345.5);
    assert.ok(typeof a.s === 'number' && a.s > 0);
    await sleep(50);
    ws.send({ t: 'ping', c: 2 });
    const b = await ws.nextJson('pong');
    assert.ok(b.s > a.s, 'the server clock moves forward');
    ws.close();
    await ws.ended;
  });

  test('protocol errors: wrong version 4004, no hello 1008, three bad messages 1008', opts, async () => {
    const version = await wsConnect({ port: srv.port, cookie });
    version.send({ ...HELLO, v: 2 });
    assert.equal((await nextClose(version)).code, 4004);

    const early = await wsConnect({ port: srv.port, cookie });
    early.send({ t: 'ping', c: 1 });
    assert.equal((await nextClose(early)).code, 1008);

    const binary = await openClient(srv, cookie, { hello: { role: 'view' } });
    binary.sendBinary(Buffer.from([1, 2, 3]));
    assert.equal((await nextClose(binary)).code, 1003, 'clients send text only');

    const ws = await openClient(srv, cookie, { hello: { role: 'view' } });
    ws.send({ t: 'made-up' });
    assert.equal((await ws.nextJson('err')).code, 'unknown_type');
    ws.send('{not json');
    ws.send({ t: 'm', g: 1, x: 5, y: 0 });
    ws.send({ t: 'k', vk: 9999, down: true });
    assert.equal((await nextClose(ws)).code, 1008);
    assert.equal(ws.messages.filter((m) => m.json && m.json.t === 'err').length, 4);
  });

  test('a client that never says hello is closed after 5 s', opts, async () => {
    const ws = await wsConnect({ port: srv.port, cookie });
    await advanceClock(srv, 6);
    assert.equal((await nextClose(ws)).code, 1008);
  });

  test('the server pings a quiet client and closes one that stays silent for 45 s', opts, async () => {
    const ws = await openClient(srv, cookie, { hello: { role: 'view' }, autoPong: false });
    ws.send({ t: 'set', paused: true });
    await sleep(200);
    await advanceClock(srv, 16);
    assert.ok(await ws.next((m) => m.ping), 'server ping after 15 s');
    await advanceClock(srv, 30);
    const close = await nextClose(ws);
    assert.equal(close.code, 1001);
  });

  test('control: first client controls, a second watches, take moves control', opts, async () => {
    await http(srv, { method: 'POST', path: '/api/test/input-log?clear=1', body: '' });
    const a = await openClient(srv, cookie);
    const other = (await signIn(srv)).cookie;
    const b = await openClient(srv, other);
    assert.equal(a.hello.role, 'control');
    assert.equal(b.hello.role, 'view');
    assert.equal((await b.nextJson('state')).controller, false);

    // Only the controller's input is accepted.
    b.send({ t: 'k', vk: 0, down: true, ch: 'b' });
    assert.equal((await b.nextJson('note')).why, 'not_controller');
    a.send({ t: 'm', g: 1, x: 0.25, y: 0.75 });
    a.send({ t: 'b', g: 1, x: 0.25, y: 0.75, btn: 0, down: true, n: 1 });
    a.send({ t: 'b', g: 1, x: 0.25, y: 0.75, btn: 0, down: false, n: 1 });
    a.send({ t: 'k', vk: 0, down: true, ch: 'a' });
    a.send({ t: 'ping', c: 1 });
    await a.nextJson('pong');
    const log = JSON.parse((await http(srv, { path: '/api/test/input-log' })).text).events;
    assert.deepEqual(log.map((e) => e.kind), ['move', 'button', 'button', 'key']);
    assert.deepEqual({ x: log[0].x, y: log[0].y, g: log[0].g }, { x: 0.25, y: 0.75, g: 1 });
    assert.equal(log[3].ch, 'a');

    b.send({ t: 'ctl', a: 'take' });
    const note = await a.nextJson('note');
    assert.equal(note.why, 'control_taken');
    assert.match(note.by, /^s-[0-9a-f]+$/, 'an opaque session label, not an address');
    assert.equal((await b.next((m) => m.json && m.json.t === 'state' && m.json.controller === true)).json.controller, true);
    a.close();
    b.close();
    await Promise.all([a.ended, b.ended]);
  });

  test('the fifth client is refused and /api/status says so', opts, async () => {
    const open = [];
    for (let i = 0; i < 4; i++) open.push(await openClient(srv, cookie, { hello: { role: 'view' } }));
    const fifth = await wsConnect({ port: srv.port, cookie });
    assert.equal(fifth.status, 503);
    assert.equal((await http(srv, { path: '/api/status', headers: { Cookie: cookie } })).status, 503);
    for (const ws of open) ws.close();
    await Promise.all(open.map((ws) => ws.ended));
    await sleep(100);
    const status = await http(srv, { path: '/api/status', headers: { Cookie: cookie } });
    assert.equal(status.status, 200);
    assert.equal(JSON.parse(status.text).clients, 0);
  });
});

// ---- idle and lifetime ---------------------------------------------------------------------

describe('session expiry', opts, () => {
  let srv;
  before(async () => { if (!skip) srv = await startServer({ args: ['--idle-timeout-min', '2', '--session-hours', '1'] }); });
  after(async () => { if (srv) await srv.stop(); });

  test('an idle session ends with bye expired and 4001; ping alone does not keep it alive', opts, async () => {
    const { cookie } = await signIn(srv);
    const ws = await openClient(srv, cookie, { hello: { role: 'view' } });
    ws.send({ t: 'set', paused: true });
    // 2 minutes without user activity; the pings keep the connection, not the session.
    await advanceClock(srv, 125, async () => {
      ws.send({ t: 'ping', c: 1 });
      await sleep(30);
    });
    assert.equal((await ws.nextJson('bye')).why, 'expired');
    assert.deepEqual(await nextClose(ws), { code: 4001, reason: 'session_timeout' });
    assert.equal((await http(srv, { path: '/api/status', headers: { Cookie: cookie } })).status, 401);
    assert.equal((await http(srv, { path: '/', headers: { Cookie: cookie } })).headers.location, '/login');
  });

  test('user activity keeps the session until the absolute lifetime ends it', { ...opts, timeout: 120000 }, async () => {
    const { cookie } = await signIn(srv);
    const ws = await openClient(srv, cookie, { hello: { role: 'view' } });
    ws.send({ t: 'set', paused: true });
    let steps = 0;
    const active = async () => {
      steps += 1;
      ws.send({ t: 'ua' });
      ws.send({ t: 'ping', c: steps });
      await sleep(15);
    };
    await advanceClock(srv, 55 * 60, active);
    assert.equal(ws.messages.filter((m) => m.close).length, 0, 'alive after 55 minutes of activity');
    assert.equal((await http(srv, { path: '/api/status', headers: { Cookie: cookie } })).status, 200);
    await advanceClock(srv, 6 * 60, active);
    assert.equal((await ws.nextJson('bye')).why, 'expired');
    assert.deepEqual(await nextClose(ws), { code: 4001, reason: 'session_timeout' });
  });
});

// ---- request classes -----------------------------------------------------------------------

describe('behind a proxy', opts, () => {
  let srv;
  const forwarded = (proto) => ({ 'X-Forwarded-For': '198.51.100.7', 'X-Forwarded-Proto': proto, 'X-Forwarded-Host': 'keyhole.example.com' });
  before(async () => {
    if (!skip) srv = await startServer({ args: ['--behind-proxy', '--allowed-host', 'keyhole.example.com'], lanPassword: LAN_PASSWORD });
  });
  after(async () => { if (srv) await srv.stop(); });

  test('an HTTPS login gets Secure __Host- cookies and HSTS', opts, async () => {
    const r = await signIn(srv, { origin: 'https://keyhole.example.com', headers: forwarded('https') });
    assert.equal(r.status, 303);
    const session = r.setCookie.find((c) => c.startsWith('__Host-kh='));
    assert.ok(session, r.setCookie.join(' | '));
    assert.deepEqual(session.split('; ').slice(1).sort(), ['HttpOnly', 'Path=/', 'SameSite=Strict', 'Secure']);
    assert.match(r.setCookie.find((c) => c.startsWith('__Host-khd=')), /Secure/);
    assert.ok(r.headers['strict-transport-security']);
    assert.match(r.headers['content-security-policy'], /wss:\/\/keyhole\.example\.com/);

    // The session exists only in its class.
    const token = session.match(/=([^;]+)/)[1];
    assert.equal((await http(srv, { path: '/api/status', headers: { ...forwarded('https'), Cookie: `__Host-kh=${token}` } })).status, 200);
    assert.equal((await http(srv, { path: '/api/status', headers: { ...forwarded('http'), Cookie: `khl=${token}` } })).status, 401);
    assert.equal((await http(srv, { path: '/api/status', headers: { ...forwarded('http'), Cookie: `__Host-kh=${token}` } })).status, 401);

    const ws = await wsConnect({ port: srv.port, cookie: `__Host-kh=${token}`, origin: 'https://keyhole.example.com', headers: forwarded('https') });
    assert.equal(ws.status, 101);
    ws.send(HELLO);
    assert.equal((await ws.nextJson('hello')).conn, 'https');
    ws.close();
    await ws.ended;
  });

  test('a cleartext login needs the LAN password and is view-only', opts, async () => {
    const page = await http(srv, { path: '/login', headers: forwarded('http') });
    assert.match(page.text, /<body class="login s-cleartext">/);
    assert.equal(page.headers['strict-transport-security'], undefined);

    const main = await signIn(srv, { origin: 'http://keyhole.example.com', headers: forwarded('http') });
    assert.equal(main.status, 401, 'the main password opens nothing over cleartext');
    const lan = await signIn(srv, { password: LAN_PASSWORD, origin: 'http://keyhole.example.com', headers: forwarded('http') });
    assert.equal(lan.status, 303);
    const session = lan.setCookie.find((c) => c.startsWith('khl='));
    assert.ok(session);
    assert.doesNotMatch(session, /Secure/);
    assert.equal((await signIn(srv, { password: LAN_PASSWORD, origin: 'https://keyhole.example.com', headers: forwarded('https') })).status, 401,
      'the LAN password opens nothing over HTTPS');

    const ws = await wsConnect({ port: srv.port, cookie: lan.cookie, origin: 'http://keyhole.example.com', headers: forwarded('http') });
    assert.equal(ws.status, 101);
    ws.send(HELLO);
    const hello = await ws.nextJson('hello');
    assert.equal(hello.conn, 'cleartext');
    assert.equal(hello.role, 'view');
    assert.equal(hello.caps.input, false);
    assert.equal((await ws.nextJson('state')).input, 'cleartext_view_only');
    ws.send({ t: 'k', vk: 0, down: true, ch: 'a' });
    assert.equal((await ws.nextJson('note')).why, 'view_only');
    ws.close();
    await ws.ended;
  });

  test('the forwarded host is checked against the allowlist', opts, async () => {
    const r = await http(srv, { path: '/login', headers: { ...forwarded('https'), 'X-Forwarded-Host': 'evil.example.com' } });
    assert.equal(r.status, 421);
  });

  test('without a LAN password cleartext logins are refused with an explanation', opts, async () => {
    const plain = await startServer({ args: ['--behind-proxy', '--allowed-host', 'keyhole.example.com'] });
    try {
      assert.match((await http(plain, { path: '/login', headers: forwarded('http') })).text, /<body class="login s-cleartext s-no-lan">/);
      const r = await signIn(plain, { origin: 'http://keyhole.example.com', headers: forwarded('http') });
      assert.equal(r.status, 403);
      assert.equal(r.setCookie.length, 0);
    } finally {
      await plain.stop();
    }
  });
});

// ---- commands ------------------------------------------------------------------------------

describe('commands', opts, () => {
  test('version, help and argument errors', opts, async () => {
    const version = await runCli(['version']);
    assert.equal(version.code, 0);
    assert.match(version.stdout, /^keyhole \d+\.\d+\.\d+ \(protocol 1\)\n$/);
    assert.match((await runCli(['help'])).stdout, /keyhole serve \[options\]/);
    assert.doesNotMatch((await runCli(['help'])).stdout, /test-pattern/, 'the hidden flag is not advertised');
    const dir = makeStateDir();
    try {
      for (const args of [['nonsense'], ['serve', '--no-such-flag'], ['serve', '--port'], ['set-password', 'in-argv'], ['passwd', '--password=x']]) {
        const r = await runCli(args, { stateDir: dir });
        assert.equal(r.code, 4, args.join(' '));
      }
      assert.ok(!existsSync(path.join(dir, 'auth.json')), 'a password is never taken from the command line');
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test('serve refuses a bad configuration with exit code 4 before listening', opts, async () => {
    const dir = makeStateDir();
    try {
      assert.equal((await runCli(['set-password'], { stateDir: dir, stdin: `${PASSWORD}\n` })).code, 0);
      const cases = [
        [[], /target/],
        [['--target', 'x', '--port', '0'], /port/],
        [['--target', 'x', '--port', '99999'], /port/],
        [['--target', 'x', '--bind', 'not-an-address'], /bind/],
        [['--target', 'x', '--web-root', path.join(dir, 'missing')], /web assets missing/],
        [['--target', 'com.apple.Terminal'], /--i-understand-full-access/],
        [['--target', 'x', '--test-password-from-env'], /KEYHOLE_PASSWORD/],
      ];
      for (const [args, message] of cases) {
        const r = await runCli(['serve', '--log-dir', path.join(dir, 'logs'), ...args], { stateDir: dir, ms: 8000 });
        assert.equal(r.code, 4, `serve ${args.join(' ')}: ${r.stderr}`);
        assert.match(r.stderr, message, args.join(' '));
        assert.doesNotMatch(r.stderr, /listening on/);
      }
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test('set-password reads standard input, stores a private salted hash and refuses weak passwords', opts, async () => {
    const dir = makeStateDir();
    try {
      const short = await runCli(['set-password'], { stateDir: dir, stdin: 'too short\n' });
      assert.equal(short.code, 1);
      assert.match(short.stderr, /at least 12 characters/);
      assert.ok(!existsSync(path.join(dir, 'auth.json')));
      assert.equal((await runCli(['set-password', '--lan'], { stateDir: dir, stdin: `${LAN_PASSWORD}\n` })).code, 1, 'LAN password before the main one');
      assert.equal((await runCli(['set-password'], { stateDir: dir, stdin: '' })).code, 1, 'empty input');

      const ok = await runCli(['passwd'], { stateDir: dir, stdin: `${PASSWORD}\r\n` });
      assert.equal(ok.code, 0, ok.stderr);
      assert.equal(ok.stdout, '', 'nothing on standard output');
      assert.ok(!ok.stderr.includes(PASSWORD));
      assert.equal(statSync(path.join(dir, 'auth.json')).mode & 0o777, 0o600);
      assert.equal(statSync(dir).mode & 0o777, 0o700);
      const stored = readFileSync(path.join(dir, 'auth.json'), 'utf8');
      assert.ok(!stored.includes(PASSWORD));
      const record = JSON.parse(stored);
      assert.equal(record.main.kdf, 'pbkdf2-sha256');
      assert.ok(record.main.iter >= 600000);
      assert.equal(record.lan, undefined);

      const generated = await runCli(['set-password', '--lan', '--generate'], { stateDir: dir });
      assert.equal(generated.code, 0, generated.stderr);
      assert.match(generated.stdout, /^[a-z2-9-]{20,}\n$/);
      assert.ok(JSON.parse(readFileSync(path.join(dir, 'auth.json'), 'utf8')).lan);
      assert.deepEqual(JSON.parse(readFileSync(path.join(dir, 'auth.json'), 'utf8')).main, record.main, 'the main password is kept');
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test('doctor --json reports checks and an exit code without touching anything', opts, async () => {
    const dir = makeStateDir();
    try {
      // Nothing set up yet: the missing password is a failure (serve would not start), and
      // doctor creates nothing.
      const fresh = await runCli(['doctor', '--json'], { stateDir: path.join(dir, 'not-created') });
      assert.equal(fresh.code, 4);
      assert.equal(JSON.parse(fresh.stdout).checks.find((c) => c.name === 'password').level, 'fail');
      assert.ok(!existsSync(path.join(dir, 'not-created')), 'doctor creates nothing');

      assert.equal((await runCli(['set-password'], { stateDir: dir, stdin: `${PASSWORD}\n` })).code, 0);
      const r = await runCli(['doctor', '--json'], { stateDir: dir });
      const report = JSON.parse(r.stdout);
      assert.equal(report.exit, r.code);
      // 0, or 2/3 depending on the permissions of whoever runs the tests.
      assert.ok([0, 2, 3].includes(r.code), `exit ${r.code}`);
      const names = report.checks.map((c) => c.name);
      for (const n of ['password', 'screen-recording', 'accessibility', 'post-events', 'responsible-process', 'web-client']) assert.ok(names.includes(n), n);
      assert.equal(report.checks.find((c) => c.name === 'password').level, 'ok');
      assert.ok(!r.stdout.includes(dir), 'no paths in the report');
      const bad = await runCli(['doctor', '--json', '--target', 'x', '--port', '0'], { stateDir: dir });
      assert.equal(bad.code, 4);
      assert.equal(JSON.parse(bad.stdout).checks.find((c) => c.name === 'config').level, 'fail');
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test('a second serve on the same state directory or the same port exits with 4', opts, async () => {
    const first = await startServer();
    try {
      const sameDir = await runCli(['serve', '--target', 'dev.keyhole.fixture', '--port', String(await freePort()), '--log-dir', first.logDir, '--test-pattern'],
        { stateDir: first.stateDir, ms: 8000 });
      assert.equal(sameDir.code, 4);
      assert.match(sameDir.stderr, /already running/);

      const otherDir = makeStateDir();
      try {
        assert.equal((await runCli(['set-password'], { stateDir: otherDir, stdin: `${PASSWORD}\n` })).code, 0);
        const samePort = await runCli(['serve', '--target', 'dev.keyhole.fixture', '--port', String(first.port), '--log-dir', path.join(otherDir, 'logs'), '--test-pattern'],
          { stateDir: otherDir, ms: 8000 });
        assert.equal(samePort.code, 4);
        assert.match(samePort.stderr, /already in use/);
        assert.doesNotMatch(samePort.stderr, /listening on/);
      } finally {
        rmSync(otherDir, { recursive: true, force: true });
      }
      assert.equal((await http(first, { path: '/healthz' })).status, 200, 'the first one still serves');
    } finally {
      await first.stop();
    }
  });

  test('without a main password serve refuses to start', opts, async () => {
    const dir = makeStateDir();
    try {
      const port = await freePort();
      const serve = ['serve', '--target', 'dev.keyhole.fixture', '--port', String(port), '--log-dir', path.join(dir, 'logs'), '--test-pattern'];
      const none = await runCli(serve, { stateDir: dir, ms: 5000 });
      assert.equal(none.code, 4);
      assert.match(none.stderr, /no password is set/);
      assert.doesNotMatch(none.stderr, /listening on/);
      // A LAN password alone is not enough either (and cannot be stored without a main one).
      assert.notEqual((await runCli(['set-password', '--lan'], { stateDir: dir, stdin: `${LAN_PASSWORD}\n` })).code, 0);
      assert.equal((await runCli(serve, { stateDir: dir, ms: 5000 })).code, 4);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test('changing the password signs everyone out: bye password_changed and 4001', opts, async () => {
    const srv = await startServer();
    try {
      const { cookie } = await signIn(srv);
      const ws = await openClient(srv, cookie, { hello: { role: 'view' } });
      ws.send({ t: 'set', paused: true });
      const changed = await runCli(['set-password'], { stateDir: srv.stateDir, stdin: 'a completely new password\n' });
      assert.equal(changed.code, 0, changed.stderr);
      assert.equal((await ws.nextJson('bye', 8000)).why, 'password_changed');
      assert.equal((await nextClose(ws)).code, 4001);
      assert.equal((await http(srv, { path: '/api/status', headers: { Cookie: cookie } })).status, 401);
      assert.equal((await signIn(srv)).status, 401, 'the old password is gone');
      assert.equal((await signIn(srv, { password: 'a completely new password' })).status, 303);
      assert.match(readFileSync(path.join(srv.logDir, 'audit.log'), 'utf8'), /"ev":"password_changed"/);
    } finally {
      await srv.stop();
    }
  });

  test('--test-password-from-env works and KEYHOLE_PASSWORD is ignored without it', opts, async () => {
    const withFlag = await startServer({ password: null, args: ['--test-password-from-env'], env: { KEYHOLE_PASSWORD: 'from the environment 1' } });
    try {
      assert.match(withFlag.stderr(), /test password in use/);
      assert.ok(!withFlag.stderr().includes('from the environment 1'));
      assert.equal((await signIn(withFlag, { password: 'from the environment 1' })).status, 303);
      assert.ok(!existsSync(path.join(withFlag.stateDir, 'auth.json')), 'the test password is not written to disk');
    } finally {
      await withFlag.stop();
    }
    const without = await startServer({ env: { KEYHOLE_PASSWORD: 'from the environment 1' } });
    try {
      assert.match(without.stderr(), /KEYHOLE_PASSWORD is ignored/);
      assert.equal((await signIn(without, { password: 'from the environment 1' })).status, 401);
      assert.equal((await signIn(without)).status, 303, 'the stored password still works');
    } finally {
      await without.stop();
    }
  });

  test('--web-root serves the files of that directory in place of the embedded ones', opts, async () => {
    const root = mkdtempSync(path.join(os.tmpdir(), 'keyhole-webroot-'));
    cpSync(path.join(repoRoot, 'Web'), root, { recursive: true });
    appendFileSync(path.join(root, 'app.css'), '\n/* web-root-marker */\n');
    appendFileSync(path.join(root, 'private-notes.txt'), 'not part of the client');
    const srv = await startServer({ args: ['--web-root', root] });
    try {
      assert.match((await http(srv, { path: '/app.css' })).text, /web-root-marker/);
      assert.equal((await http(srv, { path: '/private-notes.txt' })).status, 404, 'only the known file names are served');
      assert.equal((await http(srv, { path: '/login' })).status, 200);
    } finally {
      await srv.stop();
      rmSync(root, { recursive: true, force: true });
    }
  });

  test('--view-only: nobody controls and input is refused', opts, async () => {
    const srv = await startServer({ args: ['--view-only'] });
    try {
      const { cookie } = await signIn(srv);
      const ws = await openClient(srv, cookie);
      assert.equal(ws.hello.role, 'view');
      assert.equal(ws.hello.caps.input, false);
      assert.equal((await ws.nextJson('state')).input, 'view_only');
      ws.send({ t: 'b', g: 1, x: 0.5, y: 0.5, btn: 0, down: true });
      assert.equal((await ws.nextJson('note')).why, 'view_only');
      assert.ok((await nextBinary(ws)).payload.length > 100, 'the picture still arrives');
      assert.deepEqual(JSON.parse((await http(srv, { path: '/api/test/input-log' })).text).events, []);
      ws.close();
      await ws.ended;
    } finally {
      await srv.stop();
    }
  });

  test('SIGTERM says bye shutdown, closes with 4003 and exits 0', opts, async () => {
    const srv = await startServer();
    const { cookie } = await signIn(srv);
    const ws = await openClient(srv, cookie, { hello: { role: 'view' } });
    srv.signal('SIGTERM');
    assert.equal((await ws.nextJson('bye')).why, 'shutdown');
    assert.equal((await nextClose(ws)).code, 4003);
    const exit = await srv.exited;
    assert.equal(exit.code, 0);
    await srv.stop();
    assert.equal((await http(srv, { path: '/healthz', ms: 500 })).status, 0, 'nothing listens any more');
  });
});
