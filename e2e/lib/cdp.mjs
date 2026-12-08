// Drives a headless Chrome over the DevTools protocol, without dependencies (Node's own
// WebSocket and fetch). The browser runs with a throwaway profile directory that is removed on
// close; nothing of the user's own browser profile is read or changed.
import { spawn } from 'node:child_process';
import { mkdtemp, readFile, rm } from 'node:fs/promises';
import { existsSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

const CANDIDATES = [
  '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
  '/Applications/Chromium.app/Contents/MacOS/Chromium',
  '/usr/bin/google-chrome',
  '/usr/bin/chromium',
  '/usr/bin/chromium-browser',
];

// KEYHOLE_CHROME overrides the search. Returns null when no browser is found.
export function findChrome() {
  const env = process.env.KEYHOLE_CHROME;
  if (env) return existsSync(env) ? env : null;
  return CANDIDATES.find((p) => existsSync(p)) || null;
}

export class Page {
  constructor(ws, targetId, browser) {
    this.ws = ws;
    this.targetId = targetId;
    this.browser = browser;
    this.nextId = 0;
    this.pending = new Map();
    this.listeners = new Map();
    this.console = []; // { type, text }
    this.exceptions = [];
    ws.onmessage = (e) => {
      const m = JSON.parse(e.data);
      if (m.id && this.pending.has(m.id)) {
        const { resolve, reject, method } = this.pending.get(m.id);
        this.pending.delete(m.id);
        if (m.error) reject(new Error(`${method}: ${m.error.message}`));
        else resolve(m.result);
        return;
      }
      if (m.method === 'Runtime.consoleAPICalled') {
        this.console.push({ type: m.params.type, text: m.params.args.map((a) => a.value ?? a.description ?? '').join(' ') });
      } else if (m.method === 'Runtime.exceptionThrown') {
        const d = m.params.exceptionDetails;
        this.exceptions.push((d.exception && d.exception.description) || d.text);
      }
      for (const fn of this.listeners.get(m.method) || []) fn(m.params);
    };
  }
  send(method, params = {}) {
    return new Promise((resolve, reject) => {
      const id = ++this.nextId;
      this.pending.set(id, { resolve, reject, method });
      this.ws.send(JSON.stringify({ id, method, params }));
    });
  }
  on(method, fn) {
    if (!this.listeners.has(method)) this.listeners.set(method, []);
    this.listeners.get(method).push(fn);
  }
  // Evaluates an expression in the page and returns its JSON value; promises are awaited.
  async eval(expression) {
    const r = await this.send('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true, userGesture: false });
    if (r.exceptionDetails) {
      throw new Error(`page eval failed: ${(r.exceptionDetails.exception && r.exceptionDetails.exception.description) || r.exceptionDetails.text}`);
    }
    return r.result.value;
  }
  async navigate(url) {
    const loaded = new Promise((resolve) => {
      const fn = () => {
        const list = this.listeners.get('Page.loadEventFired');
        list.splice(list.indexOf(fn), 1);
        resolve();
      };
      this.on('Page.loadEventFired', fn);
    });
    const r = await this.send('Page.navigate', { url });
    if (r.errorText) throw new Error(`navigate ${url}: ${r.errorText}`);
    await Promise.race([loaded, sleep(10000)]);
  }
  // Polls an expression until it is truthy; returns its value.
  async waitFor(expression, { ms = 5000, step = 25 } = {}) {
    const end = Date.now() + ms;
    for (;;) {
      const v = await this.eval(expression).catch(() => undefined);
      if (v) return v;
      if (Date.now() > end) throw new Error(`timeout waiting for: ${expression}`);
      await sleep(step);
    }
  }
  // Two animation frames, so queued rAF work has run and been painted.
  frames(n = 2) {
    return this.eval(`new Promise((r) => { let n = ${n}; const f = () => (--n <= 0 ? r(true) : requestAnimationFrame(f)); requestAnimationFrame(f); })`);
  }
  // ---- input ----
  mouse(type, x, y, { button = 'none', buttons = 0, clickCount = 0, modifiers = 0 } = {}) {
    return this.send('Input.dispatchMouseEvent', { type, x, y, button, buttons, clickCount, modifiers, pointerType: 'mouse' });
  }
  async click(x, y, { button = 'left', modifiers = 0 } = {}) {
    const buttons = button === 'left' ? 1 : button === 'right' ? 2 : 4;
    await this.mouse('mousePressed', x, y, { button, buttons, clickCount: 1, modifiers });
    await this.mouse('mouseReleased', x, y, { button, buttons: 0, clickCount: 1, modifiers });
  }
  wheel(x, y, deltaX, deltaY, { modifiers = 0 } = {}) {
    return this.send('Input.dispatchMouseEvent', { type: 'mouseWheel', x, y, deltaX, deltaY, modifiers, pointerType: 'mouse' });
  }
  // modifiers: 1 Alt, 2 Ctrl, 4 Meta, 8 Shift (the DevTools protocol's bit order).
  async key(key, code, { modifiers = 0, text, windowsVirtualKeyCode = 0, up = true } = {}) {
    // No nativeVirtualKeyCode: a Windows code passed as the native one is a different key on macOS
    // and can fire a browser accelerator (it opened a settings tab in testing).
    const base = { key, code, modifiers, windowsVirtualKeyCode };
    await this.send('Input.dispatchKeyEvent', { type: text ? 'keyDown' : 'rawKeyDown', ...base, ...(text ? { text, unmodifiedText: text } : {}) });
    if (up) await this.send('Input.dispatchKeyEvent', { type: 'keyUp', ...base });
  }
  // Sends this page's downloads to `dir` and records them in `this.downloads`
  // ({ guid, url, suggestedFilename, state }), so that a test can wait for one and read the file.
  async captureDownloads(dir) {
    this.downloads = [];
    const begin = (p) => this.downloads.push({ guid: p.guid, url: p.url, suggestedFilename: p.suggestedFilename, state: 'inProgress' });
    const progress = (p) => {
      const d = this.downloads.find((x) => x.guid === p.guid);
      if (d) d.state = p.state;
    };
    this.on('Page.downloadWillBegin', begin);
    this.on('Page.downloadProgress', progress);
    await this.send('Page.setDownloadBehavior', { behavior: 'allow', downloadPath: dir });
  }
  // The centre of the first element matching `selector`, in CSS pixels of the viewport.
  center(selector) {
    return this.eval(`(() => { const r = document.querySelector(${JSON.stringify(selector)}).getBoundingClientRect(); return { x: r.left + r.width / 2, y: r.top + r.height / 2 }; })()`);
  }
  async clickOn(selector) {
    const { x, y } = await this.center(selector);
    await this.click(x, y);
  }
  async close() {
    try {
      await fetch(`http://127.0.0.1:${this.browser.port}/json/close/${this.targetId}`);
    } catch { /* browser already gone */ }
    try {
      this.ws.close();
    } catch { /* already closed */ }
  }
}

// Starts a headless browser on a random DevTools port (127.0.0.1 only).
// Returns { port, newPage(), close() }.
export async function launchChrome({ executable = findChrome(), args = [], tmpRoot = os.tmpdir() } = {}) {
  if (!executable) throw new Error('no Chrome/Chromium found; set KEYHOLE_CHROME');
  const userDataDir = await mkdtemp(path.join(tmpRoot, 'keyhole-chrome-'));
  const proc = spawn(executable, [
    '--headless=new', '--remote-debugging-port=0', '--remote-debugging-address=127.0.0.1', `--user-data-dir=${userDataDir}`,
    '--no-first-run', '--no-default-browser-check', '--disable-background-networking', '--disable-component-update',
    '--disable-sync', '--disable-extensions', '--metrics-recording-only', '--mute-audio', '--password-store=basic',
    '--use-mock-keychain', '--window-size=1280,900', ...args, 'about:blank',
  ], { stdio: 'ignore' });
  let exited = false;
  proc.on('exit', () => { exited = true; });
  const browser = {
    proc, port: 0, userDataDir, pages: [],
    async newPage() {
      const t = await (await fetch(`http://127.0.0.1:${browser.port}/json/new?about:blank`, { method: 'PUT' })).json();
      const ws = new WebSocket(t.webSocketDebuggerUrl);
      await new Promise((resolve, reject) => {
        ws.onopen = resolve;
        ws.onerror = () => reject(new Error('cannot attach to the page'));
      });
      const page = new Page(ws, t.id, browser);
      await page.send('Page.enable');
      await page.send('Runtime.enable');
      browser.pages.push(page);
      return page;
    },
    async close() {
      for (const p of browser.pages) {
        try {
          p.ws.close();
        } catch { /* already closed */ }
      }
      if (!exited) {
        proc.kill('SIGTERM');
        for (let i = 0; i < 40 && !exited; i++) await sleep(50);
        if (!exited) proc.kill('SIGKILL');
        for (let i = 0; i < 20 && !exited; i++) await sleep(50);
      }
      await rm(userDataDir, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
    },
  };
  try {
    const portFile = path.join(userDataDir, 'DevToolsActivePort');
    for (let i = 0; i < 400 && !browser.port; i++) {
      if (exited) throw new Error('the browser exited during start-up');
      try {
        const n = Number((await readFile(portFile, 'utf8')).split('\n')[0]);
        if (n > 0) browser.port = n;
      } catch { /* not written yet */ }
      if (!browser.port) await sleep(25);
    }
    if (!browser.port) throw new Error('the browser did not report a DevTools port');
    for (let i = 0; i < 100; i++) {
      try {
        if ((await fetch(`http://127.0.0.1:${browser.port}/json/version`)).ok) return browser;
      } catch { /* not listening yet */ }
      await sleep(50);
    }
    throw new Error('the DevTools endpoint did not answer');
  } catch (e) {
    await browser.close();
    throw e;
  }
}
