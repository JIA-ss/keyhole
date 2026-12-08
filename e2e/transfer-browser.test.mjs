// The transfer feature end to end in the browser: the real page in headless Chrome against the real
// `keyhole` binary (docs/transfer.md T4, T5.5, T6.1). The two sides were written against the
// specification and tested separately (`e2e/client-transfer-browser.test.mjs` against a scripted
// server, `e2e/transfer.test.mjs` with a Node client); this file checks that they agree.
//
//   swift build && KEYHOLE_BROWSER=1 node --test e2e/transfer-browser.test.mjs
//
// The server streams its test pattern and records input (`--test-hooks`): nothing is sent to any
// application. Every pasteboard call goes to a named pasteboard of this file's own
// (`--test-pasteboard`), and in the page `navigator.clipboard` and `document.execCommand` are
// recording stubs installed before any script runs: neither the Mac's general pasteboard nor the
// system clipboard Chrome would use is read or written. Downloads go to a temporary directory.
import test, { before, after } from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { mkdtemp, readFile, readdir, rm } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { launchChrome, findChrome } from './lib/cdp.mjs';
import {
  findBinary, startServer, http, testPasteboardName, pasteboardState, pasteboardDo, transferState, makePng, PASSWORD,
} from './lib/server.mjs';

const enabled = process.env.KEYHOLE_BROWSER === '1';
const skip = !enabled ? 'set KEYHOLE_BROWSER=1 to run the browser tests'
  : !findChrome() ? 'no Chrome/Chromium found'
  : !findBinary() ? 'keyhole binary not found: run "swift build" first' : false;
const opts = { skip, timeout: 60000 };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const sha256 = (data) => crypto.createHash('sha256').update(data).digest('hex');
const CLIP_TEXT = 'Keyhole fixture text ✓ <tag>&';
const CLIP_FILE = Buffer.from('fixture file\n');
const CLIP_SECOND = Buffer.from(Array.from({ length: 256 }, (_, i) => i));
const SECOND_NAME = '报告 2.bin';
const RATE_GAP = 1100; // one paste and one offer per second

// Runs before any script of the page: clipboard writes are recorded, and succeed while
// window.__clip.mode is 'ok' ('reject': refused as by a host that denies the permission).
const CLIPBOARD_STUB = `(() => {
  const state = { mode: 'ok', texts: [], images: [], exec: [], execResult: true };
  window.__clip = state;
  const refuse = () => Promise.reject(new DOMException('stubbed', 'NotAllowedError'));
  const stub = {
    writeText(s) { state.texts.push(s); return state.mode === 'ok' ? Promise.resolve() : refuse(); },
    async write(items) {
      for (const item of items) {
        const blob = await item.getType('image/png');
        const bytes = new Uint8Array(await blob.arrayBuffer());
        state.images.push({ types: [...item.types], type: blob.type, size: blob.size, head: Array.from(bytes.slice(0, 8)) });
      }
      if (state.mode !== 'ok') return refuse();
      return undefined;
    },
    readText: refuse,
    read: refuse,
  };
  Object.defineProperty(Navigator.prototype, 'clipboard', { configurable: true, get: () => stub });
  Document.prototype.execCommand = function (command) { state.exec.push(command); return state.execResult; };
  window.__csp = [];
  document.addEventListener('securitypolicyviolation', (e) => window.__csp.push(e.violatedDirective + ' ' + e.blockedURI));
})();`;

let srv;
let chrome;
let page;
let downloads;
before(async () => {
  if (skip) return;
  srv = await startServer({ args: ['--allow-upload', '--allow-clipboard-out', '--test-pasteboard', testPasteboardName()] });
  chrome = await launchChrome();
  downloads = await mkdtemp(path.join(os.tmpdir(), 'keyhole-downloads-'));
  page = await chrome.newPage();
  await page.send('Network.clearBrowserCookies');
  await page.send('Emulation.setDeviceMetricsOverride', { width: 1280, height: 900, deviceScaleFactor: 1, mobile: false });
  await page.send('Page.addScriptToEvaluateOnNewDocument', { source: CLIPBOARD_STUB });
  await page.captureDownloads(downloads);
  // Sign in through the form, as a person would.
  await page.navigate(`${srv.origin}/`);
  await page.waitFor(`location.pathname === '/login' && !!document.querySelector('input[name=password]')`);
  await page.eval(`document.querySelector('input[name=password]').focus()`);
  await page.send('Input.insertText', { text: PASSWORD });
  const loaded = new Promise((resolve) => page.on('Page.loadEventFired', resolve));
  await page.key('Enter', 'Enter', { text: '\r', windowsVirtualKeyCode: 13 });
  await Promise.race([loaded, sleep(10000)]);
  await page.waitFor(`location.pathname === '/'`, { ms: 10000 });
  await page.waitFor(`!!(window.__keyhole && window.__keyhole.connected)`, { ms: 10000 });
  await page.waitFor(`window.__keyhole.stats.drawn >= 2 && window.__keyhole.app.isController === true`, { ms: 10000 });
});
after(async () => {
  if (page) await page.close();
  if (chrome) await chrome.close();
  if (srv) await srv.stop();
  if (downloads) await rm(downloads, { recursive: true, force: true });
});

const toasts = () => page.eval(`Array.from(document.querySelectorAll('#toasts .toast:not(.card)')).map((t) => t.textContent)`);
const clipCard = () => page.eval(`(() => {
  const el = document.querySelector('#toasts [data-card="clip"]');
  if (!el) return null;
  return {
    text: el.querySelector('.card-text').textContent,
    rows: Array.from(el.querySelectorAll('.card-rows li')).map((li) => ({
      name: li.querySelector('a').textContent, href: li.querySelector('a').getAttribute('href'), used: li.querySelector('a').classList.contains('used'),
    })),
    note: el.querySelector('.card-note') ? el.querySelector('.card-note').textContent : '',
  };
})()`);
async function until(fn, what, ms = 6000) {
  const end = Date.now() + ms;
  for (;;) {
    const v = await fn();
    if (v) return v;
    if (Date.now() > end) throw new Error(`timeout waiting for ${what}`);
    await sleep(25);
  }
}
async function inputLog() {
  return JSON.parse((await http(srv, { path: '/api/test/input-log' })).text).events;
}
// A paste event on the page's input element carrying files, as the browser delivers Cmd/Ctrl+V.
function pasteFiles(files) {
  return page.eval(`(() => {
    const dt = new DataTransfer();
    for (const f of ${JSON.stringify(files.map((f) => ({ ...f, b64: Buffer.from(f.bytes).toString('base64'), bytes: undefined })))}) {
      dt.items.add(new File([Uint8Array.from(atob(f.b64), (ch) => ch.charCodeAt(0))], f.name, { type: f.type || '' }));
    }
    const ev = new ClipboardEvent('paste', { clipboardData: dt, bubbles: true, cancelable: true });
    document.getElementById('ime').dispatchEvent(ev);
    return ev.defaultPrevented;
  })()`);
}
// A real click on the picture: delivered input that arms the clipboard watcher (T5.1).
async function clickPicture() {
  const r = await page.eval(`(() => { const r = document.getElementById('screen').getBoundingClientRect(); return { x: r.left + r.width / 2, y: r.top + r.height / 2 }; })()`);
  const before = (await inputLog()).filter((e) => e.kind === 'button').length;
  await page.click(r.x, r.y);
  await until(async () => (await inputLog()).filter((e) => e.kind === 'button').length >= before + 2, 'the click at the server');
}
async function clean() {
  assert.deepEqual(await page.eval('window.__csp'), [], 'no CSP violation');
  assert.deepEqual(page.exceptions, []);
  assert.equal(await page.eval('window.__keyhole.connected'), true, 'the same WebSocket, still open');
}

test('a file pasted in the page is uploaded, pasted on the Mac as a file URL, and the toast says so', opts, async () => {
  const body = crypto.randomBytes(200000);
  const name = 'report 报告.pdf';
  assert.equal(await pasteFiles([{ name, type: 'application/pdf', bytes: body }]), true);
  await until(async () => (await toasts()).includes('Pasted on the Mac.'), 'the answer toast');
  const state = await pasteboardState(srv);
  assert.deepEqual(state.files, [{ name, size: body.length, sha256: sha256(body) }], 'the bytes and name the page sent');
  assert.ok(state.markers.includes('dev.keyhole.transfer'));
  assert.deepEqual((await transferState(srv)).uploads, [{ size: body.length, kind: 'file', pasted: true, complete: true }]);
  assert.ok((await inputLog()).some((e) => e.kind === 'paste' && e.ids === 1), 'one paste job went through the input stage');
  await clean();
});

test('one PNG pasted in the page goes as an image and lands as PNG plus TIFF', opts, async () => {
  await sleep(RATE_GAP);
  const png = makePng(7, 5, 21);
  const count = (await toasts()).filter((t) => t === 'Pasted on the Mac.').length;
  assert.equal(await pasteFiles([{ name: 'image.png', type: 'image/png', bytes: png }]), true);
  await until(async () => (await toasts()).filter((t) => t === 'Pasted on the Mac.').length > count
    || (await pasteboardState(srv)).image, 'the image on the pasteboard');
  const state = await pasteboardState(srv);
  assert.deepEqual(state.image, { bytes: png.length, sha256: sha256(png), tiff: true });
  const kinds = (await transferState(srv)).uploads.map((u) => u.kind).sort();
  assert.deepEqual(kinds, ['file', 'image']);
  await clean();
});

test('text the Mac copies right after a click in the page reaches the page\'s clipboard', opts, async () => {
  await sleep(RATE_GAP);
  await clickPicture();
  await pasteboardDo(srv, 'do=text');
  await until(async () => (await page.eval('window.__clip.texts')).includes(CLIP_TEXT), 'writeText with the copied text');
  await until(async () => (await toasts()).length > 0, 'a toast');
  await clean();
});

test('an image the Mac copies is fetched once with the token and written to the clipboard as PNG', opts, async () => {
  await sleep(RATE_GAP);
  await clickPicture();
  await pasteboardDo(srv, 'do=image');
  const image = (await pasteboardState(srv)).image;
  const written = await until(async () => (await page.eval('window.__clip.images'))[0], 'clipboard.write with the image');
  assert.deepEqual(written, { types: ['image/png'], type: 'image/png', size: image.bytes, head: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] });
  assert.equal((await transferState(srv)).tokens, 0, 'the token was used by the fetch');
  await clean();
});

test('files the Mac copies are links in the page; each downloads the copied bytes once', opts, async () => {
  await sleep(RATE_GAP);
  await clickPicture();
  await pasteboardDo(srv, 'do=files');
  await until(async () => (await clipCard())?.rows.length === 2, 'the files card');
  const k = await clipCard();
  assert.deepEqual(k.rows.map((r) => [r.name, r.used, /^\/transfer\/get\/[A-Za-z0-9_-]{43}$/.test(r.href)]),
    [['fixture-clip.txt', false, true], [SECOND_NAME, false, true]]);
  assert.match(k.note, /2/, 'the two items that were not offered are mentioned');

  await page.clickOn('#toasts [data-card="clip"] .card-rows li:nth-child(1) a');
  let d = await until(() => page.downloads.find((x) => x.state === 'completed'), 'the first download');
  assert.equal(d.suggestedFilename, 'fixture-clip.txt');
  assert.deepEqual(await readFile(path.join(downloads, 'fixture-clip.txt')), CLIP_FILE);
  await page.clickOn('#toasts [data-card="clip"] .card-rows li:nth-child(2) a');
  d = await until(() => page.downloads.filter((x) => x.state === 'completed')[1], 'the second download');
  assert.equal(d.suggestedFilename, SECOND_NAME, 'the name from filename*, not the ASCII fallback');
  assert.deepEqual(await readFile(path.join(downloads, SECOND_NAME)), CLIP_SECOND);

  assert.deepEqual((await clipCard()).rows.map((r) => r.used), [true, true], 'both links are used up');
  assert.equal((await transferState(srv)).tokens, 0);
  await clean();
});

// docs/transfer.md "Embedding hosts": a WebView host such as the Windows client (platform/windows)
// that denies every permission request and cancels every download in its download-starting event,
// which comes after the response has started (WebView2 DownloadStarting, emulated here with the
// DevTools protocol's download events). The page must not break: text falls back to the copy
// command inside the click, an image keeps its Copy image and Save controls, and a used file link
// says what to do when nothing was saved. The page stays, the WebSocket stays open.
test('an embedding host that refuses clipboard writes and cancels downloads: the page degrades, nothing breaks', opts, async () => {
  const location = await page.eval('location.href');
  const cancelled = [];
  let refusing = true;
  page.on('Browser.downloadWillBegin', (p) => {
    if (!refusing) return;
    cancelled.push(p.url);
    page.send('Browser.cancelDownload', { guid: p.guid }).catch(() => {});
  });
  await page.send('Browser.setDownloadBehavior', { behavior: 'allow', downloadPath: downloads, eventsEnabled: true });
  const filesBefore = (await readdir(downloads)).sort();
  await page.eval(`window.__clip.mode = 'reject'`);
  try {
    // Text: the write is refused; the card's Copy retries and then uses the copy command.
    await sleep(RATE_GAP);
    const texts = (await page.eval('window.__clip.texts')).length;
    await clickPicture();
    await pasteboardDo(srv, 'do=text');
    await until(async () => (await clipCard())?.text === 'Text was copied on the Mac.', 'the text card');
    assert.equal((await page.eval('window.__clip.texts')).length, texts + 1, 'one refused write on arrival');
    const execs = (await page.eval('window.__clip.exec')).length;
    await page.clickOn('#toasts [data-card="clip"] [data-action="copy"]');
    await until(async () => (await clipCard()) === null, 'the card goes after the copy');
    assert.equal((await page.eval('window.__clip.texts')).length, texts + 2, 'the click retried the write');
    assert.deepEqual((await page.eval('window.__clip.exec')).slice(execs), ['copy'], 'then the copy command');
    assert.ok((await toasts()).includes('Copied from the Mac.'));

    // Image: fetched (not a download), the write is refused; Save on the kept bytes is cancelled.
    await sleep(RATE_GAP);
    await clickPicture();
    await pasteboardDo(srv, 'do=image');
    await until(async () => (await clipCard())?.text.startsWith('An image was copied on the Mac'), 'the image card');
    assert.equal((await transferState(srv)).tokens, 0, 'the fetch used the token');
    await page.clickOn('#toasts [data-card="clip"] [data-action="save"]');
    await until(() => cancelled.some((u) => u.startsWith('blob:')), 'the cancelled blob download');
    const image = await page.eval(`Array.from(document.querySelectorAll('#toasts [data-card="clip"] .card-actions > *')).map((a) => a.dataset.action)`);
    assert.deepEqual(image, ['copy', 'save'], 'both controls stay for another try');

    // Files: the click's request reaches the server and is cancelled by the host; the link is used.
    await sleep(RATE_GAP);
    await clickPicture();
    await pasteboardDo(srv, 'do=files');
    await until(async () => (await clipCard())?.rows.length === 2, 'the files card');
    await page.clickOn('#toasts [data-card="clip"] .card-rows li:nth-child(1) a');
    await until(() => cancelled.some((u) => /\/transfer\/get\/[A-Za-z0-9_-]{43}$/.test(u)), 'the cancelled file download');
    const k = await until(async () => { const c = await clipCard(); return c && c.rows[0].used ? c : null; }, 'the used link');
    assert.deepEqual(k.rows.map((r) => r.used), [true, false]);
    assert.equal(await page.eval(`document.querySelector('#toasts [data-card="clip"] .card-used').textContent`),
      'Each link works once. If no file was saved, copy it again on the Mac.');
    assert.equal((await transferState(srv)).tokens, 1, 'the cancelled request used its token; the other is left');

    assert.deepEqual((await readdir(downloads)).sort(), filesBefore, 'nothing was saved');
    assert.equal(await page.eval('location.href'), location, 'no navigation');
    await clean();
  } finally {
    refusing = false;
    await page.eval(`window.__clip.mode = 'ok'`);
    await page.send('Browser.setDownloadBehavior', { behavior: 'default' }).catch(() => {});
  }
});
