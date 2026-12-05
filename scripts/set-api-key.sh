#!/bin/bash
# Chooses how Claude signs in for this app.
#
#   scripts/set-api-key.sh            asks for an Anthropic API key (typing is hidden) and stores it
#   scripts/set-api-key.sh --remove   deletes the stored key; Claude runs on the Claude Code sign-in again
#   scripts/set-api-key.sh --status   says which of the two is in use
#
# The key goes into your macOS login keychain, under a name that belongs to this copy of the app.
# It is never written to a file or a log, and because you paste it at a hidden prompt it does not
# land in your shell history either. (The key can also be piped in for scripted setups; then
# keeping it out of history is up to you.) The change applies from your next instruction; nothing
# needs restarting.
#
# What this protects against, plainly: the key is encrypted on disk and stays out of backups of
# your project and out of git. It is not hidden from programs you run yourself, which can ask the
# keychain for it the same way this app does.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/config.sh

has_key() { security find-generic-password -s "$KEY_SERVICE" >/dev/null 2>&1; }
# Every entry under this copy's name, in case there is more than one.
remove_key() { while has_key; do security delete-generic-password -s "$KEY_SERVICE" >/dev/null 2>&1 || break; done; }

case "${1:-}" in
  --status)
    if has_key; then echo "$APP_NAME runs Claude on the API key stored in your keychain."
    else echo "$APP_NAME runs Claude on this Mac's Claude Code sign-in. No API key is stored."; fi
    exit 0 ;;
  --remove)
    if has_key; then
      remove_key
      if has_key; then echo "The API key could not be removed from your keychain." >&2; exit 1; fi
      echo "The API key was removed. $APP_NAME runs Claude on this Mac's Claude Code sign-in again."
    else
      echo "No API key was stored for $APP_NAME. Nothing to remove."
    fi
    exit 0 ;;
  "") ;;
  *) echo "Usage: scripts/set-api-key.sh [--remove | --status]" >&2; exit 2 ;;
esac

if [ -t 0 ]; then
  echo "Paste your Anthropic API key and press Return. It will not be shown."
  echo "(Keys are made at https://console.anthropic.com/settings/keys)"
  read -r -s -p "API key: " KEY; echo
else
  read -r KEY || true   # from a pipe, for scripted setups
fi
KEY="$(printf '%s' "$KEY" | tr -d '[:space:]')"

# Only the characters a key is made of. This also keeps the line handed to the keychain tool safe.
case "$KEY" in
  "") echo "No key was entered. Nothing was changed." >&2; exit 1 ;;
  *[!A-Za-z0-9_-]*) echo "That does not look like an API key: it contains characters a key never has. Nothing was changed." >&2; exit 1 ;;
esac
if [ "${#KEY}" -lt 20 ]; then echo "That is too short to be an API key. Nothing was changed." >&2; exit 1; fi
case "$KEY" in
  sk-ant-*) ;;
  *) echo "Note: Anthropic API keys normally start with sk-ant-. Storing it anyway." >&2 ;;
esac

# The key travels to the keychain tool on its standard input, not as an argument, so it never
# shows up in the list of running programs.
# Every value on this line is made of letters, digits, dots, dashes and underscores only.
# -U replaces the entry if there already is one.
printf 'add-generic-password -U -s "%s" -a "%s" -l "%s Anthropic API key" -w "%s"\n' \
  "$KEY_SERVICE" "$APP_NAME" "$APP_NAME" "$KEY" | security -i >/dev/null

if [ "$(security find-generic-password -s "$KEY_SERVICE" -w 2>/dev/null)" != "$KEY" ]; then
  echo "The key could not be stored in your keychain. Nothing was changed." >&2
  exit 1
fi
unset KEY
[ -d "$APP_DIR" ] || echo "Note: $APP_NAME is not installed yet (./install.sh). The key is stored and will be used once it is."
echo "Stored. $APP_NAME now runs Claude on this API key, from your next instruction."
echo "Usage is billed to that API account. To go back: scripts/set-api-key.sh --remove"
