#!/bin/bash
# Tier 2 tests (docs/design.md section 16): the real capture path against the repository's own
# KeyholeFixture application.
#
#   scripts/test-capture.sh              build, then the Node stream tests and the browser tests
#   scripts/test-capture.sh --no-browser only the Node stream tests
#
# Needs: the Screen Recording permission for the terminal (or whatever runs this), ffmpeg and
# ffprobe on the PATH, Node 22 or newer, and Chrome or Chromium for the browser part.
#
# What it does to this Mac: KeyholeFixture windows appear for the length of the run (they never
# become the active application); `keyhole` listens on 127.0.0.1 on random ports and captures the
# fixture process only; no input event is posted. Evidence goes to e2e/artifacts/ (git-ignored).
#
#   KEYHOLE_FIXTURE_ORIGIN="x,y"   where the fixture's main window goes (default 560,120)
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

browser=1
for arg in "$@"; do
  case "$arg" in
    --no-browser) browser=0 ;;
    *) echo "usage: scripts/test-capture.sh [--no-browser]" >&2; exit 2 ;;
  esac
done

for tool in node ffmpeg ffprobe; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "test-capture: $tool not found on the PATH" >&2
    exit 2
  fi
done

swift build

# The permission is read, never requested: without it there is nothing to test. `doctor` also
# exits non-zero for things these tests do not need (the input permissions), so its capture checks
# are read from the JSON report instead of the exit code.
state="$(mktemp -d "${TMPDIR:-/tmp}/keyhole-doctor.XXXXXX")"
trap 'rm -rf "$state"' EXIT
report="$(KEYHOLE_STATE_DIR="$state" .build/debug/keyhole doctor --json || true)"
if ! printf '%s' "$report" | node -e '
  let text = "";
  process.stdin.on("data", (d) => { text += d; }).on("end", () => {
    const checks = JSON.parse(text).checks;
    const bad = checks.filter((c) => ["screen-recording", "capture"].includes(c.name) && c.level !== "ok");
    const others = checks.filter((c) => c.name === "other-instances");
    for (const c of [...bad, ...others]) console.error(`test-capture: ${c.name}: ${c.detail}`);
    process.exit(bad.length || others.length ? 1 : 0);
  });'; then
  echo "test-capture: screen capture is not available here (see above)" >&2
  exit 3
fi

mkdir -p e2e/artifacts
export KEYHOLE_CAPTURE=1
files=(e2e/stream.test.mjs)
if [ "$browser" = 1 ]; then
  export KEYHOLE_BROWSER=1
  files+=(e2e/browser.test.mjs)
fi
# One file at a time: both use the same fixture position on the screen.
node --test --test-concurrency=1 "${files[@]}"
