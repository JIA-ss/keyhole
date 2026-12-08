#!/bin/bash
# Input tests (docs/design.md section 16).
#
#   scripts/test-input.sh            build; dry part; then the tier 3 delivery tests
#   scripts/test-input.sh --dry      build; only the dry part (no event is posted)
#   scripts/test-input.sh --no-browser   leave out the headless-Chrome delivery test
#
# Part 1, dry (needs Screen Recording only): `keyhole serve --test-dry-input` runs the whole input
# stage against the repository's own KeyholeFixture with a poster that only records. NO EVENT IS
# POSTED. Skipped with a notice when Screen Recording is missing.
#
# Part 2, tier 3 (needs Accessibility and event posting): real events, pid-routed to the
# KeyholeFixture process the tests start and to nothing else; `keyhole selftest --input` prints the
# capability report.
#
# Both parts include the transfer tests (e2e/transfer-input.test.mjs, docs/transfer.md T11.4): the
# server and the fixture share a named pasteboard of the test's own; the general pasteboard is
# neither read nor written. Without the Accessibility permission this script prints
#
#   SKIPPED: Accessibility not granted
#
# and exits with code 77. Permissions are only read here, never requested.
#
# `keyhole` listens on 127.0.0.1 on random ports; evidence goes to e2e/artifacts/ (git-ignored).
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

dry_only=0
browser=1
for arg in "$@"; do
  case "$arg" in
    --dry) dry_only=1 ;;
    --no-browser) browser=0 ;;
    *) echo "usage: scripts/test-input.sh [--dry] [--no-browser]" >&2; exit 2 ;;
  esac
done

if ! command -v node >/dev/null 2>&1; then
  echo "test-input: node not found on the PATH" >&2
  exit 2
fi

swift build

# Permissions as `doctor` reads them (no prompt). `doctor` exits non-zero for missing permissions,
# so the JSON report is read instead of the exit code.
state="$(mktemp -d "${TMPDIR:-/tmp}/keyhole-doctor.XXXXXX")"
trap 'rm -rf "$state"' EXIT
report="$(KEYHOLE_STATE_DIR="$state" .build/debug/keyhole doctor --json || true)"
granted() {
  printf '%s' "$report" | node -e '
    let text = "";
    process.stdin.on("data", (d) => { text += d; }).on("end", () => {
      const checks = JSON.parse(text).checks;
      process.exit(checks.some((c) => c.name === process.argv[1] && c.level === "ok") ? 0 : 1);
    });' "$1"
}

mkdir -p e2e/artifacts

if granted screen-recording; then
  echo "test-input: dry part (no event is posted)"
  KEYHOLE_CAPTURE=1 node --test --test-concurrency=1 e2e/input-dry.test.mjs e2e/transfer-input.test.mjs
else
  echo "test-input: dry part skipped: Screen Recording not granted" >&2
fi

if [ "$dry_only" = 1 ]; then
  exit 0
fi

if ! granted accessibility; then
  echo "SKIPPED: Accessibility not granted"
  exit 77
fi
if ! granted post-events; then
  echo "SKIPPED: event posting not granted"
  exit 77
fi

echo "test-input: capability report"
KEYHOLE_STATE_DIR="$state" .build/debug/keyhole selftest --input --report e2e/artifacts/selftest.json

export KEYHOLE_INPUT=1
files=(e2e/input.test.mjs e2e/transfer-input.test.mjs)
if [ "$browser" = 1 ]; then
  files+=(e2e/browser-input.test.mjs)
fi
# One file at a time: both put the fixture at the same place on the screen.
node --test --test-concurrency=1 "${files[@]}"
