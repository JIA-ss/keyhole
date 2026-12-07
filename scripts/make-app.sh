#!/bin/bash
# Builds Keyhole.app and KeyholeFixture.app (docs/design.md 12.1).
#
#   scripts/make-app.sh [--adhoc] [--debug] [--build-dir <dir>] [--no-build] [--no-sign]
#
#   --adhoc          sign ad hoc even when a signing identity exists
#   --debug          package the debug build (default: release)
#   --build-dir DIR  where the bundles go (default: build/)
#   --no-build       package what `swift build` produced earlier
#   --no-sign        leave the bundles unsigned
#
# Result: <build-dir>/Keyhole.app (dev.keyhole.app) and <build-dir>/KeyholeFixture.app
# (dev.keyhole.fixture), each with Contents/Info.plist and Contents/MacOS/<name>. Nothing is
# installed and nothing outside the build directory is written; scripts/install.sh is a separate,
# deliberate step.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

adhoc=0
configuration=release
out="$root/build"
build=1
sign=1
while [ $# -gt 0 ]; do
  case "$1" in
    --adhoc) adhoc=1; shift ;;
    --debug) configuration=debug; shift ;;
    --build-dir) out="${2:-}"; shift 2 ;;
    --no-build) build=0; shift ;;
    --no-sign) sign=0; shift ;;
    -h|--help) sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "make-app: unknown argument '$1'" >&2; exit 2 ;;
  esac
done
if [ -z "$out" ]; then
  echo "make-app: --build-dir needs a directory" >&2
  exit 2
fi

if [ "$build" = 1 ]; then
  swift build -c "$configuration"
fi
bin="$(swift build -c "$configuration" --show-bin-path)"

version="$("$bin/keyhole" version | awk '{print $2}')"
if [ -z "$version" ]; then
  echo "make-app: cannot read the version from $bin/keyhole" >&2
  exit 1
fi
build_number="$(git -C "$root" rev-list --count HEAD 2>/dev/null || echo 1)"

# assemble <bundle name> <bundle id> <built executable> <executable name in the bundle>
assemble() {
  local name="$1" bundle_id="$2" source="$3" executable="$4"
  local app="$out/$name.app"
  if [ ! -x "$source" ]; then
    echo "make-app: $source not found; run 'swift build -c $configuration'" >&2
    exit 1
  fi
  rm -rf "$app"
  mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
  sed -e "s/@EXECUTABLE@/$executable/g" -e "s/@BUNDLE_ID@/$bundle_id/g" -e "s/@NAME@/$name/g" \
      -e "s/@VERSION@/$version/g" -e "s/@BUILD@/$build_number/g" \
      "$root/packaging/Info.plist.in" > "$app/Contents/Info.plist"
  plutil -lint "$app/Contents/Info.plist" >/dev/null
  cp "$source" "$app/Contents/MacOS/$executable"
  chmod 755 "$app/Contents/MacOS/$executable"
  printf 'APPL????' > "$app/Contents/PkgInfo"
  if [ -f "$root/packaging/AppIcon.icns" ]; then
    cp "$root/packaging/AppIcon.icns" "$app/Contents/Resources/AppIcon.icns"
    /usr/libexec/PlistBuddy -c 'Add :CFBundleIconFile string AppIcon' "$app/Contents/Info.plist"
  fi
  if [ "$sign" = 1 ]; then
    if [ "$adhoc" = 1 ]; then
      "$root/scripts/sign.sh" "$app" --adhoc
    else
      "$root/scripts/sign.sh" "$app"
    fi
  fi
  echo "Built $app"
}

mkdir -p "$out"
assemble Keyhole dev.keyhole.app "$bin/keyhole" Keyhole
assemble KeyholeFixture dev.keyhole.fixture "$bin/KeyholeFixture" KeyholeFixture
