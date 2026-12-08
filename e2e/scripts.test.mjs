// The repository's shell scripts, as far as they can run without permissions, servers or a browser.
//
// Added by the build and repository hygiene review, as regression tests for what it found:
// - scripts/gen-web-assets.sh word-split the output of `find`: in a checkout whose path contains a
//   space it reported every asset as out of date, and without --check it rewrote
//   Sources/KeyholeHost/Generated/WebAssets.generated.swift with broken names and empty contents
//   while exiting with 0;
// - scripts/sign.sh tried to unlock a keychain that a one-time identity had already deleted, and
//   scripts/install.sh removed the installed app before it knew that the new one could be signed;
// - the LaunchAgent had no log file, and install.sh loaded it before a password existed.
// Nothing here signs with a real identity, touches a keychain or talks to launchd: the scripts run
// with a temporary HOME and a temporary signing directory, and install.sh only with --dry-run.
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const generated = path.join('Sources', 'KeyholeHost', 'Generated', 'WebAssets.generated.swift');

// A copy of the three things the generator touches, under `parent/<name>`.
function checkoutCopy(parent, name) {
  const root = path.join(parent, name);
  mkdirSync(path.join(root, 'scripts'), { recursive: true });
  mkdirSync(path.dirname(path.join(root, generated)), { recursive: true });
  cpSync(path.join(repoRoot, 'scripts', 'gen-web-assets.sh'), path.join(root, 'scripts', 'gen-web-assets.sh'));
  cpSync(path.join(repoRoot, 'Web'), path.join(root, 'Web'), { recursive: true });
  cpSync(path.join(repoRoot, generated), path.join(root, generated));
  return root;
}

function run(root, args = []) {
  return spawnSync('/bin/bash', [path.join(root, 'scripts', 'gen-web-assets.sh'), ...args], {
    env: { PATH: process.env.PATH, TMPDIR: os.tmpdir() }, encoding: 'utf8',
  });
}

test('gen-web-assets.sh --check: the embedded web client of this checkout is up to date', () => {
  const r = run(repoRoot, ['--check']);
  assert.equal(r.status, 0, r.stderr);
});

test('gen-web-assets.sh works in a checkout whose path contains a space', () => {
  const parent = mkdtempSync(path.join(os.tmpdir(), 'keyhole-scripts-'));
  try {
    // The control: the same copy under a plain name is up to date.
    const plain = checkoutCopy(parent, 'plain');
    assert.equal(run(plain, ['--check']).status, 0, 'the copy itself is a faithful checkout');

    const spaced = checkoutCopy(parent, 'my projects');
    const before = readFileSync(path.join(spaced, generated), 'utf8');
    const check = run(spaced, ['--check']);
    assert.equal(check.status, 0, `--check must not depend on the checkout path:\n${check.stderr.slice(0, 600)}`);

    // Regenerating must reproduce the same table, not a table of path fragments with empty bodies.
    const write = run(spaced);
    assert.equal(write.status, 0, write.stderr.slice(0, 600));
    assert.equal(readFileSync(path.join(spaced, generated), 'utf8'), before, 'regenerating changes nothing');
  } finally {
    rmSync(parent, { recursive: true, force: true });
  }
});

// A bundle directory that sign.sh accepts as the fixture app, and a signing directory that says
// "one-time identity, key gone" (identity.env without a keychain next to it).
function onceSetup(parent) {
  const home = path.join(parent, 'home');
  const signing = path.join(parent, 'signing');
  const app = path.join(parent, 'KeyholeFixture.app');
  mkdirSync(home, { recursive: true });
  mkdirSync(signing, { recursive: true });
  mkdirSync(path.join(app, 'Contents', 'MacOS'), { recursive: true });
  writeFileSync(path.join(app, 'Contents', 'Info.plist'), `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>dev.keyhole.fixture</string>
<key>CFBundleExecutable</key><string>KeyholeFixture</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
`);
  cpSync('/usr/bin/true', path.join(app, 'Contents', 'MacOS', 'KeyholeFixture'));
  writeFileSync(path.join(signing, 'identity.env'), [
    'KEYHOLE_SIGNING_MODE=once',
    'KEYHOLE_SIGNING_IDENTITY="Keyhole Local Signing"',
    `KEYHOLE_LEAF_SHA1=${'AB'.repeat(20)}`,
    '',
  ].join('\n'));
  const env = { PATH: process.env.PATH, TMPDIR: os.tmpdir(), HOME: home, KEYHOLE_SIGNING_DIR: signing };
  return { home, signing, app, env };
}

function script(name, args, env) {
  return spawnSync('/bin/bash', [path.join(repoRoot, 'scripts', name), ...args], {
    env, encoding: 'utf8', timeout: 60_000, stdio: ['ignore', 'pipe', 'pipe'],
  });
}

test('sign.sh with a one-time identity whose key is gone: no keychain, a check or a clear refusal', () => {
  const parent = mkdtempSync(path.join(os.tmpdir(), 'keyhole-sign-'));
  try {
    const { app, env } = onceSetup(parent);

    const dry = script('sign.sh', [app, '--dry-run'], env);
    assert.equal(dry.status, 0, dry.stderr);
    assert.match(dry.stdout, /would check that .* carries the signature of the one-time identity/);
    assert.doesNotMatch(dry.stdout + dry.stderr, /unlock-keychain|codesign --force|--sign/,
      'a one-time identity is never asked to sign again');

    // A bundle the one-time identity did not sign (here: an ad-hoc signature, made without any
    // keychain) is refused with the reason, and stays untouched.
    const adhoc = spawnSync('/usr/bin/codesign', ['--force', '--sign', '-', app], { encoding: 'utf8' });
    assert.equal(adhoc.status, 0, adhoc.stderr);
    const before = spawnSync('/usr/bin/codesign', ['-d', '-r-', app], { encoding: 'utf8' });
    const refused = script('sign.sh', [app], env);
    assert.equal(refused.status, 1, refused.stdout + refused.stderr);
    assert.match(refused.stderr, /is not signed with the one-time identity/);
    assert.match(refused.stderr, /private key was deleted/);
    assert.doesNotMatch(refused.stdout + refused.stderr, /Unlocking|password prompt|SecKeychain/,
      'the missing keychain is not opened');
    const after = spawnSync('/usr/bin/codesign', ['-d', '-r-', app], { encoding: 'utf8' });
    assert.equal(after.stdout + after.stderr, before.stdout + before.stderr, 'the bundle is left as it was');
  } finally {
    rmSync(parent, { recursive: true, force: true });
  }
});

test('install.sh --dry-run: the copy is signed before the installed app and the agent are touched', () => {
  const parent = mkdtempSync(path.join(os.tmpdir(), 'keyhole-install-'));
  try {
    const { home, env } = onceSetup(parent);
    const r = script('install.sh', ['--dry-run'], env);
    assert.equal(r.status, 0, r.stderr);
    const out = r.stdout;
    const staged = out.indexOf('.Keyhole.app.installing --dry-run');
    const bootout = out.indexOf('launchctl bootout');
    const removed = out.indexOf(`rm -rf ${path.join(home, 'Applications', 'Keyhole.app')}`);
    assert.ok(staged >= 0 && bootout >= 0 && removed >= 0, out);
    assert.ok(staged < bootout && bootout < removed, `sign the copy, stop the agent, then replace:\n${out}`);
    assert.match(out, /mkdir -p .*Library\/Logs\/Keyhole/, 'the log directory of the agent is created');
    assert.equal(existsSync(path.join(home, 'Applications')), false, 'a dry run creates nothing');
    assert.equal(existsSync(path.join(home, 'Library')), false, 'a dry run creates nothing');
  } finally {
    rmSync(parent, { recursive: true, force: true });
  }
});

test('the LaunchAgent template: a log file for start failures, and no restart after exit code 0', () => {
  const parent = mkdtempSync(path.join(os.tmpdir(), 'keyhole-plist-'));
  try {
    const template = readFileSync(path.join(repoRoot, 'packaging', 'dev.keyhole.app.plist.in'), 'utf8');
    const filled = template.replaceAll('@APP@', '/Applications/Keyhole.app').replaceAll('@LOGS@', '/var/log/keyhole');
    assert.doesNotMatch(filled, /@[A-Z]+@/, 'install.sh fills every placeholder');
    const file = path.join(parent, 'agent.plist');
    writeFileSync(file, filled);
    const json = spawnSync('/usr/bin/plutil', ['-convert', 'json', '-o', '-', file], { encoding: 'utf8' });
    assert.equal(json.status, 0, json.stderr);
    const plist = JSON.parse(json.stdout);
    assert.equal(plist.StandardErrorPath, '/var/log/keyhole/agent.log');
    assert.equal(plist.StandardOutPath, '/var/log/keyhole/agent.log');
    assert.deepEqual(plist.KeepAlive, { SuccessfulExit: false });
    assert.equal(plist.LimitLoadToSessionType, 'Aqua');
    // The script substitutes both placeholders.
    const install = readFileSync(path.join(repoRoot, 'scripts', 'install.sh'), 'utf8');
    assert.match(install, /@APP@/);
    assert.match(install, /@LOGS@/);
  } finally {
    rmSync(parent, { recursive: true, force: true });
  }
});

test('the documents the design lists exist, and the README carries the statements it must', () => {
  const listed = ['README.md', 'SECURITY.md', 'LICENSE', 'docs/design.md', 'docs/deviations.md', 'docs/protocol.md',
    'docs/threat-model.md', 'docs/permissions.md', 'docs/testing.md', 'docs/caddy.md', 'docs/keys.md',
    'docs/roadmap.md', 'packaging/Caddyfile.example', 'README.zh-CN.md', 'docs/transfer.md'];
  for (const file of listed) assert.ok(existsSync(path.join(repoRoot, file)), `${file} exists`);

  // Every relative link of the README and of SECURITY.md leads to a file.
  for (const file of ['README.md', 'README.zh-CN.md', 'SECURITY.md']) {
    const text = readFileSync(path.join(repoRoot, file), 'utf8');
    for (const [, target] of text.matchAll(/\]\((?!https?:|#)([^)#]+)(?:#[^)]*)?\)/g)) {
      assert.ok(existsSync(path.join(repoRoot, target)), `${file} links to ${target}`);
    }
  }

  // docs/design.md section 17.
  const readme = readFileSync(path.join(repoRoot, 'README.md'), 'utf8').replace(/\s*\n>?\s*/g, ' ');
  for (const must of [
    'If the target app can run commands, browse the web or read files, the remote user can too; for such apps the password is equivalent to your macOS account.',
    'best-effort blocking of known default shortcuts',
    'Confinement is by event addressing on the background path',
    'Under takeover it is best-effort',
    "The target can display other apps' content inside its own windows",
    'The remote user can tell whether someone is at the Mac',
    '"view" is a UI role, not a privilege boundary',
    'Plain-HTTP access is readable and modifiable by anyone on that network path.',
  ]) assert.ok(readme.includes(must), `the README states: ${must}`);
  // Every --allow-* and --unsafe-* option of `keyhole help` is explained there.
  const help = spawnSync(path.join(repoRoot, '.build', 'debug', 'keyhole'), ['help'], { encoding: 'utf8' });
  if (help.status === 0) {
    const options = [...(help.stdout + help.stderr).matchAll(/^\s+(--(?:allow|unsafe)-[a-z-]+)/gm)].map((m) => m[1]);
    assert.ok(options.length >= 8, 'the help lists the options');
    for (const option of options) assert.ok(readme.includes(option), `the README explains ${option}`);
  }
  for (const never of ['sandboxed', 'cannot reach the rest of the Mac', 'no traces']) {
    assert.ok(!readme.toLowerCase().includes(never), `the README does not claim "${never}"`);
  }

  // No personal data in what is published: home directories, private addresses.
  for (const file of listed.filter((f) => f !== 'LICENSE')) {
    const text = readFileSync(path.join(repoRoot, file), 'utf8');
    assert.doesNotMatch(text, /\/Users\/[A-Za-z]/, `${file}: no home directory path`);
    assert.doesNotMatch(text, /\b(?:192\.168|10\.\d+|172\.(?:1[6-9]|2\d|3[01]))\.\d+\.\d+\b/, `${file}: no private address`);
  }
});

test('both READMEs say what stays off the viewing computer without promising concealment', () => {
  const en = readFileSync(path.join(repoRoot, 'README.md'), 'utf8').replace(/\s*\n>?\s*/g, ' ');
  const zh = readFileSync(path.join(repoRoot, 'README.zh-CN.md'), 'utf8').replace(/\s*\n>?\s*/g, '');
  // What it does not do is stated plainly, in both languages.
  for (const must of ['It is not hidden from software on that PC', 'It is not hidden from the network',
    'Use it only where you are permitted to', 'One Mac, one macOS version, a handful of actions']) {
    assert.ok(en.includes(must), `README.md states: ${must}`);
  }
  for (const must of ['那台电脑上的软件看得到它', '网络侧看得到这条连接', '只在你有权这么做的地方使用',
    '只有一台 Mac、一个系统版本、少量操作']) {
    assert.ok(zh.includes(must), `README.zh-CN.md states: ${must}`);
  }
  // Wording the design (section 17) rules out, and its equivalents.
  for (const never of ['stealth', 'undetectable', 'bypass monitoring', 'invisible', 'untraceable', 'no trace',
    'sandboxed', 'evade']) {
    assert.ok(!en.toLowerCase().includes(never), `README.md does not say "${never}"`);
  }
  for (const never of ['隐身', '无痕', '不留痕', '不被发现', '无法检测', '检测不出', '绕过监控', '规避监控', '躲过',
    '神不知', '沙箱']) {
    assert.ok(!zh.includes(never), `README.zh-CN.md does not say "${never}"`);
  }
  // The status table keeps its three columns apart.
  assert.match(en, /\| Verified by automated tests on the author's host \| Implemented, not yet verified \| Not implemented \|/);
  assert.match(zh, /\| 已在作者机器上由自动化测试验证 \| 已实现，尚未验证 \| 未实现 \|/);
  // Both describe the same options.
  for (const [, option] of en.matchAll(/`(--[a-z][a-z-]+)/g)) {
    assert.ok(zh.includes(option), `README.zh-CN.md also explains ${option}`);
  }
});
