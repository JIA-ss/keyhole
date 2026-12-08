// Runs the actual AX resize against the fixture process on a permission-granted test Mac.
import test from 'node:test';
import assert from 'node:assert/strict';
import { startFixture } from './lib/fixture.mjs';
import { inputGate } from './lib/inputgate.mjs';
import { startServer, signIn, copyBinary } from './lib/server.mjs';
import { findChrome, launchChrome } from './lib/cdp.mjs';

const skip = await inputGate({ needsChrome: true, findChrome });
test('local viewport resizing changes the real fixture window and disabling follow restores its first frame', { skip, timeout: 45000 }, async () => {
  let fx, srv, chrome, copy;
  try {
    fx = await startFixture({ frame: [40, 70, 480, 320], titled: true });
    copy = copyBinary();
    srv = await startServer({ testPattern: false, target: 'pid:' + fx.pid, bin: copy.bin,
      args: ['--test-deliver-input', '--allow-window-resize'] });
    const { cookie } = await signIn(srv);
    chrome = await launchChrome();
    const page = await chrome.newPage();
    for (const pair of cookie.split('; ')) {
      const i = pair.indexOf('=');
      await page.send('Network.setCookie', { url: srv.origin, name: pair.slice(0, i), value: pair.slice(i + 1) });
    }
    const viewport = (width, height) => page.send('Emulation.setDeviceMetricsOverride', { width, height, deviceScaleFactor: 1, mobile: false });
    await viewport(640, 460);
    await page.navigate(srv.origin + '/');
    await fx.cmd('activate');
    const original = (await fx.cmd('state')).frame;
    const button = "document.getElementById('btn-window-follow')";
    await page.waitFor(`!${button}.hidden && !${button}.disabled`, { ms: 12000 });
    await page.eval(`${button}.click()`);
    await page.waitFor('window.__keyhole.app.state.windowFollowing === true');
    await viewport(680, 500);
    await viewport(720, 540);
    const expectedSize = await page.eval("[document.getElementById('viewport').offsetWidth, document.getElementById('viewport').offsetHeight]");
    const deadline = Date.now() + 8000;
    let actual;
    do {
      actual = (await fx.cmd('state')).frame;
      if (actual[2] === expectedSize[0] && actual[3] === expectedSize[1]) break;
      await new Promise((resolve) => setTimeout(resolve, 80));
    } while (Date.now() < deadline);
    assert.deepEqual(actual, [original[0], original[1], ...expectedSize]);
    await page.eval(`${button}.click()`);
    await page.waitFor('window.__keyhole.app.state.windowFollowing === false');
    assert.deepEqual((await fx.cmd('state')).frame, original);
  } finally {
    if (chrome) await chrome.close();
    if (srv) await srv.stop();
    if (fx) await fx.stop();
    if (copy) copy.remove();
  }
});
