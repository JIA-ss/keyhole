#!/bin/bash
# Signs an app bundle built by scripts/make-app.sh (docs/design.md 12.2).
#
#   scripts/sign.sh <path to .app> [--adhoc] [--dry-run]
#
# With an identity from scripts/make-signing-identity.sh: unlocks the signing keychain (the
# password is asked for on the terminal), signs with the hardened runtime under a 30 s timeout,
# checks that the designated requirement is the expected one, and locks the keychain again.
#
# --adhoc (also used when no identity exists): an ad-hoc signature. Good for a first look; macOS
# then treats every rebuild as a new program and the permission grants do not carry over.
#
# With a one-time identity (make-signing-identity.sh --mode once) the private key was deleted
# right after the bundles in build/ were signed. Nothing can be signed with it again: this script
# then only checks that the bundle still carries that signature (a copy made with ditto does) and
# leaves it as it is. A bundle that does not carry it needs a new identity, or --adhoc.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/lib-signing.sh
. "$root/scripts/lib-signing.sh"

app=""
adhoc=0
DRY_RUN=0
while [ $# -gt 0 ]; do
  case "$1" in
    --adhoc) adhoc=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -*) echo "sign: unknown argument '$1'" >&2; exit 2 ;;
    *) app="$1"; shift ;;
  esac
done
export DRY_RUN
if [ -z "$app" ] || { [ "$DRY_RUN" != 1 ] && [ ! -d "$app" ]; }; then
  echo "usage: scripts/sign.sh <path to .app> [--adhoc] [--dry-run]" >&2
  exit 2
fi

plist="$app/Contents/Info.plist"
if [ -f "$plist" ]; then
  bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")"
else
  bundle_id="$KEYHOLE_BUNDLE_ID"
fi
case "$bundle_id" in
  "$KEYHOLE_BUNDLE_ID"|"$KEYHOLE_FIXTURE_BUNDLE_ID") ;;
  *) echo "sign: '$bundle_id' is not a Keyhole bundle" >&2; exit 2 ;;
esac

if [ "$adhoc" = 0 ] && [ ! -f "$KEYHOLE_SIGNING_INFO" ]; then
  echo "sign: no signing identity (scripts/make-signing-identity.sh); using an ad-hoc signature." >&2
  echo "sign: permission grants will not survive a rebuild." >&2
  adhoc=1
fi

if [ "$adhoc" = 1 ]; then
  run codesign --force --options runtime --timestamp=none --identifier "$bundle_id" --sign - "$app"
  [ "$DRY_RUN" = 1 ] || codesign --verify --strict "$app"
  echo "Signed ad hoc: $app"
  exit 0
fi

KEYHOLE_SIGNING_MODE=""
KEYHOLE_SIGNING_IDENTITY=""
KEYHOLE_LEAF_SHA1=""
# shellcheck disable=SC1090
. "$KEYHOLE_SIGNING_INFO"

if [ "$KEYHOLE_SIGNING_MODE" = once ] && [ "${KEYHOLE_KEYCHAIN_UNLOCKED:-0}" != 1 ] && [ ! -e "$KEYHOLE_KEYCHAIN" ]; then
  expected="$(requirement_for "$bundle_id" "$KEYHOLE_LEAF_SHA1")"
  if [ "$DRY_RUN" = 1 ]; then
    echo "would check that $app carries the signature of the one-time identity: $expected"
    exit 0
  fi
  if codesign --verify --strict "$app" 2>/dev/null; then
    actual="$(codesign -d -r- "$app" 2>&1 | sed -n 's/^designated => //p')"
    if [ "$actual" = "$expected" ]; then
      echo "Signature kept: $app"
      echo "Designated requirement: $actual"
      exit 0
    fi
  fi
  echo "sign: $app is not signed with the one-time identity, and that identity cannot sign again:" >&2
  echo "sign: its private key was deleted after its first use (mode 'once')." >&2
  echo "sign: make a new identity (scripts/make-signing-identity.sh; the permissions have to be granted again)" >&2
  echo "sign: or sign ad hoc (--adhoc)." >&2
  exit 1
fi

sign_args=(--force --options runtime --timestamp=none --identifier "$bundle_id" --sign "$KEYHOLE_SIGNING_IDENTITY")
expected=""
locked_here=0
if [ "$KEYHOLE_SIGNING_MODE" != developer-id ]; then
  expected="$(requirement_for "$bundle_id" "$KEYHOLE_LEAF_SHA1")"
  sign_args+=(--keychain "$KEYHOLE_KEYCHAIN" "-r=designated => $expected")
  if [ "${KEYHOLE_KEYCHAIN_UNLOCKED:-0}" != 1 ]; then
    echo "Unlocking the Keyhole signing keychain (password prompt):"
    run security unlock-keychain "$KEYHOLE_KEYCHAIN"
    locked_here=1
  fi
fi
relock() {
  if [ "$locked_here" = 1 ]; then run security lock-keychain "$KEYHOLE_KEYCHAIN" || true; fi
}
trap relock EXIT

# A locked keychain makes codesign wait on a dialog that may never be answered, and a codesign
# that is killed half way leaves the bundle with a broken signature: hence the timeout and the
# verification afterwards.
status=0
if [ "$DRY_RUN" = 1 ]; then
  run codesign "${sign_args[@]}" "$app"
else
  run_with_timeout 30 codesign "${sign_args[@]}" "$app" || status=$?
fi
if [ "$status" -ne 0 ]; then
  if [ "$status" = 124 ]; then
    echo "sign: codesign did not finish within 30 s (is the keychain locked?). The bundle may now be invalid; sign again." >&2
  else
    echo "sign: codesign failed with status $status" >&2
  fi
  exit 1
fi

if [ "$DRY_RUN" != 1 ]; then
  codesign --verify --strict "$app"
  actual="$(codesign -d -r- "$app" 2>&1 | sed -n 's/^designated => //p')"
  if [ -n "$expected" ] && [ "$actual" != "$expected" ]; then
    echo "sign: the designated requirement is not the expected one." >&2
    echo "  expected: $expected" >&2
    echo "  actual:   $actual" >&2
    exit 1
  fi
  echo "Signed: $app"
  echo "Designated requirement: $actual"
fi
