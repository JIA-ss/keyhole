// Tests of the e2e helpers themselves (framing, raw client, fake server, bitstream helpers,
// test proxy). Everything listens on 127.0.0.1 with a port chosen by the system.
import test from 'node:test';
import assert from 'node:assert/strict';
import { Op, acceptKey, encodeWsFrame, closePayload, WsFrameParser, WsMessageAssembler } from './lib/wsframe.mjs';
import { rawRequest, wsConnect, login } from './lib/wsclient.mjs';
import { startFakeServer, DEFAULT_HELLO } from './lib/fakeserver.mjs';
import { parseAvcC, splitAvcc, hasIdr, looksLikeAnnexB, jpegInfo, jpegComplete, NalType } from './lib/decode.mjs';
import { startProxy, Shaper } from './lib/proxy.mjs';
import { decodeFrame, FrameType, FrameFlag, msg, encode, CloseCode } from '../Web/proto.js';

const hex = (s) => Buffer.from(s.replace(/\s+/g, ''), 'hex');

// ---- framing (vectors of RFC 6455 sections 1.3 and 5.7) ----------------------------------

test('wsframe: accept key and single-frame vectors of RFC 6455', () => {
  assert.equal(acceptKey('dGhlIHNhbXBsZSBub25jZQ=='), 's3pPLMBiTxaQ9kYGzzhZRbK+xOo=');
  assert.deepEqual(encodeWsFrame(Op.TEXT, 'Hello'), hex('81 05 48 65 6c 6c 6f'));
  const p = new WsFrameParser();
  const [masked] = p.push(hex('81 85 37 fa 21 3d 7f 9f 4d 51 58'));
  assert.deepEqual({ fin: masked.fin, opcode: masked.opcode, masked: masked.masked, text: masked.payload.toString() },
    { fin: true, opcode: Op.TEXT, masked: true, text: 'Hello' });
  const [ping] = p.push(hex('89 05 48 65 6c 6c 6f'));
  assert.equal(ping.opcode, Op.PING);
  assert.deepEqual(closePayload(4001, 'bye'), hex('0f a1 62 79 65'));
});

test('wsframe: fragmented message, split chunks, 16-bit and 64-bit lengths, masking round trip', () => {
  const p = new WsFrameParser();
  const a = new WsMessageAssembler();
  // RFC 6455 5.7: "Hel" + "lo" as two fragments, fed one byte at a time, with a ping in between.
  const bytes = Buffer.concat([hex('01 03 48 65 6c'), hex('89 00'), hex('80 02 6c 6f')]);
  const got = [];
  for (const byte of bytes) for (const f of p.push(Buffer.from([byte]))) {
    const m = a.feed(f);
    if (m) got.push(m);
  }
  assert.deepEqual(got.map((m) => [m.opcode, m.payload.toString()]), [[Op.PING, ''], [Op.TEXT, 'Hello']]);

  for (const n of [125, 126, 65535, 65536, 70000]) {
    const body = Buffer.alloc(n, 0x5a);
    const plain = encodeWsFrame(Op.BINARY, body);
    assert.equal(plain.length, n + (n < 126 ? 2 : n < 65536 ? 4 : 10), `header size for ${n}`);
    const maskedFrame = encodeWsFrame(Op.BINARY, body, { mask: true });
    assert.equal(maskedFrame.length, plain.length + 4);
    const [f] = new WsFrameParser().push(maskedFrame);
    assert.ok(f.masked && f.payload.equals(body), `round trip of ${n} bytes`);
  }
  const [r] = new WsFrameParser().push(encodeWsFrame(Op.TEXT, 'x', { rsv: 4, fin: false }));
  assert.deepEqual([r.rsv, r.fin], [4, false]);
});

// ---- raw client against the fake server --------------------------------------------------

test('wsclient + fakeserver: handshake, both directions, binary frame, Keyhole close code', async () => {
  const srv = await startFakeServer();
  try {
    const pending = srv.nextClient();
    const ws = await wsConnect({ port: srv.port });
    assert.deepEqual([ws.status, ws.open, ws.acceptOk], [101, true, true]);
    assert.equal(ws.headers['sec-websocket-extensions'], undefined);
    const c = await pending;
    ws.send(encode(msg.hello({ role: 'control', codec: 'jpeg', vw: 800, vh: 600, dpr: 2 })));
    const hello = await c.waitFor((m) => m.t === 'hello', { includePast: true });
    assert.deepEqual([hello.v, hello.codec, hello.role, hello.vw, hello.dpr], [1, 'jpeg', 'control', 800, 2]);

    c.greet();
    assert.equal((await ws.nextJson('hello')).server, DEFAULT_HELLO.server);
    assert.equal((await ws.nextJson('state')).controller, true);
    const seq = c.sendFrame({ type: FrameType.JPEG, flags: FrameFlag.KEY, epoch: 3, geomId: 9, captureTsMs: 1234.5, payload: hex('ff d8 ff d9') });
    const f = decodeFrame((await ws.next((m) => m.binary)).binary);
    assert.deepEqual([f.type, f.key, f.epoch, f.seq, f.captureTsMs, f.geomId, Buffer.from(f.payload).toString('hex')],
      [FrameType.JPEG, true, 3, seq, 1234.5, 9, 'ffd8ffd9']);

    c.close(CloseCode.SESSION_ENDED, 'session');
    const closed = await ws.next((m) => m.close);
    assert.deepEqual(closed.close, { code: 4001, reason: 'session' });
    await ws.ended;
    assert.equal(ws.closed, true);
  } finally {
    await srv.close();
  }
});

test('wsclient + fakeserver: refused upgrade, origin and host as sent, raw requests, sign-in form', async () => {
  const srv = await startFakeServer();
  try {
    srv.refuseWs = 403;
    const refused = await wsConnect({ port: srv.port, origin: 'http://attacker.example.com', hostHeader: 'keyhole.example.com' });
    assert.deepEqual([refused.status, refused.open], [403, false]);
    const seen = srv.requests.find((r) => r.upgrade);
    assert.deepEqual([seen.origin, seen.host], ['http://attacker.example.com', 'keyhole.example.com']);
    refused.destroy();
    srv.refuseWs = 0;

    const page = await rawRequest({ port: srv.port, request: `GET / HTTP/1.1\r\nHost: 127.0.0.1:${srv.port}\r\nConnection: close\r\n\r\n` });
    assert.equal(page.status, 200);
    assert.equal(page.headers['cache-control'], 'no-store');
    assert.equal(page.headers['x-content-type-options'], 'nosniff');
    assert.match(page.headers['content-security-policy'], new RegExp(`connect-src 'self' ws://127\\.0\\.0\\.1:${srv.port} wss://127\\.0\\.0\\.1:${srv.port};`));
    assert.match(page.body.toString(), /<script type="module" src="app\.js"><\/script>/);

    // A request sent in pieces with pauses, as the slow-header tests of the real server need.
    const slow = await rawRequest({ port: srv.port, request: [['GET /healthz HTTP/1.1\r\n', 0], [`Host: 127.0.0.1:${srv.port}\r\n`, 30], ['Connection: close\r\n\r\n', 30]] });
    assert.deepEqual([slow.status, slow.body.toString(), slow.closed], [200, 'ok', true]);

    const r = await login({ port: srv.port, password: 'correct horse' });
    assert.deepEqual([r.status, r.headers.location, r.cookies], [303, '/', []]);
  } finally {
    await srv.close();
  }
});

// ---- bitstream helpers -------------------------------------------------------------------

test('decode: avcC record, AVCC access units, JPEG frame header', () => {
  // version 1, High 4.0 (64 00 28), 4-byte lengths, one 4-byte SPS, one 2-byte PPS
  const avcc = parseAvcC(hex('01 64 00 28 ff e1 00 04 67 64 00 28 01 00 02 68 ee'));
  assert.deepEqual([avcc.profile, avcc.compat, avcc.level, avcc.lengthSize, avcc.codec], [100, 0, 40, 4, 'avc1.640028']);
  assert.deepEqual(avcc.sps.map((s) => Buffer.from(s).toString('hex')), ['67640028']);
  assert.deepEqual(avcc.pps.map((s) => Buffer.from(s).toString('hex')), ['68ee']);
  assert.throws(() => parseAvcC(hex('00 64 00 28 ff e1')), /avcC/);
  assert.throws(() => parseAvcC(hex('01 64 00 28 ff e1 00 09 67')), /truncated/);

  const idr = hex('00 00 00 02 06 05  00 00 00 03 65 88 80');
  assert.deepEqual(splitAvcc(idr).map((n) => [n.type, n.refIdc, n.data.length]), [[NalType.SEI, 0, 2], [NalType.IDR, 3, 3]]);
  assert.equal(hasIdr(idr), true);
  assert.equal(hasIdr(hex('00 00 00 02 41 9a')), false);
  assert.throws(() => splitAvcc(hex('00 00 00 09 41')), /bad NAL length/);
  assert.equal(looksLikeAnnexB(hex('00 00 00 01 67 64')), true);
  assert.equal(looksLikeAnnexB(hex('00 00 01 67')), true);
  assert.equal(looksLikeAnnexB(idr), false);

  // SOI, APP0 (JFIF), DQT stub, SOF0 600x800 with 3 components, EOI
  const jpeg = hex(`ff d8  ff e0 00 10 4a 46 49 46 00 01 01 00 00 01 00 01 00 00
                    ff db 00 03 00
                    ff c0 00 11 08 02 58 03 20 03 01 22 00 02 11 01 03 11 01
                    ff d9`);
  assert.deepEqual(jpegInfo(jpeg), { height: 600, width: 800, components: 3, progressive: false });
  assert.equal(jpegComplete(jpeg), true);
  assert.equal(jpegComplete(jpeg.subarray(0, jpeg.length - 1)), false);
  assert.throws(() => jpegInfo(hex('ff d8 ff d9')), /no SOF/);
  assert.throws(() => jpegInfo(hex('89 50 4e 47')), /no SOI/);
});

// ---- proxy -------------------------------------------------------------------------------

test('shaper: latency and byte rate decide the delivery time, in order', () => {
  let t = 1000;
  const s = new Shaper({ latencyMs: 100, bytesPerSec: 1000, now: () => t });
  assert.equal(s.schedule(500), 600); // 500 ms on the wire + 100 ms latency
  assert.equal(s.schedule(500), 1100); // queued behind the first
  t = 3000; // link idle again
  assert.equal(s.schedule(100), 200);
  const free = new Shaper({ now: () => t });
  assert.equal(free.schedule(1e6), 0);
});

test('proxy: X-Forwarded-* added, Host kept, upstream connection pooled across requests', async () => {
  const srv = await startFakeServer();
  const px = await startProxy({ targetPort: srv.port, proto: 'https', forwardedFor: '203.0.113.7' });
  try {
    for (let i = 0; i < 3; i++) {
      const r = await rawRequest({ port: px.port, request: `GET /healthz HTTP/1.1\r\nHost: keyhole.example.com\r\nConnection: close\r\n\r\n` });
      assert.deepEqual([r.status, r.body.toString()], [200, 'ok']);
    }
    const seen = srv.requests.filter((r) => r.url === '/healthz');
    assert.equal(seen.length, 3);
    for (const r of seen) {
      assert.equal(r.headers.host, 'keyhole.example.com');
      assert.equal(r.headers['x-forwarded-for'], '203.0.113.7');
      assert.equal(r.headers['x-forwarded-proto'], 'https');
      assert.equal(r.headers['x-forwarded-host'], 'keyhole.example.com');
    }
    assert.equal(px.upstreamConnections, 1, 'three client connections share one upstream connection');
    assert.equal(srv.connections, 1);

    // A client-supplied X-Forwarded-For is kept in front of the proxy's own entry, as real proxies do.
    await rawRequest({ port: px.port, request: `GET /api/status HTTP/1.1\r\nHost: keyhole.example.com\r\nX-Forwarded-For: 198.51.100.9\r\nConnection: close\r\n\r\n` });
    assert.equal(srv.requests.at(-1).headers['x-forwarded-for'], '198.51.100.9, 203.0.113.7');

    const body = 'password=x';
    const post = await rawRequest({ port: px.port, request: `POST /login HTTP/1.1\r\nHost: keyhole.example.com\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: ${body.length}\r\nConnection: close\r\n\r\n${body}` });
    assert.deepEqual([post.status, post.headers.location], [303, '/']);
  } finally {
    await px.close();
    await srv.close();
  }
});

test('proxy: WebSocket tunnel with forwarded headers, latency and a byte-rate limit', async () => {
  const srv = await startFakeServer();
  const px = await startProxy({ targetPort: srv.port, latencyMs: 40, bytesPerSec: 200000 });
  try {
    const pending = srv.nextClient();
    const ws = await wsConnect({ port: px.port, hostHeader: 'keyhole.example.com', origin: 'https://keyhole.example.com' });
    assert.deepEqual([ws.status, ws.acceptOk], [101, true]);
    const c = await pending;
    const up = srv.requests.find((r) => r.upgrade);
    assert.deepEqual([up.host, up.origin, up.headers['x-forwarded-proto'], up.headers['x-forwarded-for']],
      ['keyhole.example.com', 'https://keyhole.example.com', 'https', '203.0.113.7']);
    assert.equal(px.tunnels, 1);

    const t0 = performance.now();
    ws.send(encode(msg.ping(1)));
    await c.waitFor((m) => m.t === 'ping', { includePast: true });
    c.sendJSON({ t: 'pong', c: 1, s: 5 });
    await ws.nextJson('pong');
    const rtt = performance.now() - t0;
    assert.ok(rtt >= 75, `round trip ${rtt.toFixed(1)} ms should include 2 x 40 ms`);

    // 40 000 bytes at 200 000 bytes/s need at least 200 ms; allow generous slack above.
    const t1 = performance.now();
    c.sendFrame({ type: FrameType.JPEG, flags: FrameFlag.KEY, payload: Buffer.alloc(40000, 7) });
    const m = await ws.next((x) => x.binary, 5000);
    const took = performance.now() - t1;
    assert.equal(decodeFrame(m.binary).payload.length, 40000);
    assert.ok(took >= 180 && took < 3000, `40 kB took ${took.toFixed(1)} ms`);

    c.close(1000);
    await ws.ended;
  } finally {
    await px.close();
    await srv.close();
  }
});
