#!/bin/bash
# Makes the helper start by itself when you log in, and come back if it stops.
#
#   scripts/login-items.sh install                   the helper only
#   scripts/login-items.sh install --with-tailscale  also run Tailscale's daemon as you (see docs/INSTALL.md)
#   scripts/login-items.sh remove                    stop both and remove the login items
#
# Use --with-tailscale only if you do NOT run the regular Tailscale app. It starts the open-source
# `tailscaled` in "userspace" mode under your own account, which needs no administrator password.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/config.sh

HELPER_PLIST="$AGENTS_DIR/$HELPER_LABEL.plist"
TS_PLIST="$AGENTS_DIR/$TS_LABEL.plist"
DOMAIN="gui/$(id -u)"

unload() { launchctl bootout "$DOMAIN/$1" 2>/dev/null || true; }
# Stop the old one, wait until it is really gone, then start the new one.
load() {
  unload "$2"
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    launchctl print "$DOMAIN/$2" >/dev/null 2>&1 || break
    sleep 1
  done
  launchctl bootstrap "$DOMAIN" "$1"
}

case "${1:-}" in
install)
  [ -d "$APP_DIR" ] || { echo "$APP_NAME is not installed yet. Run ./install.sh first."; exit 1; }
  mkdir -p "$AGENTS_DIR" "$SUPPORT"
  cat > "$HELPER_PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$HELPER_LABEL</string>
    <key>ProgramArguments</key>
    <array><string>$APP_DIR/Contents/MacOS/$APP_NAME</string></array>
    <key>AssociatedBundleIdentifiers</key><array><string>$BUNDLE_ID</string></array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
    <key>ProcessType</key><string>Interactive</string>
</dict>
</plist>
PLIST
  load "$HELPER_PLIST" "$HELPER_LABEL"
  echo "$APP_NAME is running, and starts at every login."

  if [ "${2:-}" = "--with-tailscale" ]; then
    TSD="$(command -v tailscaled || true)"
    [ -n "$TSD" ] || { echo "tailscaled was not found. Install it with: brew install tailscale"; exit 1; }
    mkdir -p "$SUPPORT/tailscale"
    cat > "$TS_PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$TS_LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>$TSD</string>
        <string>--tun=userspace-networking</string>
        <string>--statedir=$SUPPORT/tailscale</string>
        <string>--socket=$SUPPORT/tailscale/tailscaled.sock</string>
    </array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
    <key>StandardErrorPath</key><string>$LOG_DIR/$APP_NAME-tailscaled.log</string>
    <key>StandardOutPath</key><string>$LOG_DIR/$APP_NAME-tailscaled.log</string>
</dict>
</plist>
PLIST
    load "$TS_PLIST" "$TS_LABEL"
    echo "Tailscale's daemon is running, and starts at every login. Sign in with: scripts/ts up"
  fi
  ;;
remove)
  unload "$HELPER_LABEL"
  unload "$TS_LABEL"
  rm -f "$HELPER_PLIST" "$TS_PLIST"
  echo "Login items removed. $APP_NAME will not start by itself any more."
  ;;
*)
  sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'
  exit 1
  ;;
esac
