// Wire-format tests for Web/proto.js against byte vectors written by hand from
// docs/design.md section 5. No server and no browser are needed.
//
// The server-facing protocol cases of tier 1b (deadlines, smuggling shapes, Host/Origin
// rules, security headers) need a running `keyhole serve` and are added next to these.
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import {
  HEADER_SIZE, FrameType, FrameFlag, Mods, Limits, CloseCode, PROTOCOL_VERSION, ProtoError,
  decodeFrame, encodeFrame, seqDiff, seqNext, msg, encode, utf8Length, splitText, singleScalarLower,
  parseServerMessage, base64ToBytes, ClockSync, isUploadId, isClipToken,
} from '../Web/proto.js';
import { transferCaps } from '../Web/transfer.js';

const hex = (s) => Uint8Array.from(s.replace(/[^0-9a-f]/gi, '').match(/../g).map((b) => parseInt(b, 16)));

// ---- 5.3 binary video frame ---------------------------------------------------------------

test('header: H.264 keyframe vector', () => {
  // type=01 flags=01 epoch=0x0102 seq=0x01020304 captureTsMs=1234.5 (0x40934A0000000000) geomId=7, payload 3 bytes
  const bytes = hex('01 01 02 01 04 03 02 01 00 00 00 00 00 4a 93 40 07 00 00 00  aa bb cc');
  const f = decodeFrame(bytes);
  assert.equal(f.type, FrameType.H264);
  assert.equal(f.key, true);
  assert.equal(f.refresh, false);
  assert.equal(f.masked, false);
  assert.equal(f.epoch, 0x0102);
  assert.equal(f.seq, 0x01020304);
  assert.equal(f.captureTsMs, 1234.5);
  assert.equal(f.geomId, 7);
  assert.deepEqual([...f.payload], [0xaa, 0xbb, 0xcc]);
});

test('header: JPEG vector with REFRESH|MASKED and maximum integer fields', () => {
  const bytes = hex('02 06 ff ff ff ff ff ff 00 00 00 00 00 00 00 00 ff ff ff ff  ff d8 ff d9');
  const f = decodeFrame(bytes.buffer);
  assert.equal(f.type, FrameType.JPEG);
  assert.equal(f.flags, FrameFlag.REFRESH | FrameFlag.MASKED);
  assert.equal(f.key, false);
  assert.equal(f.refresh, true);
  assert.equal(f.masked, true);
  assert.equal(f.epoch, 65535);
  assert.equal(f.seq, 4294967295);
  assert.equal(f.captureTsMs, 0);
  assert.equal(f.geomId, 4294967295);
  assert.deepEqual([...f.payload], [0xff, 0xd8, 0xff, 0xd9]);
});

test('header: fields are little-endian at the documented offsets', () => {
  const b = new Uint8Array(HEADER_SIZE);
  b[0] = 1;
  b[2] = 0x34; b[3] = 0x12; // epoch
  b[4] = 0x78; b[5] = 0x56; b[6] = 0x34; b[7] = 0x12; // seq
  b[16] = 0xef; b[17] = 0xcd; b[18] = 0xab; b[19] = 0x89; // geomId
  new DataView(b.buffer).setFloat64(8, 98765.4321, true);
  const f = decodeFrame(b);
  assert.equal(f.epoch, 0x1234);
  assert.equal(f.seq, 0x12345678);
  assert.equal(f.geomId, 0x89abcdef);
  assert.equal(f.captureTsMs, 98765.4321);
  assert.equal(f.payload.byteLength, 0);
});

test('header: decodes from a view with a byte offset without copying', () => {
  const frame = hex('01 00 01 00 02 00 00 00 00 00 00 00 00 00 f0 3f 03 00 00 00  09 08');
  const big = new Uint8Array(5 + frame.length);
  big.set(frame, 5);
  const f = decodeFrame(big.subarray(5));
  assert.equal(f.epoch, 1);
  assert.equal(f.seq, 2);
  assert.equal(f.captureTsMs, 1);
  assert.equal(f.geomId, 3);
  assert.equal(f.payload.buffer, big.buffer);
  assert.deepEqual([...f.payload], [9, 8]);
  assert.equal(decodeFrame(new DataView(big.buffer, 5)).seq, 2);
});

test('header: rejects short frames, unknown types and non-finite timestamps', () => {
  assert.throws(() => decodeFrame(new Uint8Array(19)), (e) => e instanceof ProtoError && e.code === 'short_frame');
  assert.throws(() => decodeFrame(hex('00'.repeat(20))), (e) => e.code === 'bad_type');
  assert.throws(() => decodeFrame(hex('03' + '00'.repeat(19))), (e) => e.code === 'bad_type');
  assert.throws(() => decodeFrame(hex('01 00 00 00 00 00 00 00 00 00 00 00 00 00 f8 7f 00 00 00 00')), (e) => e.code === 'bad_ts'); // NaN
  assert.throws(() => decodeFrame('not binary'), (e) => e.code === 'bad_frame');
});

test('header: reserved flag bits are reported and do not change the known flags', () => {
  const f = decodeFrame(hex('02 f9' + '00'.repeat(18)));
  assert.equal(f.flags, FrameFlag.KEY);
  assert.equal(f.reserved, 0xf8);
  assert.equal(f.key, true);
});

test('header: encodeFrame produces the hand-built vectors', () => {
  const a = encodeFrame({ type: 1, flags: 1, epoch: 0x0102, seq: 0x01020304, captureTsMs: 1234.5, geomId: 7, payload: hex('aa bb cc') });
  assert.deepEqual([...a], [...hex('01 01 02 01 04 03 02 01 00 00 00 00 00 4a 93 40 07 00 00 00 aa bb cc')]);
  const b = encodeFrame({ type: 2, flags: 6, epoch: 65535, seq: 4294967295, captureTsMs: 0, geomId: 4294967295, payload: hex('ff d8 ff d9') });
  assert.deepEqual([...b], [...hex('02 06 ff ff ff ff ff ff 00 00 00 00 00 00 00 00 ff ff ff ff ff d8 ff d9')]);
});

test('seq: u32 wrap-around ordering', () => {
  assert.equal(seqDiff(5, 3), 2);
  assert.equal(seqDiff(3, 5), -2);
  assert.equal(seqDiff(0, 0xffffffff), 1);
  assert.equal(seqDiff(0xffffffff, 0), -1);
  assert.equal(seqDiff(2, 0xfffffffe), 4);
  assert.equal(seqNext(0xffffffff), 0);
  assert.equal(seqNext(1), 2);
});

// ---- 5.4 client -> server -----------------------------------------------------------------

test('client messages: exact wire strings', () => {
  assert.equal(PROTOCOL_VERSION, 1);
  assert.equal(encode(msg.hello({ codec: 'h264', role: 'control', dpr: 2, vw: 1280, vh: 720 })),
    '{"t":"hello","v":1,"codec":"h264","role":"control","dpr":2,"vw":1280,"vh":720}');
  assert.equal(encode(msg.hello({ codec: 'jpeg', role: 'view', dpr: 1.25, vw: 1024.4, vh: 767.6 })),
    '{"t":"hello","v":1,"codec":"jpeg","role":"view","dpr":1.25,"vw":1024,"vh":768}');
  assert.equal(encode(msg.set({ paused: true })), '{"t":"set","paused":true}');
  for (const quality of ['host', 'saver', 'detail']) assert.deepEqual(msg.set({ quality }), { t: 'set', quality });
  assert.throws(() => msg.set({ quality: 'custom' }), ProtoError);
  assert.throws(() => msg.set({ quality: 'detail', fps: 60 }), ProtoError);
  assert.equal(encode(msg.set({ codec: 'jpeg' })), '{"t":"set","codec":"jpeg"}');
  assert.equal(encode(msg.set({ vw: 800, vh: 600, dpr: 1 })), '{"t":"set","vw":800,"vh":600,"dpr":1}');
  assert.equal(encode(msg.set({ fps: 30, scale: 0, kbps: 4000, mode: 'takeover' })), '{"t":"set","fps":30,"scale":0,"kbps":4000,"mode":"takeover"}');
  assert.equal(encode(msg.idr()), '{"t":"idr"}');
  assert.equal(encode(msg.ack(42)), '{"t":"ack","seq":42}');
  assert.equal(encode(msg.ack(4294967295)), '{"t":"ack","seq":4294967295}');
  assert.equal(encode(msg.ping(1500.25)), '{"t":"ping","c":1500.25}');
  assert.equal(encode(msg.ua()), '{"t":"ua"}');
  assert.equal(encode(msg.m({ g: 3, x: 0.5, y: 0.25, b: 1, mods: 1 })), '{"t":"m","g":3,"x":0.5,"y":0.25,"b":1,"mods":1}');
  assert.equal(encode(msg.b({ g: 3, x: 0.5, y: 0.25, btn: 0, down: true, n: 2, mods: 0 })),
    '{"t":"b","g":3,"x":0.5,"y":0.25,"btn":0,"down":true,"n":2,"mods":0}');
  assert.equal(encode(msg.b({ g: 9, x: 0, y: 0.999999, btn: 2, down: false, n: 1, mods: 8 })),
    '{"t":"b","g":9,"x":0,"y":0.999999,"btn":2,"down":false,"n":1,"mods":8}');
  assert.equal(encode(msg.w({ g: 1, x: 0.5, y: 0.5, dx: 0, dy: -120, mods: 0 })), '{"t":"w","g":1,"x":0.5,"y":0.5,"dx":0,"dy":-120,"mods":0}');
  assert.equal(encode(msg.k({ vk: 36, down: true, mods: 8, rep: false })), '{"t":"k","vk":36,"down":true,"mods":8,"rep":false}');
  assert.equal(encode(msg.k({ vk: 0, down: true, mods: 8, rep: true, ch: 'a' })), '{"t":"k","vk":0,"down":true,"mods":8,"rep":true,"ch":"a"}');
  assert.equal(encode(msg.text('你好')), '{"t":"text","s":"你好"}');
  assert.equal(encode(msg.act('release')), '{"t":"act","a":"release"}');
  assert.equal(encode(msg.act('restore')), '{"t":"act","a":"restore"}');
  assert.equal(encode(msg.ctl('take')), '{"t":"ctl","a":"take"}');
  assert.equal(encode(msg.ctl('release')), '{"t":"ctl","a":"release"}');
});

// ---- transfer (docs/transfer.md T4.5): the vectors shared with Tests/KeyholeCoreTests -------

const ID_A = 'A'.repeat(22);
const ID_B = 'B'.repeat(22);
const TOK_A = 'A'.repeat(43);
const TOK_B = 'B'.repeat(43);

test('transfer: client paste vectors, exact wire strings', () => {
  assert.equal(encode(msg.paste({ n: 7, ids: [ID_A] })), '{"t":"paste","n":7,"ids":["AAAAAAAAAAAAAAAAAAAAAA"]}');
  assert.equal(encode(msg.paste({ n: 4294967295, ids: [ID_A, ID_B] })),
    '{"t":"paste","n":4294967295,"ids":["AAAAAAAAAAAAAAAAAAAAAA","BBBBBBBBBBBBBBBBBBBBBB"]}');
  // the builder copies the list
  const ids = [ID_A];
  const m = msg.paste({ n: 0, ids });
  ids.push(ID_B);
  assert.deepEqual(m, { t: 'paste', n: 0, ids: [ID_A] });
});

test('transfer: paste range checks (no ids, more than 16, malformed or repeated id, n out of range)', () => {
  const sixteen = Array.from({ length: 16 }, (_, i) => String.fromCharCode(97 + i).repeat(22));
  assert.equal(msg.paste({ n: 1, ids: sixteen }).ids.length, 16);
  assert.equal(Limits.pasteIds, 16);
  for (const bad of [
    { n: 1, ids: [] }, { n: 1 }, { n: 1, ids: ID_A }, { n: 1, ids: [...sixteen, ID_A] }, { n: 1, ids: [ID_A, ID_A] },
    { n: 1, ids: ['A'.repeat(21)] }, { n: 1, ids: ['A'.repeat(23)] }, { n: 1, ids: [`${'A'.repeat(21)}+`] }, { n: 1, ids: [`${'A'.repeat(21)}=`] },
    { n: 1, ids: [`${'A'.repeat(21)}/`] }, { n: 1, ids: [7] }, { n: 1, ids: [null] },
    { n: -1, ids: [ID_A] }, { n: 4294967296, ids: [ID_A] }, { n: 1.5, ids: [ID_A] }, { n: '1', ids: [ID_A] }, { n: NaN, ids: [ID_A] }, { ids: [ID_A] },
  ]) {
    assert.throws(() => msg.paste(bad), ProtoError, JSON.stringify(bad));
  }
  assert.equal(isUploadId('abcdefghijklmnopqrst-_'), true);
  assert.equal(isUploadId(TOK_A), false);
  assert.equal(isClipToken(TOK_A), true);
  assert.equal(isClipToken(`${'A'.repeat(42)}_`), true);
  assert.equal(isClipToken(`${'A'.repeat(42)}.`), false);
  assert.equal(isClipToken(ID_A), false);
  assert.equal(isClipToken(undefined), false);
});

test('transfer: server vectors parse to the documented values', () => {
  assert.deepEqual(parseServerMessage('{"t":"paste","n":7,"ok":true}'), { t: 'paste', n: 7, ok: true });
  assert.deepEqual(parseServerMessage('{"t":"paste","n":7,"ok":false,"why":"bad_upload"}'), { t: 'paste', n: 7, ok: false, why: 'bad_upload' });
  assert.deepEqual(parseServerMessage('{"t":"clip","id":3,"kind":"text","s":"a \\u003cb\\u003e \\u0026 c\\nd"}'),
    { t: 'clip', id: 3, kind: 'text', s: 'a <b> & c\nd' });
  assert.deepEqual(parseServerMessage(`{"t":"clip","id":4,"kind":"image","size":68,"tok":"${TOK_A}"}`),
    { t: 'clip', id: 4, kind: 'image', size: 68, tok: TOK_A });
  assert.deepEqual(
    parseServerMessage(`{"t":"clip","id":5,"kind":"files","files":[{"name":"a b.txt","size":12,"tok":"${TOK_A}"},{"name":"报告.pdf","size":3,"tok":"${TOK_B}"}],"skipped":1}`),
    { t: 'clip', id: 5, kind: 'files', files: [{ name: 'a b.txt', size: 12, tok: TOK_A }, { name: '报告.pdf', size: 3, tok: TOK_B }], skipped: 1 });
  assert.deepEqual(parseServerMessage('{"t":"note","kind":"clip","why":"clip_concealed","n":1}'), { t: 'note', kind: 'clip', why: 'clip_concealed', n: 1 });
  // the literal token of the vector is 43 characters
  assert.equal('AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA', TOK_A);
});

// The block of T4.5 in docs/transfer.md is the artifact both codecs share; the Swift side reads the
// same block (TransferWireTests.testTheVectorsAreTheSpecificationsBlock).
test('transfer: the vectors are the specification\'s block, both ways', () => {
  const spec = readFileSync(new URL('../docs/transfer.md', import.meta.url), 'utf8');
  const block = spec.slice(spec.indexOf('### T4.5 Wire vectors')).split(/\r?\n/).slice(0, 20);
  const client = block.filter((l) => l.startsWith('C->S  ')).map((l) => l.slice(6));
  const server = block.filter((l) => l.startsWith('S->C  ')).map((l) => l.slice(6));
  assert.equal(client.length, 2);
  assert.equal(server.length, 6);
  for (const line of client) {
    const { n, ids } = JSON.parse(line);
    assert.equal(encode(msg.paste({ n, ids })), line, 'the client produces the vector exactly');
  }
  for (const line of server) {
    const parsed = parseServerMessage(line);
    assert.ok(parsed, `the client accepts ${line}`);
    assert.deepEqual(parsed, JSON.parse(line));
  }
});

test('transfer: the hello vector, and a hello without the new members', () => {
  const hello = parseServerMessage('{"t":"hello","v":1,"server":"0.1.0","role":"control","target":{"name":"Fixture","bundle":"dev.keyhole.fixture"},"conn":"loopback",' +
    '"caps":{"input":true,"rightClick":false,"hover":false,"takeover":false,"drag":true,"pointerMods":false,"paste":false,"copy":false,"clipOut":false,"upload":false},"limits":{"maxText":4096,"maxFps":30,"maxKbps":12000,"maxScale":2,"maxTransfer":104857600},"chords":["cmd+a"]}');
  assert.deepEqual(hello.caps, { input: true, rightClick: false, hover: false, takeover: false, drag: true, pointerMods: false, paste: false, copy: false, clipOut: false, upload: false });
  assert.deepEqual(hello.limits, { maxText: 4096, maxFps: 30, maxKbps: 12000, maxScale: 2, maxTransfer: 104857600 });
  assert.deepEqual(transferCaps(hello), { clipOut: false, upload: false, maxTransfer: 104857600 });
  const old = parseServerMessage('{"t":"hello","v":1,"caps":{"input":true},"limits":{"maxText":4096}}');
  assert.deepEqual(transferCaps(old), { clipOut: false, upload: false, maxTransfer: 0 });
});

test('transfer: malformed paste and clip messages are dropped', () => {
  const file = `{"name":"a","size":1,"tok":"${TOK_A}"}`;
  for (const s of [
    '{"t":"paste","n":7}', '{"t":"paste","ok":true}', '{"t":"paste","n":"7","ok":true}', '{"t":"paste","n":7,"ok":1}', '{"t":"paste","n":7,"ok":"true"}',
    '{"t":"clip","kind":"text","s":"x"}', '{"t":"clip","id":"3","kind":"text","s":"x"}',
    '{"t":"clip","id":3,"s":"x"}', '{"t":"clip","id":3,"kind":"html","s":"x"}', '{"t":"clip","id":3,"kind":"toString","s":"x"}',
    '{"t":"clip","id":3,"kind":"text"}', '{"t":"clip","id":3,"kind":"text","s":5}',
    `{"t":"clip","id":4,"kind":"image","tok":"${TOK_A}"}`, `{"t":"clip","id":4,"kind":"image","size":-1,"tok":"${TOK_A}"}`,
    `{"t":"clip","id":4,"kind":"image","size":"68","tok":"${TOK_A}"}`, '{"t":"clip","id":4,"kind":"image","size":68}',
    `{"t":"clip","id":4,"kind":"image","size":68,"tok":"${TOK_A}A"}`, `{"t":"clip","id":4,"kind":"image","size":68,"tok":"${'A'.repeat(42)}/"}`,
    `{"t":"clip","id":4,"kind":"image","size":68,"tok":"../../api/status?${'A'.repeat(26)}"}`,
    '{"t":"clip","id":5,"kind":"files"}', '{"t":"clip","id":5,"kind":"files","files":[]}', '{"t":"clip","id":5,"kind":"files","files":{}}',
    `{"t":"clip","id":5,"kind":"files","files":[${Array(17).fill(file).join(',')}]}`,
    `{"t":"clip","id":5,"kind":"files","files":[${file},null]}`, `{"t":"clip","id":5,"kind":"files","files":[${file},"x"]}`,
    `{"t":"clip","id":5,"kind":"files","files":[{"size":1,"tok":"${TOK_A}"}]}`, `{"t":"clip","id":5,"kind":"files","files":[{"name":1,"size":1,"tok":"${TOK_A}"}]}`,
    `{"t":"clip","id":5,"kind":"files","files":[{"name":"a","size":-1,"tok":"${TOK_A}"}]}`, '{"t":"clip","id":5,"kind":"files","files":[{"name":"a","size":1,"tok":"short"}]}',
  ]) {
    assert.equal(parseServerMessage(s), null, s);
  }
  assert.ok(parseServerMessage(`{"t":"clip","id":5,"kind":"files","files":[${Array(16).fill(file).join(',')}]}`), '16 files, no skipped');
  assert.ok(parseServerMessage('{"t":"clip","id":3,"kind":"text","s":""}'));
  // unknown note kinds and reasons are accepted as before
  assert.ok(parseServerMessage('{"t":"note","kind":"clip","why":"some_future_reason","n":2}'));
});

test('client messages: mods carry only Shift/Control/Option/Command', () => {
  assert.deepEqual([Mods.SHIFT, Mods.CONTROL, Mods.OPTION, Mods.COMMAND], [1, 2, 4, 8]);
  assert.equal(msg.k({ vk: 0, down: true, mods: 0xff }).mods, 15); // bits 16 (CapsLock) and 32 (Fn) never travel
  assert.equal(msg.m({ g: 1, x: 0, y: 0, mods: 16 | 32 | 1 }).mods, 1);
  assert.equal(msg.w({ g: 1, x: 0, y: 0, mods: 48 }).mods, 0);
  assert.equal(msg.b({ g: 1, x: 0, y: 0, btn: 0, down: true, mods: 0x3f }).mods, 15);
});

test('client messages: ranges are enforced', () => {
  // x, y in [0, 1]
  assert.deepEqual(msg.m({ g: 1, x: -0.5, y: 1.5 }), { t: 'm', g: 1, x: 0, y: 1, b: 0, mods: 0 });
  // wheel deltas are integers within +-2000
  assert.deepEqual(msg.w({ g: 1, x: 0, y: 0, dx: 2500.9, dy: -99999 }), { t: 'w', g: 1, x: 0, y: 0, dx: 2000, dy: -2000, mods: 0 });
  assert.equal(Object.is(msg.w({ g: 1, x: 0, y: 0, dx: -0.4, dy: 0 }).dx, 0), true);
  // click count 1..3, btn 0 or 2 only
  assert.equal(msg.b({ g: 1, x: 0, y: 0, btn: 0, down: true, n: 7 }).n, 3);
  assert.equal(msg.b({ g: 1, x: 0, y: 0, btn: 0, down: true, n: 0 }).n, 1);
  assert.throws(() => msg.b({ g: 1, x: 0, y: 0, btn: 1, down: true }), ProtoError);
  // vk 0..127
  assert.throws(() => msg.k({ vk: 128, down: true }), ProtoError);
  assert.throws(() => msg.k({ vk: -1, down: true }), ProtoError);
  assert.throws(() => msg.k({ vk: 1.5, down: true }), ProtoError);
  // ch: one lower-case Unicode scalar
  assert.throws(() => msg.k({ vk: 0, down: true, ch: 'A' }), ProtoError);
  assert.throws(() => msg.k({ vk: 0, down: true, ch: 'ab' }), ProtoError);
  assert.equal(msg.k({ vk: 0, down: true, ch: '😀' }).ch, '😀');
  // NaN and infinities never reach the wire
  assert.throws(() => msg.m({ g: 1, x: NaN, y: 0 }), ProtoError);
  assert.throws(() => msg.w({ g: 1, x: 0, y: 0, dx: Infinity }), ProtoError);
  assert.throws(() => msg.ping(NaN), ProtoError);
  assert.throws(() => msg.ack(-1), ProtoError);
  assert.throws(() => msg.ack(4294967296), ProtoError);
  assert.throws(() => msg.ack(1.5), ProtoError);
  // set: controller values clamped to the protocol ranges
  assert.equal(msg.set({ fps: 1 }).fps, Limits.fpsMin);
  assert.equal(msg.set({ fps: 500 }).fps, Limits.fpsMax);
  assert.equal(msg.set({ kbps: 1 }).kbps, 200);
  assert.equal(msg.set({ kbps: 1e9 }).kbps, 20000);
  assert.throws(() => msg.set({ scale: 3 }), ProtoError);
  assert.throws(() => msg.set({ mode: 'hid' }), ProtoError);
  assert.throws(() => msg.set({ codec: 'vp9' }), ProtoError);
  assert.throws(() => msg.hello({ codec: 'h264', role: 'admin', dpr: 1, vw: 1, vh: 1 }), ProtoError);
  assert.throws(() => msg.act('quit'), ProtoError);
  assert.throws(() => msg.ctl('steal'), ProtoError);
});

test('text: 1..4096 UTF-16 units, split without cutting surrogate pairs, 16 KiB message cap', () => {
  assert.throws(() => msg.text(''), ProtoError);
  assert.equal(msg.text('x'.repeat(4096)).s.length, 4096);
  assert.throws(() => msg.text('x'.repeat(4097)), ProtoError);

  assert.deepEqual(splitText('abcdef', 4), ['abcd', 'ef']);
  assert.deepEqual(splitText('', 4), []);
  const s = 'ab😀cd'; // the pair sits at units 2..3
  assert.deepEqual(splitText(s, 3), ['ab', '😀c', 'd']);
  for (const piece of splitText('😀'.repeat(50) + 'x', 7)) {
    assert.ok(piece.length <= 7);
    assert.equal(/[\ud800-\udbff]$/.test(piece), false);
    assert.equal(/^[\udc00-\udfff]/.test(piece), false);
  }
  assert.equal(splitText('😀'.repeat(50) + 'x', 7).join(''), '😀'.repeat(50) + 'x');

  assert.equal(utf8Length('aé你😀'), 1 + 2 + 3 + 4);
  // 4096 CJK characters are 12288 UTF-8 bytes plus framing: still below 16384
  assert.ok(utf8Length(encode(msg.text('你'.repeat(4096)))) < Limits.maxClientMessage);
  // 4096 quotes escape to 8192 bytes: fine. 4096 control characters escape to \u00XX (24576 bytes): refused.
  assert.ok(encode(msg.text('"'.repeat(4096))).length < Limits.maxClientMessage);
  assert.throws(() => encode(msg.text('\u0001'.repeat(4096))), (e) => e.code === 'too_long');
});

test('singleScalarLower: what may travel as ch', () => {
  assert.equal(singleScalarLower('a'), 'a');
  assert.equal(singleScalarLower('A'), 'a');
  assert.equal(singleScalarLower('É'), 'é');
  assert.equal(singleScalarLower('+'), '+');
  assert.equal(singleScalarLower(' '), ' ');
  assert.equal(singleScalarLower('😀'), '😀');
  assert.equal(singleScalarLower('Enter'), undefined);
  assert.equal(singleScalarLower('F1'), undefined);
  assert.equal(singleScalarLower(''), undefined);
  assert.equal(singleScalarLower('\u0008'), undefined);
  assert.equal(singleScalarLower('\ud83d'), undefined); // lone surrogate
  assert.equal(singleScalarLower('İ'), undefined); // lower case is two scalars
  assert.equal(singleScalarLower(undefined), undefined);
});

// ---- 5.5 server -> client -----------------------------------------------------------------

test('server messages: every type of 5.5 parses', () => {
  const samples = [
    '{"t":"hello","v":1,"server":"0.1.0","role":"control","target":{"name":"Fixture","bundle":"dev.keyhole.fixture"},"conn":"loopback","caps":{"input":true,"rightClick":false,"hover":false,"takeover":false,"drag":true,"pointerMods":false,"paste":false,"copy":false,"clipOut":false,"upload":false},"limits":{"maxText":4096,"maxFps":30,"maxKbps":12000,"maxScale":2,"maxTransfer":104857600},"chords":["cmd+a"]}',
    '{"t":"config","epoch":1,"codec":"avc1.640028","w":1280,"h":720,"desc":"AWQAKP/hAAA="}',
    '{"t":"config","epoch":2,"codec":"jpeg","w":640,"h":480}',
    '{"t":"geom","g":1,"w":640,"h":400,"k":2,"ox":0,"oy":0}',
    '{"t":"geom","g":2,"w":648,"h":408,"k":1.5,"ox":-8,"oy":-8}',
    '{"t":"state","target":"visible","session":"ok","perm":{"capture":true,"input":false},"capture":"running","input":"view_only","mode":"background","controller":false,"viewers":1}',
    '{"t":"pong","c":12.5,"s":99999.75}',
    '{"t":"note","kind":"key","why":"policy_chord","n":1}',
    '{"t":"note","kind":"control","why":"control_taken","n":1,"by":"s3"}',
    '{"t":"bye","why":"expired"}',
    '{"t":"err","code":"bad_msg","msg":"range"}',
    '{"t":"paste","n":7,"ok":true}',
    '{"t":"clip","id":3,"kind":"text","s":"x"}',
    '{"t":"note","kind":"clip","why":"clip_concealed","n":1}',
  ];
  for (const s of samples) {
    const m = parseServerMessage(s);
    assert.ok(m, s);
    assert.equal(m.t, JSON.parse(s).t);
  }
  assert.equal(parseServerMessage(samples[0]).caps.input, true);
  assert.equal(parseServerMessage(samples[4]).ox, -8);
});

test('server messages: malformed input is rejected, unknown fields are kept', () => {
  for (const s of [
    '', 'null', '[]', '42', '"hello"', '{', '{"t":5}', '{"t":"nope"}', '{"t":"constructor"}', '{"t":"__proto__"}',
    '{"t":"config","epoch":1,"codec":"avc1.640028","w":1280,"h":720}', // H.264 needs desc
    '{"t":"config","epoch":1,"codec":"vp09.00.10.08","w":1280,"h":720,"desc":"AA=="}',
    '{"t":"config","epoch":70000,"codec":"jpeg","w":1,"h":1}',
    '{"t":"config","epoch":1,"codec":"jpeg","w":0,"h":480}',
    '{"t":"geom","g":1,"w":640,"h":400,"k":0,"ox":0,"oy":0}',
    '{"t":"geom","g":1,"w":"640","h":400,"k":1,"ox":0,"oy":0}',
    '{"t":"pong","c":"1","s":2}',
    '{"t":"note","kind":"key"}',
    '{"t":"bye"}',
  ]) {
    assert.equal(parseServerMessage(s), null, s);
  }
  assert.equal(parseServerMessage('{"t":"pong","c":1,"s":2,"future":true}').future, true);
});

test('base64ToBytes decodes an avcC description', () => {
  assert.deepEqual([...base64ToBytes('AWQAKP/h')], [0x01, 0x64, 0x00, 0x28, 0xff, 0xe1]);
});

test('close codes of 5.2', () => {
  assert.deepEqual([CloseCode.SESSION_ENDED, CloseCode.SHUTDOWN, CloseCode.VERSION_UNSUPPORTED], [4001, 4003, 4004]);
});

// ---- clock sync ---------------------------------------------------------------------------

test('clock sync: offset from the minimum round trip among recent pongs', () => {
  const c = new ClockSync(4);
  assert.equal(c.serverNow(100), null);
  // sent at 1000, server stamped 51010 at the midpoint, answer back at 1020 -> rtt 20, offset 50000
  assert.equal(c.sample(1020, 1000, 51010), true);
  assert.equal(c.rtt, 20);
  assert.equal(c.offset, 50000);
  assert.equal(c.serverNow(2000), 52000);
  // a slow, asymmetric pong does not move the estimate
  c.sample(3400, 3000, 53390);
  assert.equal(c.rtt, 400);
  assert.equal(c.offset, 50000);
  // a faster one replaces it
  c.sample(5004, 5000, 55003);
  assert.equal(c.offset, 50001);
  // old samples age out, so drift is followed
  for (let i = 0; i < 4; i++) c.sample(7000 + i * 100 + 30, 7000 + i * 100, 57000 + i * 100 + 15 + 7);
  assert.equal(c.offset, 50007);
  // impossible samples are ignored
  assert.equal(c.sample(100, 200, 5), false);
  assert.equal(c.sample(NaN, 1, 1), false);
  c.reset();
  assert.equal(c.offset, null);
});

// The same vector is checked against KeyCharacterRules.isAcceptable in
// Tests/KeyholeCoreTests/ReviewFixTests.swift (testKeyCharacterVectorSharedWithTheWebClient):
// a `k.ch` the page offers must be one the server accepts.
test('k.ch: the page and the server agree on which characters a key may carry', async () => {
  const { isKeyCharacter, singleScalarLower } = await import('../Web/proto.js');
  const accepted = [0x20, 0x61, 0x7e, 0xa0, 0xe9, 0x3b1, 0x2027, 0x202a, 0xf6ff, 0xf900, 0xfdcf, 0xfdf0, 0xfff8, 0xfffc, 0x10000, 0x1f600, 0x10fffd];
  const refused = [0x00, 0x09, 0x1f, 0x7f, 0x9f, 0x2028, 0x2029, 0xd800, 0xdfff, 0xf700, 0xf8ff, 0xfdd0, 0xfdef, 0xfff9, 0xfffb, 0xfffd, 0xfffe, 0xffff, 0x1fffe, 0x1ffff, 0x10fffe, 0x10ffff];
  for (const cp of accepted) assert.equal(isKeyCharacter(cp), true, `U+${cp.toString(16)}`);
  for (const cp of refused) assert.equal(isKeyCharacter(cp), false, `U+${cp.toString(16)}`);
  assert.equal(singleScalarLower('A'), 'a');
  assert.equal(singleScalarLower('\u{f8ff}'), undefined);
  assert.equal(singleScalarLower('\u2028'), undefined);
});
