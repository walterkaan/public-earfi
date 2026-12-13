#!/bin/bash
# Build, sign and package the sandboxed Mac App Store variant of RoomCast.
# Run this on Walter's Mac. It does NOT upload anything. It prints the
# validate and upload commands at the end for you to run yourself.
#
# You need (Apple Developer portal, Certificates, Identifiers & Profiles):
#   - an "Apple Distribution" certificate (signs the app)
#   - a "Mac Installer Distribution" certificate (signs the .pkg)
#   - a Mac App Store provisioning profile for channel.roomcast.mac
# See docs/APP_STORE.md.
#
#   APPSTORE_PROFILE=~/Downloads/RoomCast_Mac_AppStore.provisionprofile \
#   PUBLIC_EARFI_VERSION=1.0.0 PUBLIC_EARFI_BUILD=4 ./scripts/package-appstore.sh
# PUBLIC_EARFI_BUILD must be higher than every build already uploaded for this
# version. The next upload is build 4 (build 3 was the last upload).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

VERSION="${PUBLIC_EARFI_VERSION:-1.0.0}"
BUILD_NUMBER="${PUBLIC_EARFI_BUILD:-4}"
TEAM_ID="${APPSTORE_TEAM_ID:-6G2V545X95}"
BUNDLE_ID="${APPSTORE_BUNDLE_ID:-channel.roomcast.mac}"
APP_IDENTITY="${APPSTORE_APP_IDENTITY:-Apple Distribution: Walter Kaan (6G2V545X95)}"
# Older portals call this "3rd Party Mac Developer Installer"; newer ones
# call it "Mac Installer Distribution". Run: security find-identity -v
# and set APPSTORE_INSTALLER_IDENTITY to the exact name if this default fails.
INSTALLER_IDENTITY="${APPSTORE_INSTALLER_IDENTITY:-3rd Party Mac Developer Installer: Walter Kaan (6G2V545X95)}"
PROFILE="${APPSTORE_PROFILE:-}"

if [[ -z "$PROFILE" || ! -f "$PROFILE" ]]; then
  echo "Set APPSTORE_PROFILE to the Mac App Store .provisionprofile for $BUNDLE_ID." >&2
  exit 1
fi

# The profile must be for this bundle ID and team.
PROFILE_PLIST="$(mktemp -t roomcast-profile).plist"
security cms -D -i "$PROFILE" > "$PROFILE_PLIST"
PROFILE_APPID="$(/usr/libexec/PlistBuddy -c "Print :Entitlements:com.apple.application-identifier" "$PROFILE_PLIST" 2>/dev/null || true)"
rm -f "$PROFILE_PLIST"
if [[ "$PROFILE_APPID" != "$TEAM_ID.$BUNDLE_ID" ]]; then
  echo "Profile app ID is '$PROFILE_APPID' but this build is '$TEAM_ID.$BUNDLE_ID'." >&2
  exit 1
fi

# The app entitlements plus the two keys the store signature needs. These stay
# out of scripts/appstore-app.entitlements so an ad-hoc local test still launches
# (those keys need a provisioning profile).
mkdir -p "$ROOT/build"
ENT="$ROOT/build/appstore-app-signed.entitlements"
cp "$ROOT/scripts/appstore-app.entitlements" "$ENT"
/usr/libexec/PlistBuddy -c "Add :com.apple.application-identifier string $TEAM_ID.$BUNDLE_ID" "$ENT"
/usr/libexec/PlistBuddy -c "Add :com.apple.developer.team-identifier string $TEAM_ID" "$ENT"

export APPSTORE=1
export APPSTORE_BUNDLE_ID="$BUNDLE_ID"
export APPSTORE_PROFILE="$PROFILE"
export APPSTORE_APP_ENTITLEMENTS="$ENT"
export SIGN_IDENTITY="$APP_IDENTITY"
export PUBLIC_EARFI_VERSION="$VERSION"
export PUBLIC_EARFI_BUILD="$BUILD_NUMBER"
unset SKIP_X86   # App Store builds are universal

"$ROOT/scripts/build-app.sh"

APP="$ROOT/dist/RoomCast.app"
PKG="$ROOT/dist/RoomCast-AppStore-$VERSION.pkg"
rm -f "$PKG"
productbuild --component "$APP" /Applications --sign "$INSTALLER_IDENTITY" "$PKG"

echo
echo "== Entitlements actually signed =="
for target in "$APP" "$APP/Contents/Helpers/ffmpeg" "$APP/Contents/Helpers/mediamtx"; do
  echo "--- $target"
  codesign -d --entitlements :- "$target" 2>/dev/null || true
done
echo
pkgutil --check-signature "$PKG"
echo
echo "Built $PKG (version $VERSION, build $BUILD_NUMBER). Nothing has been uploaded."
echo
echo "Validate, then upload, yourself. Use an App Store Connect API key"
echo "(Users and Access, Integrations) or an Apple ID with an app-specific password:"
echo
echo "  xcrun altool --validate-app -f \"$PKG\" -t macos --apiKey KEY_ID --apiIssuer ISSUER_ID"
echo "  xcrun altool --upload-app   -f \"$PKG\" -t macos --apiKey KEY_ID --apiIssuer ISSUER_ID"
echo "    (or: -u APPLE_ID -p @keychain:APP_SPECIFIC_PASSWORD_ITEM)"
echo
echo "Or drag the .pkg into the Transporter app and press Deliver."
