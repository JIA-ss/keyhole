// Web/app.js reconnect policy, Web/ui.js string tables and banner rules, and static checks that
// the pages obey the server's Content-Security-Policy (docs/design.md 5.1, 7.4, 10). Pure tests.
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, readdirSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import path from 'node:path';
import { Backoff, closeAction, statusAction, controllerFrom, TOO_MANY_RETRY_MS } from '../Web/app.js';
import { STRINGS, pickLocale, translator, bannersFor, inputAllowed, serverViewOnly, formatStats, targetCursor } from '../Web/ui.js';

const WEB = path.join(path.dirname(fileURLToPath(import.meta.url)), '..', 'Web');
const read = (name) => readFileSync(path.join(WEB, name), 'utf8');

test('only an active takeover controller can display a recognized cursor', () => {
  const state = { session: 'ok', capture: 'running', mode: 'takeover', input: 'on', cursor: 'text' };
  assert.equal(targetCursor(state, true), 'text');
  assert.equal(targetCursor(state, false), '');
  for (const change of [{ cursor: undefined }, { cursor: 'url(private.png)' }, { mode: 'background' },
    { session: 'locked' }, { capture: 'paused' }, { input: 'view_only' }]) {
    assert.equal(targetCursor({ ...state, ...change }, true), '');
  }
});

// ---- reconnect ----------------------------------------------------------------------------

test('backoff: 0.5 / 1 / 2 / 4 / 8 s, capped at 10 s with jitter', () => {
  const none = new Backoff({ random: () => 0 });
  assert.deepEqual([1, 2, 3, 4, 5, 6, 7].map(() => none.next()), [500, 1000, 2000, 4000, 8000, 8000, 8000]);
  none.reset();
  assert.equal(none.next(), 500);
  const full = new Backoff({ random: () => 1 });
  assert.deepEqual([1, 2, 3, 4, 5, 6].map(() => full.next()), [625, 1250, 2500, 5000, 10000, 10000]);
  const real = new Backoff();
  for (let i = 0; i < 50; i++) {
    const d = real.next();
    assert.ok(d >= 500 && d <= 10000);
  }
});

test('after a close: probe /api/status, except for a logout and an unsupported version', () => {
  assert.equal(closeAction({ code: 1006 }), 'probe'); // closed before open, or abnormal
  assert.equal(closeAction({ code: 4001 }), 'probe'); // expired / revoked / password changed
  assert.equal(closeAction({ code: 4001, bye: 'expired' }), 'probe');
  assert.equal(closeAction({ code: 4001, bye: 'password_changed' }), 'probe');
  assert.equal(closeAction({ code: 4003, bye: 'shutdown' }), 'probe');
  assert.equal(closeAction({ code: 1000 }), 'probe');
  assert.equal(closeAction({ code: 1008 }), 'probe');
  assert.equal(closeAction({ code: 4001, bye: 'logout' }), 'login');
  assert.equal(closeAction({ code: 4004 }), 'version');
});

test('status probe: 401 -> login, 503 -> wait 10 s, 200 -> reconnect, anything else -> backoff', () => {
  assert.deepEqual(statusAction(401), { kind: 'login' });
  assert.deepEqual(statusAction(503), { kind: 'wait', delayMs: 10000 });
  assert.equal(TOO_MANY_RETRY_MS, 10000);
  assert.deepEqual(statusAction(200), { kind: 'reconnect' });
  for (const s of [0, 421, 404, 500, 502]) assert.deepEqual(statusAction(s), { kind: 'backoff' }, String(s));
});

test('controller: taken from state.controller', () => {
  const hello = { role: 'control' };
  assert.equal(controllerFrom(true, hello, { controller: false }), false);
  assert.equal(controllerFrom(false, hello, { controller: true }), true);
  assert.equal(controllerFrom(true, hello, { controller: null }), false);
  assert.equal(controllerFrom(true, hello, {}), true); // field absent: keep what hello said
  assert.equal(controllerFrom(false, { logId: 's2' }, { controller: 's2' }), true);
  assert.equal(controllerFrom(true, { logId: 's2' }, { controller: 's3' }), false);
  assert.equal(controllerFrom(true, hello, { controller: 's3' }), true); // no id to compare with
  assert.equal(controllerFrom(false, hello, { controller: 'you' }), true);
  assert.equal(controllerFrom(true, hello, { controller: 'other' }), false);
  assert.equal(controllerFrom(true, hello, { controller: 'none' }), false);
});

// ---- strings ------------------------------------------------------------------------------

test('strings: zh-CN has exactly the keys of en, with the same placeholders', () => {
  const en = STRINGS.en;
  const zh = STRINGS['zh-CN'];
  assert.deepEqual(Object.keys(zh).sort(), Object.keys(en).sort());
  const holes = (s) => (s.match(/\{[a-z]+\}/g) || []).sort();
  for (const k of Object.keys(en)) {
    assert.ok(en[k].trim().length > 0, k);
    assert.ok(zh[k].trim().length > 0, k);
    assert.deepEqual(holes(zh[k]), holes(en[k]), k);
  }
});

test('strings: every note reason of design 5.5 has a message', () => {
  const reasons = ['policy_chord', 'policy_key', 'outside_target', 'blocked_window', 'right_click_off', 'not_controller',
    'view_only', 'locked', 'no_permission', 'stale_geom', 'local_user_active', 'newline_removed', 'text_rejected',
    'drag_unsupported', 'side_effect', 'rate', 'input_overflow', 'secure_input', 'control_taken', 'busy'];
  for (const r of reasons) for (const loc of ['en', 'zh-CN']) assert.ok(STRINGS[loc][`note.${r}`], `${loc} ${r}`);
});

test('strings: every clip note reason and new paste reason of docs/transfer.md T4.3 has a message', () => {
  const reasons = ['clip_concealed', 'clip_denied', 'clip_too_large', 'clip_unreadable', 'clip_refused', 'clip_unsupported', 'clip_rate',
    'bad_upload', 'bad_image', 'paste_busy'];
  for (const r of reasons) for (const loc of ['en', 'zh-CN']) assert.ok(STRINGS[loc][`note.${r}`], `${loc} ${r}`);
});

test('strings: every data-i18n key used in index.html exists', () => {
  const html = read('index.html');
  const keys = [...html.matchAll(/data-i18n(?:-title)?="([^"]+)"/g)].map((m) => m[1]);
  assert.ok(keys.length >= 8);
  for (const k of keys) assert.ok(Object.hasOwn(STRINGS.en, k), k);
});

test('locale: Chinese for zh*, English otherwise, first supported language wins', () => {
  assert.equal(pickLocale(['zh-CN', 'en']), 'zh-CN');
  assert.equal(pickLocale(['zh-TW']), 'zh-CN');
  assert.equal(pickLocale('zh'), 'zh-CN');
  assert.equal(pickLocale(['en-US', 'zh-CN']), 'en');
  assert.equal(pickLocale(['fr-FR', 'zh-Hans-CN']), 'zh-CN');
  assert.equal(pickLocale(['de-DE']), 'en');
  assert.equal(pickLocale([]), 'en');
  assert.equal(pickLocale(undefined), 'en');
});

test('translator: parameters, fallback to English, unknown keys', () => {
  const zh = translator('zh-CN');
  const en = translator('en');
  assert.equal(en('status.retry_in', { s: 4 }), 'Connection lost. Retrying in 4 s…');
  assert.equal(zh('status.retry_in', { s: 4 }), '连接已断开，4 秒后重试…');
  assert.equal(translator('xx')('btn.fit'), 'Fit');
  assert.equal(en('no.such.key'), 'no.such.key');
  assert.equal(en('toString'), 'toString');
  assert.equal(formatStats(en, { fps: 29.6, kbps: 2345, rttMs: 15.6, latencyMs: 41.4 }),
    '30 fps · 2.3 Mbit/s · Round trip 16 ms · Capture to draw ≈41 ms');
  assert.equal(formatStats(en, { fps: 12, kbps: 640, latencyMs: null }), '12 fps · 640 kbit/s');
  assert.equal(formatStats(zh, { fps: 12, kbps: NaN, rttMs: 0, latencyMs: 8 }), '12 帧/秒 · 连接往返 0 毫秒 · 采集到绘制 ≈8 毫秒');
});

// ---- banners and input rights -------------------------------------------------------------

const hello = (o = {}) => ({ t: 'hello', v: 1, role: 'control', conn: 'https', caps: { input: true }, ...o });
const state = (o = {}) => ({ t: 'state', target: 'visible', session: 'ok', perm: { capture: true, input: true }, capture: 'running', input: 'on', mode: 'background', controller: true, viewers: 0, ...o });
const ids = (list) => list.map((b) => b.key.replace('banner.', ''));

test('input is forwarded only by the controller of an input-capable, unlocked session', () => {
  assert.equal(inputAllowed(hello(), state(), true), true);
  assert.equal(inputAllowed(hello(), state(), false), false);
  assert.equal(inputAllowed(hello(), state({ input: 'view_only' }), true), false);
  assert.equal(inputAllowed(hello(), state({ input: 'paused' }), true), false);
  assert.equal(inputAllowed(hello(), state({ input: 'no_permission' }), true), false);
  assert.equal(inputAllowed(hello(), state({ input: 'no_panel_guard' }), true), false);
  assert.equal(inputAllowed(hello(), state({ input: 'cleartext_view_only' }), true), false);
  assert.equal(inputAllowed(hello(), state({ session: 'locked' }), true), false);
  assert.equal(inputAllowed(hello({ caps: { input: false } }), state(), true), false);
  assert.equal(inputAllowed(null, state(), true), false);
  assert.equal(inputAllowed(hello(), null, true), false);
  assert.equal(serverViewOnly(hello(), state({ input: 'view_only' })), true);
  assert.equal(serverViewOnly(hello(), state({ input: 'cleartext_view_only' })), true);
  assert.equal(serverViewOnly(hello({ caps: { input: false } }), state()), true);
  assert.equal(serverViewOnly(hello(), state({ input: 'paused' })), false);
});

test('banners: quiet when everything is fine', () => {
  assert.deepEqual(bannersFor(hello(), state(), { isController: true }), []);
  assert.deepEqual(bannersFor(null, null, {}), []);
});

test('banners: unencrypted connection is permanent, also before the first state', () => {
  assert.deepEqual(ids(bannersFor(hello({ conn: 'cleartext' }), null, {})), ['cleartext']);
  assert.deepEqual(ids(bannersFor(hello({ conn: 'cleartext' }), state({ input: 'cleartext_view_only' }), {})), ['cleartext', 'input_cleartext_view_only']);
  assert.deepEqual(ids(bannersFor(hello({ conn: 'loopback' }), state(), { isController: true })), []);
});

test('banners: target states of design section 8, Restore only for a controller who may send input', () => {
  let b = bannersFor(hello(), state({ target: 'not_running' }), { isController: true });
  assert.deepEqual(b, [{ id: 'target', key: 'banner.target_not_running', level: 'warn' }]);
  b = bannersFor(hello(), state({ target: 'hidden' }), { isController: true });
  assert.deepEqual(b, [{ id: 'target', key: 'banner.target_hidden', level: 'warn', action: 'restore' }]);
  b = bannersFor(hello(), state({ target: 'no_window' }), { isController: true });
  assert.deepEqual(b, [{ id: 'target', key: 'banner.target_no_window', level: 'warn', action: 'restore' }]);
  b = bannersFor(hello(), state({ target: 'no_window' }), { isController: false });
  assert.equal(b[0].action, undefined);
  b = bannersFor(hello(), state({ target: 'hidden', input: 'view_only' }), { isController: true });
  assert.equal(b[0].action, undefined);
  b = bannersFor(hello(), state({ target: 'hidden', perm: { capture: true, input: false } }), { isController: true });
  assert.equal(b[0].action, undefined);
});

test('banners: session, permission, capture and input states', () => {
  const c = { isController: true };
  assert.deepEqual(ids(bannersFor(hello(), state({ session: 'locked' }), c)), ['session_locked']);
  assert.deepEqual(ids(bannersFor(hello(), state({ session: 'off_console' }), c)), ['session_off_console']);
  assert.deepEqual(ids(bannersFor(hello(), state({ session: 'display_asleep' }), c)), ['session_display_asleep']);
  assert.deepEqual(ids(bannersFor(hello(), state({ session: 'unavailable' }), c)), ['session_unavailable']); // --hide-presence
  assert.deepEqual(ids(bannersFor(hello(), state({ perm: { capture: false, input: true }, capture: 'failed' }), c)), ['perm_capture']);
  assert.deepEqual(ids(bannersFor(hello(), state({ capture: 'failed' }), c)), ['capture_failed']);
  assert.deepEqual(ids(bannersFor(hello(), state({ capture: 'starting' }), c)), ['capture_starting']);
  assert.deepEqual(ids(bannersFor(hello(), state({ capture: 'paused' }), c)), []);
  assert.deepEqual(ids(bannersFor(hello(), state({ input: 'view_only' }), c)), ['input_view_only']);
  assert.deepEqual(ids(bannersFor(hello(), state({ input: 'paused' }), c)), ['input_paused']);
  assert.deepEqual(ids(bannersFor(hello(), state({ input: 'no_permission' }), c)), ['input_no_permission']);
  assert.deepEqual(ids(bannersFor(hello(), state({ input: 'no_panel_guard' }), c)), ['input_no_panel_guard']);
  assert.deepEqual(ids(bannersFor(hello(), state(), { isController: false })), ['not_controller']);
});

test('banners: blocked-window and JPEG fallback notices', () => {
  assert.deepEqual(ids(bannersFor(hello(), state(), { isController: true, masked: true })), ['masked']);
  assert.deepEqual(ids(bannersFor(hello(), state(), { isController: true, jpegFallback: true })), ['jpeg_fallback']);
  for (const b of bannersFor(hello({ conn: 'cleartext' }), state({ session: 'locked', target: 'hidden', input: 'paused' }), { masked: true, jpegFallback: true })) {
    assert.ok(STRINGS.en[b.key], b.key);
    assert.ok(['info', 'warn', 'error'].includes(b.level));
  }
});

// ---- the pages obey the CSP the server sends ----------------------------------------------
// default-src 'self'; connect-src 'self' ws://<H> wss://<H>; img-src 'self'; object-src 'none';
// frame-ancestors 'none'; base-uri 'none'; form-action 'self'

const FILES = ['login.html', 'login.css', 'index.html', 'app.css', 'app.js', 'proto.js', 'video.js', 'layout.js', 'input.js',
  'keymap.js', 'winkeys.js', 'ui.js', 'transfer.js', 'favicon.svg'];

test('Web/ holds exactly the files of the design', () => {
  assert.equal(FILES.length, 14); // the count docs/threat-model.md states
  assert.deepEqual(readdirSync(WEB).filter((f) => !f.startsWith('.')).sort(), [...FILES].sort());
});

test('pages: no inline script, no inline style, no event-handler attributes, no external resources', () => {
  for (const name of ['index.html', 'login.html']) {
    const html = read(name).replace(/<!--[\s\S]*?-->/g, '');
    assert.equal(/<script(?![^>]*\bsrc=)[^>]*>/i.test(html), false, `${name}: inline script`);
    assert.equal(/<style\b/i.test(html), false, `${name}: style element`);
    assert.equal(/\sstyle\s*=/i.test(html), false, `${name}: style attribute`);
    assert.equal(/\son[a-z]+\s*=/i.test(html), false, `${name}: event handler attribute`);
    assert.equal(/javascript:/i.test(html), false, `${name}: javascript: URL`);
    assert.equal(/(?:src|href|action)\s*=\s*["']?(?:[a-z][a-z0-9+.-]*:|\/\/)/i.test(html), false, `${name}: absolute URL`);
    assert.equal(/<(?:iframe|object|embed|base)\b/i.test(html), false, `${name}: forbidden element`);
    for (const m of html.matchAll(/(?:src|href)="([^"#?]+)"/g)) assert.ok(FILES.includes(m[1]), `${name}: ${m[1]} is not a Web/ file`);
  }
});

test('login page: script-less form that posts the password to /login', () => {
  const html = read('login.html').replace(/<!--[\s\S]*?-->/g, '');
  assert.equal(/<script/i.test(html), false);
  assert.match(html, /<form method="post" action="\/login"[^>]*>/);
  assert.match(html, /<input[^>]*\bname="password"[^>]*>/);
  const input = html.match(/<input[^>]*>/)[0];
  assert.match(input, /type="password"/);
  assert.match(input, /autocomplete="off"/);
  // the variant marker the server replaces occurs exactly once in the whole file
  assert.equal(read('login.html').split('<body class="login">').length - 1, 1);
  const css = read('login.css');
  for (const v of ['s-cleartext', 's-wrong', 's-limited', 's-no-lan']) assert.ok(css.includes(`.${v} `), v);
});

test('app page: module entry point, logout form, IME field and canvas', () => {
  const html = read('index.html');
  assert.match(html, /<script type="module" src="app\.js"><\/script>/);
  assert.match(html, /<form method="post" action="\/logout">/);
  assert.match(html, /<canvas id="screen"/);
  assert.match(html, /<textarea id="ime"/);
  for (const id of ['status', 'status-text', 'btn-reload', 'target-name', 'badge-role', 'badge-codec', 'stats', 'btn-control', 'btn-mode',
    'btn-paste', 'btn-fit', 'btn-actual', 'viewport', 'placeholder', 'drop-overlay', 'banners', 'toasts', 'dlg-take']) {
    assert.ok(html.includes(`id="${id}"`), id);
  }
});

test('scripts: dependency-free modules; no eval, no HTML injection, no inline styles, no storage, no foreign hosts', () => {
  for (const name of FILES.filter((f) => f.endsWith('.js'))) {
    const src = read(name);
    for (const m of src.matchAll(/^\s*import\s[^;]*?from\s+'([^']+)'/gm)) {
      assert.match(m[1], /^\.\/[a-z]+\.js$/, `${name}: import ${m[1]}`);
      assert.ok(FILES.includes(m[1].slice(2)), `${name}: import ${m[1]}`);
    }
    assert.equal(/\bimport\s*\(/.test(src), false, `${name}: dynamic import`);
    assert.equal(/\beval\s*\(|new\s+Function\b/.test(src), false, `${name}: eval`);
    assert.equal(/innerHTML|outerHTML|insertAdjacentHTML|document\.write/.test(src), false, `${name}: HTML injection`);
    assert.equal(/setAttribute\(\s*['"]style['"]|cssText/.test(src), false, `${name}: inline style`);
    assert.equal(/localStorage|sessionStorage|indexedDB|document\.cookie/.test(src), false, `${name}: storage`);
    assert.equal(/https?:\/\//.test(src.replace(/^\s*\/\/.*$/gm, '')), false, `${name}: absolute URL`);
  }
});

test('stylesheets and icon: no external resources, no scripts', () => {
  for (const name of ['app.css', 'login.css']) {
    const css = read(name);
    assert.equal(/@import|url\(/i.test(css), false, name);
    assert.equal(/expression\(|javascript:/i.test(css), false, name);
  }
  const svg = read('favicon.svg');
  assert.equal(/<script|href=|on[a-z]+=/i.test(svg), false);
});

test('no personal data, addresses or secrets in Web/', () => {
  for (const name of FILES) {
    const src = read(name);
    assert.equal(/\/Users\/|\/home\/[a-z]/.test(src), false, `${name}: home path`);
    assert.equal(/\b(?:\d{1,3}\.){3}\d{1,3}\b/.test(src), false, `${name}: IP address`);
    assert.equal(/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[a-z]{2,}/.test(src), false, `${name}: e-mail address`);
  }
});
