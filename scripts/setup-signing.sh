#!/bin/bash
# Optional, once per Mac: gives the helper a signing identity that exists only on this Mac.
#
# Why: macOS ties Screen Recording and Accessibility permission to an app's signature. A build
# without a stable signature counts as a new app every time, so both switches reset on every
# rebuild. With this identity they stay on.
#
# What it does: makes a self-signed code-signing certificate, puts it in its own small keychain
# (~/Library/Keychains/telehand-signing.keychain-db), adds that keychain to your keychain list,
# and saves the keychain's random password in a file only you can read. Nothing is sent anywhere,
# and the certificate is not trusted by anyone else's Mac.
#
# The trade-off, so you can decide: anything that can use this key can produce an app that macOS
# treats as this one, permissions included. build.sh locks the keychain again after every build.
# For the strictest setup, delete the password file afterwards and type the password at each build
# (keep it in your password manager).
#
#   scripts/setup-signing.sh            create the identity
#   scripts/setup-signing.sh --remove   delete it again (builds go back to ad-hoc signing)
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/config.sh

# The keychains in your list now, one per line, without the quotes `security` prints.
current_keychains() { security list-keychains -d user | sed -E 's/^[[:space:]]*"//; s/"[[:space:]]*$//'; }

if [ "${1:-}" = "--remove" ]; then
  KEEP=()
  while IFS= read -r k; do
    if [ -n "$k" ] && [ "$k" != "$KEYCHAIN" ]; then KEEP+=("$k"); fi
  done < <(current_keychains)
  if [ "${#KEEP[@]}" -gt 0 ]; then security list-keychains -d user -s "${KEEP[@]}"; fi
  security delete-keychain "$KEYCHAIN" 2>/dev/null || true
  rm -f "$PWFILE"
  echo "Removed the signing identity \"$SIGN_NAME\". The next build is signed ad-hoc."
  exit 0
fi

if [ -f "$KEYCHAIN" ]; then
  echo "A signing keychain already exists at $KEYCHAIN. Nothing to do."
  echo "To start over, run: scripts/setup-signing.sh --remove"
  exit 0
fi

# The keychains on your list now. The new one is added to these, so they are read first: if the
# list cannot be read, stop before changing anything rather than risk replacing it.
LIST=()
while IFS= read -r k; do
  if [ -n "$k" ]; then LIST+=("$k"); fi
done < <(current_keychains)
if [ "${#LIST[@]}" -eq 0 ]; then
  echo "Could not read your keychain list (security list-keychains -d user). Nothing was changed." >&2
  exit 1
fi

mkdir -p "$SUPPORT"
PW="$(/usr/bin/openssl rand -hex 24)"
WORK="$(mktemp -d)"
# If anything below fails, take the half-made keychain and its password away again, so that a
# second try starts clean instead of finding a keychain nobody has the password for.
DONE=0
cleanup() {
  rm -rf "$WORK"
  if [ "$DONE" != 1 ]; then
    security list-keychains -d user -s "${LIST[@]}" >/dev/null 2>&1 || true   # your list, as it was
    security delete-keychain "$KEYCHAIN" >/dev/null 2>&1 || true
    rm -f "$PWFILE"
    echo "Setting up the signing identity failed. Nothing was left behind; builds stay ad-hoc signed." >&2
  fi
}
trap cleanup EXIT
( umask 077; printf '%s' "$PW" > "$PWFILE" )   # saved before the keychain exists, so the two never part

/usr/bin/openssl req -x509 -newkey rsa:2048 -keyout "$WORK/key.pem" -out "$WORK/cert.pem" -days 3650 -nodes \
  -subj "/CN=$SIGN_NAME" -addext "keyUsage=critical,digitalSignature" \
  -addext "extendedKeyUsage=critical,codeSigning" -addext "basicConstraints=critical,CA:false" 2>/dev/null
/usr/bin/openssl pkcs12 -export -inkey "$WORK/key.pem" -in "$WORK/cert.pem" -out "$WORK/id.p12" \
  -passout "pass:$PW" -name "$SIGN_NAME"

security create-keychain -p "$PW" "$KEYCHAIN"
security set-keychain-settings -l -u -t 300 "$KEYCHAIN"      # locks on sleep, and after 5 minutes
security unlock-keychain -p "$PW" "$KEYCHAIN"
security import "$WORK/id.p12" -k "$KEYCHAIN" -P "$PW" -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$PW" "$KEYCHAIN" >/dev/null

# codesign only finds identities in keychains on your list, so add this one, keeping the others.
security list-keychains -d user -s "${LIST[@]}" "$KEYCHAIN"
security lock-keychain "$KEYCHAIN"
DONE=1
echo "Created the signing identity \"$SIGN_NAME\"."
echo "Its keychain password is in: ~${PWFILE#"$HOME"} (readable only by you)."
echo "Next: ./install.sh"
