// Starts the real `keyhole` binary for protocol and browser tests. Dependency-free.
//
// Every instance gets its own state directory and log directory under the system temp directory
// (KEYHOLE_STATE_DIR, --log-dir), listens on 127.0.0.1 only, on a port that was free a moment
// before, and is killed when the test file ends. Nothing under the user's Library is read or
// written, and by default the server streams its built-in test pattern: no screen is captured and
// no input is delivered anywhere. (The capture tests pass `testPattern: false` and a fixture pid.)
import { spawn } from 'node:child_process';
import crypto from 'node:crypto';
import { existsSync, mkdtempSync, rmSync, copyFileSync, chmodSync } from 'node:fs';
import net from 'node:net';
import zlib from 'node:zlib';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { rawRequest } from './wsclient.mjs';

export const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..', '..');

// KEYHOLE_BIN overrides the debug build of this checkout.
export function findBinary() {
  const candidate = process.env.KEYHOLE_BIN || path.join(repoRoot, '.build', 'debug', 'keyhole');
  return existsSync(candidate) ? candidate : null;
}

// A copy of the executable in a directory of its own: { bin, remove() }.
//
// Why: macOS tells command-line screen-capture clients apart by executable path. Two `keyhole`
// processes started from the same file can get each other's capture (docs/deviations.md, M2), so a
// test that captures while another server may be running starts its server from a copy.
export function copyBinary(source = findBinary()) {
  if (!source) throw new Error('keyhole binary not found: run "swift build" first');
  const dir = mkdtempSync(path.join(os.tmpdir(), 'keyhole-bin-'));
  const bin = path.join(dir, 'keyhole');
  copyFileSync(source, bin);
  chmodSync(bin, 0o755);
  return { bin, remove: () => rmSync(dir, { recursive: true, force: true }) };
}

export const PASSWORD = 'correct horse battery';
export const LAN_PASSWORD = 'another long password';

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const live = new Set();
process.on('exit', () => {
  for (const child of live) {
    try {
      child.kill('SIGKILL');
    } catch { /* already gone */ }
  }
});

export function freePort() {
  return new Promise((resolve, reject) => {
    const s = net.createServer();
    s.on('error', reject);
    s.listen(0, '127.0.0.1', () => {
      const { port } = s.address();
      s.close(() => resolve(port));
    });
  });
}

// Runs one `keyhole` command to completion: { code, stdout, stderr }. `stdin` is written and closed.
export function runCli(args, { stateDir, stdin = '', env = {}, ms = 20000 } = {}) {
  const bin = findBinary();
  return new Promise((resolve, reject) => {
    const child = spawn(bin, args, {
      env: { PATH: process.env.PATH, TMPDIR: os.tmpdir(), ...(stateDir ? { KEYHOLE_STATE_DIR: stateDir } : {}), ...env },
      stdio: ['pipe', 'pipe', 'pipe'],
    });
    live.add(child);
    let stdout = '';
    let stderr = '';
    child.stdout.on('data', (d) => { stdout += d; });
    child.stderr.on('data', (d) => { stderr += d; });
    const timer = setTimeout(() => child.kill('SIGKILL'), ms);
    child.on('error', reject);
    child.on('close', (code, signal) => {
      clearTimeout(timer);
      live.delete(child);
      resolve({ code, signal, stdout, stderr });
    });
    child.stdin.on('error', () => {});
    child.stdin.end(stdin);
  });
}

export function makeStateDir() {
  return mkdtempSync(path.join(os.tmpdir(), 'keyhole-e2e-'));
}

// Starts `keyhole serve`. Options:
//   args          extra serve arguments
//   password      main password set through `keyhole set-password` on stdin (null: none)
//   lanPassword   LAN password, set the same way
//   testPattern, testHooks   the two test-only flags (both on by default)
//   stateDir      reuse a directory instead of creating one
//   target        what --target names (capture tests pass `pid:<fixture pid>`)
//   env           extra environment for `serve`
//   bin           the executable (default: findBinary())
// Resolves with { port, origin, host, stateDir, logDir, stderr(), exited, stop(), signal(name) }.
export async function startServer({
  args = [], password = PASSWORD, lanPassword = null, testPattern = true, testHooks = true, stateDir = null, env = {}, port = null,
  target = 'dev.keyhole.fixture', bin = findBinary(),
} = {}) {
  if (!bin) throw new Error('keyhole binary not found: run "swift build" first');
  const ownsDir = !stateDir;
  const dir = stateDir || makeStateDir();
  const logDir = path.join(dir, 'logs');
  if (password !== null) {
    const r = await runCli(['set-password'], { stateDir: dir, stdin: `${password}\n` });
    if (r.code !== 0) throw new Error(`set-password failed: ${r.stderr}`);
  }
  if (lanPassword !== null) {
    const r = await runCli(['set-password', '--lan'], { stateDir: dir, stdin: `${lanPassword}\n` });
    if (r.code !== 0) throw new Error(`set-password --lan failed: ${r.stderr}`);
  }

  let lastError = '';
  for (let attempt = 0; attempt < 5; attempt++) {
    const chosen = port ?? await freePort();
    const child = spawn(bin, [
      'serve', '--target', target, '--port', String(chosen), '--log-dir', logDir,
      ...(testPattern ? ['--test-pattern'] : []), ...(testHooks ? ['--test-hooks'] : []), ...args,
    ], { env: { PATH: process.env.PATH, TMPDIR: os.tmpdir(), KEYHOLE_STATE_DIR: dir, ...env }, stdio: ['ignore', 'ignore', 'pipe'] });
    live.add(child);
    let stderr = '';
    let exit = null;
    child.stderr.on('data', (d) => { stderr += d; });
    const exited = new Promise((resolve) => child.on('close', (code, signal) => {
      exit = { code, signal };
      live.delete(child);
      resolve(exit);
    }));
    for (let i = 0; i < 400 && !exit && !stderr.includes('listening on http://'); i++) await sleep(25);
    if (!exit && stderr.includes('listening on http://')) {
      const server = {
        port: chosen, host: `127.0.0.1:${chosen}`, origin: `http://127.0.0.1:${chosen}`, stateDir: dir, logDir, child, exited,
        stderr: () => stderr,
        signal: (name) => child.kill(name),
        async stop() {
          if (!exit) {
            child.kill('SIGTERM');
            await Promise.race([exited, sleep(3000)]);
            if (!exit) {
              child.kill('SIGKILL');
              await exited;
            }
          }
          if (ownsDir) rmSync(dir, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
          return exit;
        },
      };
      return server;
    }
    if (!exit) {
      child.kill('SIGKILL');
      await exited;
    }
    lastError = stderr;
    // Another process took the probed port in the meantime: try another one.
    if (port !== null || !/already in use/.test(stderr)) break;
  }
  if (ownsDir) rmSync(dir, { recursive: true, force: true });
  const error = new Error(`keyhole serve did not start: ${lastError.trim()}`);
  error.stderr = lastError;
  throw error;
}

// One HTTP/1.1 request on its own connection: { status, headers, body (Buffer), text, setCookie[], closed }.
// `headers` replaces the defaults of the same name; a null value removes a default.
export async function http(server, { method = 'GET', path: target = '/', headers = {}, body = null, ms = 5000 } = {}) {
  const all = { Host: server.host, Connection: 'close', ...headers };
  const payload = body === null ? null : Buffer.from(body);
  if (payload && !('Content-Length' in all)) all['Content-Length'] = String(payload.length);
  const lines = Object.entries(all).filter(([, v]) => v !== null && v !== undefined).map(([k, v]) => `${k}: ${v}`);
  const head = Buffer.from(`${method} ${target} HTTP/1.1\r\n${lines.join('\r\n')}\r\n\r\n`, 'latin1');
  const r = await rawRequest({ port: server.port, request: payload ? Buffer.concat([head, payload]) : head, ms });
  const setCookie = [].concat(r.headers['set-cookie'] || []);
  return { ...r, text: r.body.toString('utf8'), setCookie };
}

// POST /login as a browser on the server's own origin would. Returns the response plus
// `cookie`: the "name=value; name=value" text for later requests.
export async function signIn(server, { password = PASSWORD, headers = {}, origin = server.origin } = {}) {
  const r = await http(server, {
    method: 'POST', path: '/login', body: `password=${encodeURIComponent(password)}`,
    headers: { Origin: origin, 'Content-Type': 'application/x-www-form-urlencoded', ...headers },
  });
  return { ...r, cookie: r.setCookie.map((c) => c.split(';')[0]).join('; ') };
}

// Moves the server clock (needs --test-hooks) in steps of at most 20 s: below the 30 s write-stall
// limit and the 45 s WebSocket silence limit, so those rules fire only when a test wants them to.
// `between` runs after every step.
export async function advanceClock(server, seconds, between = async () => {}) {
  let left = seconds;
  while (left > 0) {
    const step = Math.min(20, left);
    const r = await http(server, { method: 'POST', path: `/api/test/clock?advance=${step}`, body: '' });
    if (r.status !== 200) throw new Error(`clock advance failed: ${r.status}`);
    left -= step;
    await between();
  }
}

// ---- transfer (docs/transfer.md) -------------------------------------------------------------

// A pasteboard name of this run's own for `--test-pasteboard` (and the fixture's `--pasteboard`).
// No test reads or writes the general pasteboard; the server releases the named one when it stops.
export function testPasteboardName() {
  return `dev.keyhole.test.${crypto.randomBytes(8).toString('hex')}`;
}

// POST /transfer/put as the page does: the session cookie, the server's own Origin, the bytes as
// the body. Resolves with the response of `http` plus `json` (the parsed body, or null) and `id`.
export async function upload(server, cookie, { kind = 'file', name = 'upload.bin', body = 'x', query = null, headers = {}, origin = server.origin, ms = 15000 } = {}) {
  const target = query ?? `kind=${kind}${name === null ? '' : `&name=${encodeURIComponent(name)}`}`;
  const r = await http(server, {
    method: 'POST', path: `/transfer/put?${target}`, body, ms,
    headers: { ...(cookie ? { Cookie: cookie } : {}), Origin: origin, 'Content-Type': 'application/octet-stream', ...headers },
  });
  let json = null;
  try { json = JSON.parse(r.text); } catch { /* not JSON */ }
  return { ...r, json, id: json && typeof json.id === 'string' ? json.id : null };
}

// GET /transfer/get/<token> with the session cookie.
export function download(server, cookie, token, { headers = {}, method = 'GET', ms = 15000 } = {}) {
  return http(server, { method, path: `/transfer/get/${token}`, ms, headers: { ...(cookie ? { Cookie: cookie } : {}), ...headers } });
}

// The test hooks of T10.2 (need --test-hooks; the pasteboard writes need --test-pasteboard).
// `pasteboardState` is what the named pasteboard holds, as sizes and hashes; `pasteboardDo` writes
// known content as a foreign application would, or sets `access` / `local-idle`; `transferState` is
// the stored uploads and live tokens, without ids, names or tokens.
export async function pasteboardState(server) {
  return JSON.parse((await http(server, { path: '/api/test/pasteboard' })).text);
}
export async function pasteboardDo(server, query) {
  const r = await http(server, { method: 'POST', path: `/api/test/pasteboard?${query}`, body: '' });
  if (r.status !== 200) throw new Error(`pasteboard?${query} failed: ${r.status} ${r.text}`);
}
export async function transferState(server) {
  return JSON.parse((await http(server, { path: '/api/test/transfer' })).text);
}

export const PNG_SIGNATURE = Buffer.from([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);

// A valid RGB PNG of w x h pixels whose bytes depend on `seed`.
export function makePng(w = 3, h = 2, seed = 1) {
  const crcTable = Array.from({ length: 256 }, (_, n) => {
    let c = n;
    for (let k = 0; k < 8; k++) c = c & 1 ? 0xEDB88320 ^ (c >>> 1) : c >>> 1;
    return c >>> 0;
  });
  const crc32 = (buf) => {
    let c = 0xFFFFFFFF;
    for (const b of buf) c = crcTable[(c ^ b) & 0xFF] ^ (c >>> 8);
    return (c ^ 0xFFFFFFFF) >>> 0;
  };
  const chunk = (type, data) => {
    const body = Buffer.concat([Buffer.from(type, 'latin1'), data]);
    const out = Buffer.alloc(8 + body.length);
    out.writeUInt32BE(data.length, 0);
    body.copy(out, 4);
    out.writeUInt32BE(crc32(body), 4 + body.length);
    return out;
  };
  const header = Buffer.alloc(13);
  header.writeUInt32BE(w, 0);
  header.writeUInt32BE(h, 4);
  header[8] = 8; // bit depth
  header[9] = 2; // RGB
  const rows = Buffer.alloc(h * (1 + 3 * w));
  for (let y = 0; y < h; y++) {
    for (let x = 0; x < 3 * w; x++) rows[y * (1 + 3 * w) + 1 + x] = (seed * 37 + y * 91 + x * 17) & 0xFF;
  }
  return Buffer.concat([PNG_SIGNATURE, chunk('IHDR', header), chunk('IDAT', zlib.deflateSync(rows)), chunk('IEND', Buffer.alloc(0))]);
}

// The 20-byte header of a binary frame (design 5.4), little endian.
export function frameHeader(buffer) {
  return {
    type: buffer.readUInt8(0), flags: buffer.readUInt8(1), epoch: buffer.readUInt16LE(2), seq: buffer.readUInt32LE(4),
    captureTsMs: buffer.readDoubleLE(8), geomId: buffer.readUInt32LE(16), payload: buffer.subarray(20),
  };
}
