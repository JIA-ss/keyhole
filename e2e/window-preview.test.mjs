// The secondary window is fully behind the same app's main window. Its purple pixels are
// absent from the ordinary stream and must still be present in the independent preview.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { copyFile, mkdir, mkdtemp, readFile, readdir, rm, writeFile } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { countColour, decodeJpeg, findTool, sleep } from './lib/capture.mjs';
import { findFixture, startFixture } from './lib/fixture.mjs';
import { inputGate } from './lib/inputgate.mjs';
import { startProxy } from './lib/proxy.mjs';
import { frameHeader, freePort, PASSWORD, startServer } from './lib/server.mjs';
import { wsConnect } from './lib/wsclient.mjs';

const skip = await inputGate() || (!findTool('ffmpeg') && 'requires ffmpeg');
test('an obscured standard window has independent pixels and only receives an explicitly enabled visible gesture', { skip, timeout: 55000 }, async () => {
  const dir = await mkdtemp(path.join(os.tmpdir(), 'keyhole-preview-'));
  const cleanup = [() => rm(dir, { recursive: true, force: true })];
  try {
    const contents = path.join(dir, 'Fixture.app', 'Contents');
    const executable = path.join(contents, 'MacOS', 'KeyholeFixture');
    await mkdir(path.dirname(executable), { recursive: true });
    await copyFile(findFixture(), executable);
    await writeFile(path.join(contents, 'Info.plist'), '<?xml version="1.0" encoding="UTF-8"?>' +
      '<plist version="1.0"><dict><key>CFBundleExecutable</key><string>KeyholeFixture</string>' +
      '<key>CFBundleIdentifier</key><string>dev.keyhole.window-preview-fixture</string>' +
      '<key>CFBundleName</key><string>Fixture</string><key>CFBundlePackageType</key><string>APPL</string></dict></plist>');
    execFileSync('/usr/bin/codesign', ['--force', '--sign', '-', path.dirname(contents)], { stdio: 'ignore' });
    const eventLog = path.join(dir, 'events.jsonl');
    const fixture = await startFixture({ executable, frame: [100, 100, 640, 480], lifetime: 90, log: eventLog, regular: true });
    cleanup.push(() => fixture.stop());
    const placed = await fixture.cmd('preview-place');
    const [x, y, w, h] = placed.frame;
    await fixture.cmd('activate');
    const sx = Math.round(x + (w - 240) / 2), sy = Math.round(y + (h - 120) / 2 + 12);
    const secondary = (await fixture.cmd(`second covered ${sx} ${sy} 240 120`)).second.window;
    assert.ok(Number.isInteger(secondary), 'fixture must return the native window number');
    const port = await freePort();
    const proxy = await startProxy({ targetPort: port, proto: 'https' });
    cleanup.push(() => proxy.close());
    const server = await startServer({ port, testHooks: false, testPattern: false, target: `pid:${fixture.pid}`,
      args: ['--behind-proxy', '--allowed-host', `127.0.0.1:${proxy.port}`, '--log-level', 'debug'] });
    cleanup.push(() => server.stop());
    const origin = `https://127.0.0.1:${proxy.port}`;
    const login = await fetch(proxy.origin + '/login', { method: 'POST', redirect: 'manual',
      headers: { Origin: origin, 'Content-Type': 'application/x-www-form-urlencoded' }, body: 'password=' + encodeURIComponent(PASSWORD) });
    const cookie = login.headers.getSetCookie().map(c => c.split(';')[0]).join('; ');
    const connect = async token => {
      const ws = await wsConnect({ port: proxy.port, origin, cookie });
      cleanup.push(() => ws.destroy());
      assert.equal(ws.status, 101);
      ws.send({ t: 'hello', v: 1, role: token ? 'view' : 'control', codec: 'jpeg', vw: 960, vh: 640, dpr: 1,
        ...(token ? { windowToken: token } : {}) });
      return ws;
    };
    const picture = async ws => {
      const config = await ws.nextJson('config', 10000);
      const frame = frameHeader((await ws.next(m => m.binary, 10000)).binary);
      ws.send({ t: 'ack', seq: frame.seq });
      return decodeJpeg(frame.payload, config.w, config.h);
    };
    const parent = await connect();
    assert.equal((await parent.nextJson('hello')).role, 'control');
    const main = await picture(parent);
    const purple = [128, 0, 255];
    assert.ok(countColour(main, purple) < main.width * main.height * 0.01, 'secondary window must actually be covered');
    let offer;
    for (let attempt = 0; attempt < 5 && !offer; attempt++) {
      parent.send({ t: 'act', a: 'windows' });
      offer = (await parent.nextJson('windows')).items.find(i => i.w === 240);
      if (!offer) await sleep(1100);
    }
    assert.ok(offer, 'macOS must identify the covered 240 pt standard window');
    const child = await connect(offer.token);
    assert.equal((await child.nextJson('hello')).caps.windowPreview, true);
    const independent = await picture(child);
    assert.ok(countColour(independent, purple) > independent.width * independent.height * 0.65);
    const latestGeometry = () => frameHeader(child.messages.filter(m => m.binary).at(-1).binary).geomId;
    child.send({ t: 'act', a: 'windowPointer' });
    await child.next(m => m.text && JSON.parse(m.text).t === 'state' && JSON.parse(m.text).previewPointer === true);
    const click = () => {
      const g = latestGeometry();
      for (const down of [true, false]) child.send({ t: 'b', btn: 0, n: 1, down, g, x: 0.5, y: 0.5, mods: 0 });
    };
    const fixtureEvents = async () => (await readFile(eventLog, 'utf8')).trim().split('\n').filter(Boolean).map(l => JSON.parse(l));
    const beforeCovered = (await fixtureEvents()).length;
    click();
    assert.equal((await child.nextJson('note')).why, 'blocked_window');
    assert.equal((await fixtureEvents()).slice(beforeCovered).filter(e => e.type === 'leftMouseDown').length, 0);
    const front = await fixture.cmd('second activate');
    assert.equal(front.second.window, secondary);
    let baseline;
    const systemState = state => ({ front: state.systemFrontPID, cursor: state.physicalCursor });
    const diagnostic = async () => {
      const state = await fixture.cmd('preview-status');
      const after = (await fixtureEvents()).slice(beforeCovered);
      const text = child.messages.filter(m => m.json).map(m => m.json);
      const logs = (await Promise.all((await readdir(server.logDir)).map(f => readFile(path.join(server.logDir, f), 'utf8')))).join('\n');
      return JSON.stringify({
        main: state.window, secondary, frame: state.frame, secondaryFrame: state.second?.frame,
        ownerAtCenter: state.ownerAtSecondCenter, cover: state.cover, inputHit: state.inputHit,
        active: state.active, key: state.key, secondaryKey: state.secondaryKey,
        beforeGesture: baseline, afterGesture: systemState(state),
        remoteState: text.filter(m => m.t === 'state').map(m => [m.session, m.mode, m.previewPointer]),
        notes: text.filter(m => m.t === 'note').map(m => [m.kind, m.why]),
        geometries: text.filter(m => m.t === 'geom').map(m => [m.g, m.w, m.h]), drawnGeometry: latestGeometry(),
        captureClosed: child.closed,
        hostGestures: [...(logs + '\n' + server.stderr()).matchAll(/window preview gesture (posted|refused)/g)].map(m => m[1]),
        fixtureEvents: after.filter(e => e.type !== 'mouseMoved').slice(-30).map(e => [e.type, e.window]),
      });
    };
    const waitForTarget = async (frontPID, requireKey) => {
      for (let tries = 0; tries < 50; tries++) {
        const state = await fixture.cmd('preview-status');
        if (state.inputHit.mouseWindow === secondary && state.inputHit.mousePID === fixture.pid &&
            state.systemFrontPID === frontPID && (!requireKey || state.secondaryKey)) {
          console.log(JSON.stringify({ expected: secondary, fixturePID: fixture.pid, inputHit: state.inputHit,
            windowServerTop: state.ownerAtSecondCenter, cover: state.cover }));
          return state;
        }
        await sleep(100);
      }
      assert.fail('secondary did not reach required z-order and foreground state: ' + await diagnostic());
    };
    const received = async (type, offset) => {
      for (let tries = 0; tries < 40; tries++) {
        if ((await fixtureEvents()).slice(offset).some(e => e.type === type && e.window === secondary)) return;
        await sleep(100);
      }
      assert.fail('fixture secondary window did not receive ' + type + ': ' + await diagnostic());
    };
    const exercise = async (frontPID, requireKey) => {
      const target = await waitForTarget(frontPID, requireKey);
      baseline = systemState(target);
      assert.ok(Number.isInteger(baseline.front) && baseline.cursor?.length === 2, 'fixture did not observe system input state');
      const offset = (await fixtureEvents()).length;
      click();
      await received('leftMouseDown', offset);
      await received('leftMouseUp', offset);
      assert.deepEqual(systemState(await fixture.cmd('preview-status')), baseline, 'click changed physical cursor or system front PID');
      child.send({ t: 'w', g: latestGeometry(), x: 0.5, y: 0.5, dx: 0, dy: 30, mods: 0 });
      await received('scrollWheel', offset);
      assert.deepEqual(systemState(await fixture.cmd('preview-status')), baseline, 'scroll changed physical cursor or system front PID');
      return target;
    };
    const target = await exercise(fixture.pid, true);
    const [left, top, width, height] = target.visibleArea;
    const helperX = sx + 120 < left + width / 2 ? left + width - 115 : left + 4;
    const helperY = sy + 60 < top + height / 2 ? top + height - 95 : top + 4;
    const helper = await startFixture({ frame: [helperX, helperY, 110, 90], lifetime: 30, regular: true });
    cleanup.push(() => helper.stop());
    await helper.cmd('activate');
    await exercise(helper.pid, false);
    await fixture.cmd('second off');
    await child.next(m => m.close, 5000);
  } finally {
    for (const release of cleanup.reverse()) await release();
  }
});
