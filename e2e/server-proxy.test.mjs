// The real `keyhole` binary behind the in-repo reverse proxy (e2e/lib/proxy.mjs), which behaves
// like a real one: X-Forwarded-*, Host kept, pooled upstream connections, WebSocket tunnels
// (design 5.1, 10.2, section 15 "behind a proxy").
//
//   swift build && node --test e2e/                      wire-level tests
//   swift build && KEYHOLE_BROWSER=1 node --test e2e/    plus the cleartext path in headless Chrome
//
// Everything listens on 127.0.0.1; the server streams its test pattern only.
import test, { before, after, describe } from 'node:test';
import assert from 'node:assert/strict';
import { startProxy } from './lib/proxy.mjs';
import { wsConnect } from './lib/wsclient.mjs';
import { jpegComplete } from './lib/decode.mjs';
import { launchChrome, findChrome } from './lib/cdp.mjs';
import { findBinary, startServer, advanceClock, frameHeader, freePort, PASSWORD, LAN_PASSWORD } from './lib/server.mjs';

const skip = findBinary() ? false : 'keyhole binary not found: run "swift build" first';
const opts = { skip, timeout: 60000 };
const browserSkip = skip || (process.env.KEYHOLE_BROWSER !== '1' ? 'set KEYHOLE_BROWSER=1 to run the browser tests'
  : !findChrome() ? 'no Chrome/Chromium found' : false);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// A server that trusts a proxy on loopback, and that proxy. The proxy is created first so that
// its address can be put on the server's Host allowlist.
async function startBehindProxy(proto) {
  const port = await freePort();
  const proxy = await startProxy({ targetPort: port, proto, forwardedFor: '198.51.100.23' });
  const server = await startServer({
    port, lanPassword: LAN_PASSWORD,
    args: ['--behind-proxy', '--allowed-host', `127.0.0.1:${proxy.port}`],
  });
  return { proxy, server, async close() { await proxy.close(); await server.stop(); } };
}

async function login(origin, password) {
  const r = await fetch(`${origin}/login`, {
    method: 'POST', redirect: 'manual',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded', Origin: origin },
    body: `password=${encodeURIComponent(password)}`,
  });
  const setCookie = r.headers.getSetCookie();
  await r.arrayBuffer();
  return { status: r.status, setCookie, cookie: setCookie.map((c) => c.split(';')[0]).join('; ') };
}

describe('behind a TLS-terminating proxy', opts, () => {
  let env;
  before(async () => { if (!skip) env = await startBehindProxy('https'); });
  after(async () => { if (env) await env.close(); });

  test('requests through the proxy are the HTTPS class: __Host- cookies, HSTS, wss in the CSP', opts, async () => {
    const { proxy } = env;
    const page = await fetch(`${proxy.origin}/login`);
    assert.equal(page.status, 200);
    assert.match(await page.text(), /<body class="login">/);
    assert.ok(page.headers.get('strict-transport-security'));
    assert.match(page.headers.get('content-security-policy'), new RegExp(`wss://127\\.0\\.0\\.1:${proxy.port}`));

    const origin = `https://127.0.0.1:${proxy.port}`;
    const r = await fetch(`${proxy.origin}/login`, {
      method: 'POST', redirect: 'manual', headers: { 'Content-Type': 'application/x-www-form-urlencoded', Origin: origin },
      body: `password=${encodeURIComponent(PASSWORD)}`,
    });
    assert.equal(r.status, 303);
    const session = r.headers.getSetCookie().find((c) => c.startsWith('__Host-kh='));
    assert.ok(session, 'the session cookie carries the __Host- prefix');
    assert.match(session, /; Secure/);
    assert.match(session, /; HttpOnly/);

    // An Origin with the wrong scheme for this class is refused.
    assert.equal((await login(proxy.origin, PASSWORD)).status, 403, 'http:// origin on an HTTPS-class request');
  });

  test('sessions are not tied to a connection: two clients share one pooled upstream socket', opts, async () => {
    const { proxy } = env;
    const origin = `https://127.0.0.1:${proxy.port}`;
    const signIn = async () => {
      const r = await fetch(`${proxy.origin}/login`, {
        method: 'POST', redirect: 'manual', headers: { 'Content-Type': 'application/x-www-form-urlencoded', Origin: origin },
        body: `password=${encodeURIComponent(PASSWORD)}`,
      });
      await r.arrayBuffer();
      return r.headers.getSetCookie().map((c) => c.split(';')[0]).join('; ');
    };
    const cookie = await signIn();
    const before = proxy.upstreamConnections;
    for (let i = 0; i < 6; i++) {
      const withCookie = await fetch(`${proxy.origin}/api/status`, { headers: { Cookie: cookie } });
      await withCookie.arrayBuffer();
      assert.equal(withCookie.status, 200);
      const without = await fetch(`${proxy.origin}/healthz`);
      await without.arrayBuffer();
      assert.equal(without.status, 200);
    }
    assert.equal(proxy.upstreamConnections, before, 'every request reused the pooled upstream connection');
    // A request without the cookie on that same upstream connection is still unauthenticated.
    const anonymous = await fetch(`${proxy.origin}/api/status`);
    await anonymous.arrayBuffer();
    assert.equal(anonymous.status, 401);
  });

  test('an idle proxy connection is kept for more than a minute, so the proxy never reuses a dying one', opts, async () => {
    const { proxy, server } = env;
    const ping = async () => {
      const r = await fetch(`${proxy.origin}/healthz`);
      await r.arrayBuffer();
      return r.status;
    };
    assert.equal(await ping(), 200);
    const before = proxy.upstreamConnections;
    await advanceClock(server, 100);
    await sleep(100);
    assert.equal(await ping(), 200);
    assert.equal(proxy.upstreamConnections, before, 'the upstream connection survived 100 s of idleness');
    // Past 150 s the server closes it; the next request simply opens a new one.
    await advanceClock(server, 160);
    await sleep(200);
    assert.equal(await ping(), 200);
    assert.ok(proxy.upstreamConnections > before, 'a fresh upstream connection after the idle limit');
  });

  test('the WebSocket works through the proxy tunnel', opts, async () => {
    const { proxy } = env;
    const origin = `https://127.0.0.1:${proxy.port}`;
    const r = await fetch(`${proxy.origin}/login`, {
      method: 'POST', redirect: 'manual', headers: { 'Content-Type': 'application/x-www-form-urlencoded', Origin: origin },
      body: `password=${encodeURIComponent(PASSWORD)}`,
    });
    await r.arrayBuffer();
    const cookie = r.headers.getSetCookie().map((c) => c.split(';')[0]).join('; ');

    assert.equal((await wsConnect({ port: proxy.port, cookie, origin: proxy.origin })).status, 403, 'http origin on the HTTPS class');
    const ws = await wsConnect({ port: proxy.port, cookie, origin });
    assert.equal(ws.status, 101);
    ws.send({ t: 'hello', v: 1, codec: 'jpeg', role: 'control', dpr: 1, vw: 800, vh: 600 });
    const hello = await ws.nextJson('hello');
    assert.equal(hello.conn, 'https');
    assert.equal(hello.role, 'control');
    const frame = frameHeader((await ws.next((m) => m.binary)).binary);
    assert.equal(frame.seq, 1);
    assert.ok(jpegComplete(frame.payload));
    ws.close();
    await ws.ended;
  });
});

describe('behind a proxy without TLS', opts, () => {
  let env;
  before(async () => { if (!skip) env = await startBehindProxy('http'); });
  after(async () => { if (env) await env.close(); });

  test('the cleartext class needs the LAN password and gets the khl cookie', opts, async () => {
    const { proxy } = env;
    const page = await fetch(`${proxy.origin}/login`);
    assert.match(await page.text(), /<body class="login s-cleartext">/);
    assert.equal(page.headers.get('strict-transport-security'), null);
    assert.equal((await login(proxy.origin, PASSWORD)).status, 401);
    const ok = await login(proxy.origin, LAN_PASSWORD);
    assert.equal(ok.status, 303);
    const session = ok.setCookie.find((c) => c.startsWith('khl='));
    assert.ok(session);
    assert.doesNotMatch(session, /Secure/);
  });

  test('in a real browser: cleartext notice, LAN sign-in, view-only page with the picture', { skip: browserSkip, timeout: 60000 }, async () => {
    const { proxy } = env;
    const chrome = await launchChrome();
    try {
      const page = await chrome.newPage();
      await page.send('Emulation.setDeviceMetricsOverride', { width: 1280, height: 900, deviceScaleFactor: 1, mobile: false });
      await page.send('Page.addScriptToEvaluateOnNewDocument', {
        source: `window.__csp = []; document.addEventListener('securitypolicyviolation', (e) => window.__csp.push(e.violatedDirective + ' ' + e.blockedURI));`,
      });
      await page.navigate(`${proxy.origin}/`);
      await page.waitFor(`location.pathname === '/login'`);
      assert.equal(await page.eval('document.body.className'), 'login s-cleartext');
      const notice = await page.eval(`(() => { const n = document.querySelector('.n-cleartext'); return !!n && getComputedStyle(n).display !== 'none'; })()`);
      assert.ok(notice, 'the unencrypted-connection notice is visible');

      await page.eval(`document.querySelector('input[name=password]').focus()`);
      await page.send('Input.insertText', { text: LAN_PASSWORD });
      await page.key('Enter', 'Enter', { text: '\r', windowsVirtualKeyCode: 13 });
      await page.waitFor(`location.pathname === '/' && !!(window.__keyhole && window.__keyhole.connected)`, { ms: 10000 });
      await page.waitFor(`window.__keyhole.stats.drawn >= 2`, { ms: 10000 });

      assert.equal(await page.eval('window.__keyhole.app.hello.conn'), 'cleartext');
      assert.equal(await page.eval('window.__keyhole.app.isController'), false, 'cleartext sessions only watch');
      const pixel = await page.eval(`Array.from(document.getElementById('screen').getContext('2d').getImageData(160, 96, 1, 1).data.slice(0, 3))`);
      assert.ok(pixel[0] > 230 && pixel[1] < 30 && pixel[2] < 30, `top left is red: ${pixel}`);
      const banner = await page.eval(`Array.from(document.querySelectorAll('[data-banner], .banner')).filter((b) => !b.hidden && b.offsetParent !== null).map((b) => b.textContent).join(' | ')`);
      assert.match(banner, /Unencrypted connection/);
      assert.deepEqual(await page.eval('window.__csp'), []);
      assert.deepEqual(page.exceptions, []);
    } finally {
      await chrome.close();
    }
  });
});
