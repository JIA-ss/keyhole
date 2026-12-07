#!/bin/bash
# Installs Keyhole.app for the current user and starts it at login (docs/design.md 12.4).
# Run it yourself, on purpose: no other script and no Makefile dependency runs it for you.
#
#   scripts/install.sh [--no-agent] [--dry-run]
#
# What it does:
#   1. copies build/Keyhole.app to ~/Applications/Keyhole.app (ditto) and signs the copy;
#   2. writes ~/Library/LaunchAgents/dev.keyhole.app.plist from packaging/dev.keyhole.app.plist.in;
#   3. loads the agent into your graphical login session (unless --no-agent).
#
# Before the first start: `keyhole set-password`, a config.json with the target, and the
# permissions. The script prints the commands at the end. Undo with scripts/uninstall.sh.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/lib-signing.sh
. "$root/scripts/lib-signing.sh"

agent=1
DRY_RUN=0
for arg in "$@"; do
  case "$arg" in
    --no-agent) agent=0 ;;
    --dry-run) DRY_RUN=1 ;;
    -h|--help) sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "install: unknown argument '$arg'" >&2; exit 2 ;;
  esac
done
export DRY_RUN

source_app="$root/build/Keyhole.app"
target_app="$HOME/Applications/Keyhole.app"
agents="$HOME/Library/LaunchAgents"
plist="$agents/$KEYHOLE_BUNDLE_ID.plist"
domain="gui/$(id -u)"

if [ "$DRY_RUN" != 1 ] && [ ! -d "$source_app" ]; then
  echo "install: $source_app not found; run scripts/make-app.sh first" >&2
  exit 1
fi

# Stop a running agent before its executable is replaced.
run launchctl bootout "$domain/$KEYHOLE_BUNDLE_ID" 2>/dev/null || true

run mkdir -p "$HOME/Applications"
run rm -rf "$target_app"
run ditto "$source_app" "$target_app"
# The copy is signed again, so that the signature is made over the installed bundle.
if [ "$DRY_RUN" = 1 ]; then
  run "$root/scripts/sign.sh" "$target_app" --dry-run
else
  "$root/scripts/sign.sh" "$target_app"
fi

run mkdir -p "$agents"
if [ "$DRY_RUN" = 1 ]; then
  echo "would write $plist from packaging/dev.keyhole.app.plist.in"
else
  escaped="$(printf '%s' "$target_app" | sed -e 's/[\/&|]/\\&/g')"
  sed -e "s|@APP@|$escaped|g" "$root/packaging/dev.keyhole.app.plist.in" > "$plist"
  chmod 644 "$plist"
  plutil -lint "$plist" >/dev/null
fi

if [ "$agent" = 1 ]; then
  run launchctl bootstrap "$domain" "$plist"
  [ "$DRY_RUN" = 1 ] || echo "The agent is loaded: Keyhole starts now and at every login."
else
  echo "The agent is written but not loaded. Load it with: launchctl bootstrap $domain \"$plist\""
fi

cat <<NOTE

Next steps:
  1. Password:     "$target_app/Contents/MacOS/Keyhole" set-password
  2. Target:       put {"target": "<bundle id>"} into "$KEYHOLE_SUPPORT_DIR/config.json"
                   ("$target_app/Contents/MacOS/Keyhole" list-apps shows the candidates)
  3. Permissions:  open -n -W -a "$target_app" --args setup
                   (-n is needed: without it 'open' only reaches the running server)
  4. Restart:      launchctl kickstart -k $domain/$KEYHOLE_BUNDLE_ID
  5. Check:        "$target_app/Contents/MacOS/Keyhole" doctor
NOTE
