#!/bin/bash
# Removes what scripts/install.sh and scripts/make-signing-identity.sh created (docs/design.md 12.2).
#
#   scripts/uninstall.sh [--keep-identity] [--purge] [--dry-run]
#
#   - unloads and deletes the LaunchAgent, deletes ~/Applications/Keyhole.app;
#   - deletes the signing identity and its keychain (unless --keep-identity);
#   - resets the Screen Recording, Accessibility and event-posting grants of dev.keyhole.app;
#   - with --purge also deletes passwords, configuration and logs in the support directory.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/lib-signing.sh
. "$root/scripts/lib-signing.sh"

keep_identity=0
purge=0
DRY_RUN=0
for arg in "$@"; do
  case "$arg" in
    --keep-identity) keep_identity=1 ;;
    --purge) purge=1 ;;
    --dry-run) DRY_RUN=1 ;;
    -h|--help) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "uninstall: unknown argument '$arg'" >&2; exit 2 ;;
  esac
done
export DRY_RUN

domain="gui/$(id -u)"
plist="$HOME/Library/LaunchAgents/$KEYHOLE_BUNDLE_ID.plist"

run launchctl bootout "$domain/$KEYHOLE_BUNDLE_ID" 2>/dev/null || true
run rm -f "$plist"
run rm -rf "$HOME/Applications/Keyhole.app"

if [ "$keep_identity" = 0 ]; then
  if [ "$DRY_RUN" = 1 ] || [ -e "$KEYHOLE_KEYCHAIN" ]; then
    # Deletes the keychain file and with it the private key.
    run security delete-keychain "$KEYHOLE_KEYCHAIN" || true
  fi
  run rm -rf "$KEYHOLE_SIGNING_DIR"
fi

# The grants belong to the bundle identifier; without the app they are only clutter, and with a
# new identity they would not match anyway.
for service in ScreenCapture Accessibility PostEvent; do
  run tccutil reset "$service" "$KEYHOLE_BUNDLE_ID" || true
done

if [ "$purge" = 1 ]; then
  run rm -rf "$KEYHOLE_SUPPORT_DIR"
  run rm -rf "$HOME/Library/Logs/Keyhole"
fi
echo "Keyhole is uninstalled."
