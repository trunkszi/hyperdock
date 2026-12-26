#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$PWD"
INSTALL_DIR="/Applications"
APP="$INSTALL_DIR/HyperDock.app"
CONFIG="${CONFIG:-Debug}"
# shellcheck source=scripts/signing-lib.sh
. "$ROOT/scripts/signing-lib.sh"

echo "==> Generating Xcode project"
xcodegen generate --quiet

echo "==> Building ($CONFIG)"
set +e
xcodebuild \
  -project HyperDock.xcodeproj \
  -scheme HyperDock \
  -configuration "$CONFIG" \
  -derivedDataPath "$ROOT/.build/DerivedData" \
  -quiet \
  build 2>&1 | grep -v "CoreSimulator" | grep -v "^$"
STATUS=${PIPESTATUS[0]}
set -e
if [ "$STATUS" -ne 0 ]; then
  echo "==> BUILD FAILED"
  exit "$STATUS"
fi

BUILT="$ROOT/.build/DerivedData/Build/Products/$CONFIG/HyperDock.app"
if [ ! -d "$BUILT" ]; then
  echo "==> Could not find built app at $BUILT"
  exit 1
fi

if [ "$CONFIG" = "Release" ]; then
  CONTAMINATION="$(release_contamination "$BUILT")"
  if [ -n "$CONTAMINATION" ]; then
    echo "==> REFUSING: Release contains debug dylibs or coverage instrumentation"
    printf '%s\n' "$CONTAMINATION" | head -5 | sed 's/^/    /'
    exit 1
  fi
fi

# Signed before it is installed, so a signing failure leaves the working copy in place.
STAGED="$ROOT/.build/stage/HyperDock.app"
rm -rf "$ROOT/.build/stage"
mkdir -p "$ROOT/.build/stage"
cp -R "$BUILT" "$STAGED"

IDENTITIES=""
if [ -f "$SIGN_KEYCHAIN" ]; then
  IDENTITIES="$(security find-identity "$SIGN_KEYCHAIN" 2>/dev/null || true)"
fi
if [[ "$IDENTITIES" == *"$SIGN_IDENTITY"* ]]; then
  echo "==> Signing as '$SIGN_IDENTITY'"
  unlock_signing_keychain
  sign_bundle "$STAGED" "$SIGN_IDENTITY" --keychain "$SIGN_KEYCHAIN"
else
  echo "==> Signing (ad-hoc — run scripts/setup-signing.sh to stop losing permissions on rebuild)"
  sign_bundle "$STAGED" -
fi

echo "==> Installing to $APP"
mkdir -p "$INSTALL_DIR"
pkill -x HyperDock 2>/dev/null || true
rm -rf "$APP"
mv "$STAGED" "$APP"

/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
  -f "$APP" 2>/dev/null || true

echo "==> designated requirement (stable across rebuilds if certificate-based):"
codesign -d -r- "$APP" 2>&1 | grep '^designated' | sed 's/^/    /' || true
echo
echo "==> Built $APP"
echo
echo "    Launch it with:  open \"$APP\""
echo
echo "    Do NOT run the binary directly from a shell. A process started that way"
echo "    inherits the TERMINAL's TCC grants rather than the app's, so permissions"
echo "    will look granted when they are not."
