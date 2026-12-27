#!/usr/bin/env bash
#
# package.sh — build a universal MaccessHub release and package it into dist/MaccessHub.dmg.
#
# With a "Developer ID Application" identity in the keychain the app is signed
# with the hardened runtime, the DMG is signed, and — when an ASC API key env
# file is available — the DMG is notarized and stapled so it opens cleanly on
# any Mac. Otherwise an unsigned DMG is produced.
#
# The version comes from VERSION (e.g. 1.0.3, set by release.sh from the tag);
# the build number is the commit count so Sparkle always sees it increase.
#
# Optional overrides:
#   DEVID_IDENTITY  "Developer ID Application: … (TEAMID)"   (auto-detected)
#   ASC_ENV         path to a file exporting ASC_KEY_PATH, ASC_KEY_ID, ASC_ISSUER
#                   (default: Signing/asc.env here, else ../DECTalkApple/Signing/asc.env)
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$HERE"
APP=MaccessHub
PROJ="$APP.xcodeproj"
DIST="$HERE/dist"
ENT="Sources/$APP/$APP.entitlements"
ASC_ENV="${ASC_ENV:-}"
if [ -z "$ASC_ENV" ]; then
  for candidate in "$HERE/Signing/asc.env" "$HERE/../DECTalkApple/Signing/asc.env"; do
    [ -f "$candidate" ] && ASC_ENV="$candidate" && break
  done
fi

command -v xcodegen >/dev/null || { echo "xcodegen not found (brew install xcodegen)"; exit 1; }
xcodegen generate >/dev/null
mkdir -p "$DIST"

DEVID="${DEVID_IDENTITY:-}"
if [ -z "$DEVID" ]; then
  DEVID="$(security find-identity -v -p codesigning 2>/dev/null \
    | grep 'Developer ID Application' | head -1 | sed -E 's/.*"(.*)".*/\1/' || true)"
fi

VERSION="${VERSION:-$(grep -m1 'MARKETING_VERSION:' project.yml | sed -E 's/.*"([^"]+)".*/\1/')}"
BUILD_NUMBER="${BUILD_NUMBER:-$(git rev-list --count HEAD)}"
echo "==> Building $APP $VERSION ($BUILD_NUMBER), universal Release (arm64 and x86_64)"
xcodebuild -project "$PROJ" -scheme "$APP" -configuration Release \
  -destination 'generic/platform=macOS' \
  -derivedDataPath build/pkg \
  ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO \
  MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM="" build >/dev/null
BUNDLE="build/pkg/Build/Products/Release/$APP.app"
if ! xcrun lipo "$BUNDLE/Contents/MacOS/$APP" -verify_arch arm64 x86_64; then
  echo "Expected $APP to contain both arm64 and x86_64 before packaging" >&2
  exit 1
fi

if [ -n "$DEVID" ]; then
  echo "==> Signing with Developer ID + hardened runtime ($DEVID)"
  cs() { codesign --force --options runtime --timestamp --sign "$DEVID" "$@"; }
  # Sparkle ships helper executables that must be signed inside-out before the app.
  SPARKLE="$BUNDLE/Contents/Frameworks/Sparkle.framework"
  if [ -d "$SPARKLE" ]; then
    for x in "$SPARKLE"/Versions/B/XPCServices/*.xpc; do [ -e "$x" ] && cs "$x"; done
    [ -e "$SPARKLE/Versions/B/Autoupdate" ] && cs "$SPARKLE/Versions/B/Autoupdate"
    [ -e "$SPARKLE/Versions/B/Updater.app" ] && cs "$SPARKLE/Versions/B/Updater.app"
    cs "$SPARKLE"
  fi
  codesign --force --options runtime --timestamp --entitlements "$ENT" --sign "$DEVID" "$BUNDLE"
  codesign --verify --deep --strict --verbose=1 "$BUNDLE" 2>&1 | tail -1
else
  echo "==> No Developer ID identity found — building an UNSIGNED DMG"
fi

echo "==> Creating DMG"
STAGE="$(mktemp -d)"
cp -R "$BUNDLE" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
rm -f "$DIST/$APP.dmg"
hdiutil create -volname "$APP" -srcfolder "$STAGE" -ov -format UDZO "$DIST/$APP.dmg" >/dev/null
rm -rf "$STAGE"

if [ -n "$DEVID" ]; then
  codesign --force --timestamp --sign "$DEVID" "$DIST/$APP.dmg"
  if [ -n "$ASC_ENV" ] && [ -f "$ASC_ENV" ]; then
    # shellcheck disable=SC1090
    source "$ASC_ENV"
    echo "==> Notarizing DMG (can take a few minutes)…"
    xcrun notarytool submit "$DIST/$APP.dmg" \
      --key "$ASC_KEY_PATH" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER" --wait
    xcrun stapler staple "$DIST/$APP.dmg"
    echo "==> Notarized + stapled."
  else
    echo "==> Signed with Developer ID but NOT notarized (no ASC env file)."
  fi
fi

echo; ls -lh "$DIST/$APP.dmg"
