#!/bin/bash
# Removes this app from the Mac: its login items, its macOS permissions, its signing identity,
# the app itself, its folder (paired phones, the chat, your word list), its logs, and the API key
# stored for it, if any.
#
#   scripts/uninstall.sh          asks before removing anything
#   scripts/uninstall.sh --yes    does not ask
#
# It does not touch the Tailscale app. If you used `tailscale serve` for this app, run this FIRST,
# while Tailscale is still running:
#   tailscale serve reset
# (If you started Tailscale with `login-items.sh install --with-tailscale`, this script stops that
# copy of Tailscale and removes its sign-in, which lives in this app's folder.)
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/config.sh

echo "This removes $APP_NAME from this Mac:"
echo "  $APP_DIR"
echo "  $SUPPORT   (paired phones, the chat, your word list)"
echo "  its login items, its signing identity, its logs, and its entries in Privacy & Security"
echo "  the Anthropic API key stored for it, if there is one"
if [ "${1:-}" != "--yes" ]; then
  read -r -p "Remove all of this? [y/N] " answer
  case "$answer" in y|Y|yes|YES) ;; *) echo "Nothing was removed."; exit 0 ;; esac
fi

scripts/login-items.sh remove >/dev/null
pkill -x "$APP_NAME" 2>/dev/null || true
pkill -f "$APP_DIR/Contents/MacOS/$APP_NAME" 2>/dev/null || true   # long names are cut short in the process list
pkill -f "$SUPPORT/agent/agent.ts" 2>/dev/null || true

# Permissions first, while macOS can still look the app up.
tccutil reset All "$BUNDLE_ID" >/dev/null 2>&1 || true
scripts/setup-signing.sh --remove >/dev/null

# The stored API key, if any (every entry under this copy's name).
while security find-generic-password -s "$KEY_SERVICE" >/dev/null 2>&1; do
  security delete-generic-password -s "$KEY_SERVICE" >/dev/null 2>&1 || break
done
# The fingerprint of the installed files.
while security find-generic-password -s "$SEAL_SERVICE" >/dev/null 2>&1; do
  security delete-generic-password -s "$SEAL_SERVICE" >/dev/null 2>&1 || break
done
# The helper's own remembered choices, such as "allow phones on the same Wi-Fi". Left behind, a
# later install would start with that choice already made.
defaults delete "$BUNDLE_ID" >/dev/null 2>&1 || true
rm -f "$HOME/Library/Preferences/$BUNDLE_ID.plist"

rm -rf "$APP_DIR" "$SUPPORT"
rm -f "$LOG_DIR/$APP_NAME.log" "$LOG_DIR/$APP_NAME-agent.log" "$LOG_DIR/$APP_NAME-tailscaled.log"
echo "$APP_NAME has been removed. Delete its icon from your phone's home screen too."
