// Runs the shipping Windows document-start hook on the real web client in a disposable
// Chromium profile. The repository's loopback server records every remote input message.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import test from 'node:test';
import { findChrome, launchChrome } from '../../../e2e/lib/cdp.mjs';
import { startFakeServer } from '../../../e2e/lib/fakeserver.mjs';
import { FrameType } from '../../../Web/proto.js';

test('immersive controls stay local and fit the full portrait picture', {
  skip: !findChrome() && 'set KEYHOLE_CHROME to Chrome or Edge',
  timeout: 35000,
}, async () => {
  const server = await startFakeServer();
  let browser;
  try {
    browser = await launchChrome();
    const page = await browser.newPage();
    const hook = await readFile(new URL('../src/remote/window.js', import.meta.url), 'utf8');
    await page.send('Emulation.setDeviceMetricsOverride', {
      width: 1000, height: 700, screenWidth: 1000, screenHeight: 700, deviceScaleFactor: 1, mobile: false,
    });
    await page.send('Page.addScriptToEvaluateOnNewDocument', {
      source: 'window.localMessages=[]; window.ipc={postMessage:s=>localMessages.push(s)};\n' + hook,
    });
    await page.navigate(server.url('/login'));
    await page.click(100, 100, { modifiers: 1 });
    assert.deepEqual(await page.eval('localMessages'), ['__KEYHOLE_WINDOW_COMMAND__state','drag']);
    assert.equal(await page.eval('!!document.querySelector("input[type=password]")'), true);

    const connected = server.nextClient();
    await page.navigate(server.url('/?codec=jpeg'));
    const client = await connected;
    await client.waitFor('hello', { includePast: true });
    client.greet({ caps: { rightClick: true } });
    const image = await page.eval(`(() => {const c=document.createElement('canvas'); c.width=400; c.height=950;
      return c.toDataURL('image/jpeg').split(',')[1]})()`);
    client.sendJSON({ t: 'config', epoch: 1, codec: 'jpeg', w: 400, h: 950 });
    client.sendJSON({ t: 'geom', g: 1, w: 400, h: 950, k: 1, ox: 0, oy: 0 });
    client.sendFrame({ type: FrameType.JPEG, epoch: 1, geomId: 1, payload: Buffer.from(image, 'base64') });
    await page.waitFor('window.__keyhole.stats.drawn > 0 && localMessages.some(s=>s.startsWith("fit:"))');
    assert.deepEqual(await page.eval('[document.getElementById("toolbar").hidden, document.getElementById("viewport").clientHeight === innerHeight]'), [true, true]);
    const [w, h] = (await page.eval('localMessages.filter(s=>s.startsWith("fit:")).at(-1).slice(4).split("@")[0]')).split('x').map(Number);
    assert.ok(w <= 1000 && h <= 700 && Math.abs(w - h * 400 / 950) <= 1);
    const rect = await page.eval(`(() => { const r=document.getElementById('screen').getBoundingClientRect();
      return [r.x,r.y,r.right,r.bottom,r.width/r.height] })()`);
    assert.ok(rect[0] >= -1 && rect[1] >= -1 && rect[2] <= 1001 && rect[3] <= 701);
    assert.ok(Math.abs(rect[4] - 400 / 950) < 0.01);
    const fitCount = await page.eval('localMessages.filter(s=>s.startsWith("fit:")).length');
    await page.send('Emulation.setDeviceMetricsOverride', {
      width: w, height: h, screenWidth: 1000, screenHeight: 700, deviceScaleFactor: 1, mobile: false,
    });
    // Allow both the native-hook size debounce and the page layout debounce to fire.
    await page.eval('new Promise(resolve=>setTimeout(resolve,350))');
    const afterFit = await page.eval('({messages:localMessages.filter(s=>s.startsWith("fit:")), metrics:[innerWidth,innerHeight,outerWidth,outerHeight,screen.availWidth,screen.availHeight]})');
    assert.equal(afterFit.messages.length, fitCount, JSON.stringify(afterFit));
    await page.send('Emulation.setDeviceMetricsOverride', {
      width: 1000, height: 700, screenWidth: 1000, screenHeight: 700, deviceScaleFactor: 1, mobile: false,
    });

    await page.key('F10', 'F10', { windowsVirtualKeyCode: 121 });
    assert.equal(await page.eval('document.getElementById("toolbar").hidden'), false);
    assert.equal(await page.eval('window.keyholeToggleToolbar()'), false);
    await page.send('Emulation.setDeviceMetricsOverride', {
      width: 240, height: 500, screenWidth: 1000, screenHeight: 700, deviceScaleFactor: 1, mobile: false,
    });
    assert.ok(await page.eval("document.querySelector('[data-action=close]').getBoundingClientRect().right <= innerWidth"));
    await page.key('F6', 'F6', { windowsVirtualKeyCode: 117 });
    await page.key('Tab', 'Tab', { windowsVirtualKeyCode: 9 });
    await page.key('Tab', 'Tab', { windowsVirtualKeyCode: 9 });
    assert.equal(await page.eval('document.activeElement.dataset.action'), 'pin');
    await page.key('Enter', 'Enter', { windowsVirtualKeyCode: 13, text: '\r' });
    assert.ok(await page.eval('localMessages.includes("__KEYHOLE_WINDOW_COMMAND__pin")'));
    await page.send('Emulation.setDeviceMetricsOverride', {
      width: 1000, height: 700, screenWidth: 1000, screenHeight: 700, deviceScaleFactor: 1, mobile: false,
    });
    await page.key('F11', 'F11', { windowsVirtualKeyCode: 122 });
    const buttonsBefore = client.of('b').length;
    await page.mouse('mouseMoved', 500, 10);
    await page.waitFor('document.getElementById("keyhole-window-grip").style.pointerEvents === "auto"');
    await page.click(500, 10);
    await page.click(500, 350, { modifiers: 1 });
    await page.click(6, 6, { modifiers: 1 });
    await page.click(998, 350, { modifiers: 1 });
    assert.deepEqual(await page.eval('localMessages.filter(s=>!s.startsWith("fit:"))'),
      ['__KEYHOLE_WINDOW_COMMAND__state','__KEYHOLE_WINDOW_COMMAND__pin','fullscreen','drag-grip','drag','resize:nw','resize:e']);
    // A normal right click still reaches the remote, and orders the earlier remote input.
    await page.click(500, 350, { button: 'right', modifiers: 1 });
    await client.waitFor(m => m.t === 'b' && !m.down, { includePast: true });
    assert.equal(client.of('b').length, buttonsBefore + 2);
    assert.equal(client.of('k').length, 0);
    assert.deepEqual(page.exceptions, []);

    // Simulate a fixed-size, maximized or fullscreen host that will not honor a fit:
    // resize request. A small remote stage must fill the available height without cropping.
    const small = await page.eval(`(() => {const c=document.createElement('canvas'); c.width=160; c.height=200;
      return c.toDataURL('image/jpeg').split(',')[1]})()`);
    client.sendJSON({ t: 'config', epoch: 2, codec: 'jpeg', w: 160, h: 200 });
    client.sendJSON({ t: 'geom', g: 2, w: 160, h: 200, k: 1, ox: 0, oy: 0 });
    client.sendFrame({ type: FrameType.JPEG, seq: 2, epoch: 2, geomId: 2, payload: Buffer.from(small, 'base64') });
    await page.waitFor(`(() => {const r=document.getElementById('screen').getBoundingClientRect();
      return Math.abs(r.width-560)<1 && Math.abs(r.height-700)<1 && Math.abs(r.left-220)<1 && Math.abs(r.top)<1})()`);
    // In a normal window the host accepts the requested aspect ratio. Both dimensions fill the viewport.
    const size = await page.eval('localMessages.filter(s=>s.startsWith("fit:")).at(-1).slice(4).split("@")[0]');
    const [fitW, fitH] = size.split('x').map(Number);
    await page.send('Emulation.setDeviceMetricsOverride', {
      width: fitW, height: fitH, screenWidth: 1000, screenHeight: 700, deviceScaleFactor: 1, mobile: false,
    });
    await page.waitFor(`(() => {const r=document.getElementById('screen').getBoundingClientRect();
      return Math.abs(r.left)<1 && Math.abs(r.top)<1 && Math.abs(r.right-innerWidth)<1 && Math.abs(r.bottom-innerHeight)<1})()`);

    const ordinary = await browser.newPage();
    await ordinary.navigate(server.url('/'));
    assert.equal(await ordinary.eval('document.getElementById("toolbar").hidden'), false);
  } finally {
    try { if (browser) await browser.close(); } finally { await server.close(); }
  }
});
