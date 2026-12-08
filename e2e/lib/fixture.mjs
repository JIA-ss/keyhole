// Starts the repository's own KeyholeFixture application for capture tests and talks to it over
// its standard input and output: one command per line in, one JSON line per command out.
//
// The fixture is the only window a capture test may put on the screen. It never becomes the
// active application, exits when its standard input closes (so a test that dies leaves nothing
// behind) and exits by itself after `lifetime` seconds whatever happens.
import { spawn } from 'node:child_process';
import { existsSync } from 'node:fs';
import path from 'node:path';
import { repoRoot } from './server.mjs';

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const live = new Set();
process.on('exit', () => {
  for (const child of live) {
    try {
      child.kill('SIGKILL');
    } catch { /* already gone */ }
  }
});

export function findFixture() {
  const candidate = process.env.KEYHOLE_FIXTURE_BIN || path.join(repoRoot, '.build', 'debug', 'KeyholeFixture');
  return existsSync(candidate) ? candidate : null;
}

// Options: role ('main' | 'occluder'), frame [x, y, w, h] in global top-left points, color [r, g, b]
// (occluder), log (path of the event log), lifetime (seconds), floating (window above normal ones),
// pasteboard (the named pasteboard its "Copy" and "Paste" use; without it the general one, which no
// test may touch) and clip (what "Copy" writes: text, image, file, files, concealed, unreadable, none).
// Resolves with { pid, ready, state, cmd(text), stop() } once the fixture printed its ready line.
export async function startFixture({
  role = 'main', frame = [1860, 80, 640, 480], color = null, log = null, lifetime = 300, floating = false, titled = false,
  pasteboard = null, clip = null, executable = null, regular = false,
} = {}) {
  const bin = executable ?? findFixture();
  if (!bin) throw new Error('KeyholeFixture binary not found: run "swift build" first');
  const args = ['--role', role, '--frame', frame.join(','), '--lifetime', String(lifetime)];
  if (color) args.push('--color', color.join(','));
  if (log) args.push('--log', log);
  if (floating) args.push('--floating');
  if (regular) args.push('--regular');
  if (titled) args.push('--titled', '--regular');
  if (pasteboard) args.push('--pasteboard', pasteboard);
  if (clip) args.push('--clip', clip);
  const child = spawn(bin, args, { env: { PATH: process.env.PATH }, stdio: ['pipe', 'pipe', 'pipe'] });
  live.add(child);
  let exit = null;
  let stderr = '';
  let pending = '';
  const lines = [];
  const waiters = [];
  child.stderr.on('data', (d) => { stderr += d; });
  child.stdout.on('data', (d) => {
    pending += d;
    let i;
    while ((i = pending.indexOf('\n')) >= 0) {
      const text = pending.slice(0, i);
      pending = pending.slice(i + 1);
      let json = null;
      try { json = JSON.parse(text); } catch { /* not a reply */ }
      if (!json) continue;
      const w = waiters.shift();
      if (w) w(json); else lines.push(json);
    }
  });
  child.stdin.on('error', () => {});
  const exited = new Promise((resolve) => child.on('close', (code, signal) => {
    exit = { code, signal };
    live.delete(child);
    for (const w of waiters.splice(0)) w(null);
    resolve(exit);
  }));
  const nextLine = (ms = 5000) => new Promise((resolve, reject) => {
    if (lines.length) { resolve(lines.shift()); return; }
    if (exit) { reject(new Error(`fixture exited: ${stderr.trim()}`)); return; }
    const timer = setTimeout(() => {
      const i = waiters.indexOf(w);
      if (i >= 0) waiters.splice(i, 1);
      reject(new Error('fixture: no reply'));
    }, ms);
    const w = (json) => {
      clearTimeout(timer);
      if (json) resolve(json); else reject(new Error(`fixture exited: ${stderr.trim()}`));
    };
    waiters.push(w);
  });

  const ready = await nextLine(10000);
  if (!ready.ready) throw new Error('fixture: no ready line');
  const fixture = {
    pid: child.pid, ready, state: ready, exited,
    // Sends one command and resolves with the fixture's state after it: the reply carries the
    // window ids, frames and the expected colour of every region.
    async cmd(text) {
      child.stdin.write(`${text}\n`);
      const reply = await nextLine();
      if (reply.ok === false) throw new Error(`fixture: '${text}' failed: ${reply.error}`);
      fixture.state = reply;
      return reply;
    },
    async stop() {
      if (!exit) {
        child.stdin.end();
        await Promise.race([exited, sleep(2000)]);
        if (!exit) {
          child.kill('SIGKILL');
          await exited;
        }
      }
      return exit;
    },
  };
  return fixture;
}
