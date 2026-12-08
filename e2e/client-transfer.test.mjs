// Web/transfer.js (docs/transfer.md T5.5, T6.1 and T11.3): what a paste or a drop means, which
// files are sent, the upload sequence against the scripted server (e2e/lib/fakeserver.mjs), the
// `paste` request and its answer, and `clip` offers with a stubbed clipboard. No browser, no real
// server, and no clipboard of the machine: `navigator.clipboard` is always a stub here.
import test, { before, after } from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import path from 'node:path';
import {
  TransferController, classifyPaste, uploadKind, planUpload, uploadPath, droppedFiles, hasFiles, formatSize, transferCaps, fitName,
  MAX_NAME_BYTES, MAX_FILES, MAX_CLIP_IMAGE, OFFER_MS, PASTE_ANSWER_MS,
} from '../Web/transfer.js';
import { translator, STRINGS } from '../Web/ui.js';
import { parseServerMessage } from '../Web/proto.js';
import { startFakeServer, contentDisposition } from './lib/fakeserver.mjs';
import { FakeTarget, FakeWindow, fakeXHR } from './lib/fakedom.mjs';

const WEB = path.join(path.dirname(fileURLToPath(import.meta.url)), '..', 'Web');
const en = translator('en');
const sha256 = (b) => createHash('sha256').update(b).digest('hex');
const PNG = Buffer.from('89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c4890000000d49444154789c626001000000ffff03000006000557bfabd40000000049454e44ae426082', 'hex');
const TOK_A = 'A'.repeat(43);
const TOK_B = 'B'.repeat(43);
const f = (name, type = '', content = 'x') => new File([content], name, { type });
const sized = (name, size, type = '') => ({ name, size, type });

async function until(fn, what = 'condition', ms = 3000) {
  const end = Date.now() + ms;
  for (;;) {
    const v = fn();
    if (v) return v;
    if (Date.now() > end) throw new Error(`timeout waiting for ${what}`);
    await new Promise((r) => setTimeout(r, 5));
  }
}
const tick = () => new Promise((r) => setTimeout(r, 20));

// ---- pure rules ---------------------------------------------------------------------------

test('classifyPaste: the decision table of T6.1', () => {
  const png = sized('image.png', 10, 'image/png');
  const jpg = sized('photo.jpg', 10, 'image/jpeg');
  const doc = sized('report.pdf', 10, 'application/pdf');
  const table = [
    [{ text: 'hello', files: [] }, 'text'], // no files
    [{ text: '', files: [] }, 'text'],
    [{}, 'text'],
    [{ text: '', files: [png] }, 'upload'], // a screenshot
    [{ text: ' \n', files: [png] }, 'upload'], // white space counts as empty
    [{ text: 'report.pdf', files: [doc] }, 'upload'], // a file manager: the text is the names
    [{ text: 'report.pdf\nphoto.jpg', files: [doc, jpg] }, 'upload'],
    [{ text: 'report.pdf\r\nphoto.jpg\r\n', files: [doc, jpg] }, 'upload'],
    [{ text: 'photo.jpg', files: [jpg] }, 'upload'],
    [{ text: 'something else', files: [doc] }, 'upload'], // any file that is not a picture
    [{ text: 'cell A1', files: [png, doc] }, 'upload'],
    [{ text: 'cell A1', files: [png] }, 'text'], // text plus only pictures of it: a spreadsheet cell
    [{ text: 'a paragraph', files: [png, jpg] }, 'text'],
    [{ text: 'photo.jpg\nother', files: [jpg] }, 'text'], // not exactly the names
    [{ text: 'x', files: [sized('noType', 1)] }, 'upload'],
  ];
  for (const [input, want] of table) assert.equal(classifyPaste(input), want, JSON.stringify(input));
});

test('kind: image only for a paste of exactly one PNG', () => {
  const png = sized('image.png', 10, 'image/png');
  assert.equal(uploadKind('paste', [png]), 'image');
  assert.equal(uploadKind('drop', [png]), 'file');
  assert.equal(uploadKind('paste', [png, png]), 'file');
  assert.equal(uploadKind('paste', [sized('a.jpg', 1, 'image/jpeg')]), 'file');
  assert.equal(uploadKind('paste', [sized('a.png', 1, '')]), 'file');
});

test('planUpload: 16 files per gesture, size limits, empty files', () => {
  const max = 1000;
  const many = Array.from({ length: 20 }, (_, i) => sized(`f${i}`, 10));
  let p = planUpload(many, { gesture: 'drop', maxTransfer: max });
  assert.equal(MAX_FILES, 16);
  assert.equal(p.items.length, 16);
  assert.equal(p.tooMany, 4);
  assert.deepEqual(p.items.map((x) => x.name), many.slice(0, 16).map((x) => x.name));
  assert.ok(p.items.every((x) => x.kind === 'file'));

  p = planUpload([sized('ok', 1000), sized('big', 1001), sized('empty', 0), sized('', 5)], { gesture: 'drop', maxTransfer: max });
  assert.deepEqual(p.items.map((x) => x.name), ['ok', 'upload']); // a file without a name still needs one
  assert.deepEqual([p.tooMany, p.tooLarge, p.empty, p.limit], [0, 1, 1, 1000]);

  // a clipboard image has its own limit of 32 MiB, below a larger maxTransfer
  const big = 900 * 1048576;
  p = planUpload([sized('image.png', MAX_CLIP_IMAGE, 'image/png')], { gesture: 'paste', maxTransfer: big });
  assert.deepEqual([p.items.length, p.items[0].kind, p.limit], [1, 'image', MAX_CLIP_IMAGE]);
  p = planUpload([sized('image.png', MAX_CLIP_IMAGE + 1, 'image/png')], { gesture: 'paste', maxTransfer: big });
  assert.deepEqual([p.items.length, p.tooLarge], [0, 1]);
  // the same picture dropped is a file and may be that large
  p = planUpload([sized('image.png', MAX_CLIP_IMAGE + 1, 'image/png')], { gesture: 'drop', maxTransfer: big });
  assert.deepEqual([p.items.length, p.items[0].kind], [1, 'file']);
  // and a small maxTransfer applies to pictures too
  p = planUpload([sized('image.png', 2000, 'image/png')], { gesture: 'paste', maxTransfer: max });
  assert.deepEqual([p.items.length, p.tooLarge, p.limit], [0, 1, 1000]);
});

test('fitName: a name longer than 255 UTF-8 bytes is shortened before its extension', () => {
  const bytes = (s) => Buffer.byteLength(s, 'utf8');
  const decoded = (name) => new URL(uploadPath('file', name), 'http://x').searchParams.get('name');
  assert.equal(MAX_NAME_BYTES, 255);
  for (const name of ['a.txt', '报告.pdf', 'x'.repeat(255)]) assert.equal(fitName(name), name);
  // 90 CJK characters and .pdf: 274 bytes, allowed by APFS, refused by the server unshortened
  const long = '报'.repeat(90) + '.pdf';
  assert.equal(bytes(long), 274);
  assert.equal(fitName(long), '报'.repeat(83) + '.pdf');
  assert.ok(bytes(fitName(long)) <= 255);
  assert.ok(bytes(decoded(planUpload([sized(long, 10)], { gesture: 'drop', maxTransfer: 100 }).items[0].name)) <= 255);
  // characters outside the BMP are never cut in half
  const emoji = '😀'.repeat(70) + '.txt';
  assert.equal(fitName(emoji), '😀'.repeat(62) + '.txt');
  // no extension, or one longer than 16 bytes: the whole name is cut
  assert.equal(fitName('é'.repeat(200)), 'é'.repeat(127));
  assert.equal(fitName('a'.repeat(300) + '.' + 'b'.repeat(20)), 'a'.repeat(255));
  assert.equal(fitName('.' + 'b'.repeat(300)), '.' + 'b'.repeat(254));
  // nothing usable
  for (const name of ['', undefined, 'bad\ud800name']) assert.equal(fitName(name), 'upload');
});

test('uploadPath: the query of POST /transfer/put', () => {
  assert.equal(uploadPath('file', 'a b.txt'), '/transfer/put?kind=file&name=a%20b.txt');
  assert.equal(uploadPath('file', '报告 2.bin'), '/transfer/put?kind=file&name=%E6%8A%A5%E5%91%8A%202.bin');
  assert.equal(uploadPath('file', 'a&b=c?#/%.txt'), '/transfer/put?kind=file&name=a%26b%3Dc%3F%23%2F%25.txt');
  assert.equal(uploadPath('image', 'image.png'), '/transfer/put?kind=image&name=image.png');
  assert.equal(uploadPath('file', 'bad\ud800name'), '/transfer/put?kind=file&name=upload');
  // what the server decodes is the name again
  assert.equal(new URL(uploadPath('file', 'a&b=c?#/%.txt'), 'http://x').searchParams.get('name'), 'a&b=c?#/%.txt');
});

test('droppedFiles: directories are counted, not sent', () => {
  const a = sized('a.txt', 1);
  const b = sized('b.txt', 1);
  const item = (file, entry) => ({ kind: 'file', getAsFile: () => file, ...(entry === undefined ? {} : { webkitGetAsEntry: () => entry }) });
  const dt = { items: [item(a, { isDirectory: false }), item(null, { isDirectory: true }), { kind: 'string' }, item(b), item(sized('c', 1), null)], files: [a, b] };
  const got = droppedFiles(dt);
  assert.deepEqual(got.files.map((x) => x.name), ['a.txt', 'b.txt', 'c']);
  assert.equal(got.dirs, 1);
  assert.deepEqual(droppedFiles({ files: [a] }), { files: [a], dirs: 0 }); // no item list
  assert.deepEqual(droppedFiles({ items: [], files: [a] }), { files: [a], dirs: 0 });
  assert.deepEqual(droppedFiles(null), { files: [], dirs: 0 });
  assert.equal(hasFiles({ types: ['text/plain', 'Files'] }), true);
  assert.equal(hasFiles({ types: ['text/plain'] }), false);
  assert.equal(hasFiles({}), false);
  assert.equal(hasFiles(null), false);
});

test('formatSize', () => {
  assert.equal(formatSize(0), '0 B');
  assert.equal(formatSize(1023), '1023 B');
  assert.equal(formatSize(1024), '1.0 KB');
  assert.equal(formatSize(1536), '1.5 KB');
  assert.equal(formatSize(104857600), '100 MB');
  assert.equal(formatSize(33554432), '32.0 MB');
  assert.equal(formatSize(5 * 1024 ** 3), '5.0 GB');
  assert.equal(formatSize(NaN), '');
});

test('capabilities: a hello without clipOut, upload or maxTransfer is read as both off', () => {
  const hello = (caps, limits) => ({ t: 'hello', v: 1, caps, limits });
  assert.deepEqual(transferCaps(hello({ clipOut: true, upload: true }, { maxTransfer: 104857600 })), { clipOut: true, upload: true, maxTransfer: 104857600 });
  assert.deepEqual(transferCaps(hello({ clipOut: true, upload: false }, { maxTransfer: 5 })), { clipOut: true, upload: false, maxTransfer: 5 });
  assert.deepEqual(transferCaps(hello({ input: true }, { maxTransfer: 5 })), { clipOut: false, upload: false, maxTransfer: 5 });
  assert.deepEqual(transferCaps(hello({ clipOut: true, upload: true }, { maxText: 4096 })), { clipOut: false, upload: false, maxTransfer: 0 });
  assert.deepEqual(transferCaps(hello({ clipOut: true, upload: true }, undefined)), { clipOut: false, upload: false, maxTransfer: 0 });
  assert.deepEqual(transferCaps(hello({ clipOut: 1, upload: 'yes' }, { maxTransfer: 5 })), { clipOut: false, upload: false, maxTransfer: 5 });
  assert.deepEqual(transferCaps(hello({ clipOut: true, upload: true }, { maxTransfer: '5' })), { clipOut: false, upload: false, maxTransfer: 0 });
  assert.deepEqual(transferCaps(null), { clipOut: false, upload: false, maxTransfer: 0 });
});

test('strings: every reason of T4.3 and every transfer text exists in both languages', () => {
  const keys = ['clip_copied', 'clip_copy', 'clip_copy_image', 'clip_save', 'clip_files', 'clip_skipped', 'clip_expired',
    'up_sending', 'up_cancel', 'up_done', 'up_failed', 'up_too_large', 'up_empty', 'up_too_many', 'up_dir', 'up_off',
    'up_not_controller', 'up_no_answer',
    ...['clip_concealed', 'clip_denied', 'clip_too_large', 'clip_unreadable', 'clip_refused', 'clip_unsupported', 'rate',
      'not_controller', 'view_only', 'locked', 'no_permission', 'outside_target', 'blocked_window', 'local_user_active',
      'secure_input', 'side_effect', 'input_overflow', 'bad_upload', 'bad_image', 'paste_busy'].map((r) => `note.${r}`)];
  for (const k of keys) for (const loc of ['en', 'zh-CN']) assert.ok(STRINGS[loc][k], `${loc} ${k}`);
});

// ---- the controller against the scripted server -------------------------------------------

let srv;
before(async () => {
  srv = await startFakeServer();
});
after(async () => {
  await srv.close();
});

function fakeUi() {
  return {
    t: en,
    toasts: [],
    cards: new Map(), // slot -> { spec, updates }
    copyCalls: [],
    copyResult: true,
    toast(text) {
      this.toasts.push(text);
    },
    card(slot, spec) {
      const c = { spec: { ...spec }, updates: [] };
      this.cards.set(slot, c);
      return { update: (next) => { c.updates.push(next); Object.assign(c.spec, next); } };
    },
    dropCard(slot) {
      this.cards.delete(slot);
    },
    copyText(s) {
      this.copyCalls.push(s);
      return this.copyResult;
    },
  };
}

// clipboard: 'ok' | 'reject' | 'none'; item: whether ClipboardItem exists.
function rig({ caps = { clipOut: true, upload: true }, maxTransfer = 104857600, control = { controller: true, allowed: true }, clipboard = 'ok', item = true } = {}) {
  srv.transfer.puts.length = 0;
  srv.transfer.gets.length = 0;
  srv.transfer.offers.clear();
  srv.transfer.refuse = null;
  srv.transfer.delayMs = 0;
  srv.transfer.maxTransfer = 104857600;
  const w = new FakeWindow();
  const doc = new FakeTarget();
  w.document = doc;
  const clip = { mode: clipboard, texts: [], images: [] };
  w.navigator = {};
  if (clipboard !== 'none') {
    w.navigator.clipboard = {
      writeText: async (s) => {
        clip.texts.push(s);
        if (clip.mode !== 'ok') throw new Error('NotAllowedError');
      },
      write: async (items) => {
        clip.images.push(items);
        if (clip.mode !== 'ok') throw new Error('NotAllowedError');
      },
    };
  }
  if (item) w.ClipboardItem = class { constructor(parts) { this.parts = parts; } };
  const urls = { made: [], revoked: [] };
  w.URL = {
    createObjectURL: (blob) => {
      const u = `blob:fake/${urls.made.length + 1}`;
      urls.made.push({ u, blob });
      return u;
    },
    revokeObjectURL: (u) => urls.revoked.push(u),
  };
  const fetched = [];
  w.fetch = (p, o) => {
    fetched.push({ p, o });
    return fetch(srv.origin + p);
  };
  const ui = fakeUi();
  const sent = [];
  const st = { connected: true };
  const inside = new FakeTarget();
  const outside = new FakeTarget();
  const overlay = { hidden: true };
  const tc = new TransferController({
    win: w, ui, overlay,
    stage: { contains: (n) => n === inside },
    send: (m) => {
      if (!st.connected) return false;
      sent.push(JSON.parse(JSON.stringify(m)));
      return true;
    },
    XMLHttpRequest: fakeXHR(srv.origin),
    now: () => w.now,
  });
  tc.attach();
  tc.setHello({ t: 'hello', v: 1, caps: { input: true, ...caps }, limits: { maxTransfer } });
  tc.setControl(control);
  const puts = () => srv.transfer.puts;
  return { w, doc, ui, sent, st, tc, clip, urls, fetched, inside, outside, overlay, puts };
}
const pastes = (r) => r.sent.filter((m) => m.t === 'paste');
const answer = (r, o) => r.tc.onMessage(parseServerMessage(JSON.stringify({ t: 'paste', n: pastes(r).at(-1).n, ...o })));
const cardAction = (r, slot, id) => r.ui.cards.get(slot).spec.actions.find((a) => a.id === id);

test('upload: one request at a time, in order, then one paste with the ids; ok -> "Pasted on the Mac"', async () => {
  const r = rig();
  const a = f('a b.txt', 'text/plain', 'first file');
  const b = f('报告.pdf', 'application/pdf', Buffer.alloc(70000, 7));
  srv.transfer.delayMs = 30;
  assert.equal(r.tc.offerFiles([a, b], 'drop'), true);
  const card = r.ui.cards.get('upload');
  assert.equal(card.spec.text, 'Sending 1 of 2 to the Mac… 0%');
  assert.equal(card.spec.progress, 0);
  assert.deepEqual(card.spec.actions.map((x) => [x.id, x.label]), [['cancel', 'Cancel']]);
  // the second request starts only after the first was answered
  await until(() => r.puts().length === 1 && r.puts()[0].sha256, 'the first upload');
  assert.equal(r.puts().length, 1);
  await until(() => pastes(r).length === 1, 'the paste message');

  const [p1, p2] = r.puts();
  assert.equal(r.puts().length, 2);
  assert.deepEqual([p1.method, p1.query, p1.length, p1.sha256], ['POST', '?kind=file&name=a%20b.txt', 10, sha256('first file')]);
  assert.deepEqual([p2.method, p2.kind, p2.name, p2.length, p2.sha256], ['POST', 'file', '报告.pdf', 70000, sha256(Buffer.alloc(70000, 7))]);
  for (const p of [p1, p2]) {
    assert.equal(p.headers['content-type'], 'application/octet-stream');
    assert.equal(p.status, 200);
  }
  assert.deepEqual(pastes(r), [{ t: 'paste', n: 1, ids: [p1.id, p2.id] }]);
  // progress was reported per file, and the card lost its Cancel button once everything was sent
  assert.ok(card.updates.some((u) => u.text === 'Sending 1 of 2 to the Mac… 100%'));
  assert.ok(card.updates.some((u) => u.text === 'Sending 2 of 2 to the Mac… 50%' && u.progress === 0.5));
  assert.deepEqual(card.updates.at(-1), { text: 'Pasting on the Mac…', progress: 1, actions: [] });
  assert.deepEqual(r.ui.toasts, []);

  // an answer for another request is not ours
  r.tc.onMessage({ t: 'paste', n: 99, ok: true });
  await tick();
  assert.ok(r.ui.cards.has('upload'));
  answer(r, { ok: true });
  await until(() => !r.ui.cards.has('upload'), 'the card to go');
  assert.deepEqual(r.ui.toasts, ['Pasted on the Mac.']);
  assert.equal(r.w.timers.length, 0, 'the answer timer was cleared');
});

test('upload: a pasted PNG goes as kind=image', async () => {
  const r = rig();
  r.tc.offerFiles([f('image.png', 'image/png', PNG)], 'paste');
  await until(() => pastes(r).length === 1, 'the paste message');
  assert.deepEqual([r.puts()[0].kind, r.puts()[0].length, r.puts()[0].sha256], ['image', PNG.length, sha256(PNG)]);
  assert.equal(r.ui.cards.get('upload').spec.text, 'Pasting on the Mac…');
  // a pasted file that only claims to be a PNG is refused by the server: 400
  const r2 = rig();
  r2.tc.offerFiles([f('image.png', 'image/png', 'not a png')], 'paste');
  await until(() => r2.ui.toasts.length === 1, 'the failure');
  assert.deepEqual(r2.ui.toasts, ['Sending failed: 0 of 1 sent.']);
  assert.deepEqual(pastes(r2), []);
});

test('upload: a failed request ends the batch; what was sent is not pasted', async () => {
  const r = rig();
  let n = 0;
  srv.transfer.refuse = () => (++n === 2 ? { status: 507, error: 'quota' } : null);
  r.tc.offerFiles([f('1'), f('2'), f('3')], 'drop');
  await until(() => r.ui.toasts.length === 1, 'the failure');
  assert.deepEqual(r.ui.toasts, ['Sending failed: 1 of 3 sent. The Mac has no room for more uploads.']);
  assert.equal(r.ui.cards.has('upload'), false);
  await tick();
  assert.deepEqual(r.puts().map((p) => p.status), [200, 507]); // the third was never sent
  assert.deepEqual(pastes(r), []);

  // each error code of the route; the ones with their own text say more
  const cases = [
    [{ status: 401, error: 'no_session' }, 'Sending failed: 0 of 1 sent.'],
    [{ status: 403, error: 'not_controller' }, 'Sending failed: 0 of 1 sent. You are not in control.'],
    [{ status: 403, error: 'view_only' }, 'Sending failed: 0 of 1 sent. This server is view only.'],
    [{ status: 429, error: 'busy' }, 'Sending failed: 0 of 1 sent. The Mac is busy right now.'],
    [{ status: 408, error: 'timeout' }, 'Sending failed: 0 of 1 sent.'],
  ];
  for (const [refusal, text] of cases) {
    const c = rig();
    srv.transfer.refuse = () => refusal;
    c.tc.offerFiles([f('x')], 'drop');
    await until(() => c.ui.toasts.length === 1, refusal.error);
    assert.deepEqual(c.ui.toasts, [text]);
    assert.deepEqual(pastes(c), []);
  }
  // 413 from a server whose limit is lower than the hello said
  const big = rig();
  srv.transfer.maxTransfer = 4;
  big.tc.offerFiles([f('x', '', 'five!')], 'drop');
  await until(() => big.ui.toasts.length === 1, '413');
  assert.deepEqual(big.ui.toasts, ['Sending failed: 0 of 1 sent. The file is larger than this Mac accepts.']);
  // a 200 without a usable id is a failure too, and so is a network error
  const odd = rig();
  odd.tc.XHR = class {
    constructor() { this.upload = {}; }
    open() {}
    setRequestHeader() {}
    send() { this.status = 200; this.responseText = '{"id":"short","size":1}'; queueMicrotask(() => this.onload()); }
    abort() {}
  };
  odd.tc.offerFiles([f('x')], 'drop');
  await until(() => odd.ui.toasts.length === 1, 'bad id');
  assert.deepEqual(odd.ui.toasts, ['Sending failed: 0 of 1 sent.']);
  const net = rig();
  net.tc.XHR = fakeXHR('http://127.0.0.1:1');
  net.tc.offerFiles([f('x')], 'drop');
  await until(() => net.ui.toasts.length === 1, 'network error');
  assert.deepEqual(net.ui.toasts, ['Sending failed: 0 of 1 sent.']);
  assert.deepEqual(pastes(net), []);
});

test('upload: Cancel aborts the request and the rest of the batch', async () => {
  const r = rig();
  srv.transfer.delayMs = 5000;
  r.tc.offerFiles([f('1', '', Buffer.alloc(1000)), f('2')], 'drop');
  await until(() => r.puts().length === 1 && r.puts()[0].sha256, 'the first upload to arrive');
  cardAction(r, 'upload', 'cancel').onClick();
  await until(() => !r.ui.cards.has('upload'), 'the card to go');
  await tick();
  assert.equal(r.puts().length, 1);
  assert.deepEqual(pastes(r), []);
  assert.deepEqual(r.ui.toasts, []);
  assert.equal(r.tc.batch, null);
  // the next gesture works
  srv.transfer.delayMs = 0;
  r.tc.offerFiles([f('3')], 'drop');
  await until(() => pastes(r).length === 1, 'the next batch');
  assert.equal(pastes(r)[0].n, 1);
});

test('paste answer: the text for `why`, an unknown reason, and no answer within 10 s', async () => {
  const go = async () => {
    const r = rig();
    r.tc.offerFiles([f('x')], 'drop');
    await until(() => pastes(r).length === 1, 'the paste message');
    return r;
  };
  for (const [why, text] of [
    ['bad_upload', 'The upload is no longer on the Mac. Send it again.'],
    ['bad_image', 'The Mac could not read that image.'],
    ['paste_busy', 'The Mac clipboard is busy. Try again.'],
    ['not_controller', 'You are not in control.'],
    ['view_only', 'This server is view only.'],
    ['locked', 'The Mac is locked.'],
    ['outside_target', 'That point is outside the app.'],
    ['blocked_window', 'Input is blocked for this window. Press Esc to close it.'],
    ['secure_input', 'A password field on the Mac is blocking this.'],
    ['rate', 'Too fast: some input was dropped.'],
    ['busy', 'The Mac is busy right now.'],
    ['some_future_reason', 'Input was not delivered (some_future_reason).'],
    ['unknown', 'Input was not delivered (unknown).'],
    [undefined, 'Input was not delivered (?).'],
  ]) {
    const r = await go();
    answer(r, why === undefined ? { ok: false } : { ok: false, why });
    await until(() => r.ui.toasts.length === 1, String(why));
    assert.deepEqual(r.ui.toasts, [text]);
    assert.equal(r.ui.cards.has('upload'), false);
  }
  const r = await go();
  assert.equal(PASTE_ANSWER_MS, 10000);
  r.w.advance(9999);
  await tick();
  assert.deepEqual(r.ui.toasts, []);
  r.w.advance(1);
  await until(() => r.ui.toasts.length === 1, 'the timeout');
  assert.deepEqual(r.ui.toasts, ['No answer from the Mac.']);
  assert.equal(r.ui.cards.has('upload'), false);
  // a late answer changes nothing
  r.tc.onMessage({ t: 'paste', n: 1, ok: true });
  await tick();
  assert.deepEqual(r.ui.toasts, ['No answer from the Mac.']);
});

test('paste: gestures queue, each gets its own n, and two pastes are at least a second apart', async () => {
  const r = rig();
  r.tc.offerFiles([f('1')], 'drop');
  r.tc.offerFiles([f('2'), f('3')], 'drop');
  await until(() => pastes(r).length === 1, 'the first paste');
  await tick();
  assert.equal(r.puts().length, 1, 'the second gesture waits for the answer of the first');
  answer(r, { ok: true });
  await until(() => r.puts().length === 3 && r.w.timers.length === 1, 'the second batch to be uploaded');
  assert.equal(pastes(r).length, 1, 'the second paste waits for the rate limit');
  r.w.advance(1099);
  await tick();
  assert.equal(pastes(r).length, 1);
  r.w.advance(1);
  await until(() => pastes(r).length === 2, 'the second paste');
  assert.deepEqual(pastes(r).map((m) => [m.n, m.ids.length]), [[1, 1], [2, 2]]);
  answer(r, { ok: false, why: 'paste_busy' });
  await until(() => r.ui.toasts.length === 2, 'both answers');
  assert.deepEqual(r.ui.toasts, ['Pasted on the Mac.', 'The Mac clipboard is busy. Try again.']);
});

test('before sending: more than 16 files, too large, empty; nothing without control', async () => {
  const r = rig({ maxTransfer: 100 });
  const files = [f('big', '', Buffer.alloc(101)), f('empty', '', ''), ...Array.from({ length: 16 }, (_, i) => f(`f${i}`))];
  r.tc.offerFiles(files, 'drop');
  assert.deepEqual(r.ui.toasts, ['Only the first 16 files are sent.', 'Not sent: 1 larger than 100 B.', 'Not sent: 1 empty.']);
  await until(() => pastes(r).length === 1, 'the paste message', 8000);
  assert.equal(r.puts().length, 14);
  assert.deepEqual(r.puts().map((p) => p.name), Array.from({ length: 14 }, (_, i) => `f${i}`));
  assert.equal(pastes(r)[0].ids.length, 14);

  // everything filtered out: no request and no card
  const none = rig({ maxTransfer: 100 });
  none.tc.offerFiles([f('empty', '', '')], 'paste');
  await tick();
  assert.deepEqual(none.ui.toasts, ['Not sent: 1 empty.']);
  assert.equal(none.ui.cards.has('upload'), false);
  assert.equal(none.puts().length, 0);

  const viewer = rig({ control: { controller: false, allowed: false } });
  assert.equal(viewer.tc.offerFiles([f('x')], 'paste'), true);
  const paused = rig({ control: { controller: true, allowed: false } });
  assert.equal(paused.tc.offerFiles([f('x')], 'drop'), true);
  await tick();
  assert.deepEqual(viewer.ui.toasts, ['You are not in control; nothing was sent.']);
  assert.deepEqual(paused.ui.toasts, ['Input is off right now; nothing was sent.']);
  assert.equal(srv.transfer.puts.length, 0);
});

test('capability off: a hint at most once per 10 s, and the caller keeps its own path', async () => {
  const r = rig({ caps: { clipOut: true, upload: false } });
  assert.equal(r.tc.offerFiles([f('x')], 'paste'), false);
  assert.equal(r.tc.offerFiles([f('x')], 'drop'), false);
  assert.deepEqual(r.ui.toasts, ['File transfer is off on this Mac.']);
  r.w.advance(9999);
  r.tc.offerFiles([f('x')], 'paste');
  assert.equal(r.ui.toasts.length, 1);
  r.w.advance(1);
  r.tc.offerFiles([f('x')], 'paste');
  assert.equal(r.ui.toasts.length, 2);
  await tick();
  assert.equal(r.puts().length, 0);
  assert.deepEqual(r.sent, []);
  // an old server whose hello has no transfer members at all
  const old = rig();
  old.tc.setHello({ t: 'hello', v: 1, caps: { input: true }, limits: { maxText: 4096 } });
  assert.equal(old.tc.offerFiles([f('x')], 'paste'), false);
  old.tc.onMessage({ t: 'clip', id: 1, kind: 'text', s: 'x' });
  await tick();
  assert.deepEqual(old.clip.texts, []);
});

test('connection lost: the request is aborted, the queue dropped, the waiting paste given up', async () => {
  const r = rig();
  srv.transfer.delayMs = 5000;
  r.tc.offerFiles([f('1'), f('2')], 'drop');
  r.tc.offerFiles([f('3')], 'drop');
  await until(() => r.puts().length === 1 && r.puts()[0].sha256, 'the first upload to arrive');
  r.tc.connectionLost();
  await until(() => r.ui.toasts.length === 1, 'the failure');
  assert.deepEqual(r.ui.toasts, ['Sending failed: 0 of 2 sent.']);
  await tick();
  assert.equal(r.puts().length, 1);
  assert.equal(r.ui.cards.size, 0);
  assert.equal(r.tc.running, false);

  // lost while waiting for the answer
  const w = rig();
  w.tc.offerFiles([f('1')], 'drop');
  await until(() => pastes(w).length === 1, 'the paste message');
  w.tc.connectionLost();
  await until(() => w.ui.toasts.length === 1, 'the failure');
  assert.deepEqual(w.ui.toasts, ['Sending failed: 1 of 1 sent.']);
  assert.equal(w.w.timers.length, 0);

  // the socket is already gone when the uploads finish
  const g = rig();
  g.st.connected = false;
  g.tc.offerFiles([f('1')], 'drop');
  await until(() => g.ui.toasts.length === 1, 'the failure');
  assert.deepEqual(g.ui.toasts, ['Sending failed: 1 of 1 sent.']);
  assert.equal(g.ui.cards.size, 0);
});

// ---- drag and drop ------------------------------------------------------------------------

const drag = (files, extra = {}) => ({ dataTransfer: { types: files ? ['Files'] : ['text/plain'], files: files || [], dropEffect: '' }, ...extra });

test('drop: files never navigate the page; only a drop on the stage uploads', async () => {
  const r = rig();
  // dragging text over the page is none of our business
  assert.equal(r.doc.fire('dragover', drag(null, { target: r.inside })).defaultPrevented, false);
  assert.equal(r.doc.fire('drop', drag(null, { target: r.inside })).defaultPrevented, false);
  assert.equal(r.overlay.hidden, true);

  let e = r.doc.fire('dragenter', drag([], { target: r.outside }));
  assert.equal(e.defaultPrevented, true);
  assert.equal(r.overlay.hidden, false);
  e = r.doc.fire('dragover', drag([], { target: r.outside }));
  assert.equal(e.defaultPrevented, true);
  assert.equal(e.dataTransfer.dropEffect, 'none');
  e = r.doc.fire('dragover', drag([], { target: r.inside }));
  assert.equal(e.dataTransfer.dropEffect, 'copy');
  // moving between elements: enter the new one, leave the old one
  r.doc.fire('dragenter', drag([], { target: r.inside, relatedTarget: r.outside }));
  r.doc.fire('dragleave', drag([], { target: r.outside, relatedTarget: r.inside }));
  assert.equal(r.overlay.hidden, false);
  r.doc.fire('dragleave', drag([], { target: r.inside, relatedTarget: null })); // left the window
  assert.equal(r.overlay.hidden, true);

  r.doc.fire('dragenter', drag([], { target: r.outside }));
  e = r.doc.fire('drop', drag([f('outside.txt')], { target: r.outside }));
  assert.equal(e.defaultPrevented, true);
  assert.equal(r.overlay.hidden, true);
  await tick();
  assert.equal(r.puts().length, 0);

  r.doc.fire('dragenter', drag([], { target: r.inside }));
  e = r.doc.fire('drop', drag([f('inside.txt')], { target: r.inside }));
  assert.equal(e.defaultPrevented, true);
  assert.equal(r.overlay.hidden, true);
  await until(() => pastes(r).length === 1, 'the paste message');
  assert.deepEqual(r.puts().map((p) => [p.kind, p.name]), [['file', 'inside.txt']]);

  // a dropped PNG is a file, not clipboard picture data
  const p = rig();
  p.doc.fire('drop', drag([f('shot.png', 'image/png', PNG)], { target: p.inside }));
  await until(() => pastes(p).length === 1, 'the paste message');
  assert.deepEqual(p.puts().map((x) => [x.kind, x.name]), [['file', 'shot.png']]);
});

test('drop: folders are skipped with a toast; the overlay only shows when a drop would be sent', async () => {
  const r = rig();
  const a = f('a.txt');
  const dt = {
    types: ['Files'], files: [a],
    items: [{ kind: 'file', getAsFile: () => a, webkitGetAsEntry: () => ({ isDirectory: false }) },
      { kind: 'file', getAsFile: () => null, webkitGetAsEntry: () => ({ isDirectory: true }) }],
  };
  r.doc.fire('drop', { dataTransfer: dt, target: r.inside });
  assert.deepEqual(r.ui.toasts, ['Folders cannot be sent.']);
  await until(() => pastes(r).length === 1, 'the paste message');
  assert.equal(r.puts().length, 1);

  for (const o of [{ caps: { upload: false } }, { control: { controller: false, allowed: false } }, { control: { controller: true, allowed: false } }]) {
    const x = rig(o);
    const e = x.doc.fire('dragenter', drag([], { target: x.inside }));
    assert.equal(e.defaultPrevented, true, 'still no navigation');
    assert.equal(x.doc.fire('dragover', drag([], { target: x.inside })).defaultPrevented, true);
    assert.equal(x.overlay.hidden, true);
    assert.equal(x.doc.fire('drop', drag([f('x')], { target: x.inside })).defaultPrevented, true);
    assert.equal(x.ui.toasts.length, 1);
    await tick();
    assert.equal(x.puts().length, 0);
  }
  // the overlay goes when control is lost or the window loses focus in the middle of a drag
  const y = rig();
  y.doc.fire('dragenter', drag([], { target: y.inside }));
  assert.equal(y.overlay.hidden, false);
  y.tc.setControl({ controller: false, allowed: false });
  assert.equal(y.overlay.hidden, true);
  y.tc.setControl({ controller: true, allowed: true });
  y.doc.fire('dragenter', drag([], { target: y.inside }));
  y.w.fire('blur');
  assert.equal(y.overlay.hidden, true);
});

// ---- clipboard out ------------------------------------------------------------------------

const clipMsg = (o) => parseServerMessage(JSON.stringify({ t: 'clip', ...o }));

test('clip text: written to the clipboard; the toast shows no content', async () => {
  const r = rig();
  r.tc.onMessage(clipMsg({ id: 3, kind: 'text', s: 'a <b> & c\nd' }));
  await until(() => r.ui.toasts.length === 1, 'the toast');
  assert.deepEqual(r.clip.texts, ['a <b> & c\nd']);
  assert.deepEqual(r.ui.toasts, ['Copied from the Mac.']);
  assert.equal(r.ui.cards.size, 0);
  assert.equal(r.tc.offer, null);
  assert.equal(r.w.timers.length, 0);
});

test('clip text: a refused write leaves a Copy button whose click tries again, then the copy command', async () => {
  const r = rig({ clipboard: 'reject' });
  r.tc.onMessage(clipMsg({ id: 3, kind: 'text', s: 'secret words' }));
  await until(() => r.ui.cards.has('clip'), 'the card');
  const spec = r.ui.cards.get('clip').spec;
  assert.equal(spec.text, 'Text was copied on the Mac.');
  assert.deepEqual(spec.actions.map((a) => [a.id, a.label]), [['copy', 'Copy']]);
  assert.equal(JSON.stringify(spec).includes('secret'), false, 'the content is not shown');
  assert.deepEqual(r.ui.toasts, []);
  // the click: writeText is refused again, the copy command works
  await cardAction(r, 'clip', 'copy').onClick();
  assert.deepEqual(r.clip.texts, ['secret words', 'secret words']);
  assert.deepEqual(r.ui.copyCalls, ['secret words']);
  assert.deepEqual(r.ui.toasts, ['Copied from the Mac.']);
  assert.equal(r.ui.cards.size, 0);
  assert.equal(r.tc.offer, null, 'the text is dropped with the toast');

  // the click: writeText works this time (the browser wanted a gesture)
  const g = rig({ clipboard: 'reject' });
  g.tc.onMessage(clipMsg({ id: 4, kind: 'text', s: 'again' }));
  await until(() => g.ui.cards.has('clip'), 'the card');
  g.clip.mode = 'ok';
  await cardAction(g, 'clip', 'copy').onClick();
  assert.deepEqual(g.ui.copyCalls, []);
  assert.deepEqual(g.ui.toasts, ['Copied from the Mac.']);

  // no clipboard API at all (a cleartext origin): straight to the copy command, inside the click
  const n = rig({ clipboard: 'none' });
  n.tc.onMessage(clipMsg({ id: 5, kind: 'text', s: 'plain http' }));
  await until(() => n.ui.cards.has('clip'), 'the card');
  await cardAction(n, 'clip', 'copy').onClick();
  assert.deepEqual(n.ui.copyCalls, ['plain http']);
  assert.deepEqual(n.ui.toasts, ['Copied from the Mac.']);

  // nothing works: the button stays
  const x = rig({ clipboard: 'reject' });
  x.ui.copyResult = false;
  x.tc.onMessage(clipMsg({ id: 6, kind: 'text', s: 'stuck' }));
  await until(() => x.ui.cards.has('clip'), 'the card');
  await cardAction(x, 'clip', 'copy').onClick();
  assert.deepEqual(x.ui.toasts, ['This browser did not allow the copy. Try again.']);
  assert.ok(x.ui.cards.has('clip'));
});

test('clip image: fetched once, checked, written as a ClipboardItem', async () => {
  const r = rig();
  srv.transfer.offer(TOK_A, { kind: 'image', bytes: PNG });
  r.tc.onMessage(clipMsg({ id: 4, kind: 'image', size: PNG.length, tok: TOK_A }));
  await until(() => r.ui.toasts.length === 1, 'the toast');
  assert.deepEqual(r.ui.toasts, ['Copied from the Mac.']);
  assert.deepEqual(r.fetched.map((x) => x.p), [`/transfer/get/${TOK_A}`]);
  assert.equal(r.fetched[0].o.credentials, 'same-origin');
  assert.equal(r.clip.images.length, 1);
  const blob = r.clip.images[0][0].parts['image/png'];
  assert.equal(blob.type, 'image/png');
  assert.equal(sha256(Buffer.from(await blob.arrayBuffer())), sha256(PNG));
  assert.deepEqual(srv.transfer.gets.map((g) => g.status), [200]);
  assert.equal(r.ui.cards.size, 0);
  assert.deepEqual(r.urls.made, []);
});

test('clip image: a refused write leaves Copy image and Save on the kept bytes', async () => {
  const r = rig({ clipboard: 'reject' });
  srv.transfer.offer(TOK_A, { kind: 'image', bytes: PNG });
  r.tc.onMessage(clipMsg({ id: 4, kind: 'image', size: PNG.length, tok: TOK_A }));
  await until(() => r.ui.cards.has('clip'), 'the card');
  const spec = r.ui.cards.get('clip').spec;
  assert.equal(spec.text, `An image was copied on the Mac (${PNG.length} B).`);
  assert.deepEqual(spec.actions.map((a) => [a.id, a.label]), [['copy', 'Copy image'], ['save', 'Save']]);
  const save = cardAction(r, 'clip', 'save');
  assert.deepEqual([save.href, save.download, save.once], ['blob:fake/1', 'image.png', undefined]);
  assert.equal(r.urls.made.length, 1);
  assert.equal(r.fetched.length, 1, 'the token was used exactly once');
  // the click retries with the kept bytes, without another request
  await cardAction(r, 'clip', 'copy').onClick();
  assert.deepEqual(r.ui.toasts, ['This browser did not allow the copy. Try again.']);
  assert.ok(r.ui.cards.has('clip'));
  r.clip.mode = 'ok';
  await cardAction(r, 'clip', 'copy').onClick();
  assert.deepEqual(r.ui.toasts.at(-1), 'Copied from the Mac.');
  assert.equal(r.fetched.length, 1);
  assert.equal(r.clip.images.length, 3);
  assert.equal(r.ui.cards.size, 0);
  assert.deepEqual(r.urls.revoked, ['blob:fake/1'], 'the object URL is revoked when the toast goes');
  assert.equal(r.tc.offer, null);
});

test('clip image: a 429 busy answer is tried again, and a token that stays busy is left for Save', async () => {
  // two downloads are running (the server keeps the token of a third request)
  const busy = (n) => {
    let calls = 0;
    return (r) => (p, o) => {
      r.fetched.push({ p, o });
      calls += 1;
      if (calls <= n) return Promise.resolve({ status: 429, headers: new Map([['retry-after', '2']]) });
      return fetch(srv.origin + p);
    };
  };
  const r = rig();
  r.w.fetch = busy(2)(r);
  srv.transfer.offer(TOK_A, { kind: 'image', bytes: PNG });
  r.tc.onMessage(clipMsg({ id: 4, kind: 'image', size: PNG.length, tok: TOK_A }));
  await until(() => r.w.timers.some((t) => t.ms === 2000), 'the retry timer');
  assert.equal(r.fetched.length, 1);
  r.w.advance(2000);
  await until(() => r.fetched.length === 2 && r.w.timers.some((t) => t.ms === 2000), 'the second retry timer');
  r.w.advance(2000);
  await until(() => r.ui.toasts.length === 1, 'the toast');
  assert.deepEqual(r.ui.toasts, ['Copied from the Mac.']);
  assert.equal(r.fetched.length, 3);
  assert.equal(r.clip.images.length, 1);

  const stuck = rig();
  stuck.w.fetch = busy(100)(stuck);
  stuck.tc.onMessage(clipMsg({ id: 4, kind: 'image', size: PNG.length, tok: TOK_A }));
  for (let i = 1; i <= 3; i++) {
    await until(() => stuck.fetched.length === i && stuck.w.timers.some((t) => t.ms === 2000), `retry ${i}`);
    stuck.w.advance(2000);
  }
  await until(() => stuck.ui.cards.has('clip'), 'the card');
  assert.equal(stuck.fetched.length, 4);
  assert.deepEqual(stuck.ui.toasts, [], 'not "no longer available": the token is still valid');
  assert.deepEqual(stuck.ui.cards.get('clip').spec.actions, [{ id: 'save', label: 'Save', href: `/transfer/get/${TOK_A}`, download: 'image.png', once: true }]);
  assert.ok(stuck.tc.offer);

  // a new offer while waiting: the old one is not fetched again
  const moved = rig();
  moved.w.fetch = busy(100)(moved);
  moved.tc.onMessage(clipMsg({ id: 4, kind: 'image', size: PNG.length, tok: TOK_A }));
  await until(() => moved.w.timers.some((t) => t.ms === 2000), 'the retry timer');
  moved.tc.onMessage(clipMsg({ id: 5, kind: 'text', s: 'x' }));
  moved.w.advance(2000);
  await tick();
  assert.equal(moved.fetched.length, 1);
});

test('clip image: without ClipboardItem there is no fetch, only a Save link on the token', async () => {
  for (const o of [{ item: false }, { clipboard: 'none' }]) {
    const r = rig(o);
    srv.transfer.offer(TOK_A, { kind: 'image', bytes: PNG });
    r.tc.onMessage(clipMsg({ id: 4, kind: 'image', size: 68, tok: TOK_A }));
    await tick();
    assert.deepEqual(r.fetched, []);
    assert.equal(srv.transfer.gets.length, 0);
    const spec = r.ui.cards.get('clip').spec;
    assert.deepEqual(spec.actions, [{ id: 'save', label: 'Save', href: `/transfer/get/${TOK_A}`, download: 'image.png', once: true }]);
    assert.equal(spec.usedNote, 'Each link works once. If no file was saved, copy it again on the Mac.');
  }
  // an image larger than a clipboard image may be is not fetched into memory either
  const big = rig();
  big.tc.onMessage(clipMsg({ id: 4, kind: 'image', size: MAX_CLIP_IMAGE + 1, tok: TOK_A }));
  await tick();
  assert.deepEqual(big.fetched, []);
  assert.deepEqual(big.ui.cards.get('clip').spec.actions.map((a) => a.id), ['save']);
});

test('clip image: a token that is gone, or an answer that is not a PNG, says so', async () => {
  const gone = rig();
  gone.tc.onMessage(clipMsg({ id: 4, kind: 'image', size: 68, tok: TOK_A })); // never registered: 404
  await until(() => gone.ui.toasts.length === 1, 'the toast');
  assert.deepEqual(gone.ui.toasts, ['That copy from the Mac is no longer available.']);
  assert.equal(gone.clip.images.length, 0);
  assert.equal(gone.tc.offer, null);

  const wrong = rig();
  srv.transfer.offer(TOK_A, { kind: 'files', name: 'x.html', bytes: '<html>' }); // application/octet-stream
  wrong.tc.onMessage(clipMsg({ id: 4, kind: 'image', size: 6, tok: TOK_A }));
  await until(() => wrong.ui.toasts.length === 1, 'the toast');
  assert.deepEqual(wrong.ui.toasts, ['That copy from the Mac is no longer available.']);
  assert.equal(wrong.clip.images.length, 0);

  const net = rig();
  net.w.fetch = async () => { throw new TypeError('network'); };
  net.tc.onMessage(clipMsg({ id: 4, kind: 'image', size: 6, tok: TOK_A }));
  await until(() => net.ui.toasts.length === 1, 'the toast');
  assert.deepEqual(net.ui.toasts, ['That copy from the Mac is no longer available.']);
});

test('clip files: a list of names and sizes with single-use links; nothing is fetched', async () => {
  const r = rig();
  r.tc.onMessage(clipMsg({ id: 5, kind: 'files', files: [{ name: 'a b.txt', size: 12, tok: TOK_A }, { name: '报告.pdf', size: 3 * 1048576, tok: TOK_B }], skipped: 1 }));
  const spec = r.ui.cards.get('clip').spec;
  assert.equal(spec.text, 'Files copied on the Mac:');
  assert.deepEqual(spec.rows, [
    { name: 'a b.txt', detail: '12 B', href: `/transfer/get/${TOK_A}`, download: 'a b.txt', once: true },
    { name: '报告.pdf', detail: '3.0 MB', href: `/transfer/get/${TOK_B}`, download: '报告.pdf', once: true },
  ]);
  assert.equal(spec.note, 'Not offered: 1 more.');
  // after a click: the page cannot tell a saved file from a refused download (an embedding host)
  assert.equal(spec.usedNote, 'Each link works once. If no file was saved, copy it again on the Mac.');
  assert.equal(typeof spec.onClose, 'function');
  await tick();
  assert.deepEqual(r.fetched, []);
  assert.deepEqual(r.clip.texts, []);
  // closing the toast forgets the offer
  spec.onClose();
  assert.equal(r.tc.offer, null);
  assert.equal(r.ui.cards.size, 0);

  const none = rig();
  none.tc.onMessage(clipMsg({ id: 6, kind: 'files', files: [{ name: '', size: 0, tok: TOK_A }], skipped: 0 }));
  assert.equal(none.ui.cards.get('clip').spec.note, '');
  assert.equal(none.ui.cards.get('clip').spec.rows[0].download, 'download');
});

test('clip: a new offer replaces the previous one; offers end after 300 s, on bye, on reconnect, with the control', async () => {
  const r = rig({ clipboard: 'reject' });
  srv.transfer.offer(TOK_A, { kind: 'image', bytes: PNG });
  r.tc.onMessage(clipMsg({ id: 1, kind: 'image', size: PNG.length, tok: TOK_A }));
  await until(() => r.ui.cards.has('clip'), 'the image card');
  r.tc.onMessage(clipMsg({ id: 2, kind: 'files', files: [{ name: 'x', size: 1, tok: TOK_B }], skipped: 0 }));
  assert.deepEqual(r.urls.revoked, ['blob:fake/1'], 'the kept image went with its toast');
  assert.equal(r.ui.cards.get('clip').spec.text, 'Files copied on the Mac:');
  assert.equal(r.w.timers.length, 1, 'one expiry timer, of the current offer');

  assert.equal(OFFER_MS, 300000);
  r.w.advance(299999);
  assert.ok(r.ui.cards.has('clip'));
  r.w.advance(1);
  assert.equal(r.ui.cards.size, 0);
  assert.deepEqual(r.ui.toasts, ['That copy from the Mac is no longer available.']);
  assert.equal(r.tc.offer, null);

  const ends = [
    (x) => x.tc.offerGone(), // bye
    (x) => x.tc.connectionLost(), // reconnect
    (x) => x.tc.setControl({ controller: false, allowed: false }), // control moved
    (x) => x.tc.setHello({ t: 'hello', v: 1, caps: { clipOut: false }, limits: { maxTransfer: 5 } }),
  ];
  for (const end of ends) {
    const x = rig();
    x.tc.onMessage(clipMsg({ id: 2, kind: 'files', files: [{ name: 'x', size: 1, tok: TOK_B }], skipped: 0 }));
    assert.ok(x.ui.cards.has('clip'));
    end(x);
    assert.equal(x.ui.cards.size, 0);
    assert.equal(x.tc.offer, null);
    assert.equal(x.w.timers.length, 0);
    assert.deepEqual(x.ui.toasts, []);
  }

  // an image still being fetched when the next offer arrives is dropped, not written
  const late = rig();
  srv.transfer.offer(TOK_A, { kind: 'image', bytes: PNG });
  late.tc.onMessage(clipMsg({ id: 1, kind: 'image', size: PNG.length, tok: TOK_A }));
  late.tc.onMessage(clipMsg({ id: 2, kind: 'files', files: [{ name: 'x', size: 1, tok: TOK_B }], skipped: 0 }));
  await until(() => srv.transfer.gets.length === 1, 'the fetch');
  await tick();
  assert.equal(late.clip.images.length, 0);
  assert.equal(late.ui.cards.get('clip').spec.text, 'Files copied on the Mac:');
});

test('clip: ignored without the capability', async () => {
  const r = rig({ caps: { clipOut: false, upload: true } });
  srv.transfer.offer(TOK_A, { kind: 'image', bytes: PNG });
  r.tc.onMessage(clipMsg({ id: 3, kind: 'text', s: 'x' }));
  r.tc.onMessage(clipMsg({ id: 4, kind: 'image', size: PNG.length, tok: TOK_A }));
  r.tc.onMessage(clipMsg({ id: 5, kind: 'files', files: [{ name: 'x', size: 1, tok: TOK_B }], skipped: 0 }));
  await tick();
  assert.deepEqual([r.clip.texts.length, r.fetched.length, r.ui.cards.size, r.ui.toasts.length, r.w.timers.length], [0, 0, 0, 0, 0]);
});

// ---- the scripted server keeps the contract of T4.1 ---------------------------------------

test('scripted server: status and error code per check, and the download headers', async () => {
  const r = rig();
  void r;
  const put = async (query, { body = 'abc', headers = {}, method = 'POST' } = {}) => {
    const res = await fetch(`${srv.origin}/transfer/put${query}`, { method, body: method === 'POST' ? body : undefined, headers });
    return [res.status, res.headers.get('content-type') === 'application/json' ? (await res.json()).error : await res.text()];
  };
  assert.deepEqual(await put('?kind=file&name=a.txt', { headers: { Origin: 'http://evil.example' } }), [403, 'origin']);
  assert.deepEqual(await put('?kind=file'), [400, 'bad_request']);
  assert.deepEqual(await put('?kind=other&name=a'), [400, 'bad_request']);
  assert.deepEqual(await put('?kind=file&name=a&x=1'), [400, 'bad_request']);
  assert.deepEqual(await put('?kind=file&name=%ff'), [400, 'bad_request']);
  assert.deepEqual(await put(`?kind=file&name=${'a'.repeat(256)}`), [400, 'bad_request']);
  assert.deepEqual(await put('?kind=image', { body: 'not a png' }), [400, 'bad_request']);
  srv.transfer.maxTransfer = 2;
  assert.deepEqual(await put('?kind=file&name=a'), [413, 'too_large']);
  srv.transfer.maxTransfer = 104857600;
  srv.transfer.upload = false;
  assert.deepEqual(await put('?kind=file&name=a'), [404, 'not found']);
  srv.transfer.upload = true;
  const ok = await fetch(`${srv.origin}/transfer/put?kind=file&name=a`, { method: 'POST', body: 'abc' });
  const body = await ok.json();
  assert.equal(ok.status, 200);
  assert.match(body.id, /^[A-Za-z0-9_-]{22}$/);
  assert.equal(body.size, 3);

  srv.transfer.offer(TOK_A, { kind: 'files', name: '报告 a.pdf', bytes: 'pdf' });
  const get = (p, init) => fetch(srv.origin + p, init);
  assert.equal((await get(`/transfer/get/${TOK_A}`, { method: 'HEAD' })).status, 405);
  assert.equal((await get(`/transfer/get/${TOK_A}`, { headers: { 'Sec-Fetch-Site': 'cross-site' } })).status, 403);
  assert.equal((await get(`/transfer/get/${TOK_A}?x=1`)).status, 404);
  assert.equal((await get(`/transfer/get/${TOK_A}x`)).status, 404);
  assert.equal((await get(`/transfer/get/${TOK_B}`)).status, 404);
  const first = await get(`/transfer/get/${TOK_A}`, { headers: { 'Sec-Fetch-Site': 'same-origin' } });
  assert.equal(first.status, 200);
  assert.equal(first.headers.get('content-type'), 'application/octet-stream');
  assert.equal(first.headers.get('content-length'), '3');
  assert.equal(first.headers.get('x-content-type-options'), 'nosniff');
  assert.equal(first.headers.get('content-disposition'), `attachment; filename="______ a.pdf"; filename*=UTF-8''%E6%8A%A5%E5%91%8A%20a.pdf`);
  assert.equal(await first.text(), 'pdf');
  assert.equal((await get(`/transfer/get/${TOK_A}`)).status, 404, 'single use');
  assert.equal(contentDisposition('image.png'), `attachment; filename="image.png"; filename*=UTF-8''image.png`);
  assert.equal(contentDisposition(`a"b;c\\d'.txt`), `attachment; filename="a_b_c_d_.txt"; filename*=UTF-8''a%22b%3Bc%5Cd%27.txt`);
});

// ---- the source keeps the rules of T4.1 and T5.5 ------------------------------------------

test('source: nothing transferred is rendered, no storage, text only through textContent', () => {
  for (const name of ['transfer.js', 'ui.js']) {
    const src = readFileSync(path.join(WEB, name), 'utf8');
    assert.equal(/createElement\(\s*['"](?:img|image|picture|video|audio|iframe|object|embed|canvas|script)['"]/.test(src), false, `${name}: an element that renders content`);
    assert.equal(/new\s+Image\b|createImageBitmap|FileReader|readAsDataURL/.test(src), false, `${name}: reads transferred bytes`);
    assert.equal(/innerHTML|outerHTML|insertAdjacentHTML|document\.write/.test(src), false, `${name}: HTML injection`);
    assert.equal(/localStorage|sessionStorage|indexedDB|document\.cookie/.test(src), false, `${name}: storage`);
  }
  const src = readFileSync(path.join(WEB, 'transfer.js'), 'utf8');
  // the only request targets are the two routes of T4.1
  const paths = [...src.matchAll(/[`'"](\/[a-z][^`'"$?]*)/g)].map((m) => m[1]);
  assert.deepEqual([...new Set(paths)].sort(), ['/transfer/get/', '/transfer/put']);
  // the capability gates are where T5.5 and T6.1 put them
  assert.match(src, /onClip\(m\) \{\s*if \(!this\.caps\.clipOut\) return;/);
  assert.match(src, /if \(!this\.caps\.upload\) \{/);
  // the page keeps its CSP: no new element in index.html that could show a transfer
  const html = readFileSync(path.join(WEB, 'index.html'), 'utf8');
  assert.equal(/<img\b|<input[^>]*type="file"/i.test(html), false);
  assert.match(html, /<div id="drop-overlay" class="drop-overlay" hidden>/);
});
