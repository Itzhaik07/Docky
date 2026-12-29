#!/bin/bash
#
# Builds Docky.app from source, signs it, and optionally installs it.
#
#   Scripts/build.sh              build to ./build/Docky.app
#   Scripts/build.sh --install    also copy to /Applications and relaunch
#   Scripts/build.sh --run        build, then launch from ./build
#
# Signing: uses the self-signed "Docky" certificate if present. It must stay
# the SAME certificate: macOS ties the Accessibility and Screen Recording
# grants to it, and installed copies only accept updates signed with it.
# Without it the build is signed ad hoc, which works but needs the permissions
# granted again after every rebuild. Set DOCKY_SIGN_IDENTITY to use your own.

set -euo pipefail
cd "$(dirname "$0")/.."

APP_NAME="Docky"
BUNDLE_ID="com.itzhaik07.docky"
VERSION="0.3.3"
BUILD_NUMBER="10"
CONFIG="release"
OUT="build"
APP="$OUT/$APP_NAME.app"
IDENTITY="${DOCKY_SIGN_IDENTITY:-Docky}"

INSTALL=0
RUN=0
for arg in "$@"; do
  case "$arg" in
    --install) INSTALL=1 ;;
    --run) RUN=1 ;;
    --debug) CONFIG="debug" ;;
    *) echo "unknown option: $arg" >&2; exit 1 ;;
  esac
done

echo "==> Building ($CONFIG)"
# Universal: SwiftPM builds host-arch only by default, which shipped
# an arm64-only binary that simply will not launch on an Intel Mac.
swift build -c "$CONFIG" --arch arm64 --arch x86_64 2>&1 | grep -v "was deprecated in macOS 27" | grep -v "^ *[0-9]* |" | grep -v "^ *|" | grep -v "^\[#" || true
# SwiftPM maintains .build/<config> as a symlink into the real products
# directory, which has moved across toolchains (.build/apple/Products/<Config>,
# now .build/out/Products/<Config>). The symlink is the stable interface, so it
# is the primary; the layout-specific paths only catch a stale or missing link.
CONFIG_CAP="$(tr '[:lower:]' '[:upper:]' <<< "${CONFIG:0:1}")${CONFIG:1}"
BIN=".build/$CONFIG/$APP_NAME"
[ -f "$BIN" ] || BIN=".build/out/Products/$CONFIG_CAP/$APP_NAME"
[ -f "$BIN" ] || BIN=".build/apple/Products/$CONFIG_CAP/$APP_NAME"
[ -f "$BIN" ] || { echo "build failed: no binary at $BIN" >&2; exit 1; }

echo "==> Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/$APP_NAME"
# Debug symbols carry the full path of this folder, and so the builder's
# username. Nothing at runtime needs them.
[ "$CONFIG" = "release" ] && strip -S "$APP/Contents/MacOS/$APP_NAME"
[ -f Assets/AppIcon.icns ] && cp Assets/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp Sounds/*.wav "$APP/Contents/Resources/" 2>/dev/null || true

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>$APP_NAME</string>
  <key>CFBundleDisplayName</key><string>$APP_NAME</string>
  <key>CFBundleExecutable</key><string>$APP_NAME</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>DockyRepository</key><string>Itzhaik07/Docky</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>NSHumanReadableCopyright</key><string>Free and open source.</string>
  <key>NSSupportsAutomaticTermination</key><false/>
  <key>NSSupportsSuddenTermination</key><false/>
</dict>
</plist>
PLIST

echo "==> Signing as \"$IDENTITY\""
if security find-identity -p codesigning 2>/dev/null | grep -q "\"$IDENTITY\""; then
  codesign --force --options runtime --sign "$IDENTITY" "$APP"
else
  echo "    identity not found — falling back to ad-hoc."
  echo "    (Permissions will need re-granting after each rebuild.)"
  codesign --force --sign - "$APP"
fi
codesign -d -r- "$APP" 2>&1 | grep designated || true

if [ "$INSTALL" = "1" ]; then
  echo "==> Installing to /Applications"
  pkill -x "$APP_NAME" 2>/dev/null || true
  # Opening it while the old copy is still quitting fails with error -600.
  for _ in $(seq 1 50); do pgrep -x "$APP_NAME" >/dev/null || break; sleep 0.1; done
  rm -rf "/Applications/$APP_NAME.app"
  cp -R "$APP" "/Applications/$APP_NAME.app"
  # -g: never pull focus from whatever is in front.
  open -g "/Applications/$APP_NAME.app"
  echo "    launched from /Applications"
elif [ "$RUN" = "1" ]; then
  pkill -x "$APP_NAME" 2>/dev/null || true
  open "$APP"
  echo "==> launched $APP"
else
  echo "==> Done: $APP"
fi
