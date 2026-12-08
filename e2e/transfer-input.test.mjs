// Tier 3 of the transfer feature (docs/transfer.md T11.4): uploads pasted into the repository's own
// KeyholeFixture, and what the fixture copies offered to the browser, against a real window.
//
//   scripts/test-input.sh
//   (or: swift build && KEYHOLE_CAPTURE=1 node --test e2e/transfer-input.test.mjs     part 1, dry
//        and          KEYHOLE_INPUT=1 node --test e2e/transfer-input.test.mjs        part 2, delivery)
//
// SAFETY. The server targets `pid:<fixture pid>`; every event is pid-routed to that fixture and to
// nothing else, and takeover is not enabled. The server (`--test-pasteboard`) and the fixture
// (`--pasteboard`) use one named pasteboard of this file's own, so the Mac's general pasteboard is
// neither read nor written; its change count (an alert-free number, no content) is compared before
// and after as evidence. The server listens on 127.0.0.1 on a random port with a temporary state
// directory.
//
// Part 1 (KEYHOLE_CAPTURE=1, Screen Recording): `--test-dry-input`, nothing is posted. The paste job
// and the offer logic run against the fixture's real window and the real gate set; the fixture's
// "Copy" is triggered on its standard input in place of the click that is only recorded.
// Part 2 (KEYHOLE_INPUT=1, Accessibility and event posting; skipped with exit code 77 without them):
// real events. The fixture receives the internal Cmd+V and reports what it pasted; a real click on
// its "Copy" button and a real Cmd+C produce the offers.
import test, { before, after, describe } from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { mkdirSync, readFileSync, rmSync } from 'node:fs';
import path from 'node:path';
import {
  findBinary, startServer, signIn, http, repoRoot, copyBinary, advanceClock, testPasteboardName, upload, download,
  pasteboardState, pasteboardDo, makePng,
} from './lib/server.mjs';
import { startFixture, findFixture } from './lib/fixture.mjs';
import { inputGate, fixtureEvents } from './lib/inputgate.mjs';
import * as cap from './lib/capture.mjs';

const binaries = findBinary() && findFixture();
const drySkip = process.env.KEYHOLE_CAPTURE !== '1' ? 'set KEYHOLE_CAPTURE=1 to run the dry transfer tests (scripts/test-input.sh)'
  : !binaries ? 'binaries not found: run "swift build" first' : false;
const liveSkip = await inputGate();
const { sleep } = cap;

const [X0, Y0] = (process.env.KEYHOLE_FIXTURE_ORIGIN || '560,120').split(',').map(Number);
const FRAME = [X0, Y0, 640, 480];
const artifacts = path.join(repoRoot, 'e2e', 'artifacts');
const CMD_FLAG = 1 << 20; // the Command bit of a posted event's flags
const MOD_CMD = 8; // the Command bit of a `k` message's mods
const VK_C = 8;
const VK_V = 9;
const RATE_GAP = 1100; // paste and offers: at most one per second

// The fixture's known content (T10.1).
const CLIP_TEXT = 'Keyhole fixture text ✓ <tag>&';
const CLIP_FILE = Buffer.from('fixture file\n');
const CLIP_SECOND = Buffer.from(Array.from({ length: 256 }, (_, i) => i));
const SECOND_NAME = '报告 2.bin';
const sha256 = (data) => crypto.createHash('sha256').update(data).digest('hex');

// The change count of the general pasteboard: a number, read without its content (T2.1, P6).
function generalChangeCount() {
  try {
    const out = execFileSync('/usr/bin/osascript', ['-l', 'JavaScript', '-e',
      'ObjC.import("AppKit"); $.NSPasteboard.generalPasteboard.changeCount'], { encoding: 'utf8', timeout: 5000 });
    return Number(out.trim());
  } catch {
    return null;
  }
}

// One fixture, one server that targets it, one controlling client. `mode` is 'dry' or 'live'.
function harness(mode) {
  const h = { logFile: path.join(artifacts, `fixture-events-transfer-${mode}.jsonl`), pastes: 0 };

  h.start = async () => {
    mkdirSync(artifacts, { recursive: true });
    rmSync(h.logFile, { force: true });
    h.general = generalChangeCount();
    h.pasteboard = testPasteboardName();
    h.fx = await startFixture({ frame: FRAME, lifetime: 600, log: h.logFile, pasteboard: h.pasteboard });
    h.copy = copyBinary();
    const delivery = mode === 'dry' ? ['--test-dry-input', '--unsafe-no-panel-guard'] : ['--test-deliver-input'];
    h.srv = await startServer({
      testPattern: false, target: `pid:${h.fx.pid}`, bin: h.copy.bin,
      args: [...delivery, '--allow-upload', '--allow-clipboard-out', '--allow-copy', '--test-pasteboard', h.pasteboard,
        '--log-level', 'debug'],
    });
    h.cookie = (await signIn(h.srv)).cookie;
    h.c = await cap.StreamClient.open(h.srv, h.cookie, { role: 'control' });
    await h.c.waitFrame(() => true, 8000, 0, 'the first frame');
    h.c.send({ t: 'ctl', a: 'take' });
    await h.c.until(() => h.c.states.some((s) => s.controller === true), 5000, 'control');
    assert.equal(h.c.hello.caps.upload, true);
    assert.equal(h.c.hello.caps.clipOut, true);
  };

  h.stop = async () => {
    if (h.c) h.c.close();
    if (h.srv) await h.srv.stop();
    if (h.fx) await h.fx.stop();
    if (h.copy) h.copy.remove();
  };

  h.logged = (type) => fixtureEvents(readFileSync, h.logFile, type);
  h.at = (local) => {
    const geom = h.c.geomOf(h.c.frames[h.c.frames.length - 1]);
    return { g: geom.g, x: local[0] / geom.w, y: local[1] / geom.h };
  };
  h.click = (local) => {
    const p = h.at(local);
    h.c.send({ t: 'b', ...p, btn: 0, down: true, n: 1 });
    h.c.send({ t: 'b', ...p, btn: 0, down: false, n: 1 });
  };
  h.clickCopyButton = async () => {
    const rect = (await h.fx.cmd('state')).controls.copy;
    assert.ok(rect, 'the fixture reports its Copy button');
    h.click([rect[0] + rect[2] / 2, rect[1] + rect[3] / 2]);
  };
  h.key = (vk, ch, mods) => {
    h.c.send({ t: 'k', vk, down: true, mods, ch });
    h.c.send({ t: 'k', vk, down: false, mods, ch });
  };
  // Sends one `paste` message; resolves with the server's answer.
  h.paste = async (ids) => {
    h.pastes += 1;
    const n = h.pastes;
    const from = h.c.json.length;
    h.c.send({ t: 'paste', n, ids });
    return h.c.waitJson('paste', 8000, from, (j) => j.n === n);
  };
  // The next offer or clip note after index `from` of the client's messages.
  h.nextTransfer = (from, ms = 4000) => h.c.until(
    () => h.c.json.slice(from).find((j) => j.t === 'clip' || (j.t === 'note' && j.kind === 'clip')), ms, 'a clip offer or note');
  h.transfersSince = (from) => h.c.json.slice(from).filter((j) => j.t === 'clip' || (j.t === 'note' && j.kind === 'clip'));
  h.get = async (tok) => {
    const r = await download(h.srv, h.cookie, tok, { headers: { 'Sec-Fetch-Site': 'same-origin' } });
    assert.equal(r.status, 200, r.text);
    return r;
  };
  h.waitRestore = async (ms = 6000) => {
    const end = Date.now() + ms;
    for (;;) {
      const state = await pasteboardState(h.srv);
      if (!state.pendingRestore) return state;
      if (Date.now() > end) assert.fail('the pasteboard was not restored');
      if (mode === 'dry') await advanceClock(h.srv, 3);
      await sleep(100);
    }
  };
  // Waits until the fixture logged `count` more entries of `type` than `before`.
  h.until = async (type, before, what, ms = 5000) => {
    const end = Date.now() + ms;
    for (;;) {
      const all = h.logged(type);
      if (all.length > before) return all[all.length - 1];
      if (Date.now() > end) assert.fail(`timed out waiting for ${what}`);
      await sleep(50);
    }
  };
  // The offer a Copy of `mode` must produce, checked against the fixture's known content and the
  // bytes the tokens download.
  h.checkOffer = async (mode, got) => {
    switch (mode) {
      case 'text':
        assert.equal(got.t, 'clip', JSON.stringify(got));
        assert.deepEqual([got.kind, got.s], ['text', CLIP_TEXT]);
        break;
      case 'image': {
        const known = h.logged('clipImage')[0];
        assert.equal(got.t, 'clip', JSON.stringify(got));
        assert.equal(got.kind, 'image');
        assert.equal(got.size, known.bytes);
        const r = await h.get(got.tok);
        assert.equal(r.headers['content-type'], 'image/png');
        assert.equal(sha256(r.body), known.sha256, 'the PNG the fixture copied, byte for byte');
        break;
      }
      case 'file': {
        assert.equal(got.t, 'clip', JSON.stringify(got));
        assert.equal(got.kind, 'files');
        assert.deepEqual(got.files.map((f) => [f.name, f.size]), [['fixture-clip.txt', CLIP_FILE.length]]);
        assert.equal(got.skipped, 0);
        assert.deepEqual((await h.get(got.files[0].tok)).body, CLIP_FILE);
        break;
      }
      case 'files': {
        assert.equal(got.t, 'clip', JSON.stringify(got));
        assert.equal(got.kind, 'files');
        assert.deepEqual(got.files.map((f) => [f.name, f.size]), [['fixture-clip.txt', CLIP_FILE.length], [SECOND_NAME, 256]]);
        assert.equal(got.skipped, 2, 'the directory and the symbolic link are not offered');
        assert.deepEqual((await h.get(got.files[0].tok)).body, CLIP_FILE);
        const second = await h.get(got.files[1].tok);
        assert.deepEqual(second.body, CLIP_SECOND);
        assert.match(second.headers['content-disposition'], /filename\*=UTF-8''%E6%8A%A5%E5%91%8A%202\.bin$/);
        break;
      }
      case 'concealed':
        assert.deepEqual([got.t, got.kind, got.why], ['note', 'clip', 'clip_concealed']);
        break;
      case 'unreadable':
        assert.deepEqual([got.t, got.kind, got.why], ['note', 'clip', 'clip_unreadable']);
        break;
      default:
        assert.fail(`no expectation for ${mode}`);
    }
  };
  // The general pasteboard was not written while this harness ran (a person copying something at
  // the Mac at the same time would also change it, so a difference is reported, not failed).
  h.generalUnchanged = (t) => {
    const now = generalChangeCount();
    if (h.general === null || now === null) t.diagnostic('general pasteboard change count not readable');
    else if (now !== h.general) t.diagnostic(`general pasteboard change count moved ${h.general} -> ${now} (someone at the Mac?)`);
    else t.diagnostic(`general pasteboard change count unchanged (${now})`);
  };
  return h;
}

describe('transfer, tier 3 part 1: dry input against the fixture', { skip: drySkip, timeout: 120000 }, () => {
  const h = harness('dry');
  before(async () => { if (!drySkip) await h.start(); });
  after(async () => { await h.stop(); });

  test('a pasted file: file URL on the named pasteboard, Cmd+V for the fixture only, then the restore', { timeout: 60000 }, async () => {
    await pasteboardDo(h.srv, 'do=text');
    const original = await pasteboardState(h.srv);
    const body = crypto.randomBytes(100000);
    const name = 'tier3 upload 报告.bin';
    const r = await upload(h.srv, h.cookie, { name, body });
    assert.equal(r.status, 200, r.text);
    await http(h.srv, { method: 'POST', path: '/api/test/posted?clear=1' });

    const answer = await h.paste([r.id]);
    assert.equal(answer.ok, true, JSON.stringify(answer));
    const state = await pasteboardState(h.srv);
    assert.deepEqual(state.files, [{ name, size: body.length, sha256: sha256(body) }]);
    for (const marker of ['org.nspasteboard.TransientType', 'org.nspasteboard.AutoGeneratedType', 'dev.keyhole.transfer']) {
      assert.ok(state.markers.includes(marker), `marker ${marker}`);
    }
    assert.equal(state.pendingRestore, true);

    // What would have been posted: Cmd+V down and up, addressed to the fixture's process, nothing else.
    const posted = JSON.parse((await http(h.srv, { path: '/api/test/posted' })).text).events;
    const keys = posted.filter((e) => e.kind === 'keyDown' || e.kind === 'keyUp');
    // (The key-up carries no Command bit, as for every allowed chord.)
    assert.deepEqual(keys.map((e) => [e.kind, e.vk]), [['keyDown', VK_V], ['keyUp', VK_V]]);
    assert.ok((keys[0].flags & CMD_FLAG) !== 0, 'Command on the key-down');
    for (const e of posted) if (e.pid !== undefined) assert.equal(e.pid, h.fx.pid, `addressed to the fixture: ${JSON.stringify(e)}`);
    assert.ok(posted.every((e) => e.kind !== 'mouseDown' && e.kind !== 'text'), JSON.stringify(posted));

    // The fixture reads the same pasteboard through the file URL.
    const before = h.logged('paste').length;
    await h.fx.cmd('paste');
    const seen = await h.until('paste', before, "the fixture's paste report");
    assert.deepEqual(seen.files, [{ name, size: body.length, sha256: sha256(body) }]);

    const restored = await h.waitRestore();
    assert.equal(restored.text.sha256, original.text.sha256, 'the owner\'s text is back');
    assert.ok(restored.markers.includes('org.nspasteboard.RestoredType'));
  });

  test('a pasted image: PNG and TIFF on the named pasteboard, as the fixture reads it', { timeout: 60000 }, async () => {
    await sleep(RATE_GAP);
    const png = makePng(5, 4, 11);
    const r = await upload(h.srv, h.cookie, { kind: 'image', name: 'image.png', body: png });
    assert.equal(r.status, 200, r.text);
    assert.equal((await h.paste([r.id])).ok, true);
    const state = await pasteboardState(h.srv);
    assert.deepEqual(state.image, { bytes: png.length, sha256: sha256(png), tiff: true });
    const before = h.logged('paste').length;
    await h.fx.cmd('paste');
    const seen = await h.until('paste', before, "the fixture's paste report");
    assert.deepEqual(seen.image, { bytes: png.length, sha256: sha256(png), tiff: true });
    await h.waitRestore();
  });

  for (const mode of ['text', 'image', 'file', 'files', 'concealed', 'unreadable']) {
    test(`a click on the fixture's Copy button, then its copy (${mode}): the offer logic against the real window`, { timeout: 30000 }, async () => {
      await sleep(RATE_GAP);
      await h.fx.cmd(`clip ${mode}`);
      const from = h.c.json.length;
      await h.clickCopyButton();
      // The click is only recorded; the fixture's own "Copy" stands in for its delivery.
      await sleep(150);
      await h.fx.cmd('copy');
      await h.checkOffer(mode, await h.nextTransfer(from));
    });
  }

  test('a Copy that writes nothing is not offered, and the general pasteboard was not written', { timeout: 30000 }, async (t) => {
    await sleep(RATE_GAP);
    await h.fx.cmd('clip none');
    const from = h.c.json.length;
    await h.clickCopyButton();
    await sleep(150);
    await h.fx.cmd('copy');
    await sleep(800);
    assert.deepEqual(h.transfersSince(from), []);
    h.generalUnchanged(t);
  });
});

describe('transfer, tier 3 part 2: real delivery into the fixture', { skip: liveSkip, timeout: 180000 }, () => {
  const h = harness('live');
  before(async () => { if (!liveSkip) await h.start(); });
  after(async () => { await h.stop(); });

  test('an uploaded file arrives through the real Cmd+V with its name, size and SHA-256', { timeout: 60000 }, async () => {
    await pasteboardDo(h.srv, 'do=text');
    const original = await pasteboardState(h.srv);
    const body = crypto.randomBytes(100000);
    const name = 'tier3 upload 报告.bin';
    const r = await upload(h.srv, h.cookie, { name, body });
    assert.equal(r.status, 200, r.text);
    const before = h.logged('paste').length;
    const answer = await h.paste([r.id]);
    assert.equal(answer.ok, true, JSON.stringify(answer));
    const seen = await h.until('paste', before, 'the fixture\'s Paste menu item');
    assert.deepEqual(seen.files, [{ name, size: body.length, sha256: sha256(body) }]);
    assert.ok(seen.markers.includes('dev.keyhole.transfer'), 'Keyhole\'s marker was on the pasteboard');
    const restored = await h.waitRestore();
    assert.equal(restored.text.sha256, original.text.sha256, 'the owner\'s text is back after the delay');
  });

  test('an uploaded image arrives as the uploaded PNG plus a TIFF form', { timeout: 60000 }, async () => {
    await sleep(RATE_GAP);
    const png = makePng(6, 5, 13);
    const r = await upload(h.srv, h.cookie, { kind: 'image', name: 'image.png', body: png });
    assert.equal(r.status, 200, r.text);
    const before = h.logged('paste').length;
    assert.equal((await h.paste([r.id])).ok, true);
    const seen = await h.until('paste', before, 'the fixture\'s Paste menu item');
    assert.deepEqual(seen.image, { bytes: png.length, sha256: sha256(png), tiff: true });
    await h.waitRestore();
  });

  for (const mode of ['text', 'image', 'file', 'files', 'concealed', 'unreadable']) {
    test(`a real click on Copy (${mode}) produces the matching offer`, { timeout: 30000 }, async () => {
      await sleep(RATE_GAP);
      await h.fx.cmd(`clip ${mode}`);
      const writes = h.logged('clipWrite').length;
      const from = h.c.json.length;
      await h.clickCopyButton();
      await h.until('clipWrite', writes, 'the fixture\'s Copy action');
      await h.checkOffer(mode, await h.nextTransfer(from));
    });
  }

  for (const mode of ['text', 'image', 'file', 'files']) {
    test(`a real Cmd+C (--allow-copy, ${mode}) produces the matching offer`, { timeout: 30000 }, async () => {
      await sleep(RATE_GAP);
      await h.fx.cmd(`clip ${mode}`);
      const writes = h.logged('clipWrite').length;
      const from = h.c.json.length;
      h.key(VK_C, 'c', MOD_CMD);
      await h.until('clipWrite', writes, 'the fixture\'s Copy menu item');
      await h.checkOffer(mode, await h.nextTransfer(from));
    });
  }

  test('a paste while the fixture is hidden is refused, and nothing is pasted', { timeout: 60000 }, async (t) => {
    await sleep(RATE_GAP);
    const r = await upload(h.srv, h.cookie, { name: 'hidden.txt', body: 'not for a hidden window' });
    assert.equal(r.status, 200, r.text);
    const before = h.logged('paste').length;
    await h.fx.cmd('hide');
    try {
      await sleep(1500);
      const answer = await h.paste([r.id]);
      assert.equal(answer.ok, false, JSON.stringify(answer));
      assert.ok(['outside_target', 'blocked_window'].includes(answer.why), JSON.stringify(answer));
      await sleep(800);
      assert.equal(h.logged('paste').length, before, 'the fixture pasted nothing');
      assert.equal((await pasteboardState(h.srv)).pendingRestore, false, 'the pasteboard was not taken');
    } finally {
      await h.fx.cmd('unhide');
    }
    h.generalUnchanged(t);
  });
});
