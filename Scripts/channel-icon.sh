#!/bin/zsh
# Select only artwork; this does not change bundle identity or release maturity.
set -euo pipefail
ROOT="${0:A:h:h}"
CHANNEL="${RELEASE_CHANNEL:-${APP_CHANNEL:-}}"
if [[ "${TALKREAD_ALPHA:-0}" != 0 ]]; then
  [[ -z "$CHANNEL" || "$CHANNEL" == alpha || "$CHANNEL" == α ]] || { print -u2 'Alpha flag conflicts with icon channel'; exit 64; }
  CHANNEL=alpha
fi
if [[ "${TALKREAD_BETA:-0}" != 0 ]]; then
  [[ -z "$CHANNEL" || "$CHANNEL" == beta || "$CHANNEL" == β ]] || { print -u2 'Beta flag conflicts with icon channel'; exit 64; }
  CHANNEL=beta
fi
if [[ -z "$CHANNEL" ]]; then
  CHANNEL=$(/usr/libexec/PlistBuddy -c 'Print CreatorOSChannel' "$ROOT/Resources/Info.plist" 2>/dev/null || true)
fi
CHANNEL="${CHANNEL:-stable}"
case "$CHANNEL" in
  alpha|α) CHANNEL=alpha ;;
  beta|β) CHANNEL=beta ;;
  stable|release|public|rc|RC) CHANNEL=stable ;;
  *) print -u2 "Unknown icon channel: $CHANNEL"; exit 64 ;;
esac
ICON="$ROOT/Design/Icon/Channels/$CHANNEL.icns"
[[ -f "$ICON" ]] || { print -u2 "Missing channel artwork: $ICON"; exit 1; }
print -r -- "$ICON"
