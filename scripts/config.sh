# Shared settings for the scripts. Sourced, not run.
#
# Everything that names an installed copy is derived from the app's name here, and build.sh writes
# the same values into the app, so the helper and the scripts always agree.
#
# To build a second, fully separate copy (its own app, folder, port, login item and signing key),
# set these in the environment before running any script, for example:
#
#   export TELEHAND_NAME=TelehandTest TELEHAND_PORT=8378
#
# Two copies whose names differ (ignoring capitals) share nothing. Give each its own port.

# Settings for this Mac only, if you have any: scripts/config.local.sh is never committed. Use it
# to keep your installed copy under a name of your own, for example:
#   TELEHAND_NAME=MyRemote
# A name given in the environment always means "some other copy", so then the file is not read at
# all: a test copy can never pick up, or be mistaken for, the copy the file describes.
if [ -z "${TELEHAND_NAME-}" ] && [ -f "$(dirname "${BASH_SOURCE[0]}")/config.local.sh" ]; then
  _env_port="${TELEHAND_PORT-}"
  _env_id="${TELEHAND_BUNDLE_ID-}"
  source "$(dirname "${BASH_SOURCE[0]}")/config.local.sh"
  if [ -n "$_env_port" ]; then TELEHAND_PORT="$_env_port"; fi   # what you typed still wins over the file
  if [ -n "$_env_id" ]; then TELEHAND_BUNDLE_ID="$_env_id"; fi
  unset _env_port _env_id
fi

APP_NAME="${TELEHAND_NAME:-Telehand}"
PORT="${TELEHAND_PORT:-8377}"

# These values end up in folder names that the scripts create and delete, so they are checked
# strictly. Letters and digits only: no slash or dot can ever reach a delete, and two different
# names can never boil down to the same identifier.
case "$APP_NAME" in
  ""|*[!A-Za-z0-9]*|[0-9]*) echo "TELEHAND_NAME may only contain letters and digits, and must start with a letter (got: $APP_NAME)" >&2; return 1 2>/dev/null || exit 1 ;;
esac
if [ "${#APP_NAME}" -gt 30 ]; then echo "TELEHAND_NAME may be at most 30 characters" >&2; return 1 2>/dev/null || exit 1; fi
case "$PORT" in
  ""|*[!0-9]*) echo "TELEHAND_PORT must be a number (got: $PORT)" >&2; return 1 2>/dev/null || exit 1 ;;
esac
if [ "${#PORT}" -gt 5 ] || [ "$PORT" -lt 1024 ] || [ "$PORT" -gt 65535 ]; then echo "TELEHAND_PORT must be between 1024 and 65535" >&2; return 1 2>/dev/null || exit 1; fi

SLUG="$(printf '%s' "$APP_NAME" | tr '[:upper:]' '[:lower:]')"
BUNDLE_ID="${TELEHAND_BUNDLE_ID:-local.$SLUG.helper}"
case "$BUNDLE_ID" in
  ""|*[!A-Za-z0-9.-]*) echo "TELEHAND_BUNDLE_ID may only contain letters, digits, . and - (got: $BUNDLE_ID)" >&2; return 1 2>/dev/null || exit 1 ;;
esac

APP_DIR="$HOME/Applications/$APP_NAME.app"
SUPPORT="$HOME/Library/Application Support/$APP_NAME"
LOG_DIR="$HOME/Library/Logs"

SIGN_NAME="$APP_NAME Local Signing"
KEYCHAIN="$HOME/Library/Keychains/$SLUG-signing.keychain-db"
PWFILE="$SUPPORT/signing-password"

# Where an Anthropic API key is kept in the keychain, if you store one (scripts/set-api-key.sh).
KEY_SERVICE="$BUNDLE_ID.anthropic-api-key"
# Where the fingerprint of the installed files is kept (install.sh writes it, the helper checks it).
SEAL_SERVICE="$BUNDLE_ID.files"

AGENTS_DIR="$HOME/Library/LaunchAgents"
HELPER_LABEL="$BUNDLE_ID"                 # the helper finds its own login item by this name
TS_LABEL="local.$SLUG.tailscaled"
