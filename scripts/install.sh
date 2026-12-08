#!/bin/bash
# Installs Keyhole.app for the current user and starts it at login (docs/design.md 12.4).
# Run it yourself, on purpose: no other script and no Makefile dependency runs it for you.
#
#   scripts/install.sh [--no-agent] [--dry-run]
#
# What it does:
#   1. copies build/Keyhole.app next to its place in ~/Applications (ditto), signs the copy, and
#      only then replaces ~/Applications/Keyhole.app with it;
#   2. writes ~/Library/LaunchAgents/dev.keyhole.app.plist from packaging/dev.keyhole.app.plist.in;
#   3. loads the agent into your graphical login session, when a password and a config.json
#      exist (never with --no-agent). Without them the server could not start; the script then
#      prints the command that loads the agent once they are there.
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
    -h|--help) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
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

# The new bundle is copied and signed beside its final place first. If signing fails (a locked
# keychain, a one-time identity whose key is gone and a bundle it did not sign), the installed
# app and the running agent are still what they were.
staging="$HOME/Applications/.Keyhole.app.installing"
run mkdir -p "$HOME/Applications"
run rm -rf "$staging"
run ditto "$source_app" "$staging"
# The copy is signed again, so that the signature is made over the installed bundle. With a
# one-time identity (mode `once`) sign.sh only checks that the copy still carries that signature.
if [ "$DRY_RUN" = 1 ]; then
  run "$root/scripts/sign.sh" "$staging" --dry-run
elif ! "$root/scripts/sign.sh" "$staging"; then
  rm -rf "$staging"
  echo "install: the copy could not be signed; nothing was changed." >&2
  exit 1
fi

# Stop a running agent before its executable is replaced.
run launchctl bootout "$domain/$KEYHOLE_BUNDLE_ID" 2>/dev/null || true
run rm -rf "$target_app"
run mv "$staging" "$target_app"

logs="$HOME/Library/Logs/Keyhole"
run mkdir -p "$agents"
run mkdir -p "$logs"
if [ "$DRY_RUN" = 1 ]; then
  echo "would write $plist from packaging/dev.keyhole.app.plist.in"
else
  chmod 700 "$logs"
  escape() { printf '%s' "$1" | sed -e 's/[\/&|]/\\&/g'; }
  sed -e "s|@APP@|$(escape "$target_app")|g" -e "s|@LOGS@|$(escape "$logs")|g" \
      "$root/packaging/dev.keyhole.app.plist.in" > "$plist"
  chmod 644 "$plist"
  plutil -lint "$plist" >/dev/null
fi

# The server cannot start without a password and a target. Loading the agent before they exist
# would only produce a start failure in agent.log.
missing=""
[ -f "$KEYHOLE_SUPPORT_DIR/auth.json" ] || missing="a password"
if [ ! -f "$KEYHOLE_SUPPORT_DIR/config.json" ]; then
  missing="${missing:+$missing and }a config.json"
fi
loaded=0
if [ "$agent" = 0 ]; then
  echo "The agent is written but not loaded. Load it with: launchctl bootstrap $domain \"$plist\""
elif [ -n "$missing" ] && [ "$DRY_RUN" != 1 ]; then
  echo "The agent is written but not loaded yet: $missing is missing (steps 1 to 3 below)."
  echo "Then load it with: launchctl bootstrap $domain \"$plist\""
else
  run launchctl bootstrap "$domain" "$plist"
  loaded=1
  [ "$DRY_RUN" = 1 ] || echo "The agent is loaded: Keyhole starts now and at every login."
  [ "$DRY_RUN" = 1 ] || echo "If the page does not load, the reason is in $logs/agent.log."
fi
if [ "$loaded" = 1 ]; then
  last_step="Restart:      launchctl kickstart -k $domain/$KEYHOLE_BUNDLE_ID"
else
  last_step="Start:        launchctl bootstrap $domain \"$plist\""
fi

cat <<NOTE

Next steps:
  1. Password:     "$target_app/Contents/MacOS/Keyhole" set-password
  2. Target:       put {"target": "<bundle id>"} into "$KEYHOLE_SUPPORT_DIR/config.json"
                   ("$target_app/Contents/MacOS/Keyhole" list-apps shows the candidates)
  3. Permissions:  open -n -W -a "$target_app" --args setup
                   (-n is needed: without it 'open' only reaches the running server)
  4. $last_step
  5. Check:        "$target_app/Contents/MacOS/Keyhole" doctor
                   (a server that did not start says why in "$logs/agent.log")
NOTE
