#!/bin/bash
# Creates the code-signing identity Keyhole.app is signed with (docs/design.md 12.2).
#
#   scripts/make-signing-identity.sh [--mode interactive|once|developer-id] [--identity "<name>"] [--dry-run]
#
# Why an identity at all: macOS ties the Screen Recording and Accessibility grants to the app's
# designated requirement. An ad-hoc signature changes with every build, so every rebuild would
# lose the grants. A certificate gives the stable requirement
#
#   identifier "dev.keyhole.app" and certificate leaf = H"<hash>"
#
# Modes:
#   interactive (default)  A self-signed certificate "Keyhole Local Signing" in a dedicated
#                          keychain under ~/Library/Application Support/Keyhole/signing/. You choose
#                          the keychain password at the prompt; it is NEVER written to disk.
#                          scripts/sign.sh asks for it on every signing. The keychain is not in the
#                          search list, is not trusted for anything, locks on sleep and after 60 s.
#   once                   The same certificate, but the private key lives only until this
#                          script has signed build/Keyhole.app and build/KeyholeFixture.app (it
#                          calls scripts/sign.sh itself), and is then deleted. Build first
#                          (scripts/make-app.sh --no-sign). For people who do not rebuild: a
#                          rebuild needs a new identity and new permission grants. Afterwards
#                          scripts/sign.sh and scripts/install.sh only check that signature.
#   developer-id           Use your Developer ID Application certificate from the login keychain
#                          (recommended whenever you have one). Nothing is created; the name is
#                          recorded for scripts/sign.sh. Pass it with --identity.
#
# WHO CAN USE THE KEY CAN BE KEYHOLE: anyone able to sign with this identity can sign any program
# as dev.keyhole.app and inherit its Screen Recording and Accessibility grants without a prompt.
# That is why the password is not stored, and why `once` exists.
#
# This script does not touch the login keychain, the keychain search list or any trust setting.
# --dry-run prints every command and creates nothing.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/lib-signing.sh
. "$root/scripts/lib-signing.sh"

mode="interactive"
identity=""
DRY_RUN=0
while [ $# -gt 0 ]; do
  case "$1" in
    --mode) mode="${2:-}"; shift 2 ;;
    --identity) identity="${2:-}"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) sed -n '2,35p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "make-signing-identity: unknown argument '$1'" >&2; exit 2 ;;
  esac
done
export DRY_RUN

# The system's own openssl: its PKCS#12 files are the kind `security import` reads.
openssl=/usr/bin/openssl

write_info() {
  # $1 mode, $2 identity name, $3 leaf hash (may be empty)
  if [ "$DRY_RUN" = 1 ]; then
    echo "would write $KEYHOLE_SIGNING_INFO (mode, identity name, certificate hash; no secret)"
    return
  fi
  umask 077
  {
    printf 'KEYHOLE_SIGNING_MODE=%q\n' "$1"
    printf 'KEYHOLE_SIGNING_IDENTITY=%q\n' "$2"
    printf 'KEYHOLE_LEAF_SHA1=%q\n' "$3"
  } > "$KEYHOLE_SIGNING_INFO"
}

case "$mode" in
  developer-id)
    if [ -z "$identity" ]; then
      echo "make-signing-identity: --mode developer-id needs --identity \"Developer ID Application: ...\"" >&2
      echo "Identities in your keychains:" >&2
      security find-identity -v -p codesigning >&2 || true
      exit 2
    fi
    run mkdir -p "$KEYHOLE_SIGNING_DIR"
    run chmod 700 "$KEYHOLE_SIGNING_DIR"
    write_info developer-id "$identity" ""
    echo "Recorded. scripts/sign.sh will sign with: $identity"
    exit 0
    ;;
  interactive|once) ;;
  *) echo "make-signing-identity: unknown mode '$mode' (interactive, once, developer-id)" >&2; exit 2 ;;
esac

if [ "$DRY_RUN" != 1 ] && [ -e "$KEYHOLE_KEYCHAIN" ]; then
  echo "make-signing-identity: $KEYHOLE_KEYCHAIN exists already." >&2
  echo "Keep it (the permission grants depend on it), or remove it with scripts/uninstall.sh first." >&2
  exit 1
fi

run mkdir -p "$KEYHOLE_SIGNING_DIR"
run chmod 700 "$KEYHOLE_SIGNING_DIR"

if [ "$DRY_RUN" = 1 ]; then
  work="<temporary directory>"
else
  work="$(mktemp -d "${TMPDIR:-/tmp}/keyhole-identity.XXXXXX")"
  chmod 700 "$work"
  # The private key exists as a file only in here, and only until the script ends.
  trap 'rm -rf "$work"' EXIT
  cat > "$work/cert.cnf" <<'CNF'
[req]
distinguished_name=dn
x509_extensions=v3
prompt=no
[dn]
CN=Keyhole Local Signing
[v3]
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
CNF
fi

# A self-signed leaf certificate that can sign code and nothing else, valid for ten years.
run "$openssl" req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$work/cert.cnf" \
  -keyout "$work/key.pem" -out "$work/cert.pem"

if [ "$DRY_RUN" = 1 ]; then
  leaf="<sha1 of the certificate>"
  transit="<random transit password>"
else
  leaf="$("$openssl" x509 -in "$work/cert.pem" -noout -fingerprint -sha1 | sed 's/^.*=//; s/://g')"
  # Protects the PKCS#12 file on its way from openssl to the keychain; the file is deleted with
  # the temporary directory, so this is not the secret that guards the identity.
  transit="$("$openssl" rand -hex 16)"
fi
run "$openssl" pkcs12 -export -inkey "$work/key.pem" -in "$work/cert.pem" -name "$KEYHOLE_CERT_NAME" \
  -out "$work/id.p12" -passout "pass:$transit"

if [ "$mode" = once ]; then
  # The key stays in a keychain with a throw-away password that exists only in this shell, so
  # this mode signs right here, in the same step.
  if [ "$DRY_RUN" = 1 ]; then
    throwaway="<random password, kept in memory>"
  else
    throwaway="$("$openssl" rand -hex 24)"
  fi
  run security create-keychain -p "$throwaway" "$KEYHOLE_KEYCHAIN"
  run security set-keychain-settings -l -u -t 60 "$KEYHOLE_KEYCHAIN"
  run security unlock-keychain -p "$throwaway" "$KEYHOLE_KEYCHAIN"
  run security import "$work/id.p12" -k "$KEYHOLE_KEYCHAIN" -P "$transit" -T /usr/bin/codesign
  run security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$throwaway" "$KEYHOLE_KEYCHAIN"
  write_info once "$KEYHOLE_CERT_NAME" "$leaf"
  for app in "$root/build/Keyhole.app" "$root/build/KeyholeFixture.app"; do
    if [ "$DRY_RUN" = 1 ] || [ -d "$app" ]; then
      run env KEYHOLE_KEYCHAIN_UNLOCKED=1 "$root/scripts/sign.sh" "$app"
    fi
  done
  # The private key is gone after this line; the certificate hash stays in identity.env so that
  # `codesign -d -r-` can still be compared with it.
  run security delete-keychain "$KEYHOLE_KEYCHAIN"
  echo "Signed once; the private key has been deleted. A rebuild needs a new identity and new grants."
  exit 0
fi

echo "Choose a password for the Keyhole signing keychain. It is asked for on every signing and is"
echo "not stored anywhere. Type it at the prompts below."
# No -p: `security` asks on the terminal, so the password never appears in a process list or a file.
run security create-keychain "$KEYHOLE_KEYCHAIN"
# Lock when the Mac sleeps and after 60 s without use.
run security set-keychain-settings -l -u -t 60 "$KEYHOLE_KEYCHAIN"
run security unlock-keychain "$KEYHOLE_KEYCHAIN"
run security import "$work/id.p12" -k "$KEYHOLE_KEYCHAIN" -P "$transit" -T /usr/bin/codesign
# Lets codesign use the key without a GUI dialog once the keychain is unlocked (asks for the
# keychain password again).
run security set-key-partition-list -S apple-tool:,apple:,codesign: -s "$KEYHOLE_KEYCHAIN"
run security lock-keychain "$KEYHOLE_KEYCHAIN"
write_info interactive "$KEYHOLE_CERT_NAME" "$leaf"

# `security create-keychain` does not add a keychain to the search list; make sure of it.
if [ "$DRY_RUN" != 1 ] && security list-keychains -d user | grep -Fq "$KEYHOLE_KEYCHAIN"; then
  echo "make-signing-identity: warning: the signing keychain is in the keychain search list;" >&2
  echo "remove it there (Keychain Access, or 'security list-keychains -d user -s ...')." >&2
fi

echo "Identity created: $KEYHOLE_CERT_NAME"
echo "Designated requirement of Keyhole.app: $(requirement_for "$KEYHOLE_BUNDLE_ID" "$leaf")"
echo "Next: scripts/make-app.sh"
