#!/bin/bash
#
# Packages a release: builds, signs, zips, and prints the checksum plus the
# release-notes boilerplate.
#
#   Scripts/release.sh 0.1.0
#
# Distribution is direct download, un-notarized. That means macOS quarantines
# the download and Gatekeeper refuses the first launch — the user opens
# System Settings ▸ Privacy & Security and clicks "Open Anyway" (or strips
# the flag with xattr). The generated notes say so plainly, because a user
# who hits that dialog with no warning concludes the app is broken.
#
# Notarizing (a paid Apple Developer account) removes that step entirely.
# Everything else about the build is identical.

set -euo pipefail
cd "$(dirname "$0")/.."

APP_NAME="Docky"
VERSION="${1:-}"
[ -n "$VERSION" ] || { echo "usage: Scripts/release.sh <version>" >&2; exit 1; }

OUT="dist"
ZIP="$OUT/$APP_NAME-$VERSION.zip"

[[ "$VERSION" =~ ^[0-9]+(\.[0-9]+)+$ ]] || { echo "not a version number: $VERSION" >&2; exit 1; }

# Installed copies only accept updates signed with this certificate.
IDENTITY="${DOCKY_SIGN_IDENTITY:-Docky}"
security find-identity -p codesigning | grep -q "\"$IDENTITY\"" \
    || { echo "signing certificate not found: installed copies would refuse this update" >&2; exit 1; }

# The app reports the version in build.sh, and that is what the updater compares.
if ! grep -q "^VERSION=\"$VERSION\"" Scripts/build.sh; then
  BUILD=$(( $(sed -n 's/^BUILD_NUMBER="\(.*\)"/\1/p' Scripts/build.sh) + 1 ))
  sed -i '' -e "s/^VERSION=.*/VERSION=\"$VERSION\"/" -e "s/^BUILD_NUMBER=.*/BUILD_NUMBER=\"$BUILD\"/" Scripts/build.sh
fi

echo "==> Building $APP_NAME $VERSION"
./Scripts/build.sh >/dev/null
[ -d "build/$APP_NAME.app" ] || { echo "build produced no app" >&2; exit 1; }

# Never ship the path (and username) of the Mac it was built on.
if grep -rqaF "$HOME" "build/$APP_NAME.app"; then
  echo "the app contains $HOME: not packaging it" >&2; exit 1
fi

rm -rf "$OUT"; mkdir -p "$OUT"

echo "==> Packaging"
# ditto preserves the bundle's signature and resource forks; `zip` does not.
ditto -c -k --norsrc --keepParent "build/$APP_NAME.app" "$ZIP"

SHA=$(shasum -a 256 "$ZIP" | awk '{print $1}')
SIZE=$(du -h "$ZIP" | awk '{print $1}')

echo "==> Signature check"
codesign -dv "build/$APP_NAME.app" 2>&1 | grep -E "Identifier|TeamIdentifier|Signature" || true
spctl -a -vv "build/$APP_NAME.app" 2>&1 | head -2 || true

cat > "$OUT/RELEASE_NOTES.md" <<NOTES
## $APP_NAME $VERSION

<!-- describe what changed -->

### Install

1. Download \`$APP_NAME-$VERSION.zip\` below and unzip it.
2. Drag **$APP_NAME.app** to your Applications folder.
3. **First launch:** macOS will say it can't check the app for malicious
   software. That's because this build isn't notarized — open
   **System Settings ▸ Privacy & Security**, scroll down, and click
   **Open Anyway**. You only do this once.

   Prefer the terminal? \`xattr -d com.apple.quarantine /Applications/$APP_NAME.app\`

4. Grant the permissions it asks for. $APP_NAME reads only what it needs and
   only goes online to check for updates.

Building from source avoids the Gatekeeper step entirely:
\`\`\`bash
git clone https://github.com/Itzhaik07/Docky.git && cd $APP_NAME && ./Scripts/build.sh --install
\`\`\`

### Checksum

\`\`\`
SHA-256  $SHA
\`\`\`
NOTES

echo
echo "==> Done"
echo "    $ZIP  ($SIZE)"
echo "    sha256: $SHA"
echo "    notes:  $OUT/RELEASE_NOTES.md"
echo
echo "To publish (installed copies will offer it within a day):"
echo "    git push && gh release create v$VERSION $ZIP --title \"$APP_NAME $VERSION\" --notes-file $OUT/RELEASE_NOTES.md"
