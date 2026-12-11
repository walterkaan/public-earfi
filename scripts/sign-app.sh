#!/bin/bash
# Sign inside-out. SIGN_IDENTITY="-" is ad-hoc. A release identity is used when set.
set -euo pipefail

APP="${1:-}"
if [[ -z "$APP" || ! -d "$APP" ]]; then
  echo "usage: sign-app.sh Public\\ EarFi.app" >&2
  exit 1
fi

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IDENTITY="${SIGN_IDENTITY:--}"
echo "Signing with identity: $IDENTITY"

sign_one() {
  local target="$1" identifier="$2" entitlements="${3:-}"
  local args=(--force --sign "$IDENTITY" --options runtime --identifier "$identifier")
  if [[ "$IDENTITY" != "-" ]]; then
    args+=(--timestamp)
  fi
  if [[ -n "$entitlements" ]]; then
    args+=(--entitlements "$entitlements")
  fi
  codesign "${args[@]}" "$target"
}

# APPSTORE=1: sandboxed variant. Helpers get app-sandbox + inherit only. Ad-hoc
# signing ("-") still applies these, so a local sandbox test needs no certificates.
# The packaging script passes APPSTORE_APP_ENTITLEMENTS with the team ID keys added.
if [[ "${APPSTORE:-}" == "1" ]]; then
  BUNDLE_ID="${APPSTORE_BUNDLE_ID:-channel.roomcast.mac}"
  FFMPEG_ENT="$ROOT/scripts/appstore-helper.entitlements"
  MEDIAMTX_ENT="$ROOT/scripts/appstore-helper.entitlements"
  APP_ENT="${APPSTORE_APP_ENTITLEMENTS:-$ROOT/scripts/appstore-app.entitlements}"
else
  BUNDLE_ID="channel.roomcast.app"
  FFMPEG_ENT="$ROOT/scripts/ffmpeg.entitlements"
  MEDIAMTX_ENT="$ROOT/scripts/mediamtx.entitlements"
  APP_ENT="$ROOT/Sources/PublicEarFi/PublicEarFi.entitlements"
fi

sign_one "$APP/Contents/Helpers/ffmpeg" "$BUNDLE_ID.ffmpeg" "$FFMPEG_ENT"
sign_one "$APP/Contents/Helpers/mediamtx" "$BUNDLE_ID.mediamtx" "$MEDIAMTX_ENT"
sign_one "$APP" "$BUNDLE_ID" "$APP_ENT"
codesign --verify --deep --strict --verbose=2 "$APP"
echo "Signature verified"
