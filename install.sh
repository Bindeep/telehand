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

# Seals what was just installed. The helper works out a fingerprint of the phone page and of the
# agent as they now sit on this Mac; it is kept in the keychain, and the helper checks against it
# before it serves the page or starts the agent, so files changed behind its back are not used.
# Only the parts named were installed just now; a part that was not keeps the seal it had, so
# that updating one part never blesses whatever happens to be in the other.
#   seal_files "web agent"     seal_files web     seal_files agent     seal_files ""
SEALED=""   # set by the copying steps below: which parts were really installed in this run
seal_files() {
  local parts=" $1 " app bin line old new w a t
  # A helper from before sealing existed does not know --digest: it would start up as an ordinary
  # copy. A helper that does says so in its Info.plist. The installed one is asked first, and the
  # freshly built one is the fallback.
  knows_sealing() { /usr/libexec/PlistBuddy -c "Print :SealsFiles" "$1/Contents/Info.plist" 2>/dev/null | grep -q true; }
  app="$APP_DIR"
  if ! knows_sealing "$app"; then app="build/$APP_NAME.app"; fi
  if ! knows_sealing "$app"; then
    echo "note: the files are not sealed, because the installed helper is older than sealing. Run ./install.sh (without options) once."
    return 0
  fi
  bin="$app/Contents/MacOS/$APP_NAME"
  line="$("$bin" --digest 2>/dev/null || true)"
  if ! printf '%s' "$line" | grep -Eq '^web=[0-9a-f]{64};agent=[0-9a-f]{64};tailscaled=[0-9a-f,]*$'; then
    echo "note: the files could not be sealed (the helper did not give a fingerprint). Run ./install.sh again."
    return 0
  fi
  field() { printf '%s' "$1" | tr ';' '\n' | sed -n "s/^$2=//p" | head -1; }
  old="$(security find-generic-password -s "$SEAL_SERVICE" -a seal -w 2>/dev/null || true)"
  w="$(field "$line" web)"; a="$(field "$line" agent)"; t="$(field "$line" tailscaled)"
  case "$parts" in *" web "*) ;; *) w="$(field "$old" web)" ;; esac
  case "$parts" in *" agent "*) ;; *) a="$(field "$old" agent)" ;; esac
  # Which Tailscale program may say who is connecting. It is shown, because it is trusted on its
  # word. One that was not there at the last install is only accepted when you say so: that is
  # expected after Tailscale was updated, and not otherwise.
  local told wanted="" id where yn kept atterminal=no
  kept="$(field "$old" tailscaled)"
  if [ -t 0 ] && [ -r /dev/tty ]; then atterminal=yes; fi   # asked before the loop below takes over the input
  told="$("$bin" --tailscale-programs 2>/dev/null || true)"
  if [ -n "$told" ]; then
    while read -r id where; do
      [ -n "$id" ] || continue
      case ",$kept," in
        *",$id,"*) wanted="$wanted,$id" ;;
        *)
          if [ -z "$old" ]; then
            echo "trusting Tailscale at: $where"
            wanted="$wanted,$id"
          elif [ "$atterminal" = yes ]; then
            echo "A Tailscale program that was not there at the last install: $where"
            read -r -p "Trust it to say which device is connecting? Expected after updating Tailscale. [y/N] " yn < /dev/tty || yn=""
            case "$yn" in y|Y|yes|YES) wanted="$wanted,$id" ;; *) echo "not trusted. Phones coming through it can only watch and chat." ;; esac
          else
            echo "note: a Tailscale program that was not there at the last install was NOT trusted: $where"
            echo "      Run ./install.sh in a Terminal window to be asked about it. Until then, phones coming through it can only watch and chat."
          fi ;;
      esac
    done <<TELL
$told
TELL
  fi
  t="${wanted#,}"
  new="web=$w;agent=$a;tailscaled=$t"
  printf 'add-generic-password -U -s "%s" -a "seal" -l "%s file seal" -w "%s"\n' "$SEAL_SERVICE" "$APP_NAME" "$new" | security -i >/dev/null 2>&1 || true
  if [ "$(security find-generic-password -s "$SEAL_SERVICE" -a seal -w 2>/dev/null || true)" != "$new" ]; then
    echo "error: the seal could not be written to your keychain (is it locked? this can happen over ssh)." >&2
    echo "       Until it is, $APP_NAME will refuse to show the phone page or start Claude. Unlock the Mac and run ./install.sh again." >&2
    return 0
  fi
  echo "files sealed"
  # Say so when a part that was left alone does not match what it was sealed as.
  if [ "$w" != "$(field "$line" web)" ]; then echo "note: the phone page on this Mac is not what was sealed. Run ./install.sh --web, or ./install.sh for everything."; fi
  if [ "$a" != "$(field "$line" agent)" ]; then echo "note: the agent on this Mac is not what was sealed. Run ./install.sh --agent, or ./install.sh for everything."; fi
}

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
  SEALED="$SEALED web"
  echo "phone app files updated"
fi

# The Claude agent runs on Bun and uses the Claude Code sign-in on this Mac.
if [ "$WHAT" = all ] || [ "$WHAT" = --agent ] || [ "$WHAT" = --helper ]; then
  if [ -d agent/node_modules ]; then
    mkdir -p "$SUPPORT/agent" "$SUPPORT/workspace"
    rsync -a --checksum --delete agent/ "$SUPPORT/agent/"
    BUN="$(command -v bun || echo "$HOME/.bun/bin/bun")"
    CLAUDE="$(command -v claude || echo "$HOME/.local/bin/claude")"
    printf '{"runtime":"%s","script":"%s","claude":"%s"}\n' "$BUN" "$SUPPORT/agent/agent.ts" "$CLAUDE" > "$SUPPORT/agent.json"
    pkill -f "$SUPPORT/agent/agent.ts" 2>/dev/null || true   # the helper starts a fresh one on the next instruction
    SEALED="$SEALED agent"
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
  seal_files "$SEALED"   # before the helper starts again, so its first check already finds the new seal
  if [ -f "$AGENT_PLIST" ]; then
    launchctl bootstrap "$DOMAIN" "$AGENT_PLIST" && echo "helper restarted"
  else
    echo "next: scripts/login-items.sh install   (starts it now and at every login)"
  fi
fi

# Only the phone page or the agent was updated: the helper keeps running, and needs the new seal.
if [ "$WHAT" = --web ] || [ "$WHAT" = --agent ]; then seal_files "$SEALED"; fi
