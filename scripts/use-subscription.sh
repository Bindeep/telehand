#!/bin/bash
# Makes this app run Claude on your Claude subscription, through the sign-in Claude Code already
# has on this Mac. Nothing is copied or stored: the app simply uses that sign-in whenever no API key
# is stored for it.
#
#   scripts/use-subscription.sh            checks the sign-in, offers to sign in if there is none,
#                                          and offers to remove a stored API key (a key would win)
#   scripts/use-subscription.sh --status   only says what is in use; changes nothing
#   scripts/use-subscription.sh --yes      as the first, without asking before removing a stored key
#
# The other choice is an Anthropic API key, billed per use: scripts/set-api-key.sh
# Before relying on this one, read "How Claude signs in" in README.md: Anthropic's terms have
# something to say about using a Claude sign-in in tools other than their own.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/config.sh

MODE="${1:-}"
case "$MODE" in
  ""|--status|--yes) ;;
  *) echo "Usage: scripts/use-subscription.sh [--status | --yes]" >&2; exit 2 ;;
esac

has_key() { security find-generic-password -s "$KEY_SERVICE" >/dev/null 2>&1; }
remove_key() { while has_key; do security delete-generic-password -s "$KEY_SERVICE" >/dev/null 2>&1 || break; done; }

CLAUDE="$(command -v claude || echo "$HOME/.local/bin/claude")"
if [ ! -x "$CLAUDE" ]; then
  echo "Claude Code was not found on this Mac. Install it from https://claude.com/claude-code, then run this again." >&2
  exit 1
fi

# The app starts Claude with a clean set of settings, so what counts is Claude Code's own, default
# sign-in. Anything your Terminal session adds (another profile, a key, a token) is left out here
# too, or this would look at a sign-in the app never uses.
status() {
  env -u CLAUDE_CONFIG_DIR -u ANTHROPIC_API_KEY -u ANTHROPIC_AUTH_TOKEN -u CLAUDE_CODE_OAUTH_TOKEN -u ANTHROPIC_BASE_URL \
    "$CLAUDE" auth status --json 2>/dev/null || true
}
# One field out of that answer: field loggedIn, field authMethod, field subscriptionType.
# The answer is first cut into one field per line, so it reads the same whether Claude Code prints
# it spread over lines or all on one.
field() { printf '%s' "$STATUS" | tr ',{}' '\n\n\n' | sed -n "s/^[[:space:]]*\"$1\":[[:space:]]*\"\{0,1\}\([^\"]*\)\"\{0,1\}[[:space:]]*$/\1/p" | head -1; }

STATUS="$(status)"
if [ -z "$STATUS" ]; then
  echo "This copy of Claude Code cannot say whether it is signed in (it is too old). Update it with: claude update" >&2
  exit 1
fi

if [ "$(field loggedIn)" != "true" ]; then
  if [ "$MODE" = "--status" ]; then
    echo "Claude Code on this Mac is not signed in. $APP_NAME cannot use a subscription until it is."
    echo "To sign in: scripts/use-subscription.sh"
    exit 0
  fi
  echo "Claude Code on this Mac is not signed in."
  if [ -t 0 ]; then
    read -r -p "Sign in with your Claude account now? A browser window opens. [Y/n] " yn
    case "$yn" in n|N|no|NO) echo "Nothing was changed. Run this again when you want to sign in."; exit 0 ;; esac
    env -u CLAUDE_CONFIG_DIR -u ANTHROPIC_API_KEY -u ANTHROPIC_AUTH_TOKEN -u CLAUDE_CODE_OAUTH_TOKEN -u ANTHROPIC_BASE_URL \
      "$CLAUDE" auth login --claudeai || true
    STATUS="$(status)"
    if [ "$(field loggedIn)" != "true" ]; then echo "The sign-in did not finish. Nothing was changed." >&2; exit 1; fi
  else
    echo "Sign in first, in a Terminal window:  claude auth login --claudeai    Then run this again." >&2
    exit 1
  fi
fi

METHOD="$(field authMethod)"
PLAN="$(field subscriptionType)"
if [ "$METHOD" != "claude.ai" ]; then
  echo "Claude Code on this Mac is signed in, but not with a Claude subscription (it says: ${METHOD:-unknown})."
  echo "That kind of sign-in is billed per use, like an API key. For your subscription, sign in again with:"
  echo "  claude auth login --claudeai"
  exit 1
fi
WITH="your Claude subscription${PLAN:+ ($PLAN)}"

if has_key; then
  if [ "$MODE" = "--status" ]; then
    echo "$APP_NAME runs Claude on the API key stored in your keychain, billed per use."
    echo "Claude Code is also signed in with $WITH. To use that instead: scripts/use-subscription.sh"
    exit 0
  fi
  echo "An API key is stored for $APP_NAME. While it is there, the key is used and billed, not the subscription."
  if [ "$MODE" != "--yes" ]; then
    if [ ! -t 0 ]; then echo "Nothing was changed. To remove the key: scripts/use-subscription.sh --yes" >&2; exit 1; fi
    read -r -p "Remove the stored API key, so that the subscription is used? [y/N] " yn
    case "$yn" in y|Y|yes|YES) ;; *) echo "Nothing was changed. $APP_NAME keeps using the API key."; exit 0 ;; esac
  fi
  remove_key
  if has_key; then echo "The API key could not be removed from your keychain." >&2; exit 1; fi
  echo "The API key was removed."
fi

echo "$APP_NAME runs Claude on $WITH, through Claude Code's sign-in on this Mac."
if [ "$MODE" != "--status" ]; then
  echo "Nothing else to set up; it applies from your next instruction. To use an API key instead: scripts/set-api-key.sh"
  [ -d "$APP_DIR" ] || echo "Note: $APP_NAME is not installed yet (./install.sh)."
fi
