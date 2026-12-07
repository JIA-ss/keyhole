#!/bin/bash
# Development run: builds and starts `keyhole serve` from the build directory.
#
#   scripts/dev-run.sh --target <bundle id | pid:N> [serve options...]
#
# The permissions of a run like this belong to the terminal (or whatever started it), not to
# Keyhole: Screen Recording and Accessibility must be granted to that program, and `keyhole doctor`
# says so under "responsible-process". For a setup that keeps its own grants use
# scripts/make-app.sh and scripts/install.sh.
#
# The server listens on 127.0.0.1:8787 unless told otherwise. A password must exist
# (`.build/debug/keyhole set-password`).
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
swift build
exec "$root/.build/debug/keyhole" serve "$@"
