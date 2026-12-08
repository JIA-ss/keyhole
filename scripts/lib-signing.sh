# Shared by the packaging scripts; sourced, not run.
# shellcheck shell=bash

KEYHOLE_BUNDLE_ID="dev.keyhole.app"
KEYHOLE_FIXTURE_BUNDLE_ID="dev.keyhole.fixture"
KEYHOLE_CERT_NAME="Keyhole Local Signing"
# The support directory of the installed app; KEYHOLE_SIGNING_DIR moves the signing material
# (used by dry runs and tests).
KEYHOLE_SUPPORT_DIR="${HOME}/Library/Application Support/Keyhole"
KEYHOLE_SIGNING_DIR="${KEYHOLE_SIGNING_DIR:-${KEYHOLE_SUPPORT_DIR}/signing}"
KEYHOLE_KEYCHAIN="${KEYHOLE_SIGNING_DIR}/keyhole-signing.keychain-db"
# What sign.sh needs to know later: the mode, the identity and the designated requirements.
KEYHOLE_SIGNING_INFO="${KEYHOLE_SIGNING_DIR}/identity.env"

# With DRY_RUN=1, prints a command instead of running it.
run() {
  if [ "${DRY_RUN:-0}" = 1 ]; then
    printf 'would run:'
    printf ' %q' "$@"
    printf '\n'
  else
    "$@"
  fi
}

# run_with_timeout <seconds> <command...>: kills the command after the timeout and returns 124.
run_with_timeout() {
  local seconds="$1"
  shift
  "$@" &
  local pid=$!
  ( sleep "$seconds"; kill -TERM "$pid" 2>/dev/null ) &
  local watchdog=$!
  local status=0
  wait "$pid" || status=$?
  if kill -0 "$watchdog" 2>/dev/null; then
    kill "$watchdog" 2>/dev/null || true
    wait "$watchdog" 2>/dev/null || true
  else
    status=124
  fi
  return "$status"
}

# requirement_for <bundle id> <sha1 of the leaf certificate, hex>
requirement_for() {
  # codesign prints the hash in lower case; compare in that form.
  printf 'identifier "%s" and certificate leaf = H"%s"' "$1" "$(printf '%s' "$2" | tr 'A-F' 'a-f')"
}
