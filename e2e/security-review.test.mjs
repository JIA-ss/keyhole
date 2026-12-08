// Regression tests from the security review, against the real `keyhole` binary. Each one was
// committed as a reproduction that failed until its defect was fixed.
// The server listens on 127.0.0.1 only, on a random port, with its state under the temp directory;
// it streams the built-in test pattern (nothing is captured) and, with --test-hooks, records input
// instead of delivering it. The proxy cases speak to the server as a trusted reverse proxy would
// (--behind-proxy, X-Forwarded-* headers with documentation addresses).
//
//   node --test --test-concurrency=1 e2e/security-review.test.mjs
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { startServer, http, signIn, PASSWORD, LAN_PASSWORD, findBinary } from './lib/server.mjs';
import { wsConnect } from './lib/wsclient.mjs';
import { encodeWsFrame, Op } from './lib/wsframe.mjs';

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const skip = findBinary() ? false : 'keyhole binary not found: run "swift build" first';

const HOST = 'keyhole.example.com';
const proxyArgs = ['--behind-proxy', '--allowed-host', HOST];
const cleartext = (ip) => ({ 'X-Forwarded-For': ip, 'X-Forwarded-Proto': 'http', 'X-Forwarded-Host': HOST });
const https = (ip) => ({ 'X-Forwarded-For': ip, 'X-Forwarded-Proto': 'https', 'X-Forwarded-Host': HOST });

// 1. One small WebSocket message ends the server process.
//
// ClientMessage.parse hands the text to JSONSerialization after a size check only. The recursive
// parser overflows the stack of the network queue on a few hundred nested containers, far below
// the 16 KiB message limit. Any client with a session can send it: a viewer, a cleartext LAN
// session, and it works before `hello`.
test('a deeply nested JSON message is refused as bad_msg and the server keeps running', { skip }, async () => {
  const srv = await startServer({});
  try {
    const s = await signIn(srv);
    assert.equal(s.status, 303);
    const c = await wsConnect({ port: srv.port, cookie: s.cookie });
    c.send({ t: 'hello', v: 1, codec: 'jpeg', role: 'view', dpr: 1, vw: 800, vh: 600 });
    await c.nextJson('hello');
    c.send('{"a":'.repeat(1000)); // 5000 bytes, not valid JSON either
    const exit = await Promise.race([srv.exited, sleep(3000).then(() => null)]);
    c.destroy();
    assert.equal(exit, null, `the server process ended: ${JSON.stringify(exit)}`);
    assert.equal((await http(srv, { path: '/api/status', headers: { Cookie: s.cookie } })).status, 200);
  } finally {
    await srv.stop();
  }
});

// 2. A device marker earned with the LAN password opens a fresh limiter lane for the main password.
//
// The marker (`khd` / `__Host-khd`) is `v1.<id>.<ts>.<HMAC>`; nothing in it says which request
// class or which password it was earned with. A LAN-password holder signs in over cleartext, takes
// the value of `khd`, and presents it as `__Host-khd` on the HTTPS origin: the attempts then count
// in that device's own lane instead of the client-key lane (and, by the same route, outside the
// global and daily lanes). Every further LAN sign-in mints another device id.
test('a device marker from a cleartext LAN sign-in does not select a limiter lane on the HTTPS class', { skip }, async () => {
  const srv = await startServer({ lanPassword: LAN_PASSWORD, args: proxyArgs });
  try {
    const ip = '192.0.2.10';
    const lan = await signIn(srv, { password: LAN_PASSWORD, headers: cleartext(ip), origin: `http://${HOST}` });
    assert.equal(lan.status, 303, 'the LAN password signs in on the cleartext class');
    const marker = lan.setCookie.map((c) => c.split(';')[0]).find((c) => c.startsWith('khd='));
    assert.ok(marker, 'the cleartext sign-in set a device marker');
    const value = marker.slice('khd='.length);

    // Lock the client-key lane of this address on the HTTPS class.
    let locked = null;
    for (let i = 0; i < 12 && !locked; i++) {
      const r = await signIn(srv, { password: `not the password ${i}`, headers: https(ip), origin: `https://${HOST}` });
      if (r.status === 429) locked = r;
    }
    assert.ok(locked, 'wrong main passwords lock the client-key lane');

    // Same address, same class, plus the marker that was earned with the LAN password.
    const guess = await signIn(srv, {
      password: 'not the password either', headers: { ...https(ip), Cookie: `__Host-khd=${value}` }, origin: `https://${HOST}`,
    });
    assert.equal(guess.status, 429, 'the main password can still be guessed while the client-key lane is locked');
  } finally {
    await srv.stop();
  }
});

// 3. A LAN-password holder signs the owner out.
//
// SessionStore keeps eight sessions and evicts the one with the oldest user activity, whatever its
// class. Seven or eight sign-ins with the LAN password remove the owner's HTTPS session and close
// the owner's WebSocket with 4001; repeated, the owner cannot stay signed in.
test('cleartext LAN sign-ins do not evict a main-password HTTPS session', { skip }, async () => {
  const srv = await startServer({ lanPassword: LAN_PASSWORD, args: proxyArgs });
  try {
    const owner = await signIn(srv, { password: PASSWORD, headers: https('192.0.2.20'), origin: `https://${HOST}` });
    assert.equal(owner.status, 303);
    for (let i = 0; i < 9; i++) {
      const r = await signIn(srv, { password: LAN_PASSWORD, headers: cleartext('192.0.2.10'), origin: `http://${HOST}` });
      assert.equal(r.status, 303, `LAN sign-in ${i}`);
    }
    const status = await http(srv, { path: '/api/status', headers: { ...https('192.0.2.20'), Cookie: owner.cookie } });
    assert.equal(status.status, 200, 'the owner is still signed in');
  } finally {
    await srv.stop();
  }
});

// 4. The full-access rule is evaluated once, with what is known at start.
//
// `--target com.apple.ScriptEditor2` is refused without --i-understand-full-access. The same app
// named by its display name while it is not running has no bundle id yet, so the rule sees nothing
// risky, `serve` starts, and when the app is launched later it is attached and streamed (and gets
// input) without the acknowledgement, without a warning and without an audit line.
// Script Editor is never started by this test; the test is skipped while it happens to be running.
const scriptEditorRunning = spawnSync('/usr/bin/pgrep', ['-x', 'Script Editor']).status === 0;
test('a risky target named by display name needs --i-understand-full-access even while it is not running',
  { skip: skip || (scriptEditorRunning ? 'Script Editor is running' : false) }, async () => {
    const start = async (target) => {
      try {
        const srv = await startServer({ testPattern: false, testHooks: false, target, args: ['--view-only'] });
        await srv.stop();
        return 'started';
      } catch (error) {
        return `refused: ${String(error.stderr || error.message).trim().split('\n').pop()}`;
      }
    };
    assert.match(await start('com.apple.ScriptEditor2'), /^refused/, 'by bundle id the rule applies');
    assert.match(await start('Script Editor'), /^refused/, 'by display name it must apply as well');
  });

// 5. Pings without reading.
//
// Every ping was answered with a pong that was queued behind the others, pings were not counted by
// the 300 messages per second rule, and nothing limited the bytes waiting for a peer that does not
// read: one authenticated socket (a view-only one will do) took the server from 16 MB to several
// hundred MB within seconds. Now at most one pong waits, control frames have the same budget as
// messages, and a connection with too much waiting is closed at once.
const rssMB = (pid) => Number(spawnSync('/bin/ps', ['-o', 'rss=', '-p', String(pid)]).stdout.toString().trim()) / 1024;
test('a client that floods pings and never reads cannot grow the server; it is closed', { skip, timeout: 60000 }, async () => {
  const srv = await startServer({});
  try {
    const { cookie } = await signIn(srv);
    const ws = await wsConnect({ port: srv.port, cookie, hostHeader: srv.host, origin: srv.origin, autoPong: false });
    assert.equal(ws.open, true);
    ws.send(JSON.stringify({ t: 'hello', v: 1, codec: 'jpeg', role: 'view', dpr: 1, vw: 320, vh: 240 }));
    await ws.next((m) => m.json && m.json.t === 'hello');
    const before = rssMB(srv.child.pid);

    // Stop reading, then send 200 000 pings of 125 bytes (about 26 MB) as fast as the socket takes them.
    ws.socket.pause();
    const ping = encodeWsFrame(Op.PING, Buffer.alloc(125, 0x61), { mask: true });
    const batch = Buffer.concat(Array.from({ length: 1000 }, () => ping));
    let peak = before;
    for (let i = 0; i < 200 && !ws.socket.destroyed; i++) {
      await new Promise((resolve) => ws.socket.write(batch, () => resolve()));
      if (i % 20 === 0) peak = Math.max(peak, rssMB(srv.child.pid));
    }
    await sleep(500);
    peak = Math.max(peak, rssMB(srv.child.pid));
    assert.ok(peak - before < 64, `the server grew from ${before.toFixed(0)} MB to ${peak.toFixed(0)} MB`);

    // The flood is answered with a close, and the server goes on serving others.
    ws.socket.resume();
    await Promise.race([ws.ended, sleep(5000)]);
    assert.equal(ws.closed, true, 'the flooding connection was closed by the server');
    const closes = ws.messages.filter((m) => m.close).map((m) => m.close.code);
    assert.ok(closes.length === 0 || closes[0] === 1008, `closed with ${closes}`);
    const pongs = ws.messages.filter((m) => m.pong).length;
    assert.ok(pongs <= 301, `${pongs} pongs were written for a peer that was not reading`);
    const res = await http(srv, { path: '/login' });
    assert.equal(res.status, 200);
  } finally {
    await srv.stop();
  }
});
