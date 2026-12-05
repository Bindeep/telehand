#!/bin/bash
# Installs the helper app into ~/Applications. The phone app's files and the Claude agent go into
# Application Support, outside the app bundle, so updating them never touches the helper's
# signature or its macOS permissions.
#
#   ./install.sh           everything
#   ./install.sh --web     only the phone app's files
#   ./install.sh --agent   only the Claude agent (AI mode)
#   ./install.sh --helper  rebuild the helper app, and the Claude agent; phone app files untouched
set -euo pipefail
cd "$(dirname "$0")"
source scripts/config.sh
WHAT="${1:-all}"
case "$WHAT" in
  all|--web|--agent|--helper) ;;
  *) echo "Usage: ./install.sh [--web | --agent | --helper]" >&2; exit 2 ;;
esac
mkdir -p "$SUPPORT"

# Build first. If the build or its signing fails, the script stops here, before anything on the
# Mac has been changed, so the installed helper, phone files and agent never get out of step.
if [ "$WHAT" = all ] || [ "$WHAT" = --helper ]; then
  ./build.sh
fi

if [ "$WHAT" = all ] || [ "$WHAT" = --web ]; then
  rm -rf "$SUPPORT/web.new"
  cp -R web "$SUPPORT/web.new"
  rm -rf "$SUPPORT/web"
  mv "$SUPPORT/web.new" "$SUPPORT/web"
  echo "phone app files updated"
fi

# The Claude agent runs on Bun and uses the Claude Code sign-in on this Mac.
if [ "$WHAT" = all ] || [ "$WHAT" = --agent ] || [ "$WHAT" = --helper ]; then
  if [ -d agent/node_modules ]; then
    mkdir -p "$SUPPORT/agent" "$SUPPORT/workspace"
    rsync -a --delete agent/ "$SUPPORT/agent/"
    BUN="$(command -v bun || echo "$HOME/.bun/bin/bun")"
    CLAUDE="$(command -v claude || echo "$HOME/.local/bin/claude")"
    printf '{"runtime":"%s","script":"%s","claude":"%s"}\n' "$BUN" "$SUPPORT/agent/agent.ts" "$CLAUDE" > "$SUPPORT/agent.json"
    pkill -f "$SUPPORT/agent/agent.ts" 2>/dev/null || true   # the helper starts a fresh one on the next instruction
    echo "Claude agent files updated"
    [ -x "$BUN" ] || echo "note: Bun was not found, so the AI chat will not start. Install it from https://bun.sh and run ./install.sh --agent"
    [ -x "$CLAUDE" ] || echo "note: Claude Code was not found, so the AI chat will not start. Install it, sign in, and run ./install.sh --agent"
  else
    echo "note: the AI chat is not installed yet. Run:  (cd agent && bun install)  and then ./install.sh --agent"
  fi
fi

if [ "$WHAT" = all ] || [ "$WHAT" = --helper ]; then
  AGENT_PLIST="$AGENTS_DIR/$HELPER_LABEL.plist"
  DOMAIN="gui/$(id -u)"
  launchctl bootout "$DOMAIN/$HELPER_LABEL" 2>/dev/null || true
  # Wait until the old one is really gone; starting the new one too early fails.
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    launchctl print "$DOMAIN/$HELPER_LABEL" >/dev/null 2>&1 || break
    sleep 1
  done
  pkill -x "$APP_NAME" 2>/dev/null || true
  pkill -f "$APP_DIR/Contents/MacOS/$APP_NAME" 2>/dev/null || true   # long names are cut short in the process list
  SIGNATURE="$(codesign -dvv "build/$APP_NAME.app" 2>&1 || true)"
  if printf '%s\n' "$SIGNATURE" | grep -q "Signature=adhoc"; then
    # An ad-hoc signed rebuild is a new app as far as macOS permissions go. Clear the old, now dead,
    # entries so System Settings does not show a switch that is on but does nothing.
    tccutil reset ScreenCapture "$BUNDLE_ID" >/dev/null 2>&1 || true
    tccutil reset Accessibility "$BUNDLE_ID" >/dev/null 2>&1 || true
  fi
  mkdir -p "$HOME/Applications"
  rm -rf "$APP_DIR"
  cp -R "build/$APP_NAME.app" "$APP_DIR"
  echo "installed ~${APP_DIR#"$HOME"}"
  if [ -f "$AGENT_PLIST" ]; then
    launchctl bootstrap "$DOMAIN" "$AGENT_PLIST" && echo "helper restarted"
  else
    echo "next: scripts/login-items.sh install   (starts it now and at every login)"
  fi
fi
