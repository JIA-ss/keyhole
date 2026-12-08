// Tier 2 (docs/design.md section 16): the real capture path against the repository's own
// KeyholeFixture application, watched by a Node WebSocket client. Opt-in, because it needs the
// Screen Recording permission and puts the fixture's windows on the screen:
//
//   scripts/test-capture.sh        (or: swift build && KEYHOLE_CAPTURE=1 node --test e2e/stream.test.mjs)
//
// What is captured: only the fixture (`--target pid:<fixture pid>`); the stream is filtered to that
// process, so no pixel of any other application is received, decoded or saved. The server listens
// on 127.0.0.1, records input in memory (`--test-hooks`) and posts no event anywhere; the tests
// send no input at all. Evidence (elementary streams, pictures, measurements) goes to
// e2e/artifacts/, which is git-ignored.
//
// KEYHOLE_FIXTURE_ORIGIN="x,y" moves the fixture (global top-left points, default 560,120); the
// tests need 240 pt of free display to its left, 760 pt to its right and 640 pt below its top.
import test, { before, after } from 'node:test';
import assert from 'node:assert/strict';
import { mkdirSync, writeFileSync } from 'node:fs';
import path from 'node:path';
import { findBinary, startServer, signIn, http, repoRoot, freePort, copyBinary } from './lib/server.mjs';
import { startFixture, findFixture } from './lib/fixture.mjs';
import { startProxy } from './lib/proxy.mjs';
import * as cap from './lib/capture.mjs';
import { hasIdr, looksLikeAnnexB, jpegInfo, jpegComplete, parseAvcC } from './lib/decode.mjs';

const enabled = process.env.KEYHOLE_CAPTURE === '1';
const skip = !enabled ? 'set KEYHOLE_CAPTURE=1 to run the capture tests (scripts/test-capture.sh)'
  : !findBinary() || !findFixture() ? 'binaries not found: run "swift build" first'
  : !cap.findTool('ffmpeg') || !cap.findTool('ffprobe') ? 'ffmpeg and ffprobe are needed to check decoded pixels' : false;
const opts = { skip, timeout: 90000 };
const { sleep, Flags, FrameType } = cap;

const [X0, Y0] = (process.env.KEYHOLE_FIXTURE_ORIGIN || '560,120').split(',').map(Number);
const FRAME = [X0, Y0, 640, 480];
const BACKGROUND = [30, 30, 30]; // CaptureEngine.stageBackground
const TOLERANCE = 14;
const artifacts = path.join(repoRoot, 'e2e', 'artifacts');
const artifact = (name) => path.join(artifacts, name);
const measurements = {};

let fx;
let srv;
let cookie;
before(async () => {
  if (skip) return;
  mkdirSync(artifacts, { recursive: true });
  fx = await startFixture({ frame: FRAME, lifetime: 900, log: artifact('fixture-events.jsonl') });
  srv = await startServer({ testPattern: false, target: `pid:${fx.pid}`, args: ['--max-clients', '8', '--log-level', 'debug'] });
  cookie = (await signIn(srv)).cookie;
});
after(async () => {
  if (Object.keys(measurements).length) writeFileSync(artifact('measurements-stream.json'), `${JSON.stringify(measurements, null, 2)}\n`);
  if (srv) await srv.stop();
  if (fx) await fx.stop();
});

async function stats(server = srv) {
  const all = JSON.parse((await http(server, { path: '/api/test/stats' })).text);
  return { ...all.source, clients: all.clients };
}

// Waits until the server's stage is exactly `rect` ([x, y, w, h], points).
async function stageIs(rect, ms = 5000, server = srv) {
  const end = Date.now() + ms;
  let last = null;
  for (;;) {
    last = (await stats(server)).stage;
    if (last && rect.every((v, i) => Math.abs(v - last[i]) < 0.01)) return;
    if (Date.now() > end) assert.fail(`stage is ${JSON.stringify(last)}, expected ${JSON.stringify(rect)}`);
    await sleep(100);
  }
}

// The fixture as every test expects to find it: one still 640 x 480 window.
async function reset(fixture = fx, server = srv) {
  for (const c of ['anim off', 'heavy off', 'detail off', 'popup off', 'second off', 'overlay off', `frame ${FRAME.join(' ')}`, 'patch 255 255 255', 'orderfront']) {
    await fixture.cmd(c);
  }
  await stageIs(FRAME, 6000, server);
  // The clients of the test before are gone and the capture they kept running has stopped:
  // otherwise the next client would join a stream that is about to be torn down.
  const end = Date.now() + 5000;
  for (;;) {
    const s = await stats(server);
    if (s.clients === 0 && s.capture !== 'running' && s.capture !== 'starting') break;
    if (Date.now() > end) assert.fail(`the server still has ${s.clients} client(s), capture ${s.capture}`);
    await sleep(50);
  }
}

async function open(hello = {}, options = {}, server = srv, session = cookie) {
  const c = await cap.StreamClient.open(server, session, hello, options);
  try {
    await c.waitFrame(() => true, 8000, 0, 'the first frame');
  } catch (error) {
    c.close();
    throw new Error(`${error.message}; states ${JSON.stringify(c.states)}${serverLog(30, server)}`);
  }
  return c;
}

// Decodes one received frame: { width, height, rgb, geom }. An H.264 frame is decoded together
// with everything since its keyframe; the elementary stream is kept as `name`.h264.
async function pictureOf(c, frame, name) {
  const config = c.configOf(frame);
  const geom = c.geomOf(frame);
  assert.ok(config && geom, 'config and geom of the frame were sent');
  if (frame.type === FrameType.JPEG) {
    if (name) writeFileSync(artifact(`${name}.jpg`), frame.payload);
    return { ...(await cap.decodeJpeg(frame.payload, config.w, config.h)), geom };
  }
  const i = c.frames.indexOf(frame);
  let j = i;
  while (j > 0 && !c.frames[j].key) j--;
  assert.ok(c.frames[j].key, 'a keyframe precedes the frame');
  const file = artifact(`${name || 'scratch'}.h264`);
  writeFileSync(file, cap.toAnnexB(c, c.frames.slice(j, i + 1)));
  const [picture] = await cap.decodeFrames(file, [i - j], config.w, config.h);
  return { ...picture, geom, file };
}

// The newest frame once the stream went quiet.
async function settledFrame(c, quietMs = 500) {
  await c.quiet(quietMs);
  return c.frames[c.frames.length - 1];
}

function stageOrigin(c, geom, base = FRAME) {
  // `ox`, `oy` are relative to the first stage of the connection, which every test opens on FRAME.
  return [base[0] + geom.ox, base[1] + geom.oy];
}

// Asserts that the named regions of a fixture window show their colours in the picture.
function expectRegions(picture, origin, state, { names = null, tolerance = TOLERANCE, what = '' } = {}) {
  const sx = picture.width / picture.geom.w, sy = picture.height / picture.geom.h;
  const all = cap.regionsInFrame(state.regions, state.frame, origin, sx, sy);
  const seen = {};
  for (const [name, region] of Object.entries(all)) {
    if (names && !names.includes(name)) continue;
    const got = cap.regionStats(picture, region.rect).mean;
    seen[name] = got;
    assert.ok(cap.near(got, region.rgb, tolerance), `${what} ${name}: got rgb(${got}), expected about rgb(${region.rgb})`);
  }
  return seen;
}

// A rectangle in global points -> pixels of the picture.
function toPixels(picture, origin, rect, inset = 4) {
  const sx = picture.width / picture.geom.w, sy = picture.height / picture.geom.h;
  return [(rect[0] - origin[0] + inset) * sx, (rect[1] - origin[1] + inset) * sy, (rect[2] - 2 * inset) * sx, (rect[3] - 2 * inset) * sy];
}

function expectColour(picture, origin, rect, rgb, what, tolerance = TOLERANCE) {
  const got = cap.regionStats(picture, toPixels(picture, origin, rect)).mean;
  assert.ok(cap.near(got, rgb, tolerance), `${what}: got rgb(${got}), expected about rgb(${rgb})`);
  return got;
}

// A compact trace of what a client received, for assertion messages.
function trace(c) {
  const t0 = c.frames.length ? c.frames[0].at : 0;
  return c.frames.map((f) => `${f.key ? 'K' : ''}${f.refresh ? 'R' : ''}${f.masked ? 'M' : ''}${!f.flags ? '.' : ''}@${Math.round(f.at - t0)}/e${f.epoch}/g${f.geomId}`).join(' ');
}

function keyframes(c) {
  return c.frames.filter((f) => f.key).length;
}

// The end of the server's debug log, for assertion messages.
function serverLog(lines = 25, server = srv) {
  return `\n${server.stderr().split('\n').filter((l) => l && !/listening on|password/.test(l)).slice(-lines).join('\n')}`;
}

const QUADRANTS = ['red', 'green', 'blue', 'yellow', 'markerTopLeft', 'markerTopRight', 'markerBottomLeft', 'markerBottomRight', 'strip', 'patch'];

test('H.264: AVCC with avcC, decodes at the stage size, and the decoded pixels are the fixture', opts, async () => {
  await reset();
  const c = await open({ codec: 'h264' });
  try {
    // Ordering and shape of the stream (design 5.4, 7.1).
    const firstFrameAt = c.json.findIndex((j) => j.at > c.frames[0].at);
    const before = c.json.slice(0, firstFrameAt < 0 ? undefined : firstFrameAt).map((j) => j.t);
    assert.ok(before.includes('config') && before.includes('geom'), `config and geom precede the first frame: ${before}`);
    const first = c.frames[0];
    assert.equal(first.type, FrameType.H264);
    assert.ok(first.key, 'the first frame is a keyframe');
    const config = c.configOf(first);
    assert.match(config.codec, /^avc1\.64[0-9a-f]{4}$/, 'High profile codec string');
    const avcc = parseAvcC(config.description);
    assert.equal(avcc.lengthSize, 4);
    assert.equal(avcc.codec, config.codec, 'the codec string is the one in avcC');
    assert.ok(!looksLikeAnnexB(first.payload), 'AVCC, not Annex B');
    assert.ok(hasIdr(first.payload), 'the keyframe carries an IDR slice');
    const geom = c.geomOf(first);
    assert.deepEqual([geom.w, geom.h], [640, 480]);
    assert.deepEqual([config.w, config.h], [640 * geom.k, 480 * geom.k], 'output = stage x k');

    // Content follows the fixture: a new patch colour arrives without a new keyframe.
    const state = await fx.cmd('patch 10 200 90');
    const from = c.frames.length;
    await c.waitFrame(() => true, 4000, from, 'a frame after the patch changed');
    const last = await settledFrame(c, 1500);
    assert.equal(keyframes(c), 1, `no keyframe besides the first: ${trace(c)}`);
    for (let i = 1; i < c.frames.length; i++) {
      assert.equal(c.frames[i].seq, c.frames[i - 1].seq + 1, 'seq increases by one');
      assert.ok(c.frames[i].captureTsMs >= c.frames[i - 1].captureTsMs, 'capture time never goes back');
    }

    const picture = await pictureOf(c, last, 'stream-h264');
    const info = await cap.probe(picture.file, { countFrames: true });
    assert.equal(info.codec_name, 'h264');
    assert.equal(info.profile, 'High');
    assert.deepEqual([info.width, info.height], [config.w, config.h], 'ffprobe: coded size');
    assert.equal(Number(info.nb_read_frames), c.frames.length, 'every frame decodes');
    assert.equal(info.has_b_frames, 0, 'no frame reordering');
    assert.equal(info.color_space, 'bt709', 'the colour matrix is signalled');
    assert.equal(info.stderr, '', 'ffprobe has nothing to complain about');
    const seen = expectRegions(picture, stageOrigin(c, picture.geom), state, { names: QUADRANTS, what: 'h264' });
    await cap.writePng(picture, artifact('stream-h264.png'));
    measurements.h264Pixels = { size: [config.w, config.h], k: geom.k, codec: config.codec, pixFmt: info.pix_fmt, range: info.color_range, seen };
  } finally {
    c.close();
  }
});

test('JPEG mode: complete baseline pictures of the stage, and the decoded pixels are the fixture', opts, async () => {
  await reset();
  const c = await open({ codec: 'jpeg' });
  try {
    const first = c.frames[0];
    assert.equal(first.type, FrameType.JPEG);
    assert.ok(first.key, 'every JPEG frame is a keyframe');
    const config = c.configOf(first);
    assert.equal(config.codec, 'jpeg');
    const geom = c.geomOf(first);
    assert.deepEqual([geom.w, geom.h], [640, 480]);
    const state = await fx.cmd('patch 200 40 160');
    await c.waitFrame(() => true, 4000, c.frames.length, 'a frame after the patch changed');
    const last = await settledFrame(c);
    assert.ok(jpegComplete(last.payload), 'SOI ... EOI');
    const info = jpegInfo(last.payload);
    assert.deepEqual([info.width, info.height], [config.w, config.h]);
    assert.equal(info.components, 3);
    const picture = await pictureOf(c, last, 'stream-jpeg');
    const seen = expectRegions(picture, stageOrigin(c, picture.geom), state, { names: QUADRANTS, what: 'jpeg' });
    await cap.writePng(picture, artifact('stream-jpeg.png'));
    measurements.jpegPixels = { size: [config.w, config.h], bytes: last.payload.length, seen };
  } finally {
    c.close();
  }
});

test('JPEG clients with a size cap get a smaller picture of the same content', opts, async () => {
  await reset();
  const c = await open({ codec: 'jpeg', dpr: 1, vw: 320, vh: 240 }, {}, srv, cookie);
  try {
    const last = await settledFrame(c);
    const config = c.configOf(last);
    const picture = await pictureOf(c, last, null);
    assert.ok(Math.max(config.w, config.h) <= 1920, 'never above --jpeg-max-edge');
    expectRegions(picture, stageOrigin(c, picture.geom), fx.state, { names: ['red', 'green', 'blue', 'yellow'], what: 'jpeg' });
  } finally {
    c.close();
  }
});

test('geometry follows a window move and a resize; the empty stage area is the stage background', opts, async () => {
  await reset();
  const c = await open({ codec: 'h264' });
  try {
    const g1 = c.geomOf(c.frames[0]);
    const epoch1 = c.frames[0].epoch;

    // Move: same size, so the stage translates. New geom, same config, no keyframe.
    let from = c.json.length;
    let state = await fx.cmd(`move ${X0 - 60} ${Y0 + 40}`);
    assert.deepEqual(state.frame, [X0 - 60, Y0 + 40, 640, 480]);
    const moved = await c.waitJson('geom', 4000, from, (g) => g.ox === -60 && g.oy === 40);
    assert.deepEqual([moved.w, moved.h, moved.k], [g1.w, g1.h, g1.k], 'a move keeps the stage size');
    assert.ok(moved.g > g1.g, 'a new geometry id');
    let frame = await c.waitFrame((f) => f.geomId === moved.g, 4000, 0, 'a frame of the moved stage');
    frame = await settledFrame(c);
    assert.equal(frame.geomId, moved.g);
    assert.equal(frame.epoch, epoch1, 'a move does not restart the encoder');
    assert.equal(keyframes(c), 1, `a move needs no keyframe: ${trace(c)}`);
    let picture = await pictureOf(c, frame, 'stream-moved');
    expectRegions(picture, stageOrigin(c, picture.geom), state, { names: QUADRANTS, what: 'moved' });

    // Shrink: the stage keeps its size for a second (design 6.3), so the area the window left is
    // empty stage: it must show the stage background and nothing of what is behind (register item 11).
    from = c.frames.length;
    state = await fx.cmd('resize 480 400');
    assert.deepEqual(state.frame.slice(2), [480, 400]);
    await c.waitFrame((f) => f.geomId > moved.g && c.geomOf(f).w === 640, 3000, from, 'a frame of the old stage with the smaller window');
    // The first such frame may still show the window at its old size (the window list is newer
    // than the picture by up to a frame); the last one before the stage shrinks does not.
    const small = await c.waitJson('geom', 5000, 0, (g) => g.w === 480 && g.h === 400);
    const early = c.frames.filter((f) => f.geomId > moved.g && f.geomId < small.g && c.geomOf(f).w === 640).pop();
    picture = await pictureOf(c, early, 'stream-empty-area');
    const origin = stageOrigin(c, picture.geom);
    expectRegions(picture, origin, state, { names: ['red', 'green', 'blue', 'yellow', 'markerTopLeft', 'markerBottomRight'], what: 'shrunk window' });
    const right = expectColour(picture, origin, [state.frame[0] + 480, state.frame[1], 160, 480], BACKGROUND, 'empty area right of the window', 8);
    const below = expectColour(picture, origin, [state.frame[0], state.frame[1] + 400, 640, 80], BACKGROUND, 'empty area below the window', 8);
    await cap.writePng(picture, artifact('stream-empty-area.png'));
    measurements.emptyStageArea = { expected: BACKGROUND, right, below };

    // After the shrink delay: new stage size, new config epoch, keyframe first.
    frame = await c.waitFrame((f) => f.geomId === small.g, 4000, 0, 'a frame of the smaller stage');
    assert.ok(frame.key, 'a new picture size starts with a keyframe');
    assert.ok(frame.epoch > epoch1, 'and a new config epoch');
    assert.deepEqual([c.configOf(frame).w, c.configOf(frame).h], [480 * small.k, 400 * small.k]);
    frame = await settledFrame(c);
    picture = await pictureOf(c, frame, 'stream-resized');
    const info = await cap.probe(picture.file);
    assert.deepEqual([info.width, info.height], [480 * small.k, 400 * small.k], 'ffprobe: the new coded size');
    expectRegions(picture, stageOrigin(c, picture.geom), state, { names: QUADRANTS, what: 'resized' });

    // Grow: at once.
    const grewAt = performance.now();
    state = await fx.cmd('resize 720 520');
    const big = await c.waitJson('geom', 3000, 0, (g) => g.w === 720 && g.h === 520);
    assert.ok(big.at - grewAt < 900, `the stage grows without the shrink delay (${Math.round(big.at - grewAt)} ms)`);
    await c.waitFrame((f) => f.geomId === big.g, 4000, 0, 'a frame of the larger stage');
    frame = await settledFrame(c);
    picture = await pictureOf(c, frame, 'stream-grown');
    expectRegions(picture, stageOrigin(c, picture.geom), state, { names: QUADRANTS, what: 'grown' });
    measurements.geometry = { moved: [moved.ox, moved.oy], shrunk: [small.w, small.h], grown: [big.w, big.h], growMs: Math.round(big.at - grewAt) };
  } finally {
    c.close();
  }
});

test('a second window: the stage is the union, and the gap between the windows is background', opts, async () => {
  await reset();
  const c = await open({ codec: 'h264' });
  try {
    const second = [X0 - 240, Y0 + 520, 200, 120];
    const state = await fx.cmd(`second on ${second.join(' ')}`);
    assert.deepEqual(state.second.frame, second);
    const union = await c.waitJson('geom', 4000, 0, (g) => g.w === 880 && g.h === 640);
    assert.deepEqual([union.ox, union.oy], [-240, 0], 'the stage origin moved to the union');
    await c.waitFrame((f) => f.geomId === union.g, 4000, 0, 'a frame of the union');
    const frame = await settledFrame(c);
    const picture = await pictureOf(c, frame, 'stream-two-windows');
    const origin = stageOrigin(c, picture.geom);
    assert.deepEqual(origin, [X0 - 240, Y0]);
    expectRegions(picture, origin, state, { names: QUADRANTS, what: 'main window' });
    expectColour(picture, origin, second, [128, 0, 255], 'second window');
    expectColour(picture, origin, [X0 - 240, Y0, 240, 480], BACKGROUND, 'gap left of the main window', 8);
    expectColour(picture, origin, [X0, Y0 + 520, 640, 120], BACKGROUND, 'gap right of the second window', 8);
    await cap.writePng(picture, artifact('stream-two-windows.png'));

    // Gone again: the stage shrinks back after the delay.
    await fx.cmd('second off');
    const back = await c.waitJson('geom', 5000, 0, (g) => g.g > union.g && g.w === 640 && g.h === 480);
    assert.deepEqual([back.ox, back.oy], [0, 0]);
  } finally {
    c.close();
  }
});

test('a popup inside the main window gives a new geomId; one that sticks out grows the stage', opts, async () => {
  await reset();
  const c = await open({ codec: 'h264' });
  try {
    const g1 = c.geomOf(c.frames[0]);
    let state = await fx.cmd('popup inside');
    const inside = await c.waitJson('geom', 4000, 0, (g) => g.g > g1.g);
    assert.deepEqual([inside.w, inside.h, inside.ox, inside.oy], [640, 480, 0, 0], 'the stage itself did not change');
    await c.waitFrame((f) => f.geomId === inside.g, 4000, 0, 'a frame with the popup');
    let frame = await settledFrame(c);
    assert.equal(keyframes(c), 1, `no keyframe for a popup inside the stage: ${trace(c)}${serverLog()}`);
    let picture = await pictureOf(c, frame, 'stream-popup-inside');
    let origin = stageOrigin(c, picture.geom);
    expectColour(picture, origin, state.popup.frame, [255, 128, 0], 'popup');
    expectRegions(picture, origin, state, { names: ['green', 'blue', 'yellow', 'markerTopLeft'], what: 'around the popup' });

    state = await fx.cmd('popup outside');
    const outside = await c.waitJson('geom', 4000, 0, (g) => g.w > 640 && g.h > 480);
    assert.deepEqual([outside.w, outside.h], [744, 544], 'union of window and popup, sizes rounded up to 8 pt');
    await c.waitFrame((f) => f.geomId === outside.g, 4000, 0, 'a frame of the grown stage');
    frame = await settledFrame(c);
    picture = await pictureOf(c, frame, 'stream-popup-outside');
    origin = stageOrigin(c, picture.geom);
    expectColour(picture, origin, state.popup.frame, [255, 128, 0], 'popup outside');
    expectRegions(picture, origin, state, { names: ['red', 'green', 'blue', 'markerTopLeft'], what: 'beside the popup' });
    await cap.writePng(picture, artifact('stream-popup-outside.png'));
    await fx.cmd('popup off');
  } finally {
    c.close();
  }
});

test('a window fully covered by another application is still captured, without the other application', opts, async () => {
  await reset();
  // A second process, not part of the target: a window above the fixture that covers all of it.
  const colour = [90, 30, 160];
  const occluder = await startFixture({ role: 'occluder', frame: [X0 - 20, Y0 - 20, 680, 520], color: colour, floating: true, lifetime: 120 });
  try {
    await sleep(400);
    for (const codec of ['h264', 'jpeg']) {
      const c = await open({ codec });
      try {
        // The picture a client gets when it joins, and a change made while covered.
        let frame = await settledFrame(c);
        let picture = await pictureOf(c, frame, `stream-occluded-${codec}`);
        expectRegions(picture, stageOrigin(c, picture.geom), fx.state, { names: QUADRANTS, what: `${codec} covered` });
        assert.equal(cap.countColour(picture, colour, 40), 0, 'no pixel of the covering window');
        const state = await fx.cmd(codec === 'h264' ? 'patch 0 90 200' : 'patch 220 220 20');
        await c.waitFrame(() => true, 4000, c.frames.length, 'a frame after the covered window changed');
        frame = await settledFrame(c);
        picture = await pictureOf(c, frame, `stream-occluded-${codec}`);
        expectRegions(picture, stageOrigin(c, picture.geom), state, { names: QUADRANTS, what: `${codec} covered, changed` });
        assert.equal(cap.countColour(picture, colour, 40), 0, 'no pixel of the covering window');
        await cap.writePng(picture, artifact(`stream-occluded-${codec}.png`));
      } finally {
        c.close();
      }
    }
    measurements.occluder = { covering: occluder.state.frame, colour, pixelsOfItInThePicture: 0 };
  } finally {
    await occluder.stop();
  }
});

test('an overlay window of the target masks the picture; it comes back when the overlay is gone', opts, async () => {
  await reset();
  let c = null;
  let j = null;
  try {
    c = await open({ codec: 'h264' });
    // A client of the other codec joining a still stream gets its picture at once.
    const joinAt = performance.now();
    j = await open({ codec: 'jpeg' });
    assert.ok(j.frames[0].at - joinAt < 1500, `the JPEG client's first frame came after ${Math.round(j.frames[0].at - joinAt)} ms`);
    await settledFrame(c);
    // Nearly transparent, so the screen of whoever sits at the Mac is not blanked; the rule looks
    // at layer and coverage only.
    const fromC = c.frames.length, fromJ = j.frames.length;
    await fx.cmd('overlay on 0.04');
    const masked = await c.waitFrame((f) => f.masked, 4000, fromC, 'a masked H.264 frame');
    const maskedJ = await j.waitFrame((f) => f.masked, 4000, fromJ, 'a masked JPEG frame');
    await sleep(600);
    const during = c.frames.slice(c.frames.indexOf(masked));
    assert.ok(during.every((f) => f.masked), 'every frame while the overlay is up is masked');
    assert.ok(j.frames.slice(j.frames.indexOf(maskedJ)).every((f) => f.masked));
    for (const [client, frame, name] of [[c, c.frames[c.frames.length - 1], 'stream-masked'], [j, j.frames[j.frames.length - 1], null]]) {
      const picture = await pictureOf(client, frame, name);
      const whole = cap.regionStats(picture, [0, 0, picture.width, picture.height]).mean;
      assert.ok(cap.near(whole, [0, 0, 0], 3), `a masked picture is black: rgb(${whole})`);
      assert.equal(cap.countColour(picture, [255, 0, 0], 60) + cap.countColour(picture, [0, 255, 0], 60), 0, 'nothing of the fixture shows');
    }
    const s = await stats();
    assert.equal(s.maskFailures, 0);

    const offAt = performance.now();
    // Both positions are taken before the command: the two clients get the unmasked picture at the
    // same moment, and JPEG gets it exactly once (no settle refreshes), so a position taken after
    // waiting for the H.264 frame can already lie behind it.
    const offC = c.frames.length, offJ = j.frames.length;
    const state = await fx.cmd('overlay off');
    const clear = await c.waitFrame((f) => !f.masked, 4000, offC, 'an unmasked H.264 frame');
    const clearJ = await j.waitFrame((f) => !f.masked, 4000, offJ, 'an unmasked JPEG frame');
    // The mask does not come back once it is off (a late frame from before would bring it back).
    for (const [client, first] of [[c, clear], [j, clearJ]]) {
      assert.ok(client.frames.slice(client.frames.indexOf(first)).every((f) => !f.masked), 'once unmasked, it stays unmasked');
    }
    const picture = await pictureOf(c, await settledFrame(c), 'stream-unmasked');
    expectRegions(picture, stageOrigin(c, picture.geom), state, { names: QUADRANTS, what: 'after the overlay' });
    const pictureJ = await pictureOf(j, await settledFrame(j), null);
    expectRegions(pictureJ, stageOrigin(j, pictureJ.geom), state, { names: QUADRANTS, what: 'jpeg after the overlay' });
    measurements.overlay = { maskedFrames: during.length, unmaskedAfterMs: Math.round(clear.at - offAt), jpegUnmaskedAfterMs: Math.round(clearJ.at - offAt) };
  } finally {
    await fx.cmd('overlay off');
    if (c) c.close();
    if (j) j.close();
  }
});

// The picture a mask refresh takes outside the stream (SCScreenshotManager, same filter and
// configuration) must be the stream's picture: same size, same place. The frame gate relies on it
// to take a mask off a still screen, and whether the screen is ever still enough to need it depends
// on what else runs on the Mac, so the test asks for the picture directly.
test('a mask refresh picture has the size and the place of the stream\'s frames', opts, async () => {
  await reset();
  const c = await open({ codec: 'jpeg' });
  try {
    await settledFrame(c);
    const patched = c.frames.length;
    const state = await fx.cmd('patch 200 40 20');
    await c.waitFrame(() => true, 4000, patched, 'a frame after the patch changed');
    const beforeFrame = await settledFrame(c);
    const before = await stats();
    const from = c.frames.length;
    const r = await http(srv, { method: 'POST', path: '/api/test/source?do=mask-refresh', body: '' });
    assert.equal(r.status, 200, r.text);
    const frame = await c.waitFrame(() => true, 4000, from, 'the frame of the mask refresh');
    const after = await stats();
    assert.equal(after.maskRefreshes, before.maskRefreshes + 1,
      `the picture was taken and accepted (same size as the stream); misses ${after.maskRefreshMisses}, samples ${after.samples - before.samples}, forwarded ${after.forwarded - before.forwarded}${serverLog(12)}`);
    assert.equal(frame.masked, false);
    assert.equal(frame.geomId, beforeFrame.geomId, 'it lies in the geometry of the stream');
    const picture = await pictureOf(c, frame, 'stream-mask-refresh');
    const config = c.configOf(beforeFrame);
    assert.deepEqual([picture.width, picture.height], [config.w, config.h]);
    expectRegions(picture, stageOrigin(c, picture.geom), state, { what: 'mask refresh picture' });
    assert.equal((await http(srv, { method: 'POST', path: '/api/test/source?do=nonsense', body: '' })).status, 400);
  } finally {
    c.close();
  }
});

test('pause stops the frames; resume starts with a keyframe of the current content', opts, async () => {
  await reset();
  const c = await open({ codec: 'h264' });
  try {
    await settledFrame(c, 1500);
    c.send({ t: 'set', paused: true });
    await sleep(300);
    const from = c.frames.length;
    const state = await fx.cmd('patch 20 40 220');
    await sleep(800);
    assert.equal(c.frames.length, from, 'no frame while paused');
    c.send({ t: 'set', paused: false });
    const frame = await c.waitFrame(() => true, 4000, from, 'a frame after resume');
    assert.ok(frame.key, 'the first frame after resume is a keyframe');
    const picture = await pictureOf(c, await settledFrame(c), 'stream-resumed');
    expectRegions(picture, stageOrigin(c, picture.geom), state, { names: ['patch', 'red', 'yellow'], what: 'after resume' });
  } finally {
    c.close();
  }
});

test('idr: a keyframe on request, flagged as a refresh of the same content', opts, async () => {
  await reset();
  const c = await open({ codec: 'h264' });
  try {
    const last = await settledFrame(c, 1500);
    const from = c.frames.length;
    c.send({ t: 'idr' });
    const key = await c.waitFrame((f) => f.key, 4000, from, 'the requested keyframe');
    assert.ok(hasIdr(key.payload));
    assert.ok(key.refresh, 'the unchanged picture again: REFRESH');
    assert.equal(key.captureTsMs, last.captureTsMs, 'same content, same capture time');
    assert.equal(key.epoch, last.epoch, 'same encoder session');
  } finally {
    c.close();
  }
});

test('20 rapid resizes: every frame of every size decodes, with no decoder error', opts, async () => {
  await reset();
  const c = await open({ codec: 'h264' });
  try {
    let state = fx.state;
    for (let i = 0; i < 20; i++) {
      const w = 480 + ((i * 7) % 5) * 48, h = 360 + ((i * 3) % 4) * 40;
      state = await fx.cmd(`resize ${w} ${h}`);
      await sleep(60);
    }
    // The last size is smaller than some before it: wait for the stage to shrink to it.
    const want = state.frame.slice(2);
    await c.waitJson('geom', 6000, 0, (g) => g.w === want[0] && g.h === want[1]);
    await c.waitFrame((f) => c.geomOf(f).w === want[0] && c.geomOf(f).h === want[1], 4000, 0, 'a frame of the final size');
    const last = await settledFrame(c, 1500);
    const file = artifact('stream-resizes.h264');
    writeFileSync(file, cap.toAnnexB(c, c.frames));
    const decoded = await cap.decodeAll(file);
    assert.equal(decoded.errors, '', 'the decoder reported nothing');
    assert.equal(decoded.code, 0);
    assert.equal(decoded.frames, c.frames.length, 'every frame decoded');
    const epochs = new Set(c.frames.map((f) => f.epoch));
    assert.ok(epochs.size >= 3, `several picture sizes were streamed (${epochs.size})`);
    for (const epoch of epochs) {
      const firstOfEpoch = c.frames.find((f) => f.epoch === epoch);
      assert.ok(firstOfEpoch.key, `epoch ${epoch} starts with a keyframe`);
      const config = c.configs.get(epoch);
      const geom = c.geomOf(firstOfEpoch);
      assert.deepEqual([config.w, config.h], [geom.w * geom.k, geom.h * geom.k], 'config size = stage x k');
    }
    const picture = await pictureOf(c, last, 'stream-resizes-last');
    expectRegions(picture, stageOrigin(c, picture.geom), state, { names: QUADRANTS, what: 'after the resizes' });
    measurements.rapidResizes = { resizes: 20, epochs: epochs.size, frames: c.frames.length, decoderErrors: 0, finalSize: want };
  } finally {
    c.close();
  }
});

// The colour of one cell of the fixture's detail pattern (FixtureLayout.detailColor).
function detailColour(column, row, tick) {
  return [(column * 53 + row * 97 + tick * 61) & 255, (column * 151 + row * 29 + 85 + tick * 113) & 255, (column * 211 + row * 173 + 170 + tick * 197) & 255];
}

// Mean absolute error of the picture against the fixture's detail pattern, sampled at the centre of
// every cell (the cell edges are left out: there the encoder's chroma subsampling always blurs).
function errorAgainstDetail(picture, origin, state) {
  const sx = picture.width / picture.geom.w, sy = picture.height / picture.geom.h;
  const cell = state.detailCell;
  const [wx, wy, ww] = state.frame;
  const patch = state.regions.patch;
  let sum = 0, n = 0;
  for (let row = 0; (row + 1) * cell <= state.field; row++) {
    for (let column = 0; (column + 1) * cell <= ww; column++) {
      const px = column * cell, py = row * cell;
      // Not under the markers or the patch.
      if ((px < 20 || px > ww - 24) && py < 20) continue;
      if (px + cell > patch[0] - 4 && px < patch[0] + patch[2] + 4 && py + cell > patch[1] - 4 && py < patch[1] + patch[3] + 4) continue;
      const rgb = state.detail === 'noise' ? detailColour(column, row, state.tick) : detailColour(column + state.tick, row, 0);
      const x = Math.round((wx - origin[0] + px + cell / 2) * sx), y = Math.round((wy - origin[1] + py + cell / 2) * sy);
      const i = (y * picture.width + x) * 3;
      sum += Math.abs(picture.rgb[i] - rgb[0]) + Math.abs(picture.rgb[i + 1] - rgb[1]) + Math.abs(picture.rgb[i + 2] - rgb[2]);
      n += 3;
    }
  }
  return sum / n;
}

test('settle refreshes: after motion stops the still picture is sent again and gets closer to the original', opts, async () => {
  // A picture full of detail that changes completely with every frame: at the default bitrate the
  // motion visibly costs quality, and the refreshes have something to repair (register item 18).
  await reset();
  {
    const c = await open({ codec: 'h264' });
    try {
      await fx.cmd('detail noise');
      await fx.cmd('anim on 30');
      await sleep(2500);
      const state = await fx.cmd('anim off');
      await c.quiet(1600, 12000);
      // The last content frame and the refreshes that followed it.
      const lastReal = [...c.frames].reverse().find((f) => !f.refresh);
      const refreshes = c.frames.slice(c.frames.indexOf(lastReal) + 1);
      // Five are scheduled at 5 Hz; the encoder's rate control may leave one out, which is then offered again.
      assert.ok(refreshes.length >= 4 && refreshes.length <= 7, `settle refreshes follow the last content frame: ${trace(c).slice(-400)}`);
      assert.ok(refreshes.every((f) => f.refresh && !f.key && f.captureTsMs === lastReal.captureTsMs), 'refreshes: REFRESH, not keyframes, same capture time');
      const span = refreshes[refreshes.length - 1].at - lastReal.at;
      assert.ok(span > 600 && span < 2500, `the refreshes are spread over about a second (${Math.round(span)} ms)`);
      const origin = stageOrigin(c, c.geomOf(lastReal));
      const errors = [];
      let first = null, last = null;
      for (const f of [lastReal, ...refreshes]) {
        const picture = await pictureOf(c, f, 'stream-settle');
        errors.push(Number(errorAgainstDetail(picture, origin, state).toFixed(2)));
        if (!first) first = picture;
        last = picture;
      }
      await cap.writePng(first, artifact('stream-settle-before.png'));
      await cap.writePng(last, artifact('stream-settle-after.png'));
      const before = errors[0], afterSettle = errors[errors.length - 1];
      measurements.settle = {
        kbps: (await stats()).kbps, size: [first.width, first.height], meanAbsErrorOf255: { lastContentFrame: before, afterEachRefresh: errors.slice(1) },
        lastContentFrameBytes: lastReal.payload.length, refreshBytes: refreshes.map((f) => f.payload.length),
      };
      assert.ok(before > 3, `the motion left a visibly degraded picture (mean error ${before})`);
      // How much the refreshes repair is a measurement (register item 18; between 4% and 33% in
      // the runs so far, see measurements-stream.json). Asserted is the direction only.
      const best = Math.min(...errors.slice(1));
      measurements.settle.improvementPercent = Number(((1 - afterSettle / before) * 100).toFixed(1));
      assert.ok(best < before, `a refresh is closer to the original than the last content frame: ${errors}`);
      assert.ok(afterSettle < before * 1.02, `the refreshes do not make the picture worse: mean error ${before} -> ${afterSettle} (${errors})`);
    } finally {
      await fx.cmd('detail off');
      c.close();
    }
  }
});

test('a slow link (1 Mbit/s, 100 ms each way): rate adaptation bounds the latency, keyframes stay rare', opts, async () => {
  await reset();
  const port = await freePort();
  const proxy = await startProxy({ targetPort: port, proto: 'http', latencyMs: 100, bytesPerSec: 125000 });
  let server;
  // A second server while the first one is still running has to come from another file: macOS
  // tells command-line capture clients apart by executable path (docs/deviations.md, M2).
  const copy = copyBinary();
  try {
    server = await startServer({
      testPattern: false, target: `pid:${fx.pid}`, port, bin: copy.bin, args: ['--allowed-host', `127.0.0.1:${proxy.port}`, '--log-level', 'debug'],
    });
    const session = (await signIn(server)).cookie;
    const via = { ...server, host: `127.0.0.1:${proxy.port}`, origin: proxy.origin };
    const c = await cap.StreamClient.open(via, session, { codec: 'h264' }, { port: proxy.port });
    try {
      try {
        await c.waitFrame(() => true, 8000, 0, 'the first frame through the proxy');
      } catch (error) {
        throw new Error(`${error.message}; states ${JSON.stringify(c.states.map((x) => x.capture))} stats ${JSON.stringify(await stats(server))}${serverLog(30, server)}`);
      }
      await c.sync(7);
      await c.quiet(1500, 8000);
      const initial = (await stats(server)).kbps;
      // Detail that changes completely with every frame: the worst case. The encoder fills its
      // whole bitrate and cannot make a frame small, and the link carries less than it produces.
      const onset = performance.now();
      await fx.cmd('detail noise');
      await fx.cmd('anim on 30');
      await sleep(14000);
      const s = await stats(server);
      await fx.cmd('anim off');
      await sleep(800);
      const content = c.frames.filter((f) => f.at > onset && !f.refresh);
      const window = (from, to) => content.filter((f) => f.at - onset >= from && f.at - onset < to);
      const numbers = (frames, seconds) => {
        const lat = frames.map((f) => c.latency(f));
        return {
          frames: frames.length, fps: Number((frames.length / seconds).toFixed(1)),
          kbps: Math.round(frames.reduce((n, f) => n + f.payload.length + 20, 0) * 8 / seconds / 1000),
          latencyMs: frames.length ? { p50: Math.round(cap.percentile(lat, 50)), p95: Math.round(cap.percentile(lat, 95)), max: Math.round(Math.max(...lat)) } : null,
        };
      };
      const steps = server.stderr().split('\n').filter((l) => /rate adapted/.test(l)).map((l) => /kbps=(\d+) fps=(\d+)/.exec(l).slice(1, 3).map(Number));
      const result = {
        link: '1 Mbit/s, 100 ms each way', content: 'every pixel of 1280x960 changes with every frame at 30 Hz',
        whileAdapting: numbers(window(0, 7000), 7), afterAdapting: numbers(window(9000, 14000), 5),
        encoderKbpsAtStart: initial, encoderKbpsAfter: s.kbps, encoderFpsAfter: s.deliveredFps, adaptationSteps: steps,
        encoderFramesLeftOut: s.h264Dropped, keyframes: c.frames.filter((f) => f.key).length,
      };
      measurements.slowLink = result;
      // One way is 100 ms by construction; the rest is queueing, which rate adaptation must bound.
      // At the floor of 300 kbit/s this content (15 to 25 KB a frame) is about two frames a second.
      assert.ok(result.afterAdapting.frames >= 2, `frames keep flowing: ${JSON.stringify(result.afterAdapting)}`);
      assert.ok(result.afterAdapting.latencyMs.p50 >= 95, `the link delay is in the measurement (${result.afterAdapting.latencyMs.p50} ms)`);
      assert.ok(result.afterAdapting.latencyMs.p95 < 1000, `once adapted, latency stays under a second: ${JSON.stringify(result.afterAdapting)}`);
      assert.ok(result.whileAdapting.latencyMs.max < 4000, `the queue that builds while adapting is bounded: ${JSON.stringify(result.whileAdapting)}`);
      assert.ok(result.keyframes <= 3, `keyframes stay rare: ${result.keyframes}`);
      assert.ok(initial > 1000, `the starting bitrate is above what the link carries (${initial} kbit/s)`);
      assert.ok(result.encoderKbpsAfter < 1000, `rate adaptation brought the encoder under the link rate: ${initial} -> ${result.encoderKbpsAfter} kbit/s`);
      assert.ok(result.afterAdapting.kbps < 1000, `and what is sent fits the link: ${result.afterAdapting.kbps} kbit/s`);
    } finally {
      c.close();
    }
  } finally {
    await fx.cmd('detail off');
    await fx.cmd('anim off');
    if (server) await server.stop();
    await proxy.close();
    copy.remove();
  }
});

// Steady-state numbers for one client: frames per second, bitrate and capture-to-arrival latency.
async function measure(c, ms) {
  const from = c.frames.length;
  const start = performance.now();
  await sleep(ms);
  const frames = c.frames.slice(from);
  const seconds = (performance.now() - start) / 1000;
  const lat = frames.map((f) => c.latency(f));
  return {
    seconds: Number(seconds.toFixed(2)), frames: frames.length, fps: Number((frames.length / seconds).toFixed(1)),
    kbps: Number((frames.reduce((n, f) => n + f.payload.length + 20, 0) * 8 / seconds / 1000).toFixed(1)),
    captureToArrivalMs: frames.length ? { p50: Number(cap.percentile(lat, 50).toFixed(1)), p95: Number(cap.percentile(lat, 95).toFixed(1)), max: Number(Math.max(...lat).toFixed(1)) } : null,
    refreshFrames: frames.filter((f) => f.refresh).length,
  };
}

test('measurements: idle and animating fixture, both codecs; command-to-arrival latency', opts, async () => {
  await reset();
  const out = {};
  for (const codec of ['h264', 'jpeg']) {
    const c = await open({ codec });
    try {
      await c.sync(7);
      await settledFrame(c, 1500);
      const idle = await measure(c, 4000);
      await fx.cmd('anim on 30');
      await sleep(1000);
      const strip = await measure(c, 5000);
      await fx.cmd('heavy on');
      await sleep(1000);
      const heavy = await measure(c, 5000);
      await fx.cmd('heavy off');
      await fx.cmd('detail on');
      await sleep(1500);
      const detail = await measure(c, 5000);
      await fx.cmd('anim off');
      await fx.cmd('detail off');
      out[codec] = {
        size: [c.configOf(c.frames[0]).w, c.configOf(c.frames[0]).h], idle, animatingStrip: strip, animatingFlatColours: heavy, animatingDetail: detail,
      };

      // From writing a command to the fixture's stdin to the arrival of the first frame that shows
      // its effect: command handling, drawing, compositing, capture, encode and the socket.
      await settledFrame(c, 1200);
      const flips = [];
      const colours = [[0, 0, 0], [255, 255, 255]]; // the patch is white to begin with
      const marks = [];
      for (let i = 0; i < 12; i++) {
        const rgb = colours[i % 2];
        marks.push({ at: performance.now(), rgb, index: c.frames.length });
        await fx.cmd(`patch ${rgb.join(' ')}`);
        await sleep(250);
      }
      await c.quiet(600);
      let series;
      const geom = c.geomOf(c.frames[c.frames.length - 1]);
      const config = c.configOf(c.frames[c.frames.length - 1]);
      const sx = config.w / geom.w, sy = config.h / geom.h;
      const patch = cap.regionsInFrame(fx.state.regions, fx.state.frame, stageOrigin(c, geom), sx, sy).patch.rect;
      if (codec === 'h264') {
        const file = artifact('stream-latency.h264');
        writeFileSync(file, cap.toAnnexB(c, c.frames));
        series = await cap.regionSeries(file, patch);
        assert.equal(series.length, c.frames.length);
      } else {
        series = [];
        for (const [i, f] of c.frames.entries()) {
          series.push(i < marks[0].index ? null : cap.regionStats(await cap.decodeJpeg(f.payload, config.w, config.h), patch).mean);
        }
      }
      for (const m of marks) {
        for (let i = m.index; i < c.frames.length; i++) {
          if (series[i] && cap.near(series[i], m.rgb, 40)) {
            flips.push(c.frames[i].at - m.at);
            break;
          }
        }
      }
      assert.ok(flips.length >= 10, `the patch flips were seen in the stream: ${flips.length} of 12`);
      out[codec].commandToArrivalMs = {
        samples: flips.length, p50: Number(cap.percentile(flips, 50).toFixed(1)), max: Number(Math.max(...flips).toFixed(1)), min: Number(Math.min(...flips).toFixed(1)),
      };
    } finally {
      await fx.cmd('anim off');
      await fx.cmd('heavy off');
      await fx.cmd('detail off');
      c.close();
    }
  }
  out.server = await stats();
  measurements.steadyState = out;

  // Loose bounds: this is a measurement, and what is behind the fixture on the screen is not ours.
  assert.ok(out.h264.animatingStrip.fps >= 20, `H.264 keeps up with a 30 Hz animation: ${out.h264.animatingStrip.fps} fps`);
  assert.ok(out.h264.animatingStrip.captureToArrivalMs.p50 < 100, `H.264 capture-to-arrival p50 ${out.h264.animatingStrip.captureToArrivalMs.p50} ms`);
  assert.ok(out.jpeg.animatingStrip.fps >= 8 && out.jpeg.animatingStrip.fps <= 13.5, `JPEG is capped at 12 fps: ${out.jpeg.animatingStrip.fps}`);
  assert.ok(out.h264.commandToArrivalMs.p50 < 250, `command to arrival p50 ${out.h264.commandToArrivalMs.p50} ms`);
  assert.ok(out.server.retainedSurfaces <= 3, 'at most three captured surfaces are held');
  assert.equal(out.server.encodeErrors, 0);
});

test('the last client leaving stops the capture; the next one gets a fresh keyframe', opts, async () => {
  await reset();
  const a = await open({ codec: 'h264' });
  assert.equal((await stats()).capture, 'running');
  a.close();
  const end = Date.now() + 5000;
  let s;
  do {
    await sleep(150);
    s = await stats();
  } while (s.capture === 'running' && Date.now() < end);
  assert.notEqual(s.capture, 'running', 'no client, no capture');
  const b = await open({ codec: 'h264' });
  try {
    assert.ok(b.frames[0].key);
    const picture = await pictureOf(b, await settledFrame(b), 'stream-rejoin');
    expectRegions(picture, stageOrigin(b, picture.geom), fx.state, { names: QUADRANTS, what: 'after rejoining' });
  } finally {
    b.close();
  }
});
