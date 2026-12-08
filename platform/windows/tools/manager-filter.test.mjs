import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { findChrome, launchChrome } from '../../../e2e/lib/cdp.mjs';

const skip = process.env.KEYHOLE_BROWSER !== '1' || !findChrome();
test('filter saved connections by name or host, including keyboard selection and refresh', { skip }, async () => {
  const browser = await launchChrome();
  try {
    const page = await browser.newPage();
    const asset = (name) => readFile(new URL('../src/manager/' + name, import.meta.url), 'utf8');
    const [html, script] = await Promise.all([asset('page.html'), asset('app.js')]);
    await page.send('Page.addScriptToEvaluateOnNewDocument', { source:
      'window.messages = []; window.ipc = { postMessage: (msg) => window.messages.push(JSON.parse(msg)) };\n' + script });
    await page.navigate('data:text/html;charset=utf-8,' + encodeURIComponent(html));
    const entries = [
      { id: 'alpha', name: 'Telegram', url: 'https://chat.example.org/' },
      { id: 'beta', name: '微信', url: 'https://work.example.org/' },
    ];
    const refresh = (rows) => page.eval(`keyholeRefresh({ entries: ${JSON.stringify(rows)} })`);
    const filter = async (value) => page.eval(`(() => {
      const field = document.getElementById('connection-filter'); field.focus();
      field.value = ${JSON.stringify(value)}; field.dispatchEvent(new Event('input'));
    })()`);
    const key = (name, composing = false) => page.eval(`document.getElementById('connection-filter').dispatchEvent(
      new KeyboardEvent('keydown', {key: ${JSON.stringify(name)}, isComposing: ${composing}}))`);
    const rows = () => page.eval("Array.from(document.querySelectorAll('#list strong'), n => n.textContent)");
    const opens = () => page.eval("window.messages.filter(m => m.type === 'open').map(m => m.id)");
    await refresh(entries);
    await filter(' TELEG ');
    assert.deepEqual(await rows(), ['Telegram']);
    await key('Enter', true);
    assert.deepEqual(await opens(), []);
    await key('Enter');
    assert.deepEqual(await opens(), ['alpha']);
    await filter('WORK.EXAMPLE');
    assert.deepEqual(await rows(), ['微信']);
    await filter('example.org');
    await key('Enter');
    assert.deepEqual(await opens(), ['alpha']); // choose a specific row when several match
    assert.equal(await page.eval("document.activeElement.getAttribute('aria-label')"), '打开 Telegram');
    await filter('不存在');
    assert.deepEqual(await rows(), []);
    assert.equal(await page.eval("document.getElementById('no-matches').hidden"), false);
    await filter('微');
    await refresh([{ ...entries[1], name: '微信（Mac）' }]);
    assert.deepEqual(await rows(), ['微信（Mac）']);
    await filter('');
    await refresh(entries);
    assert.deepEqual(await rows(), ['Telegram', '微信']);
    await refresh([]);
    assert.equal(await page.eval("document.getElementById('empty').hidden"), false);
    assert.equal(await page.eval("document.getElementById('connection-filter').hidden"), true);
    await page.close();
  } finally {
    await browser.close();
  }
});
