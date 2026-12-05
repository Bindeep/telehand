#!/bin/bash
# Builds the helper app into ./build.
#
# Signing: if scripts/setup-signing.sh has been run on this Mac, the app is signed with that local
# identity, and macOS keeps its Screen Recording and Accessibility permissions across rebuilds.
# Otherwise it is signed ad-hoc, which works but makes macOS ask for both permissions again after
# every rebuild.
set -euo pipefail
cd "$(dirname "$0")"
source scripts/config.sh

APP="build/$APP_NAME.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

command -v swiftc >/dev/null || { echo "The Swift compiler was not found. Install Apple's command line tools with: xcode-select --install"; exit 1; }
echo "building $APP_NAME (about 10 seconds)..."
swiftc -O -suppress-warnings -swift-version 5 -target "$(uname -m)-apple-macos14.0" \
  -o "$APP/Contents/MacOS/$APP_NAME" helper/Sources/*.swift

# The app's name, identity and port live in its Info.plist; the helper reads them from there.
PLIST="$APP/Contents/Info.plist"
cp helper/Info.plist "$PLIST"
/usr/libexec/PlistBuddy \
  -c "Set :CFBundleName $APP_NAME" \
  -c "Set :CFBundleDisplayName $APP_NAME" \
  -c "Set :CFBundleExecutable $APP_NAME" \
  -c "Set :CFBundleIdentifier $BUNDLE_ID" \
  -c "Set :HelperPort $PORT" \
  -c "Set :NSSpeechRecognitionUsageDescription $APP_NAME turns the instructions you speak on your phone into text for Claude. The audio stays on this Mac." \
  "$PLIST"

# The keychain's password: from the environment, or the file setup-signing.sh wrote, or typed in.
PW="${TELEHAND_SIGNING_PASSWORD:-}"
if [ -z "$PW" ] && [ -f "$PWFILE" ]; then PW="$(cat "$PWFILE")"; fi
if [ -z "$PW" ] && [ -f "$KEYCHAIN" ] && [ -t 0 ]; then
  read -r -s -p "Password for the $APP_NAME signing keychain (Return to skip): " PW; echo
fi

if [ -f "$KEYCHAIN" ]; then
  # A signing identity was set up on this Mac, so use it or stop. Quietly falling back to an ad-hoc
  # signature here would make macOS forget the app's Screen Recording and Accessibility permissions.
  sign_failed() {
    security lock-keychain "$KEYCHAIN" 2>/dev/null || true
    echo "error: $1" >&2
    echo "Nothing was installed or changed. To sort it out, either:" >&2
    echo "  - give the right password:  TELEHAND_SIGNING_PASSWORD=... ./install.sh" >&2
    echo "  - or start over with a new identity:  scripts/setup-signing.sh --remove && scripts/setup-signing.sh" >&2
    echo "    (macOS then asks for the two permissions once more)" >&2
    exit 1
  }
  [ -n "$PW" ] || sign_failed "there is a signing keychain for $APP_NAME, but no password for it (the file ~${PWFILE#"$HOME"} is missing)."
  security unlock-keychain -p "$PW" "$KEYCHAIN" 2>/dev/null || sign_failed "the saved password does not open the signing keychain for $APP_NAME."
  codesign --force --sign "$SIGN_NAME" --keychain "$KEYCHAIN" --identifier "$BUNDLE_ID" "$APP" || sign_failed "signing with \"$SIGN_NAME\" failed."
  # Never leave the signing key usable: whoever can sign with it can make an app macOS trusts as this one.
  security lock-keychain "$KEYCHAIN" 2>/dev/null || true
  echo "signed with: $SIGN_NAME"
else
  codesign --force --sign - --identifier "$BUNDLE_ID" "$APP"
  echo "signed ad-hoc (macOS will ask for the two permissions again after each rebuild)"
fi
echo "built $APP"
