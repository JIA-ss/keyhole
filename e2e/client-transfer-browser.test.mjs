// The transfer part of the real page in headless Chrome against the scripted server
// (docs/transfer.md T11.3): pasted and dropped files, the upload and clipboard toasts, downloads.
// It needs a browser, so it only runs on request:
//
//   KEYHOLE_BROWSER=1 node --test e2e/client-transfer-browser.test.mjs
//
// Headless Chrome shares the system clipboard of the machine it runs on. No test here reads or
// writes it: `navigator.clipboard` and `document.execCommand` are replaced by recording stubs in
// every page before any script of the page runs, and the tests assert on the stubs' calls.
// Downloads go to a temporary directory that is removed afterwards.
import test, { before, after } from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { mkdtemp, readFile, rm } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { startFakeServer } from './lib/fakeserver.mjs';
import { launchChrome, findChrome } from './lib/cdp.mjs';

const enabled = process.env.KEYHOLE_BROWSER === '1';
const skip = !enabled ? 'set KEYHOLE_BROWSER=1 to run the browser tests' : !findChrome() ? 'no Chrome/Chromium found' : false;
const opts = { skip, timeout: 60000 };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const sha256 = (b) => createHash('sha256').update(b).digest('hex');
const PNG = Buffer.from('89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c4890000000d49444154789c626001000000ffff03000006000557bfabd40000000049454e44ae426082', 'hex');
const TOK_A = 'A'.repeat(43);
const TOK_B = 'B'.repeat(43);
const ON = { caps: { clipOut: true, upload: true } };

let srv;
let chrome;
let downloadRoot;
before(async () => {
  if (skip) return;
  srv = await startFakeServer();
  chrome = await launchChrome();
  downloadRoot = await mkdtemp(path.join(os.tmpdir(), 'keyhole-downloads-'));
});
after(async () => {
  if (chrome) await chrome.close();
  if (srv) await srv.close();
  if (downloadRoot) await rm(downloadRoot, { recursive: true, force: true });
});

// ---- helpers ------------------------------------------------------------------------------

// Runs before any script of the page: the clipboard never reaches the system.
// window.__clip.mode: 'ok' (writes succeed), 'reject' (they fail), 'none' (no asynchronous API).
const CLIPBOARD_STUB = `(() => {
  const state = { mode: 'ok', texts: [], images: [], exec: [], execResult: true };
  window.__clip = state;
  const refuse = () => Promise.reject(new DOMException('stubbed', 'NotAllowedError'));
  const stub = {
    writeText(s) {
      state.texts.push(s);
      return state.mode === 'ok' ? Promise.resolve() : refuse();
    },
    async write(items) {
      const seen = [];
      for (const item of items) {
        const blob = await item.getType('image/png');
        seen.push({ types: [...item.types], type: blob.type, size: blob.size });
      }
      state.images.push(seen);
      if (state.mode !== 'ok') return refuse();
      return undefined;
    },
    readText: refuse,
    read: refuse,
  };
  Object.defineProperty(Navigator.prototype, 'clipboard', { configurable: true, get: () => (state.mode === 'none' ? undefined : stub) });
  Document.prototype.execCommand = function (command) {
    const a = document.activeElement;
    state.exec.push({ command, tag: a ? a.tagName : '', value: a && 'value' in a ? a.value.slice(a.selectionStart, a.selectionEnd) : '' });
    return state.execResult;
  };
  window.__csp = [];
  document.addEventListener('securitypolicyviolation', (e) => window.__csp.push(e.violatedDirective + ' ' + e.blockedURI));
})();`;

async function newPage({ lang = 'en-US' } = {}) {
  const page = await chrome.newPage();
  await page.send('Emulation.setDeviceMetricsOverride', { width: 1280, height: 900, deviceScaleFactor: 1, mobile: false });
  if (lang) await page.send('Emulation.setUserAgentOverride', { userAgent: await page.eval('navigator.userAgent'), acceptLanguage: lang });
  await page.send('Page.addScriptToEvaluateOnNewDocument', { source: CLIPBOARD_STUB });
  return page;
}

// Loads the app page and plays the server's opening. Returns the server-side client.
async function open(page, { hello = ON, state = {} } = {}) {
  srv.transfer.puts.length = 0;
  srv.transfer.gets.length = 0;
  srv.transfer.offers.clear();
  srv.transfer.refuse = null;
  srv.transfer.delayMs = 0;
  const next = srv.nextClient();
  await page.navigate(srv.url('/?codec=jpeg'));
  const c = await next;
  await c.waitFor('hello', { includePast: true });
  c.greet(hello, state);
  await page.waitFor(`document.getElementById('badge-role').hidden === false`);
  return c;
}

// A picture on screen, so that the canvas has a size and is a drop target of its own.
async function showPicture(page, c) {
  const jpg = await page.eval(`(async () => {
    const cv = new OffscreenCanvas(640, 400);
    const x = cv.getContext('2d');
    x.fillStyle = '#204060';
    x.fillRect(0, 0, 640, 400);
    const buf = new Uint8Array(await (await cv.convertToBlob({ type: 'image/jpeg', quality: 0.9 })).arrayBuffer());
    let s = '';
    for (const b of buf) s += String.fromCharCode(b);
    return btoa(s);
  })()`);
  c.sendJSON({ t: 'config', epoch: 1, codec: 'jpeg', w: 640, h: 400 });
  c.sendJSON({ t: 'geom', g: 1, w: 640, h: 400, k: 1, ox: 0, oy: 0 });
  c.sendFrame({ type: 2, epoch: 1, geomId: 1, payload: Buffer.from(jpg, 'base64') });
  await page.waitFor('window.__keyhole.geomId === 1 && window.__keyhole.stats.drawn > 0');
}

// Page-side expressions that build a DataTransfer with files and dispatch an event with it.
const filesExpr = (files) => `(() => {
  const dt = new DataTransfer();
  for (const f of ${JSON.stringify(files)}) {
    const bytes = Uint8Array.from(atob(f.b64), (ch) => ch.charCodeAt(0));
    dt.items.add(new File([bytes], f.name, { type: f.type || '' }));
  }
  return dt;
})()`;
const file = (name, content, type = '') => ({ name, type, b64: Buffer.from(content).toString('base64') });
const pasteFiles = (page, files, text = '') => page.eval(`(() => {
  const dt = ${filesExpr(files)};
  if (${JSON.stringify(text)}) dt.setData('text/plain', ${JSON.stringify(text)});
  const ev = new ClipboardEvent('paste', { clipboardData: dt, bubbles: true, cancelable: true });
  document.getElementById('ime').dispatchEvent(ev);
  return ev.defaultPrevented;
})()`);
// type: dragenter | dragover | dragleave | drop, dispatched on the element matching `selector`.
const dragEvent = (page, type, selector, files = [file('x', 'x')]) => page.eval(`(() => {
  const dt = ${filesExpr(files)};
  const ev = new DragEvent(${JSON.stringify(type)}, { dataTransfer: dt, bubbles: true, cancelable: true, relatedTarget: null });
  document.querySelector(${JSON.stringify(selector)}).dispatchEvent(ev);
  return { prevented: ev.defaultPrevented, types: [...dt.types] };
})()`);

const toasts = (page) => page.eval(`Array.from(document.querySelectorAll('#toasts .toast:not(.card)')).map((t) => t.textContent)`);
const card = (page, slot) => page.eval(`(() => {
  const el = document.querySelector('#toasts [data-card="${slot}"]');
  if (!el) return null;
  const bar = el.querySelector('progress');
  return {
    text: el.querySelector('.card-text').textContent,
    progress: bar ? bar.value : null,
    // the accessible name of the bar: the text it is labelled by
    barName: bar && bar.getAttribute('aria-labelledby') ? (document.getElementById(bar.getAttribute('aria-labelledby')) || {}).textContent : null,
    actions: Array.from(el.querySelectorAll('.card-actions > *')).map((a) => ({ id: a.dataset.action, tag: a.tagName, label: a.textContent, href: a.getAttribute('href'), download: a.getAttribute('download') })),
    rows: Array.from(el.querySelectorAll('.card-rows li')).map((li) => ({
      name: li.querySelector('a').textContent, detail: li.querySelector('.card-detail').textContent,
      href: li.querySelector('a').getAttribute('href'), download: li.querySelector('a').getAttribute('download'), used: li.querySelector('a').classList.contains('used'),
    })),
    note: el.querySelector('.card-note') ? el.querySelector('.card-note').textContent : '',
    close: !!el.querySelector('.card-close'),
  };
})()`);
const clip = (page) => page.eval('window.__clip');
const pastes = (c) => c.messages.filter((m) => m.t === 'paste');
async function clean(page) {
  assert.deepEqual(await page.eval('window.__csp'), [], 'no CSP violation');
  assert.deepEqual(page.exceptions, []);
  assert.deepEqual(page.console.filter((m) => m.type === 'error'), []);
}
async function until(fn, what, ms = 5000) {
  const end = Date.now() + ms;
  for (;;) {
    const v = await fn();
    if (v) return v;
    if (Date.now() > end) throw new Error(`timeout waiting for ${what}`);
    await sleep(25);
  }
}

// ---- upload -------------------------------------------------------------------------------

test('paste with files: the requests the server sees, the paste message, the answer toast', opts, async () => {
  const page = await newPage();
  const c = await open(page);
  srv.transfer.delayMs = 400;
  const big = Buffer.alloc(300000, 0x61);
  assert.equal(await pasteFiles(page, [file('a b.txt', 'hello file', 'text/plain'), file('报告.pdf', big, 'application/pdf')]), true);

  // one card: progress and a Cancel button
  await page.waitFor(`!!document.querySelector('#toasts [data-card="upload"]')`);
  const first = await card(page, 'upload');
  assert.match(first.text, /^Sending 1 of 2 to the Mac… \d+%$/);
  assert.equal(typeof first.progress, 'number');
  assert.equal(first.barName, first.text, 'the progress bar is named by the card text');
  assert.deepEqual(first.actions.map((a) => [a.id, a.tag, a.label]), [['cancel', 'BUTTON', 'Cancel']]);

  const m = await c.waitFor('paste', { ms: 8000, includePast: true });
  const [p1, p2] = srv.transfer.puts;
  assert.equal(srv.transfer.puts.length, 2);
  assert.deepEqual([p1.method, p1.query, p1.length, p1.sha256], ['POST', '?kind=file&name=a%20b.txt', 10, sha256('hello file')]);
  assert.deepEqual([p2.method, p2.kind, p2.name, p2.length, p2.sha256], ['POST', 'file', '报告.pdf', big.length, sha256(big)]);
  for (const p of [p1, p2]) {
    assert.equal(p.headers['content-type'], 'application/octet-stream');
    assert.equal(p.headers['content-length'], String(p.length));
    assert.equal(p.headers.origin, srv.origin);
    assert.equal(p.headers['sec-fetch-site'], 'same-origin');
    assert.equal(p.status, 200);
  }
  assert.deepEqual(m, { t: 'paste', n: 1, ids: [p1.id, p2.id] });
  assert.deepEqual(c.messages.filter((x) => x.t === 'text'), [], 'nothing was typed');
  const waiting = await card(page, 'upload');
  assert.deepEqual([waiting.text, waiting.progress, waiting.actions.length], ['Pasting on the Mac…', 1, 0]);

  c.sendJSON({ t: 'paste', n: 1, ok: true });
  await page.waitFor(`!document.querySelector('#toasts [data-card="upload"]')`);
  assert.deepEqual(await toasts(page), ['Pasted on the Mac.']);
  await clean(page);
  await page.close();
});

test('paste: one PNG goes as an image; text next to a picture stays text; a refusal shows its reason', opts, async () => {
  const page = await newPage();
  const c = await open(page);
  await pasteFiles(page, [file('image.png', PNG, 'image/png')]);
  const m = await c.waitFor('paste', { includePast: true });
  assert.deepEqual([srv.transfer.puts[0].kind, srv.transfer.puts[0].sha256], ['image', sha256(PNG)]);
  c.sendJSON({ t: 'paste', n: m.n, ok: false, why: 'bad_upload' });
  await page.waitFor(`document.querySelectorAll('#toasts .toast:not(.card)').length === 1`);
  assert.deepEqual(await toasts(page), ['The upload is no longer on the Mac. Send it again.']);

  // a spreadsheet cell: the text is typed, nothing is uploaded
  assert.equal(await pasteFiles(page, [file('image.png', PNG, 'image/png')], 'B2'), true);
  assert.deepEqual(await c.waitFor('text', { includePast: true }), { t: 'text', s: 'B2' });
  await sleep(100);
  assert.equal(srv.transfer.puts.length, 1);

  // a failed request: no paste message
  srv.transfer.refuse = () => ({ status: 507, error: 'quota' });
  await pasteFiles(page, [file('x.bin', 'x')]);
  await until(async () => (await toasts(page)).some((t) => t.startsWith('Sending failed')), 'the failure toast');
  assert.deepEqual((await toasts(page)).filter(text => text.startsWith('Sending failed')), [
    'Sending failed: 0 of 1 sent. The Mac has no room for more uploads.',
  ]);
  assert.equal(pastes(c).length, 1);
  await clean(page);
  await page.close();
});

test('Cancel aborts the upload: no paste message, the card goes', opts, async () => {
  const page = await newPage();
  const c = await open(page);
  srv.transfer.delayMs = 5000;
  await pasteFiles(page, [file('1.bin', 'one'), file('2.bin', 'two')]);
  await page.waitFor(`!!document.querySelector('#toasts [data-card="upload"] [data-action="cancel"]')`);
  await until(() => srv.transfer.puts.length === 1 && srv.transfer.puts[0].sha256, 'the first upload to arrive');
  await page.clickOn('#toasts [data-card="upload"] [data-action="cancel"]');
  await page.waitFor(`!document.querySelector('#toasts [data-card="upload"]')`);
  await sleep(200);
  assert.equal(srv.transfer.puts.length, 1);
  assert.deepEqual(pastes(c), []);
  assert.deepEqual(await toasts(page), []);
  assert.equal(await page.eval('window.__keyhole.connected'), true);
  await clean(page);
  await page.close();
});

test('drop: an overlay while dragging, upload on the stage, and no navigation anywhere', opts, async () => {
  const page = await newPage();
  const c = await open(page);
  await showPicture(page, c);
  const overlayHidden = () => page.eval(`document.getElementById('drop-overlay').hidden`);
  assert.equal(await overlayHidden(), true);

  const enter = await dragEvent(page, 'dragenter', '#toolbar');
  assert.deepEqual(enter.types, ['Files']);
  assert.equal(enter.prevented, true);
  assert.equal(await overlayHidden(), false);
  assert.equal(await page.eval(`document.getElementById('drop-overlay').textContent`), 'Drop files here to send them to the Mac');
  // the overlay covers the stage and takes no pointer events: the drop lands on the picture
  const geo = await page.eval(`(() => {
    const o = document.getElementById('drop-overlay').getBoundingClientRect();
    const v = document.getElementById('viewport').getBoundingClientRect();
    const s = document.getElementById('screen').getBoundingClientRect();
    const hit = document.elementFromPoint(s.left + s.width / 2, s.top + s.height / 2);
    return { inside: o.top >= v.top && o.bottom <= v.bottom && o.left >= v.left && o.right <= v.right, big: o.width > v.width * 0.9 && o.height > v.height * 0.9, hit: hit && hit.id };
  })()`);
  assert.deepEqual(geo, { inside: true, big: true, hit: 'screen' });
  assert.equal((await dragEvent(page, 'dragover', '#screen')).prevented, true);
  assert.equal((await dragEvent(page, 'dragover', '#toolbar')).prevented, true);

  // dropped outside the stage: nothing is sent and the page stays
  const url = await page.eval('location.href');
  const out = await dragEvent(page, 'drop', '#toolbar', [file('outside.txt', 'no')]);
  assert.equal(out.prevented, true);
  assert.equal(await overlayHidden(), true);
  await sleep(150);
  assert.equal(srv.transfer.puts.length, 0);
  assert.equal(await page.eval('location.href'), url);

  // dropped on the picture
  await dragEvent(page, 'dragenter', '#screen');
  assert.equal(await overlayHidden(), false);
  const drop = await dragEvent(page, 'drop', '#screen', [file('shot.png', PNG, 'image/png'), file('notes.txt', 'dropped')]);
  assert.equal(drop.prevented, true);
  assert.equal(await overlayHidden(), true);
  const m = await c.waitFor('paste', { includePast: true });
  assert.deepEqual(srv.transfer.puts.map((p) => [p.kind, p.name, p.sha256]), [['file', 'shot.png', sha256(PNG)], ['file', 'notes.txt', sha256('dropped')]]);
  assert.equal(m.ids.length, 2);
  c.sendJSON({ t: 'paste', n: m.n, ok: true });
  await until(async () => (await toasts(page)).includes('Pasted on the Mac.'), 'the toast');

  // leaving the window hides the overlay again
  await dragEvent(page, 'dragenter', '#screen');
  await dragEvent(page, 'dragleave', '#screen');
  assert.equal(await overlayHidden(), true);
  assert.equal(await page.eval('location.href'), url);
  assert.equal(await page.eval('window.__keyhole.connected'), true);
  assert.equal(srv.clients.at(-1), c, 'the same WebSocket connection all along');
  await clean(page);
  await page.close();
});

test('capabilities off: files show a hint, nothing is sent, clip offers are ignored, drops still do not navigate', opts, async () => {
  const page = await newPage();
  const c = await open(page, { hello: {} }); // DEFAULT_HELLO: clipOut and upload false
  await showPicture(page, c);
  const url = await page.eval('location.href');
  assert.equal(await pasteFiles(page, [file('a.txt', 'a')]), true);
  assert.deepEqual(await toasts(page), ['File transfer is off on this Mac.']);
  assert.equal(await pasteFiles(page, [file('a.txt', 'a')], 'words that came along'), true);
  assert.deepEqual(await c.waitFor('text', { includePast: true }), { t: 'text', s: 'words that came along' });
  assert.equal((await dragEvent(page, 'dragenter', '#screen')).prevented, true);
  assert.equal(await page.eval(`document.getElementById('drop-overlay').hidden`), true);
  assert.equal((await dragEvent(page, 'dragover', '#screen')).prevented, true);
  assert.equal((await dragEvent(page, 'drop', '#screen')).prevented, true);
  assert.equal((await dragEvent(page, 'drop', '#toolbar')).prevented, true);
  c.sendJSON({ t: 'clip', id: 1, kind: 'text', s: 'not for this page' });
  c.sendJSON({ t: 'clip', id: 2, kind: 'files', files: [{ name: 'x', size: 1, tok: TOK_A }], skipped: 0 });
  await sleep(200);
  assert.deepEqual(await toasts(page), ['File transfer is off on this Mac.'], 'the hint once, and no clip toast');
  assert.equal(await page.eval(`document.querySelectorAll('#toasts .card').length`), 0);
  assert.deepEqual((await clip(page)).texts, []);
  assert.equal(srv.transfer.puts.length, 0);
  assert.equal(await page.eval('location.href'), url);
  await clean(page);
  await page.close();
});

test('a viewer sends nothing: a pasted file only gets a toast', opts, async () => {
  const page = await newPage();
  const c = await open(page, { hello: { ...ON, role: 'view' }, state: { controller: false } });
  await pasteFiles(page, [file('a.txt', 'a')]);
  assert.deepEqual(await toasts(page), ['You are not in control; nothing was sent.']);
  await dragEvent(page, 'dragenter', '#viewport');
  assert.equal(await page.eval(`document.getElementById('drop-overlay').hidden`), true);
  await sleep(100);
  assert.equal(srv.transfer.puts.length, 0);
  assert.deepEqual(pastes(c), []);
  await clean(page);
  await page.close();
});

// ---- clipboard out ------------------------------------------------------------------------

test('clip text: written through the (stubbed) clipboard; the toast shows no content', opts, async () => {
  const page = await newPage();
  const c = await open(page);
  c.sendText('{"t":"clip","id":3,"kind":"text","s":"a \\u003cb\\u003e \\u0026 c\\nd"}');
  await page.waitFor(`document.querySelectorAll('#toasts .toast').length === 1`);
  assert.deepEqual(await toasts(page), ['Copied from the Mac.']);
  assert.deepEqual((await clip(page)).texts, ['a <b> & c\nd']);
  assert.equal(await page.eval(`document.body.textContent.includes('<b>')`), false);
  assert.equal(srv.transfer.gets.length, 0);
  await clean(page);
  await page.close();
});

test('clip text: when the write is refused, a Copy button; its click retries and falls back to the copy command', opts, async () => {
  const page = await newPage();
  const c = await open(page);
  await page.eval(`window.__clip.mode = 'reject'`);
  const secret = 'line one\nline <two> & three';
  c.sendJSON({ t: 'clip', id: 3, kind: 'text', s: secret });
  await page.waitFor(`!!document.querySelector('#toasts [data-card="clip"]')`);
  let k = await card(page, 'clip');
  assert.equal(k.text, 'Text was copied on the Mac.');
  assert.deepEqual(k.actions.map((a) => [a.id, a.tag, a.label]), [['copy', 'BUTTON', 'Copy']]);
  assert.equal(k.close, true);
  assert.equal(await page.eval(`document.body.textContent.includes('line one')`), false, 'the content is not shown');
  assert.equal((await clip(page)).texts.length, 1);

  // nothing works yet: the button stays
  await page.eval(`window.__clip.execResult = false`);
  await page.clickOn('#toasts [data-card="clip"] [data-action="copy"]');
  await until(async () => (await toasts(page)).length === 1, 'the failure toast');
  assert.deepEqual(await toasts(page), ['This browser did not allow the copy. Try again.']);
  assert.ok(await card(page, 'clip'));

  // a real click: writeText is refused again, the copy command gets the whole text selected
  await page.eval(`window.__clip.execResult = true`);
  await page.clickOn('#toasts [data-card="clip"] [data-action="copy"]');
  await page.waitFor(`!document.querySelector('#toasts [data-card="clip"]')`);
  const st = await clip(page);
  assert.equal(st.texts.length, 3);
  assert.deepEqual(st.exec.at(-1), { command: 'copy', tag: 'TEXTAREA', value: secret });
  assert.ok((await toasts(page)).includes('Copied from the Mac.'));
  assert.equal(await page.eval(`document.querySelectorAll('.clip-scratch').length`), 0, 'the scratch field is gone');
  await clean(page);
  await page.close();

  // no asynchronous clipboard API at all, as on a cleartext origin
  const p2 = await newPage();
  const c2 = await open(p2);
  await p2.eval(`window.__clip.mode = 'none'`);
  c2.sendJSON({ t: 'clip', id: 4, kind: 'text', s: 'plain http' });
  await p2.waitFor(`!!document.querySelector('#toasts [data-card="clip"]')`);
  await p2.clickOn('#toasts [data-card="clip"] [data-action="copy"]');
  await p2.waitFor(`!document.querySelector('#toasts [data-card="clip"]')`);
  const st2 = await clip(p2);
  assert.deepEqual([st2.texts.length, st2.exec.length, st2.exec[0].value], [0, 1, 'plain http']);
  assert.deepEqual(await toasts(p2), ['Copied from the Mac.']);
  await clean(p2);
  await p2.close();
});

test('clip image: fetched once from the token and written as image/png', opts, async () => {
  const page = await newPage();
  const c = await open(page);
  srv.transfer.offer(TOK_A, { kind: 'image', bytes: PNG });
  c.sendJSON({ t: 'clip', id: 4, kind: 'image', size: PNG.length, tok: TOK_A });
  await page.waitFor(`document.querySelectorAll('#toasts .toast').length === 1`);
  assert.deepEqual(await toasts(page), ['Copied from the Mac.']);
  assert.deepEqual((await clip(page)).images, [[{ types: ['image/png'], type: 'image/png', size: PNG.length }]]);
  assert.deepEqual(srv.transfer.gets, [{ method: 'GET', status: 200, site: 'same-origin' }]);
  assert.equal(await page.eval(`document.querySelectorAll('img').length`), 0, 'the picture is never displayed');
  await clean(page);
  await page.close();
});

test('clip image fallback: Copy image retries with the kept bytes; Save downloads them from a blob URL under the CSP', opts, async () => {
  const page = await newPage();
  const dir = await mkdtemp(path.join(downloadRoot, 'image-'));
  await page.captureDownloads(dir);
  const c = await open(page);
  await page.eval(`window.__clip.mode = 'reject'`);
  srv.transfer.offer(TOK_A, { kind: 'image', bytes: PNG });
  c.sendJSON({ t: 'clip', id: 4, kind: 'image', size: PNG.length, tok: TOK_A });
  await page.waitFor(`!!document.querySelector('#toasts [data-card="clip"]')`);
  const k = await card(page, 'clip');
  assert.equal(k.text, `An image was copied on the Mac (${PNG.length} B).`);
  assert.deepEqual(k.actions.map((a) => [a.id, a.tag, a.label, a.download]), [['copy', 'BUTTON', 'Copy image', null], ['save', 'A', 'Save', 'image.png']]);
  assert.match(k.actions[1].href, /^blob:/);
  assert.equal(srv.transfer.gets.length, 1);

  // Save: a download of the kept bytes, no navigation, no CSP violation, the socket stays
  await page.clickOn('#toasts [data-card="clip"] [data-action="save"]');
  const d = await until(() => page.downloads.find((x) => x.state === 'completed'), 'the download');
  assert.match(d.url, /^blob:/);
  assert.equal(d.suggestedFilename, 'image.png');
  assert.equal(sha256(await readFile(path.join(dir, 'image.png'))), sha256(PNG));
  assert.equal(await page.eval('window.__keyhole.connected'), true);
  assert.ok(await card(page, 'clip'), 'the saved picture can still be copied');

  // Copy image: the click writes the kept bytes; no second request for the used token
  await page.eval(`window.__clip.mode = 'ok'`);
  await page.clickOn('#toasts [data-card="clip"] [data-action="copy"]');
  await page.waitFor(`!document.querySelector('#toasts [data-card="clip"]')`);
  assert.ok((await toasts(page)).includes('Copied from the Mac.'));
  assert.equal((await clip(page)).images.length, 2);
  assert.equal(srv.transfer.gets.length, 1);
  assert.equal(srv.clients.at(-1), c);
  await clean(page);
  await page.close();
});

test('clip image without ClipboardItem: no fetch, a single-use Save link on the token', opts, async () => {
  const page = await newPage();
  const dir = await mkdtemp(path.join(downloadRoot, 'link-'));
  await page.captureDownloads(dir);
  const c = await open(page);
  await page.eval(`window.ClipboardItem = undefined`);
  srv.transfer.offer(TOK_A, { kind: 'image', bytes: PNG });
  c.sendJSON({ t: 'clip', id: 4, kind: 'image', size: PNG.length, tok: TOK_A });
  await page.waitFor(`!!document.querySelector('#toasts [data-card="clip"]')`);
  await sleep(100);
  assert.equal(srv.transfer.gets.length, 0);
  const k = await card(page, 'clip');
  assert.deepEqual(k.actions.map((a) => [a.id, a.tag, a.href, a.download]), [['save', 'A', `/transfer/get/${TOK_A}`, 'image.png']]);
  await page.clickOn('#toasts [data-card="clip"] [data-action="save"]');
  await until(() => page.downloads.find((x) => x.state === 'completed'), 'the download');
  assert.equal(sha256(await readFile(path.join(dir, 'image.png'))), sha256(PNG));
  assert.deepEqual(srv.transfer.gets, [{ method: 'GET', status: 200, site: 'same-origin' }]);
  const used = await page.eval(`(() => { const a = document.querySelector('#toasts [data-card="clip"] [data-action="save"]'); return [a.hasAttribute('href'), a.getAttribute('aria-disabled'), a.classList.contains('used')]; })()`);
  assert.deepEqual(used, [true, null, true], 'marked used, still a link (a busy refusal leaves the token valid)');
  await clean(page);
  await page.close();
});

test('clip files: names as text, working single-use links, the socket stays open across a download', opts, async () => {
  const page = await newPage();
  const dir = await mkdtemp(path.join(downloadRoot, 'files-'));
  await page.captureDownloads(dir);
  const c = await open(page);
  const hostile = '<img src=x onerror=alert(1)>.txt';
  const second = Buffer.from(Array.from({ length: 256 }, (_, i) => i));
  srv.transfer.offer(TOK_A, { kind: 'files', name: 'fixture clip.txt', bytes: 'fixture file\n' });
  srv.transfer.offer(TOK_B, { kind: 'files', name: '报告 2.bin', bytes: second });
  c.sendJSON({ t: 'clip', id: 5, kind: 'files', files: [
    { name: 'fixture clip.txt', size: 13, tok: TOK_A }, { name: '报告 2.bin', size: 256, tok: TOK_B }, { name: hostile, size: 2048, tok: 'C'.repeat(43) },
  ], skipped: 2 });
  await page.waitFor(`!!document.querySelector('#toasts [data-card="clip"]')`);
  let k = await card(page, 'clip');
  assert.equal(k.text, 'Files copied on the Mac:');
  assert.deepEqual(k.rows, [
    { name: 'fixture clip.txt', detail: '13 B', href: `/transfer/get/${TOK_A}`, download: 'fixture clip.txt', used: false },
    { name: '报告 2.bin', detail: '256 B', href: `/transfer/get/${TOK_B}`, download: '报告 2.bin', used: false },
    { name: hostile, detail: '2.0 KB', href: `/transfer/get/${'C'.repeat(43)}`, download: hostile, used: false },
  ]);
  assert.equal(k.note, 'Not offered: 2 more.');
  assert.equal(k.close, true);
  assert.equal(await page.eval(`document.querySelectorAll('#toasts img, #toasts script').length`), 0, 'a name is text, never markup');
  assert.equal(srv.transfer.gets.length, 0, 'nothing is fetched before a click');
  assert.deepEqual((await clip(page)).texts, []);

  // first link: a download with the server's file name and bytes
  await page.clickOn('#toasts [data-card="clip"] .card-rows li:nth-child(1) a');
  let d = await until(() => page.downloads.find((x) => x.state === 'completed'), 'the first download');
  assert.equal(d.suggestedFilename, 'fixture clip.txt');
  assert.equal(await readFile(path.join(dir, 'fixture clip.txt'), 'utf8'), 'fixture file\n');
  assert.deepEqual(srv.transfer.gets, [{ method: 'GET', status: 200, site: 'same-origin' }]);
  // the link is marked used but stays a link: a second click asks again and is refused, the page stays
  k = await card(page, 'clip');
  assert.deepEqual(k.rows.map((r) => [r.href, r.used]), [[`/transfer/get/${TOK_A}`, true], [`/transfer/get/${TOK_B}`, false], [`/transfer/get/${'C'.repeat(43)}`, false]]);
  const here = await page.eval('location.href');
  const { x, y } = await page.center('#toasts [data-card="clip"] .card-rows li:nth-child(1) a');
  await page.click(x, y);
  await until(() => srv.transfer.gets.length === 2, 'the second request');
  assert.equal(srv.transfer.gets[1].status, 404);
  await sleep(200);
  assert.equal(await page.eval('location.href'), here, 'no navigation');

  // second link, with a name outside ASCII
  await page.clickOn('#toasts [data-card="clip"] .card-rows li:nth-child(2) a');
  d = await until(() => page.downloads.filter((v) => v.state === 'completed')[1], 'the second download');
  assert.equal(d.suggestedFilename, '报告 2.bin');
  assert.equal(sha256(await readFile(path.join(dir, '报告 2.bin'))), sha256(second));

  // the page never left: same document, same WebSocket, still streaming input
  assert.equal(await page.eval('window.__keyhole.connected'), true);
  assert.equal(srv.clients.at(-1), c);
  assert.equal(c.closed, false);
  await c.waitFor('ping');

  // a new offer replaces the list; the close button removes a card
  c.sendJSON({ t: 'clip', id: 6, kind: 'files', files: [{ name: 'other.txt', size: 1, tok: 'D'.repeat(43) }], skipped: 0 });
  await page.waitFor(`document.querySelectorAll('#toasts [data-card="clip"] .card-rows li').length === 1`);
  k = await card(page, 'clip');
  assert.deepEqual([k.rows[0].name, k.note], ['other.txt', '']);
  assert.equal(await page.eval(`document.querySelectorAll('#toasts [data-card="clip"]').length`), 1);
  await page.clickOn('#toasts [data-card="clip"] .card-close');
  await page.waitFor(`!document.querySelector('#toasts [data-card="clip"]')`);
  await clean(page);
  await page.close();
});

test('clip notes and the end of an offer: reasons in words, the card goes on bye and when control moves', opts, async () => {
  const page = await newPage({ lang: 'zh-CN' });
  const c = await open(page);
  c.sendText('{"t":"note","kind":"clip","why":"clip_concealed","n":1}');
  c.sendJSON({ t: 'note', kind: 'clip', why: 'rate', n: 1 });
  c.sendJSON({ t: 'note', kind: 'clip', why: 'clip_future_reason', n: 1 });
  await page.waitFor(`document.querySelectorAll('#toasts .toast').length === 3`);
  assert.deepEqual(await toasts(page), ['Mac 上复制的内容被标记为私密，不会共享。', '短时间内复制次数过多，本次内容未共享。', '输入未送达（clip_future_reason）。']);
  assert.equal(await page.eval(`document.getElementById('drop-overlay').textContent`), '将文件拖放到此处以发送到 Mac');

  const offer = () => c.sendJSON({ t: 'clip', id: 7, kind: 'files', files: [{ name: 'x.txt', size: 1, tok: TOK_A }], skipped: 0 });
  const shown = `!!document.querySelector('#toasts [data-card="clip"]')`;
  offer();
  await page.waitFor(shown);
  assert.equal((await card(page, 'clip')).text, 'Mac 上复制的文件：');
  // control moves to another browser: the tokens are dead, the links go
  c.sendJSON({ t: 'state', target: 'visible', session: 'ok', perm: { capture: true, input: true }, capture: 'running', input: 'on', mode: 'background', controller: false, viewers: 1 });
  await page.waitFor(`!(${shown})`);
  c.sendJSON({ t: 'state', target: 'visible', session: 'ok', perm: { capture: true, input: true }, capture: 'running', input: 'on', mode: 'background', controller: true, viewers: 1 });
  await page.waitFor(`document.getElementById('badge-role').dataset.role === 'controller'`);
  offer();
  await page.waitFor(shown);
  c.sendJSON({ t: 'bye', why: 'shutdown' });
  await page.waitFor(`!(${shown})`);
  await clean(page);
  await page.close();
});
