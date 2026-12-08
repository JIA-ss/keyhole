// The transfer feature against the real `keyhole` binary (docs/transfer.md T11.2, tier 1b): the two
// HTTP routes, the `paste` and `clip` messages, the transfer directory and the pasteboard swap.
//
//   swift build && node --test e2e/
//
// Every server listens on 127.0.0.1 on a random port, keeps its state in a temporary directory,
// streams the built-in test pattern and records input instead of delivering it (`--test-hooks`).
// Every pasteboard call goes to a named pasteboard of the test's own (`--test-pasteboard`): the
// Mac's general pasteboard is neither read nor written. Time-dependent rules are crossed with the
// test clock.
import test, { before, after, describe } from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import net from 'node:net';
import path from 'node:path';
import { existsSync, lstatSync, readFileSync, readdirSync, renameSync, truncateSync, writeFileSync } from 'node:fs';
import { rawRequest, wsConnect } from './lib/wsclient.mjs';
import { startProxy } from './lib/proxy.mjs';
import {
  findBinary, startServer, runCli, http, signIn, advanceClock, freePort, makeStateDir, testPasteboardName, upload, download,
  pasteboardState, pasteboardDo, transferState, makePng, PNG_SIGNATURE, PASSWORD, LAN_PASSWORD,
} from './lib/server.mjs';

const skip = findBinary() ? false : 'keyhole binary not found: run "swift build" first';
const opts = { skip, timeout: 60000 };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const sha256 = (data) => crypto.createHash('sha256').update(data).digest('hex');
const HELLO = { t: 'hello', v: 1, codec: 'jpeg', role: 'control', dpr: 1, vw: 800, vh: 600 };
const MIB = 1048576;
const ID = /^[A-Za-z0-9_-]{22}$/;
const TOKEN = /^[A-Za-z0-9_-]{43}$/;
// The fixed content of `pasteboard?do=...` (T10.1, T10.2).
const CLIP_TEXT = 'Keyhole fixture text \u2713 <tag>&';
const CLIP_FILE = Buffer.from('fixture file\n');
const CLIP_SECOND = Buffer.from(Array.from({ length: 256 }, (_, i) => i));
const SECOND_NAME = '\u62A5\u544A 2.bin';

// Opens /ws with a session and completes the hello exchange. The stream is paused: these tests
// look at control messages only.
async function openClient(server, cookie, { hello = {}, port = server.port, origin, headers = {} } = {}) {
  const ws = await wsConnect({ port, cookie, origin, headers });
  assert.equal(ws.status, 101, 'upgrade accepted');
  ws.send({ ...HELLO, ...hello });
  ws.hello = await ws.nextJson('hello');
  ws.send({ t: 'set', paused: true });
  return ws;
}

// Round trip on the connection: everything sent before it has been handled by the server.
let pings = 0;
async function settled(ws) {
  pings += 1;
  const c = pings;
  ws.send({ t: 'ping', c });
  await ws.next((m) => m.json && m.json.t === 'pong' && m.json.c === c);
}

// One accepted click of the controller: what arms the clipboard watcher (T5.1).
async function click(ws) {
  ws.send({ t: 'b', g: 1, x: 0.5, y: 0.5, btn: 0, down: true, n: 1 });
  ws.send({ t: 'b', g: 1, x: 0.5, y: 0.5, btn: 0, down: false, n: 1 });
  await settled(ws);
}

let pasteCounter = 0;
// Sends one `paste` and resolves with its answer.
async function paste(ws, ids) {
  pasteCounter += 1;
  const n = pasteCounter;
  ws.send({ t: 'paste', n, ids });
  return (await ws.next((m) => m.json && m.json.t === 'paste' && m.json.n === n, 5000)).json;
}

const transferMessages = (ws, from = 0) => ws.messages.slice(from).map((m) => m.json)
  .filter((j) => j && (j.t === 'clip' || (j.t === 'note' && j.kind === 'clip')));
const nextClip = (ws, ms = 4000) => ws.next((m) => m.json && m.json.t === 'clip', ms).then((m) => m.json);
const nextClipNote = (ws, ms = 4000) => ws.next((m) => m.json && m.json.t === 'note' && m.json.kind === 'clip', ms).then((m) => m.json);

// Waits until the server's log has `count` more lines matching `pattern` than it had at `from`.
async function logged(server, pattern, from, count = 1, ms = 4000) {
  const end = Date.now() + ms;
  const matches = () => (server.stderr().slice(from).match(new RegExp(pattern.source, 'g')) || []).length;
  while (matches() < count) {
    if (Date.now() > end) assert.fail(`no log line ${pattern} within ${ms} ms:\n${server.stderr().slice(from)}`);
    await sleep(20);
  }
}

// Lets the watcher's window pass and one poll see it, so that the next test starts disarmed.
async function disarm(server) {
  await advanceClock(server, 4);
  await sleep(350);
}

// The upload directories under <state>/transfer, without the spool.
function uploadDirs(server) {
  const root = path.join(server.stateDir, 'transfer');
  return existsSync(root) ? readdirSync(root).filter((n) => n !== 'out') : [];
}

// Every file under `dir`, recursively, as text.
function readTree(dir) {
  let text = '';
  if (!existsSync(dir)) return text;
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) text += readTree(full);
    else if (entry.isFile()) text += readFileSync(full, 'latin1');
  }
  return text;
}

// T9: no upload id, token or file name reaches the log, the audit log or the standard error
// output, at debug level. `secrets` are the strings this file's tests collected.
function assertNothingLogged(server, secrets) {
  const logs = readTree(server.logDir) + server.stderr();
  assert.ok(/transfer upload|clip offer|transfer download/.test(logs), 'the transfer lines are there to be scanned');
  for (const secret of secrets) {
    assert.ok(secret.length >= 6, `a searchable secret: ${JSON.stringify(secret)}`);
    for (const form of new Set([secret, encodeURIComponent(secret), Buffer.from(secret, 'utf8').toString('latin1')])) {
      assert.ok(!logs.includes(form), `the logs do not contain ${JSON.stringify(form)}`);
    }
  }
  assert.doesNotMatch(logs, /transfer\/put\?|name=|kind=file&/, 'the query of an upload is not logged');
  assert.doesNotMatch(logs, /transfer\/get\/[A-Za-z0-9_-]/, 'no token follows the download path');
}

function assertErrorAnswer(r, status, code, what) {
  assert.equal(r.status, status, `${what}: status (body ${JSON.stringify(r.text)})`);
  assert.deepEqual(r.json, { error: code }, `${what}: body`);
  assert.match(r.headers['content-type'], /^application\/json/, `${what}: content type`);
  assert.equal(r.headers.connection, 'close', `${what}: a refused upload closes the connection`);
  assert.equal(r.headers['x-content-type-options'], 'nosniff', `${what}: nosniff`);
  assert.equal(r.headers['cache-control'], 'no-store', `${what}: no-store`);
  assert.match(r.headers['content-security-policy'] || '', /default-src 'self'/, `${what}: csp`);
}

// ---- capabilities and switches ---------------------------------------------------------------

describe('transfer: capabilities and switches', opts, () => {
  const TOK = 'A'.repeat(43);

  // Starts a server, signs in, opens the controlling client, runs `body`, stops the server.
  async function withServer(args, body, extra = {}) {
    const srv = await startServer({ args, ...extra });
    try {
      const { cookie } = await signIn(srv);
      const ws = await openClient(srv, cookie);
      await body({ srv, cookie, ws });
      ws.destroy();
    } finally {
      await srv.stop();
    }
  }

  test('without the options: no capability, both routes 404, paste refused, no directory', opts, async () => {
    await withServer([], async ({ srv, cookie, ws }) => {
      assert.equal(ws.hello.caps.clipOut, false);
      assert.equal(ws.hello.caps.upload, false);
      assert.equal(ws.hello.limits.maxTransfer, 100 * MIB, 'the default is announced also when both are off');
      assert.equal((await upload(srv, cookie, { name: 'a.txt', body: 'x' })).status, 404);
      assert.equal((await download(srv, cookie, TOK)).status, 404);
      assert.deepEqual(await paste(ws, ['A'.repeat(22)]), { t: 'paste', n: pasteCounter, ok: false, why: 'view_only' });
      assert.equal((await http(srv, { path: '/api/test/pasteboard' })).status, 404);
      assert.equal((await http(srv, { path: '/api/test/transfer' })).status, 404);
      assert.ok(!existsSync(path.join(srv.stateDir, 'transfer')), 'no transfer directory is created');
      assert.doesNotMatch(srv.stderr(), /pasteboard access/, 'the pasteboard is not even looked at');
    });
  });

  test('--allow-upload alone: upload yes, clipboard-out no', opts, async () => {
    await withServer(['--allow-upload', '--transfer-max-mb', '5', '--test-pasteboard', testPasteboardName()], async ({ srv, cookie, ws }) => {
      assert.equal(ws.hello.caps.upload, true);
      assert.equal(ws.hello.caps.clipOut, false);
      assert.equal(ws.hello.limits.maxTransfer, 5 * MIB);
      assert.equal((await upload(srv, cookie, { name: 'a.txt', body: 'x' })).status, 200);
      assert.equal((await download(srv, cookie, TOK)).status, 404, 'the download route does not exist');
      // A click followed by a foreign write: nothing is watched, nothing is offered.
      await click(ws);
      await pasteboardDo(srv, 'do=text');
      await sleep(600);
      assert.deepEqual(transferMessages(ws), []);
      // The start-up summary of risk flags is the audit log (design 13).
      assert.match(readTree(srv.logDir), /"ev":"unsafe_flag"[^\n]*"name":"allow-upload"/, 'the flag is audited at start');
    });
  });

  test('--allow-clipboard-out alone: clipboard-out yes, upload no', opts, async () => {
    await withServer(['--allow-clipboard-out', '--test-pasteboard', testPasteboardName()], async ({ srv, cookie, ws }) => {
      assert.equal(ws.hello.caps.clipOut, true);
      assert.equal(ws.hello.caps.upload, false);
      assert.equal((await upload(srv, cookie, { name: 'a.txt', body: 'x' })).status, 404, 'the upload route does not exist');
      assert.equal((await paste(ws, ['A'.repeat(22)])).why, 'view_only');
      await click(ws);
      await pasteboardDo(srv, 'do=text');
      assert.equal((await nextClip(ws)).s, CLIP_TEXT);
      assert.match(srv.stderr(), /Cmd\+C is still refused \(--allow-copy is off\); only copies made with the pointer are offered/);
    });
  });

  test('--view-only: both options are ignored', opts, async () => {
    await withServer(['--view-only', '--allow-upload', '--allow-clipboard-out', '--test-pasteboard', testPasteboardName()], async ({ srv, cookie, ws }) => {
      assert.equal(ws.hello.caps.upload, false);
      assert.equal(ws.hello.caps.clipOut, false);
      assert.match(srv.stderr(), /--view-only is set; input options have no effect/, 'the existing "ignored" warning');
      const r = await upload(srv, cookie, { name: 'a.txt', body: 'x' });
      assert.ok(r.status === 404 || (r.status === 403 && r.json.error === 'view_only'), `upload refused: ${r.status} ${r.text}`);
      assert.equal((await download(srv, cookie, TOK)).status, 404);
      assert.equal((await paste(ws, ['A'.repeat(22)])).why, 'view_only');
      assert.deepEqual(uploadDirs(srv), []);
    });
  });

  test('configuration errors are refused before listening', opts, async () => {
    const stateDir = makeStateDir();
    try {
      const cases = [
        [['--transfer-max-mb', '5'], /transfer-max-mb/],
        [['--transfer-quota-mb', '500'], /transfer-quota-mb/],
        [['--allow-upload', '--transfer-max-mb', '0'], /transfer-max-mb/],
        [['--allow-upload', '--transfer-max-mb', '901'], /transfer-max-mb/],
        [['--allow-upload', '--transfer-max-mb', '200', '--transfer-quota-mb', '100'], /transfer-quota-mb/],
        [['--allow-upload', '--test-pasteboard', 'dev.keyhole.test.x'], /--test-pasteboard needs --test-hooks/],
        [['--allow-upload', '--test-hooks', '--test-pasteboard', 'bad name!'], /test-pasteboard/],
      ];
      for (const [args, message] of cases) {
        const r = await runCli(['serve', '--target', 'dev.keyhole.fixture', '--port', String(await freePort()), ...args], { stateDir });
        assert.equal(r.code, 4, `${args.join(' ')}: exit code (stderr ${r.stderr})`);
        assert.match(r.stderr, message, args.join(' '));
      }
    } finally {
      await import('node:fs').then(({ rmSync }) => rmSync(stateDir, { recursive: true, force: true }));
    }
  });

  test('the help explains the options and hides the test pasteboard', opts, async () => {
    const help = (await runCli(['help'])).stdout;
    assert.match(help, /--allow-clipboard-out\s+offer what the target copies to the remote user: text, images and files/);
    assert.match(help, /--allow-upload\s+let the remote user upload files and images and paste them into the target/);
    assert.match(help, /--transfer-max-mb <value>\s+largest transferred file in MiB \(default 100\)/);
    assert.match(help, /--transfer-quota-mb <value>\s+disk space for uploads in MiB \(default 1024\)/);
    assert.doesNotMatch(help, /test-pasteboard/);
  });

  test('doctor reports pasteboard-access and transfer-dir', opts, async () => {
    const stateDir = makeStateDir();
    try {
      const report = JSON.parse((await runCli(['doctor', '--json'], { stateDir })).stdout);
      const check = (name) => report.checks.find((c) => c.name === name);
      assert.ok(check('pasteboard-access'), 'pasteboard-access is reported');
      assert.equal(check('transfer-dir').level, 'ok', 'an absent transfer directory is fine');
    } finally {
      await import('node:fs').then(({ rmSync }) => rmSync(stateDir, { recursive: true, force: true }));
    }
  });
});

// ---- uploads ---------------------------------------------------------------------------------

describe('transfer: POST /transfer/put', opts, () => {
  let srv;
  let cookie; // the controlling session
  let ws;
  let viewerCookie; // a second session, signed in but not controlling
  const secrets = new Set();
  before(async () => {
    if (skip) return;
    srv = await startServer({
      args: ['--allow-upload', '--allow-clipboard-out', '--transfer-max-mb', '1', '--transfer-quota-mb', '3',
        '--test-pasteboard', testPasteboardName(), '--log-level', 'debug'],
    });
    cookie = (await signIn(srv)).cookie;
    ws = await openClient(srv, cookie);
    viewerCookie = (await signIn(srv)).cookie;
  });
  after(async () => {
    if (ws) ws.destroy();
    if (srv) await srv.stop();
  });

  const put = async (options) => {
    const r = await upload(srv, cookie, options);
    if (r.id) secrets.add(r.id);
    return r;
  };
  const stored = (id) => {
    const dir = path.join(srv.stateDir, 'transfer', id);
    return { dir, names: readdirSync(dir) };
  };

  test('an upload is stored under its sanitised name in a private directory of its own', opts, async () => {
    const body = crypto.randomBytes(70000); // more than one 65536-byte chunk
    const name = 'quarterly report \u62A5\u544A.bin';
    secrets.add('quarterly report');
    const r = await put({ name, body });
    assert.equal(r.status, 200, r.text);
    assert.deepEqual(Object.keys(r.json), ['id', 'size']);
    assert.match(r.json.id, ID);
    assert.equal(r.json.size, body.length);
    assert.match(r.headers['content-type'], /^application\/json/);
    assert.equal(r.headers['x-content-type-options'], 'nosniff');

    const { dir, names } = stored(r.json.id);
    assert.deepEqual(names, [name]);
    assert.deepEqual(readFileSync(path.join(dir, name)), body);
    assert.equal(lstatSync(path.join(srv.stateDir, 'transfer')).mode & 0o777, 0o700);
    assert.equal(lstatSync(dir).mode & 0o777, 0o700);
    assert.equal(lstatSync(path.join(dir, name)).mode & 0o777, 0o600);
    const state = await transferState(srv);
    assert.deepEqual(state.uploads, [{ size: body.length, kind: 'file', pasted: false, complete: true }]);
    assert.equal(state.bytes, body.length);
  });

  test('every refusal, in the order of the specification', opts, async () => {
    const before = uploadDirs(srv).length;
    const good = { name: 'a.txt', body: 'hello' };
    // Session before Origin before controller: each request fails only its own check.
    assertErrorAnswer(await upload(srv, null, good), 401, 'no_session', 'no cookie');
    assertErrorAnswer(await upload(srv, 'kh=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA', good), 401, 'no_session', 'a made-up cookie');
    assertErrorAnswer(await upload(srv, null, { ...good, origin: 'http://evil.example.com' }), 401, 'no_session', 'no cookie and a foreign origin');
    assertErrorAnswer(await put({ ...good, origin: 'http://evil.example.com' }), 403, 'origin', 'a foreign origin');
    assertErrorAnswer(await put({ ...good, origin: `http://localhost.example.com:${srv.port}` }), 403, 'origin', 'a look-alike origin');
    assertErrorAnswer(await put({ ...good, origin: 'null' }), 403, 'origin', 'the null origin');
    assertErrorAnswer(await put({ ...good, headers: { Origin: null } }), 403, 'origin', 'no Origin header');
    assertErrorAnswer(await upload(srv, viewerCookie, good), 403, 'not_controller', 'a session that does not control');
    assertErrorAnswer(await upload(srv, viewerCookie, { ...good, headers: { 'Content-Length': null }, body: null }), 403, 'not_controller',
      'not the controller, and no length');
    assertErrorAnswer(await put({ ...good, body: null }), 411, 'length_required', 'no Content-Length');
    assertErrorAnswer(await put({ ...good, body: '' }), 400, 'bad_request', 'an empty body');
    for (const [query, what] of [
      ['name=a.txt', 'no kind'], ['kind=folder&name=a.txt', 'an unknown kind'], ['kind=FILE&name=a.txt', 'kind in capitals'],
      ['kind=file', 'a file without a name'], ['kind=file&name=', 'an empty name'], ['kind=file&name=%ZZ', 'a broken escape'],
      ['kind=file&name=%FF%FE', 'a name that is not UTF-8'], ['kind=file&name=%C0%AF', 'an overlong encoding'],
      [`kind=file&name=${'a'.repeat(256)}`, 'a name of 256 bytes'], ['kind=file&name=a%00b.txt', 'a NUL byte (recorded deviation)'], ['kind=file&name=a.txt&dir=/tmp', 'an unknown parameter'],
      ['kind=file&name=a.txt&name=b.txt', 'a repeated parameter'], ['kind=file&kind=image&name=a.txt', 'a repeated kind'],
      ['', 'no query'],
    ]) {
      assertErrorAnswer(await put({ query, body: 'hello' }), 400, 'bad_request', what);
    }
    // Size: the announced length decides, before a body byte is read.
    assertErrorAnswer(await put({ ...good, body: null, headers: { 'Content-Length': String(MIB + 1) } }), 413, 'too_large', 'one byte over the limit');
    assertErrorAnswer(await put({ ...good, body: null, headers: { 'Content-Length': '999999999' } }), 413, 'too_large', '9 digits');
    // Recorded deviation: more than 9 digits is the parser's plain 413.
    const huge = await put({ ...good, body: null, headers: { 'Content-Length': '1'.repeat(10) } });
    assert.equal(huge.status, 413);
    assert.equal(huge.headers.connection, 'close');
    // (A leading space is optional white space before the value, so ' 5' is a valid 5.)
    for (const length of ['-1', '1e3', '0x10', '5 5', '+5', '', '5,5']) {
      const r = await put({ ...good, body: null, headers: { 'Content-Length': length } });
      assert.equal(r.status, 400, `Content-Length ${JSON.stringify(length)}`);
    }
    // The route is POST only, and only this exact path.
    for (const method of ['GET', 'HEAD', 'PUT']) {
      const r = await http(srv, { method, path: '/transfer/put?kind=file&name=a.txt', headers: { Cookie: cookie, Origin: srv.origin } });
      assert.equal(r.status, 405, method);
    }
    for (const p of ['/transfer/put/', '/transfer/put/x', '/transfer//put', '/TRANSFER/PUT', '/transfer/put%3Fkind=file', '/transfer', '/transfer/']) {
      const r = await http(srv, { method: 'POST', path: `${p}?kind=file&name=a.txt`, body: 'hello', headers: { Cookie: cookie, Origin: srv.origin } });
      assert.ok([400, 404].includes(r.status), `${p}: ${r.status}`);
    }
    await sleep(100);
    assert.equal(uploadDirs(srv).length, before, 'no refused request left anything behind');
  });

  test('hostile names stay inside the upload directory', opts, async () => {
    const cases = [
      ['../../../etc/passwd', '_.._.._etc_passwd'], ['..', 'upload'], ['.', 'upload'], ['...', 'upload'], ['.bashrc', 'bashrc'],
      ['/absolute/path.txt', '_absolute_path.txt'], ['C:\\dir\\f.txt', 'C__dir_f.txt'], ['a\u202Egnp.exe', 'agnp.exe'],
      ['bell\u0007tab\u0009.txt', 'belltab.txt'], ['  x  ', 'x'], ['. .x', 'x'], ['%2e%2e%2f', '%2e%2e%2f'],
      ['.part', 'part'], ['out', 'out'], ['\uFEFF\u200F', 'upload'],
    ];
    const outside = new Set(readdirSync(srv.stateDir));
    for (const [name, expected] of cases) {
      const r = await put({ name, body: 'data' });
      assert.equal(r.status, 200, `${JSON.stringify(name)}: ${r.text}`);
      const { dir, names } = stored(r.json.id);
      assert.deepEqual(names, [expected], JSON.stringify(name));
      assert.ok(lstatSync(path.join(dir, expected)).isFile());
    }
    // 300 two-byte characters plus an extension: shortened to 255 bytes at most, extension kept.
    const long = await put({ query: `kind=file&name=${encodeURIComponent('\u00E9'.repeat(100))}.pdf`, body: 'data' });
    assert.deepEqual(stored(long.json.id).names, [`${'\u00E9'.repeat(100)}.pdf`]);
    const longest = await put({ query: `kind=file&name=${'a'.repeat(255)}`, body: 'data' });
    assert.equal(longest.status, 200, '255 bytes is allowed');
    assert.deepEqual(new Set(readdirSync(srv.stateDir)), outside, 'nothing appeared next to the transfer directory');
    for (const entry of readdirSync(path.join(srv.stateDir, 'transfer'))) {
      assert.ok(entry === 'out' || ID.test(entry), `only upload directories: ${entry}`);
    }
    // Uploads that are never pasted go when their session ends; make room for the next tests now.
    await endSessionAndReopen();
  });

  // Signs the controlling session out (which prunes its unpasted uploads) and opens a new one.
  async function endSessionAndReopen() {
    ws.destroy();
    await http(srv, { method: 'POST', path: '/logout', body: '', headers: { Cookie: cookie, Origin: srv.origin } });
    await sleep(100);
    cookie = (await signIn(srv)).cookie;
    ws = await openClient(srv, cookie);
    assert.equal(ws.hello.role, 'control');
  }

  test('the end of the session removes its uploads that were never pasted', opts, async () => {
    assert.deepEqual(uploadDirs(srv), [], 'the uploads of the session that signed out are gone');
    assert.deepEqual((await transferState(srv)).uploads, []);
    assert.match(srv.stderr(), /transfer prune uploads=\d+ bytes=\d+/);
  });

  test('an image must start with the PNG signature; its name is chosen by the server', opts, async () => {
    const fake = await put({ kind: 'image', name: 'x.png', body: 'GIF89a not a png at all' });
    assertErrorAnswer(fake, 400, 'bad_request', 'not a PNG');
    await sleep(100);
    assert.deepEqual(uploadDirs(srv), [], 'the rejected image was deleted');

    const png = makePng();
    const ok = await put({ kind: 'image', name: '../../evil.sh', body: png });
    assert.equal(ok.status, 200, ok.text);
    const { names } = stored(ok.json.id);
    assert.equal(names.length, 1);
    assert.match(names[0], /^image-\d{8}-\d{6}\.png$/, 'the name parameter is ignored for images');
    const unnamed = await put({ query: 'kind=image', body: png });
    assert.equal(unnamed.status, 200, 'an image needs no name');
    assert.deepEqual((await transferState(srv)).uploads.map((u) => u.kind), ['image', 'image']);
    await endSessionAndReopen();
  });

  test('exactly Content-Length bytes are taken; the next request on the connection is served', opts, async () => {
    const head = (name, length, close) => `POST /transfer/put?kind=file&name=${name} HTTP/1.1\r\nHost: ${srv.host}\r\nOrigin: ${srv.origin}\r\n`
      + `Cookie: ${cookie}\r\nContent-Length: ${length}\r\n${close ? 'Connection: close\r\n' : ''}\r\n`;
    const r = await rawRequest({ port: srv.port, request: `${head('one.txt', 5)}first${head('two.txt', 6, true)}second`, ms: 5000 });
    const text = r.raw.toString('latin1');
    assert.equal(text.split('HTTP/1.1 200').length - 1, 2, `two answers on one connection:\n${text}`);
    const ids = [...text.matchAll(/"id":"([A-Za-z0-9_-]{22})","size":(\d+)/g)];
    assert.deepEqual(ids.map((m) => Number(m[2])), [5, 6]);
    for (const m of ids) secrets.add(m[1]);
    assert.deepEqual(readFileSync(path.join(stored(ids[0][1]).dir, 'one.txt'), 'utf8'), 'first');
    assert.deepEqual(readFileSync(path.join(stored(ids[1][1]).dir, 'two.txt'), 'utf8'), 'second');
    // `Expect: 100-continue` gets no interim response.
    const expect = await put({ name: 'e.txt', body: 'expect', headers: { Expect: '100-continue' } });
    assert.equal(expect.status, 200);
    assert.doesNotMatch(expect.raw.toString('latin1'), /100 Continue/i);
    await endSessionAndReopen();
  });

  test('a body that ends early leaves nothing behind', opts, async () => {
    const head = `POST /transfer/put?kind=file&name=short.bin HTTP/1.1\r\nHost: ${srv.host}\r\nOrigin: ${srv.origin}\r\nCookie: ${cookie}\r\nContent-Length: 100000\r\n\r\n`;
    const at = srv.stderr().length;
    const r = await rawRequest({ port: srv.port, request: Buffer.concat([Buffer.from(head, 'latin1'), crypto.randomBytes(70000)]), ms: 400 });
    assert.equal(r.status, 0, 'no answer before the body is complete');
    await logged(srv, /transfer upload [^\n]*ok=false[^\n]*error=disconnected/, at);
    await sleep(100);
    assert.deepEqual(uploadDirs(srv), [], 'the partial upload was deleted');
    assert.deepEqual((await transferState(srv)).uploads, []);
  });

  test('a body that stalls for 30 s is answered 408 and deleted', opts, async () => {
    // 1 MiB, the largest this server takes: the absolute deadline (30 s + size / 64 KiB/s = 46 s)
    // is not reached at 31 s, so only the rule "no byte for 30 s" can answer.
    const head = `POST /transfer/put?kind=file&name=slow.bin HTTP/1.1\r\nHost: ${srv.host}\r\nOrigin: ${srv.origin}\r\nCookie: ${cookie}\r\nContent-Length: 1048576\r\n\r\n`;
    const pending = rawRequest({ port: srv.port, request: `${head}only the start`, ms: 8000 });
    await sleep(200);
    assert.deepEqual((await transferState(srv)).uploads, [{ size: 1048576, kind: 'file', pasted: false, complete: false }]);
    assert.deepEqual(readdirSync(path.join(srv.stateDir, 'transfer', uploadDirs(srv)[0])), ['.part']);
    await advanceClock(srv, 20, () => settled(ws));
    assert.equal((await transferState(srv)).uploads.length, 1, 'still waiting after 20 s');
    await advanceClock(srv, 11, () => settled(ws));
    const r = await pending;
    assert.equal(r.status, 408, r.raw.toString('latin1'));
    assert.deepEqual(JSON.parse(r.body.toString('utf8')), { error: 'timeout' });
    assert.ok(r.closed, 'the connection is closed');
    await sleep(100);
    assert.deepEqual(uploadDirs(srv), []);
  });

  test('two uploads at a time per session; the third is 429 busy', opts, async () => {
    const open = [];
    const start = (name) => new Promise((resolve) => {
      const s = net.connect(srv.port, '127.0.0.1', () => {
        s.write(`POST /transfer/put?kind=file&name=${name} HTTP/1.1\r\nHost: ${srv.host}\r\nOrigin: ${srv.origin}\r\nCookie: ${cookie}\r\nContent-Length: 10\r\n\r\nhalf`);
        resolve(s);
      });
      s.on('error', () => {});
      s.answer = '';
      s.on('data', (d) => { s.answer += d.toString('latin1'); });
      open.push(s);
    });
    try {
      const a = await start('a.bin');
      await start('b.bin');
      await sleep(200);
      assert.equal((await transferState(srv)).uploads.filter((u) => !u.complete).length, 2);
      const third = await put({ name: 'c.bin', body: 'whole body' });
      assertErrorAnswer(third, 429, 'busy', 'a third upload');
      assert.equal(third.headers['retry-after'], '2');
      // One of the two finishes: there is room again.
      a.write('-done.');
      for (let i = 0; i < 100 && !a.answer.includes('\r\n\r\n'); i++) await sleep(20);
      assert.match(a.answer, /^HTTP\/1\.1 200 /);
      assert.equal((await put({ name: 'c.bin', body: 'whole body' })).status, 200);
    } finally {
      for (const s of open) s.destroy();
    }
    await sleep(200);
    assert.equal((await transferState(srv)).uploads.filter((u) => !u.complete).length, 0, 'the abandoned upload is gone');
    await endSessionAndReopen();
  });

  test('two tabs of one session: the session uploads, only the controlling tab pastes', opts, async () => {
    const tab = await openClient(srv, cookie);
    try {
      assert.equal(tab.hello.role, 'view', 'the second tab watches');
      const r = await put({ name: 'tab.txt', body: 'from the session' });
      assert.equal(r.status, 200, 'the upload belongs to the session, not to a tab');
      assert.deepEqual(await paste(tab, [r.json.id]), { t: 'paste', n: pasteCounter, ok: false, why: 'not_controller' });
      assert.equal((await paste(ws, [r.json.id])).ok, true);
    } finally {
      tab.destroy();
    }
    await advanceClock(srv, 3, () => settled(ws));
  });

  test('the 8192-byte body limit still holds everywhere else', opts, async () => {
    for (const target of ['/login', '/logout', '/no/such/path', '/api/status', '/transfer/get/' + 'A'.repeat(43), '/transfer/putx']) {
      const r = await http(srv, { method: 'POST', path: target, headers: { Cookie: cookie, Origin: srv.origin, 'Content-Length': '8193' } });
      assert.equal(r.status, 413, target);
      assert.doesNotMatch(r.text, /too_large/, `${target}: the parser's answer, not the route's`);
    }
    const fits = await http(srv, { method: 'POST', path: '/login', body: `password=${'x'.repeat(8192 - 9)}`, headers: { Origin: srv.origin } });
    assert.notEqual(fits.status, 413, 'exactly 8192 bytes are still read');
  });

  test('quota: full is 507, and only uploads pasted long ago make room', opts, async () => {
    await endSessionAndReopen();
    // The upload pasted by the previous test is still stored (pasted uploads are kept): fill the
    // quota of 3 MiB exactly around it.
    const kept = (await transferState(srv)).bytes;
    const block = (size = MIB) => crypto.randomBytes(size);
    const a = await put({ name: 'a.bin', body: block() });
    const b = await put({ name: 'b.bin', body: block() });
    const c = await put({ name: 'c.bin', body: block(MIB - kept) });
    assert.deepEqual([a.status, b.status, c.status], [200, 200, 200]);
    assertErrorAnswer(await put({ name: 'd.bin', body: 'one byte too many' }), 507, 'quota', 'over the quota');
    assert.equal((await transferState(srv)).bytes, 3 * MIB);

    // Pasted uploads are kept for 600 s: no room yet.
    assert.equal((await paste(ws, [a.json.id])).ok, true);
    await advanceClock(srv, 300, async () => { ws.send({ t: 'ua' }); await settled(ws); });
    assert.equal((await paste(ws, [b.json.id])).ok, true);
    assertErrorAnswer(await put({ name: 'd.bin', body: 'still no room' }), 507, 'quota', 'pasted less than 600 s ago');
    // 601 s after the first paste: the pasted uploads go, oldest first, until the new one fits (the
    // small one of the previous test is not enough); the newer pasted one and the unpasted one stay.
    await advanceClock(srv, 301, async () => { ws.send({ t: 'ua' }); await settled(ws); });
    const d = await put({ name: 'd.bin', body: block(kept + 1) });
    assert.equal(d.status, 200, d.text);
    const dirs = uploadDirs(srv);
    assert.ok(!dirs.includes(a.json.id), 'the upload pasted 601 s ago was evicted');
    assert.ok(dirs.includes(b.json.id) && dirs.includes(c.json.id) && dirs.includes(d.json.id));
    const state = await transferState(srv);
    assert.deepEqual(state.uploads.map((u) => u.pasted).sort(), [false, false, true]);
  });

  test('pasted uploads survive their session and go after 24 hours', opts, async () => {
    const pastedBefore = (await transferState(srv)).uploads.filter((u) => u.pasted).length;
    assert.equal(pastedBefore, 1);
    ws.destroy();
    await http(srv, { method: 'POST', path: '/logout', body: '', headers: { Cookie: cookie, Origin: srv.origin } });
    await sleep(150);
    assert.deepEqual((await transferState(srv)).uploads, [{ size: MIB, kind: 'file', pasted: true, complete: true }],
      'the unpasted uploads went with the session, the pasted one stays');
    // No client is connected: the clock can jump.
    await http(srv, { method: 'POST', path: '/api/test/clock?advance=82800', body: '' });
    await sleep(150);
    assert.equal((await transferState(srv)).uploads.length, 1, 'kept at 23 h');
    await http(srv, { method: 'POST', path: '/api/test/clock?advance=7200', body: '' });
    await sleep(150);
    assert.deepEqual((await transferState(srv)).uploads, []);
    assert.deepEqual(uploadDirs(srv), []);
    cookie = (await signIn(srv)).cookie;
    ws = await openClient(srv, cookie);
  });

  test('nothing partial is left, and no name, id or query reached the logs', opts, async () => {
    const tree = readTree(path.join(srv.stateDir, 'transfer'));
    assert.equal(tree, '', 'the transfer directory holds no file any more');
    for (const dir of uploadDirs(srv)) assert.ok(!readdirSync(path.join(srv.stateDir, 'transfer', dir)).includes('.part'));
    const audit = readTree(srv.logDir);
    assert.match(audit, /transfer_upload/, 'uploads are in the audit log');
    assert.match(audit, /transfer_paste/, 'pastes are in the audit log');
    for (const name of ['passwd', 'bashrc', 'evil', 'slow.bin', 'short.bin', 'tab.txt', 'd.bin']) secrets.add(name);
    assertNothingLogged(srv, [...secrets].filter((s) => s.length >= 6));
  });
});

// ---- paste -----------------------------------------------------------------------------------

describe('transfer: the paste message and the pasteboard', opts, () => {
  let srv;
  let cookie;
  let ws;
  const MARKERS = ['org.nspasteboard.TransientType', 'org.nspasteboard.AutoGeneratedType', 'dev.keyhole.transfer'];
  before(async () => {
    if (skip) return;
    srv = await startServer({ args: ['--allow-upload', '--allow-clipboard-out', '--test-pasteboard', testPasteboardName(), '--log-level', 'debug'] });
    cookie = (await signIn(srv)).cookie;
    ws = await openClient(srv, cookie);
  });
  after(async () => {
    if (ws) ws.destroy();
    if (srv) await srv.stop();
  });

  const put = (options) => upload(srv, cookie, options);
  // Past the restore delay and the one-per-second rate; the restore itself runs on a work queue.
  const pass = async (seconds = 2.5) => {
    await advanceClock(srv, seconds, () => settled(ws));
    await sleep(150);
  };
  const inputLog = async () => JSON.parse((await http(srv, { path: '/api/test/input-log' })).text).events;

  test('a file upload is pasted as a file URL with Keyhole\'s markers, and the clipboard comes back', opts, async () => {
    await pasteboardDo(srv, 'do=text');
    const original = await pasteboardState(srv);
    assert.deepEqual(original.kinds, ['text']);
    assert.equal(original.text.sha256, sha256(CLIP_TEXT));

    const body = crypto.randomBytes(5000);
    const up = await put({ name: 'notes \u2713.txt', body });
    await http(srv, { method: 'POST', path: '/api/test/input-log?clear=1', body: '' });
    assert.deepEqual(await paste(ws, [up.json.id]), { t: 'paste', n: pasteCounter, ok: true });
    assert.deepEqual(await inputLog(), [{ kind: 'paste', ids: 1 }], 'the job went through the input stage, once');

    const taken = await pasteboardState(srv);
    assert.deepEqual(taken.kinds, ['files']);
    assert.equal(taken.items, 1);
    assert.deepEqual(taken.files, [{ name: 'notes \u2713.txt', size: body.length, sha256: sha256(body) }]);
    assert.deepEqual(taken.markers, MARKERS);
    assert.equal(taken.pendingRestore, true);
    assert.ok(taken.changeCount > original.changeCount);
    assert.deepEqual((await transferState(srv)).uploads, [{ size: 5000, kind: 'file', pasted: true, complete: true }]);

    // Not yet at 1.5 s, restored after 2 s.
    await pass(1.5);
    assert.equal((await pasteboardState(srv)).pendingRestore, true);
    await pass(0.7);
    const restored = await pasteboardState(srv);
    assert.equal(restored.pendingRestore, false);
    assert.deepEqual(restored.kinds, ['text']);
    assert.deepEqual(restored.text, original.text, 'the owner\'s content is back, byte for byte');
    assert.deepEqual(restored.markers, ['org.nspasteboard.RestoredType']);
    assert.match(srv.stderr(), /transfer restore outcome=restored/);
  });

  test('one image upload is pasted as PNG and TIFF data', opts, async () => {
    const png = makePng(4, 3, 7);
    const up = await put({ kind: 'image', name: 'image.png', body: png });
    assert.equal(up.status, 200, up.text);
    assert.equal((await paste(ws, [up.json.id])).ok, true);
    const taken = await pasteboardState(srv);
    assert.deepEqual(taken.kinds, ['image']);
    assert.equal(taken.items, 1);
    assert.deepEqual(taken.image, { bytes: png.length, sha256: sha256(png), tiff: true });
    assert.deepEqual(taken.markers, MARKERS);
    await pass();
    assert.deepEqual((await pasteboardState(srv)).kinds, ['text']);
  });

  test('several uploads are pasted as files, an image among them as its .png file', opts, async () => {
    const png = makePng(2, 2, 3);
    const a = await put({ name: 'first.txt', body: 'first' });
    const b = await put({ kind: 'image', name: 'x', body: png });
    const c = await put({ name: 'third.bin', body: 'third!' });
    assert.equal((await paste(ws, [a.json.id, b.json.id, c.json.id])).ok, true);
    const taken = await pasteboardState(srv);
    assert.deepEqual(taken.kinds, ['files']);
    assert.equal(taken.items, 3, 'one pasteboard item per file');
    assert.deepEqual(taken.files.map((f) => f.size), [5, png.length, 6], 'in the order of the ids');
    assert.equal(taken.files[0].name, 'first.txt');
    assert.match(taken.files[1].name, /^image-\d{8}-\d{6}\.png$/);
    assert.equal(taken.files[1].sha256, sha256(png));
    await pass();
    // An id can be pasted again.
    assert.equal((await paste(ws, [c.json.id])).ok, true);
    assert.deepEqual((await pasteboardState(srv)).files, [{ name: 'third.bin', size: 6, sha256: sha256('third!') }]);
    await pass();
  });

  test('bad_upload, bad_image and rate are answers, never silence', opts, async () => {
    const before = await pasteboardState(srv);
    assert.deepEqual(await paste(ws, ['A'.repeat(22)]), { t: 'paste', n: pasteCounter, ok: false, why: 'bad_upload' });
    await pass(1.2);
    const mine = await put({ name: 'mine.txt', body: 'mine' });
    assert.equal((await paste(ws, [mine.json.id, 'B'.repeat(22)])).why, 'bad_upload', 'one unknown id refuses the whole paste');
    await pass(1.2);

    // A PNG signature with nothing decodable behind it is accepted as an upload and refused as a paste.
    const broken = await put({ kind: 'image', name: 'x', body: Buffer.concat([PNG_SIGNATURE, Buffer.from('not really a picture')]) });
    assert.equal(broken.status, 200);
    assert.equal((await paste(ws, [broken.json.id])).why, 'bad_image');
    const after = await pasteboardState(srv);
    assert.equal(after.changeCount, before.changeCount, 'a refused paste does not touch the pasteboard');
    assert.equal(after.pendingRestore, false);

    // One paste per second per connection.
    await pass(1.2);
    assert.equal((await paste(ws, [mine.json.id])).ok, true);
    assert.deepEqual(await paste(ws, [mine.json.id]), { t: 'paste', n: pasteCounter, ok: false, why: 'rate' });
    await pass();
  });

  test('a malformed paste is err bad_msg like any other malformed message', opts, async () => {
    const id = 'A'.repeat(22);
    const bad = [
      { t: 'paste', n: 1, ids: [] }, { t: 'paste', n: 1, ids: Array.from({ length: 17 }, (_, i) => `${String(i).padStart(2, '0')}${'A'.repeat(20)}`) },
      { t: 'paste', n: 1, ids: [id, id] }, { t: 'paste', n: 1, ids: ['short'] }, { t: 'paste', n: 1, ids: [`${'A'.repeat(21)}/`] },
      { t: 'paste', n: 1, ids: [`../${'A'.repeat(19)}`] }, { t: 'paste', n: -1, ids: [id] }, { t: 'paste', n: 4294967296, ids: [id] },
      { t: 'paste', n: 1 }, { t: 'paste', ids: [id] }, { t: 'paste', n: 1, ids: id },
    ];
    for (const message of bad) {
      // Three malformed messages in 10 s close a connection: one connection per message.
      const one = await openClient(srv, cookie);
      one.send(message);
      const err = await one.nextJson('err');
      assert.equal(err.code, 'bad_msg', JSON.stringify(message));
      assert.equal(one.messages.filter((m) => m.json && m.json.t === 'paste').length, 0);
      one.destroy();
    }
  });

  test('another session can neither paste my uploads nor paste at all', opts, async () => {
    const mine = await put({ name: 'private.txt', body: 'private' });
    const otherCookie = (await signIn(srv)).cookie;
    const other = await openClient(srv, otherCookie);
    try {
      assert.equal(other.hello.role, 'view');
      assert.equal((await paste(other, [mine.json.id])).why, 'not_controller');
      assert.equal((await upload(srv, otherCookie, { name: 'theirs.txt', body: 'theirs' })).json.error, 'not_controller');
      // After taking control the other session controls, and still cannot name my upload.
      other.send({ t: 'ctl', a: 'take' });
      await other.next((m) => m.json && m.json.t === 'state' && m.json.controller === true);
      assert.equal((await paste(other, [mine.json.id])).why, 'bad_upload', 'an id of another session is unknown');
      assert.equal((await pasteboardState(srv)).pendingRestore, false);
      assert.equal((await upload(srv, cookie, { name: 'late.txt', body: 'late' })).json.error, 'not_controller', 'the former controller cannot upload');
    } finally {
      other.destroy();
    }
    await sleep(100);
    // Control is taken back by the first client (its own session may take at most once per 10 s).
    await advanceClock(srv, 11, () => settled(ws));
    ws.send({ t: 'ctl', a: 'take' });
    await ws.next((m) => m.json && m.json.t === 'state' && m.json.controller === true);
  });

  test('a second paste before the restore keeps the owner\'s original content', opts, async () => {
    await pasteboardDo(srv, 'do=image');
    const original = await pasteboardState(srv);
    assert.deepEqual(original.kinds, ['image']);
    const a = await put({ name: 'a.txt', body: 'a' });
    const b = await put({ name: 'b.txt', body: 'bb' });
    assert.equal((await paste(ws, [a.json.id])).ok, true);
    await pass(1.2);
    assert.equal((await pasteboardState(srv)).pendingRestore, true);
    assert.equal((await paste(ws, [b.json.id])).ok, true);
    assert.equal((await pasteboardState(srv)).files[0].name, 'b.txt');
    // 1.2 s after the second paste the first one's 2 s have passed: the restore waits for the last.
    await pass(1.2);
    assert.equal((await pasteboardState(srv)).pendingRestore, true);
    await pass(1.2);
    const restored = await pasteboardState(srv);
    assert.deepEqual(restored.kinds, ['image']);
    assert.equal(restored.image.sha256, original.image.sha256, 'not the first upload: the content from before both');
  });

  test('the restore is skipped when somebody else wrote the pasteboard meanwhile', opts, async () => {
    const up = await put({ name: 'a.txt', body: 'a' });
    assert.equal((await paste(ws, [up.json.id])).ok, true);
    await pasteboardDo(srv, 'do=files');
    const foreign = await pasteboardState(srv);
    const at = srv.stderr().length;
    await pass();
    await logged(srv, /transfer restore outcome=skipped/, at);
    const after = await pasteboardState(srv);
    assert.equal(after.changeCount, foreign.changeCount, 'nothing was touched');
    assert.equal(after.pendingRestore, false);
    assert.equal(after.items, 4);
  });

  test('when the pasteboard may not be read nothing is saved and it is cleared afterwards', opts, async () => {
    await pasteboardDo(srv, 'do=text&access=ask');
    try {
      const up = await put({ name: 'a.txt', body: 'a' });
      const at = srv.stderr().length;
      assert.equal((await paste(ws, [up.json.id])).ok, true, 'writing is not restricted');
      await logged(srv, /transfer paste [^\n]*ok=true saved=false/, at);
      await pass();
      const after = await pasteboardState(srv);
      assert.deepEqual(after.kinds, [], 'cleared, not restored');
      assert.equal(after.items, 0);
      assert.match(srv.stderr().slice(at), /transfer restore outcome=cleared/);
    } finally {
      await pasteboardDo(srv, 'access=allow');
    }
  });

  test('losing control restores the pasteboard at once; Keyhole\'s own write is never offered', opts, async () => {
    await pasteboardDo(srv, 'do=text');
    const from = ws.messages.length;
    await click(ws); // arms the watcher
    const up = await put({ name: 'a.txt', body: 'a' });
    assert.equal((await paste(ws, [up.json.id])).ok, true);
    await sleep(500);
    assert.deepEqual(transferMessages(ws, from), [], 'the upload on the pasteboard is not offered back');
    assert.equal((await pasteboardState(srv)).pendingRestore, true);

    const other = await openClient(srv, (await signIn(srv)).cookie);
    try {
      other.send({ t: 'ctl', a: 'take' });
      await other.next((m) => m.json && m.json.t === 'state' && m.json.controller === true);
      await sleep(300);
      const after = await pasteboardState(srv);
      assert.equal(after.pendingRestore, false);
      assert.deepEqual(after.kinds, ['text'], 'restored without waiting for the delay');
      await sleep(400);
      assert.deepEqual(transferMessages(ws, from), []);
      assert.deepEqual(transferMessages(other), [], 'the restore is not offered to the new controller either');
    } finally {
      other.destroy();
    }
  });

  test('shutdown restores the pasteboard and no id or name reached the logs', opts, async () => {
    // A server of its own, so that its pasteboard can be looked at through a second server.
    const name = testPasteboardName();
    const args = ['--allow-upload', '--test-pasteboard', name, '--log-level', 'debug'];
    const first = await startServer({ args });
    let second;
    try {
      second = await startServer({ args });
      const c1 = (await signIn(first)).cookie;
      const w1 = await openClient(first, c1);
      await pasteboardDo(first, 'do=text');
      const up = await upload(first, c1, { name: 'shutdown-secret.txt', body: 'x' });
      assert.equal((await paste(w1, [up.json.id])).ok, true);
      assert.deepEqual((await pasteboardState(second)).kinds, ['files'], 'the named pasteboard is shared between processes');
      w1.destroy();
      const exit = await first.stop();
      assert.equal(exit.code, 0);
      const after = await pasteboardState(second);
      assert.deepEqual(after.kinds, ['text'], 'restored at shutdown');
      assert.deepEqual(after.markers, ['org.nspasteboard.RestoredType']);
      assertNothingLogged({ logDir: first.logDir, stderr: first.stderr }, [up.json.id, 'shutdown-secret']);
    } finally {
      await first.stop();
      if (second) await second.stop();
    }
  });
});

// ---- clipboard out ---------------------------------------------------------------------------

describe('transfer: clip offers and GET /transfer/get', opts, () => {
  let srv;
  let cookie;
  let ws;
  const secrets = new Set();
  before(async () => {
    if (skip) return;
    srv = await startServer({ args: ['--allow-upload', '--allow-clipboard-out', '--test-pasteboard', testPasteboardName(), '--log-level', 'debug'] });
    cookie = (await signIn(srv)).cookie;
    ws = await openClient(srv, cookie);
  });
  after(async () => {
    if (ws) ws.destroy();
    if (srv) await srv.stop();
  });

  // One offer: a click of the controller, then a foreign write. Offers are limited to one per
  // second, so the clock moves on first.
  async function offer(mode, client = ws) {
    await advanceClock(srv, 1.1, () => settled(client));
    await click(client);
    await pasteboardDo(srv, `do=${mode}`);
    const clip = await nextClip(client);
    if (clip.tok) secrets.add(clip.tok);
    for (const f of clip.files || []) secrets.add(f.tok);
    return clip;
  }
  const get = (token, options) => download(srv, cookie, token, options);

  test('text copied right after remote input is offered, unchanged', opts, async () => {
    const clip = await offer('text');
    assert.deepEqual(Object.keys(clip), ['t', 'id', 'kind', 's']);
    assert.equal(clip.kind, 'text');
    assert.equal(clip.s, CLIP_TEXT);
    assert.equal(Buffer.byteLength(clip.s), 31);
    // "<", ">" and "&" travel escaped, as in every other message.
    const raw = ws.messages.find((m) => m.json === clip || (m.json && m.json.t === 'clip' && m.json.id === clip.id)).text;
    assert.match(raw, /\\u003ctag\\u003e\\u0026/);
    assert.equal((await transferState(srv)).tokens, 0, 'a text offer has no token');
  });

  test('without remote input, after the window, or with local input nothing is offered and nothing is said', opts, async () => {
    await disarm(srv);
    const from = ws.messages.length;
    let at = srv.stderr().length;
    // No input at all: the watcher is not armed.
    await pasteboardDo(srv, 'do=text');
    await sleep(700);
    assert.deepEqual(transferMessages(ws, from), []);
    assert.doesNotMatch(srv.stderr().slice(at), /clip (offer|dropped)/, 'the pasteboard was not even looked at');

    // Input that does not arm: a move, a wheel step, a button release.
    ws.send({ t: 'm', g: 1, x: 0.5, y: 0.5 });
    ws.send({ t: 'w', g: 1, x: 0.5, y: 0.5, dx: 0, dy: 10 });
    ws.send({ t: 'b', g: 1, x: 0.5, y: 0.5, btn: 0, down: false, n: 1 });
    ws.send({ t: 'k', vk: 0, down: false, ch: 'a' });
    await settled(ws);
    await pasteboardDo(srv, 'do=image');
    await sleep(700);
    assert.deepEqual(transferMessages(ws, from), []);

    // A click, then more than 3 s: the window has passed.
    await click(ws);
    await disarm(srv);
    await pasteboardDo(srv, 'do=text');
    await sleep(700);
    assert.deepEqual(transferMessages(ws, from), []);
    assert.doesNotMatch(srv.stderr().slice(at), /clip (offer|dropped)/);

    // Somebody is at the Mac: dropped silently.
    await pasteboardDo(srv, 'local-idle=0');
    try {
      at = srv.stderr().length;
      await click(ws);
      await pasteboardDo(srv, 'do=image');
      await logged(srv, /clip dropped reason=local_input/, at);
    } finally {
      await pasteboardDo(srv, 'local-idle=3600');
    }
    // A writer that names itself and is not the target: dropped silently.
    at = srv.stderr().length;
    await click(ws);
    await pasteboardDo(srv, 'do=source-other');
    await logged(srv, /clip dropped reason=source_mismatch/, at);
    await sleep(300);
    assert.deepEqual(transferMessages(ws, from), [], 'no clip and no note for any of them');
    assert.equal((await transferState(srv)).tokens, 0);
  });

  test('key-down and text arm the watcher as a click does', opts, async () => {
    await disarm(srv);
    ws.send({ t: 'k', vk: 0, down: true, ch: 'a' });
    ws.send({ t: 'k', vk: 0, down: false, ch: 'a' });
    await settled(ws);
    await pasteboardDo(srv, 'do=text');
    assert.equal((await nextClip(ws)).kind, 'text');
    await disarm(srv);
    ws.send({ t: 'text', s: 'typed' });
    await settled(ws);
    await pasteboardDo(srv, 'do=text');
    assert.equal((await nextClip(ws)).kind, 'text');
  });

  test('concealed and remote content, a denied pasteboard and the rate limit produce their notes', opts, async () => {
    await disarm(srv);
    for (const [mode, why] of [['concealed', 'clip_concealed'], ['remote', 'clip_concealed']]) {
      await advanceClock(srv, 1.1, () => settled(ws));
      await click(ws);
      await pasteboardDo(srv, `do=${mode}`);
      const note = await nextClipNote(ws);
      assert.deepEqual({ t: note.t, kind: note.kind, why: note.why }, { t: 'note', kind: 'clip', why }, mode);
    }
    await advanceClock(srv, 1.1, () => settled(ws));
    await click(ws);
    await pasteboardDo(srv, 'do=text&access=ask');
    try {
      assert.equal((await nextClipNote(ws)).why, 'clip_denied');
    } finally {
      await pasteboardDo(srv, 'access=allow');
    }
    // Two offers within one second: the second becomes a note.
    const first = await offer('text');
    assert.equal(first.kind, 'text');
    await click(ws);
    await pasteboardDo(srv, 'do=text');
    assert.equal((await nextClipNote(ws)).why, 'rate');
    assert.equal(transferMessages(ws).filter((j) => j.t === 'clip' && j.id > first.id).length, 0);
  });

  test('an image is offered with its size and one token; the download is the PNG', opts, async () => {
    const clip = await offer('image');
    assert.deepEqual(Object.keys(clip), ['t', 'id', 'kind', 'size', 'tok']);
    assert.match(clip.tok, TOKEN);
    const onPasteboard = (await pasteboardState(srv)).image;
    assert.equal(clip.size, onPasteboard.bytes);
    assert.equal((await transferState(srv)).tokens, 1);

    const r = await get(clip.tok);
    assert.equal(r.status, 200);
    assert.equal(r.headers['content-type'], 'image/png');
    assert.equal(r.headers['content-length'], String(clip.size));
    assert.equal(r.headers['content-disposition'], 'attachment; filename="image.png"; filename*=UTF-8\'\'image.png');
    assert.equal(r.headers['x-content-type-options'], 'nosniff');
    assert.equal(r.headers['cache-control'], 'no-store');
    assert.match(r.headers['content-security-policy'], /default-src 'self'/);
    assert.equal(r.headers['x-frame-options'], 'DENY');
    assert.deepEqual(r.body.subarray(0, 8), PNG_SIGNATURE);
    assert.equal(sha256(r.body), onPasteboard.sha256);
    assert.equal((await get(clip.tok)).status, 404, 'a token works once');
    assert.equal((await transferState(srv)).tokens, 0);
    assert.deepEqual(readdirSync(path.join(srv.stateDir, 'transfer', 'out')), [], 'the spool file has no name on disk');
  });

  test('files: two are offered, the directory and the link are skipped; downloads are byte-identical', opts, async () => {
    const clip = await offer('files');
    assert.deepEqual(Object.keys(clip), ['t', 'id', 'kind', 'files', 'skipped']);
    assert.equal(clip.skipped, 2);
    assert.deepEqual(clip.files.map((f) => [f.name, f.size]), [['fixture-clip.txt', CLIP_FILE.length], [SECOND_NAME, 256]]);
    for (const f of clip.files) assert.match(f.tok, TOKEN);
    assert.notEqual(clip.files[0].tok, clip.files[1].tok);
    assert.deepEqual(await transferState(srv).then((s) => [s.tokens, s.openFiles]), [2, 2]);

    const second = await get(clip.files[1].tok);
    assert.equal(second.status, 200);
    assert.equal(second.headers['content-type'], 'application/octet-stream');
    assert.equal(second.headers['content-length'], '256');
    // The ASCII fallback replaces every byte outside [A-Za-z0-9._ -]: three per CJK character.
    assert.equal(second.headers['content-disposition'], 'attachment; filename="______ 2.bin"; filename*=UTF-8\'\'%E6%8A%A5%E5%91%8A%202.bin');
    assert.deepEqual(second.body, CLIP_SECOND);
    // `Range` is ignored: the whole file, once.
    const first = await get(clip.files[0].tok, { headers: { Range: 'bytes=0-3' } });
    assert.equal(first.status, 200);
    assert.deepEqual(first.body, CLIP_FILE);
    assert.equal(first.headers['content-range'], undefined);
    await sleep(100);
    assert.deepEqual(await transferState(srv).then((s) => [s.tokens, s.openFiles]), [0, 0], 'the descriptors are closed');
  });

  test('a token is refused without its session, from another site, with another method, and stays usable', opts, async () => {
    const clip = await offer('file');
    const tok = clip.files[0].tok;
    const otherCookie = (await signIn(srv)).cookie;
    // None of these consumes the token.
    assert.equal((await download(srv, null, tok)).status, 401, 'no session');
    assert.equal((await download(srv, 'kh=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA', tok)).status, 401, 'a made-up session');
    const foreign = await download(srv, otherCookie, tok);
    assert.equal(foreign.status, 404, 'another signed-in session');
    const never = await get('A'.repeat(43));
    assert.deepEqual([foreign.status, foreign.text, foreign.headers['content-type']], [never.status, never.text, never.headers['content-type']],
      'another session\'s token looks like one that never existed');
    for (const site of ['cross-site', 'same-site', 'none']) {
      assert.equal((await get(tok, { headers: { 'Sec-Fetch-Site': site } })).status, 403, `Sec-Fetch-Site: ${site}`);
    }
    assert.equal((await get(tok, { method: 'HEAD' })).status, 405, 'HEAD would reveal the size');
    assert.equal((await http(srv, { method: 'POST', path: `/transfer/get/${tok}`, body: '', headers: { Cookie: cookie, Origin: srv.origin } })).status, 405);
    for (const variant of [`${tok}?x=1`, `${tok}?`, `${tok}/`, `${tok}A`, tok.slice(0, 42), `../get/${tok}`, `${tok.slice(0, 42)}%41`, `${tok}%00`, `x/${tok}`]) {
      const r = await http(srv, { path: `/transfer/get/${variant}`, headers: { Cookie: cookie } });
      assert.ok([400, 404].includes(r.status), `${variant.replace(tok, '<tok>')}: ${r.status}`);
    }
    assert.equal((await http(srv, { path: `/TRANSFER/GET/${tok}`, headers: { Cookie: cookie } })).status, 404);
    assert.equal((await transferState(srv)).tokens, 1, 'still there after every refusal');
    const ok = await get(tok, { headers: { 'Sec-Fetch-Site': 'same-origin' } });
    assert.equal(ok.status, 200);
    assert.deepEqual(ok.body, CLIP_FILE);
    assert.equal((await get(tok, { headers: { 'Sec-Fetch-Site': 'same-origin' } })).status, 404, 'used');
  });

  test('a token dies after 300 s and when a new offer replaces it', opts, async () => {
    const old = await offer('file');
    const replaced = await offer('image');
    assert.ok(replaced.id > old.id, 'offer ids increase');
    assert.equal((await get(old.files[0].tok)).status, 404, 'the previous offer was revoked');
    assert.equal((await transferState(srv)).tokens, 1);

    await advanceClock(srv, 299, async () => { ws.send({ t: 'ua' }); await settled(ws); });
    assert.equal((await transferState(srv)).tokens, 1, 'alive at 299 s');
    await advanceClock(srv, 2, () => settled(ws));
    assert.equal((await transferState(srv)).tokens, 0);
    assert.equal((await get(replaced.tok)).status, 404, 'expired');
    assert.equal((await transferState(srv)).openFiles, 0);
  });

  test('the file that is sent is the one that was copied, whatever happens to its path', opts, async () => {
    const file = path.join(srv.stateDir, 'test-clip', 'fixture-clip.txt');
    // Replaced by another file under the same name: the held descriptor still reads the original.
    const swapped = await offer('file');
    writeFileSync(`${file}.new`, 'something else entirely, and longer than before');
    renameSync(`${file}.new`, file);
    const original = await get(swapped.files[0].tok);
    assert.equal(original.status, 200);
    assert.deepEqual(original.body, CLIP_FILE);

    // Truncated in place: the announced length cannot be met, and the connection just ends.
    const cut = await offer('file');
    assert.equal(cut.files[0].size, CLIP_FILE.length);
    truncateSync(file, 4);
    const short = await get(cut.files[0].tok);
    assert.equal(short.status, 200);
    assert.equal(short.headers['content-length'], String(CLIP_FILE.length));
    assert.ok(short.body.length < CLIP_FILE.length, `a failed download, not a short file passed off as whole (${short.body.length} bytes)`);
    assert.ok(short.closed);

    // Grown after the offer: bytes beyond the announced size are not sent.
    const grown = await offer('file');
    writeFileSync(file, Buffer.concat([CLIP_FILE, Buffer.from('appended after the offer')]));
    const exact = await get(grown.files[0].tok);
    assert.deepEqual(exact.body, CLIP_FILE);
    await logged(srv, /transfer download [^\n]*complete=false/, 0);
  });

  test('only the controller gets the offer, and its end takes the tokens along', opts, async () => {
    const otherCookie = (await signIn(srv)).cookie;
    const viewer = await openClient(srv, otherCookie);
    const tab = await openClient(srv, cookie);
    try {
      assert.equal(viewer.hello.role, 'view');
      const clip = await offer('file');
      await sleep(300);
      assert.deepEqual(transferMessages(viewer), [], 'a viewer of another session sees nothing');
      assert.deepEqual(transferMessages(tab), [], 'nor does a second tab of the same session');
      // A viewer's input does not arm the watcher.
      await disarm(srv);
      const fromWs = ws.messages.length;
      viewer.send({ t: 'b', g: 1, x: 0.5, y: 0.5, btn: 0, down: true, n: 1 });
      await settled(viewer);
      await pasteboardDo(srv, 'do=text');
      await sleep(600);
      assert.deepEqual(transferMessages(viewer), []);
      assert.deepEqual(transferMessages(ws, fromWs), []);

      // Control moves: the offer is revoked.
      const fresh = await offer('file');
      assert.notEqual(fresh.files[0].tok, clip.files[0].tok);
      viewer.send({ t: 'ctl', a: 'take' });
      await viewer.next((m) => m.json && m.json.t === 'state' && m.json.controller === true);
      assert.equal((await get(fresh.files[0].tok)).status, 404, 'control moved');
      assert.deepEqual(await transferState(srv).then((s) => [s.tokens, s.openFiles]), [0, 0]);

      // The new controller's offer dies with its connection.
      const theirs = await offer('file', viewer);
      viewer.destroy();
      await sleep(200);
      assert.equal((await download(srv, otherCookie, theirs.files[0].tok)).status, 404, 'the controlling connection closed');
      assert.equal((await transferState(srv)).tokens, 0);
    } finally {
      viewer.destroy();
      tab.destroy();
    }
    // The first client takes control again for the last tests.
    await advanceClock(srv, 11, () => settled(ws));
    ws.send({ t: 'ctl', a: 'take' });
    await ws.next((m) => m.json && m.json.t === 'state' && m.json.controller === true);
  });

  test('logout ends the offer, and no name or token reached the logs', opts, async () => {
    const clip = await offer('files');
    await http(srv, { method: 'POST', path: '/logout', body: '', headers: { Cookie: cookie, Origin: srv.origin } });
    await sleep(150);
    assert.equal((await get(clip.files[0].tok)).status, 401, 'the session is gone');
    const again = (await signIn(srv)).cookie;
    assert.equal((await download(srv, again, clip.files[1].tok)).status, 404, 'and a new session cannot use the old token');
    assert.deepEqual(await transferState(srv).then((s) => [s.tokens, s.openFiles]), [0, 0]);

    const audit = readTree(srv.logDir);
    assert.match(audit, /clip_offer/);
    assert.match(audit, /transfer_download/);
    assertNothingLogged(srv, [...secrets, 'fixture-clip', 'fixture text', encodeURIComponent(SECOND_NAME), 'test-clip']);
  });
});

// ---- behind the proxy ------------------------------------------------------------------------

describe('transfer: behind the proxy', opts, () => {
  let proxy;
  let srv;
  before(async () => {
    if (skip) return;
    const port = await freePort();
    proxy = await startProxy({ targetPort: port, proto: 'https', forwardedFor: '198.51.100.23' });
    srv = await startServer({
      port, lanPassword: LAN_PASSWORD,
      args: ['--behind-proxy', '--allowed-host', `127.0.0.1:${proxy.port}`, '--allow-upload', '--allow-clipboard-out',
        '--test-pasteboard', testPasteboardName()],
    });
  });
  after(async () => {
    if (proxy) await proxy.close();
    if (srv) await srv.stop();
  });

  test('upload, paste, offer and download in the HTTPS class', opts, async () => {
    const origin = `https://127.0.0.1:${proxy.port}`;
    const login = await fetch(`${proxy.origin}/login`, {
      method: 'POST', redirect: 'manual', headers: { 'Content-Type': 'application/x-www-form-urlencoded', Origin: origin },
      body: `password=${encodeURIComponent(PASSWORD)}`,
    });
    await login.arrayBuffer();
    const cookie = login.headers.getSetCookie().map((c) => c.split(';')[0]).join('; ');
    assert.match(cookie, /__Host-kh=/);
    const ws = await openClient(srv, cookie, { port: proxy.port, origin });
    try {
      assert.equal(ws.hello.conn, 'https');
      assert.deepEqual([ws.hello.caps.upload, ws.hello.caps.clipOut], [true, true]);

      const body = crypto.randomBytes(200000);
      const put = (o, extra = {}) => fetch(`${proxy.origin}/transfer/put?kind=file&name=${encodeURIComponent('via proxy.bin')}`, {
        method: 'POST', body, headers: { Cookie: cookie, Origin: o, 'Content-Type': 'application/octet-stream', ...extra },
      });
      const wrong = await put(proxy.origin);
      assert.equal(wrong.status, 403, 'an http:// origin on the HTTPS class');
      assert.deepEqual(await wrong.json(), { error: 'origin' });
      const ok = await put(origin);
      assert.equal(ok.status, 200);
      assert.ok(ok.headers.get('strict-transport-security'), 'the class\'s headers are on the answer');
      const { id, size } = await ok.json();
      assert.equal(size, body.length);
      assert.equal((await paste(ws, [id])).ok, true);
      assert.deepEqual((await pasteboardState(srv)).files, [{ name: 'via proxy.bin', size: body.length, sha256: sha256(body) }]);
      await advanceClock(srv, 2.5, () => settled(ws));
      await sleep(150);

      await click(ws);
      await pasteboardDo(srv, 'do=files');
      const clip = await nextClip(ws);
      const r = await fetch(`${proxy.origin}/transfer/get/${clip.files[1].tok}`, { headers: { Cookie: cookie, 'Sec-Fetch-Site': 'same-origin' } });
      assert.equal(r.status, 200);
      assert.match(r.headers.get('content-disposition'), /^attachment; filename="______ 2\.bin"/);
      assert.ok(r.headers.get('strict-transport-security'));
      assert.deepEqual(Buffer.from(await r.arrayBuffer()), CLIP_SECOND);
      // The session exists only in its class: the same token over the loopback class is 401.
      assert.equal((await download(srv, cookie, clip.files[0].tok)).status, 401);
      assert.equal((await transferState(srv)).tokens, 1);
    } finally {
      ws.destroy();
    }
  });

  test('the cleartext class gets neither capability', opts, async () => {
    const forwarded = { 'X-Forwarded-For': '198.51.100.7', 'X-Forwarded-Proto': 'http', 'X-Forwarded-Host': `127.0.0.1:${proxy.port}` };
    const origin = `http://127.0.0.1:${proxy.port}`;
    const lan = await signIn(srv, { password: LAN_PASSWORD, origin, headers: forwarded });
    assert.equal(lan.status, 303);
    const ws = await openClient(srv, lan.cookie, { origin, headers: forwarded });
    try {
      assert.equal(ws.hello.conn, 'cleartext');
      assert.deepEqual([ws.hello.caps.upload, ws.hello.caps.clipOut, ws.hello.caps.input], [false, false, false]);
      const r = await upload(srv, lan.cookie, { name: 'a.txt', body: 'x', origin, headers: forwarded });
      assertErrorAnswer(r, 403, 'view_only', 'an upload over cleartext');
      assert.equal((await paste(ws, ['A'.repeat(22)])).why, 'view_only');
      assert.equal((await download(srv, lan.cookie, 'A'.repeat(43), { headers: forwarded })).status, 404);
    } finally {
      ws.destroy();
    }
  });
});
