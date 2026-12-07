// The repository's shell scripts, as far as they can run without permissions, servers or a browser.
//
// Added by the build and repository hygiene review. The second test FAILS until
// scripts/gen-web-assets.sh stops word-splitting the output of `find`: in a checkout whose path
// contains a space the script reports every asset as out of date, and without --check it rewrites
// Sources/KeyholeHost/Generated/WebAssets.generated.swift with broken names and empty contents
// while exiting with 0.
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { cpSync, mkdirSync, mkdtempSync, readFileSync, rmSync } from 'node:fs';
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
