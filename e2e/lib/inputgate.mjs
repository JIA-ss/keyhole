// The gate of the tier 3 tests (docs/design.md section 16): they deliver real input events, to the
// repository's own KeyholeFixture only, and need the Accessibility and event-posting permissions.
//
//   KEYHOLE_INPUT=1 unset      the tests are skipped (a plain `node --test e2e/` never posts an event)
//   KEYHOLE_INPUT=1, no grant  one line "SKIPPED: Accessibility not granted" and exit code 77
//   KEYHOLE_INPUT=1, granted   the tests run
//
// The permissions are read with `keyhole doctor --json`, which never shows a prompt.
import { rmSync } from 'node:fs';
import { findBinary, makeStateDir, runCli } from './server.mjs';
import { findFixture } from './fixture.mjs';

export const SKIP_CODE = 77;
export const SKIP_ACCESSIBILITY = 'SKIPPED: Accessibility not granted';
export const SKIP_POST_EVENTS = 'SKIPPED: event posting not granted';

// { accessibility, postEvents, capture } as `doctor` reports them.
export async function readPermissions() {
  const stateDir = makeStateDir();
  try {
    const r = await runCli(['doctor', '--json'], { stateDir });
    const checks = JSON.parse(r.stdout).checks;
    const ok = (name) => checks.some((c) => c.name === name && c.level === 'ok');
    return { accessibility: ok('accessibility'), postEvents: ok('post-events'), capture: ok('screen-recording') };
  } finally {
    rmSync(stateDir, { recursive: true, force: true });
  }
}

// Resolves with the `skip` value for node:test (false = run). When the tests were asked for but the
// permissions are missing, a file that is run directly (`node e2e/input.test.mjs`) prints the line
// and exits with 77; under the `node --test` runner, which would report a child that exits with 77
// as a failed test, the line becomes the skip reason of every test instead.
export async function inputGate({ needsChrome = false, findChrome = null } = {}) {
  if (process.env.KEYHOLE_INPUT !== '1') return 'set KEYHOLE_INPUT=1 to run the input delivery tests (scripts/test-input.sh)';
  if (!findBinary() || !findFixture()) return 'binaries not found: run "swift build" first';
  const permissions = await readPermissions();
  const missing = !permissions.accessibility ? SKIP_ACCESSIBILITY : !permissions.postEvents ? SKIP_POST_EVENTS : null;
  if (missing) {
    if (process.env.NODE_TEST_CONTEXT) return missing;
    console.log(missing);
    process.exit(SKIP_CODE);
  }
  if (!permissions.capture) return 'the Screen Recording permission is missing (the geometry a click refers to comes from capture)';
  if (needsChrome && findChrome && !findChrome()) return 'no Chrome/Chromium found';
  return false;
}

// Reads the fixture's own event log (JSON lines): every event the fixture received.
export function fixtureEvents(readFileSync, file, type = null) {
  let text = '';
  try { text = readFileSync(file, 'utf8'); } catch { return []; }
  const out = [];
  for (const line of text.split('\n')) {
    if (!line) continue;
    try {
      const event = JSON.parse(line);
      if (!type || event.type === type) out.push(event);
    } catch { /* a line still being written */ }
  }
  return out;
}

// The process id of the application macOS itself calls frontmost (`lsappinfo`), or null. This is
// the system's view. An application that received a pid-routed click may *believe* it is active
// (NSApp.isActive turns true; documented in the README under the background path) while the
// system's front application, the menu bar and the real key focus stay where they were.
export function systemFrontPid(execFileSync) {
  try {
    const asn = execFileSync('/usr/bin/lsappinfo', ['front'], { encoding: 'utf8' }).trim();
    const info = execFileSync('/usr/bin/lsappinfo', ['info', '-only', 'pid', asn], { encoding: 'utf8' });
    const m = /"pid"\s*=\s*(\d+)/.exec(info);
    return m ? Number(m[1]) : null;
  } catch {
    return null;
  }
}
