#!/bin/zsh
# Builds a signed release of Keyboard Guru and the Sparkle feed that announces it.
#
#   scripts/release.sh 0.2.0
#
# Writes to dist/:
#   KeyboardGuru-<version>.zip   the app
#   appcast.xml                  the feed: the published one plus this version
#
# Both go on the GitHub release for tag v<version>. Installed copies read the feed from
# the latest release (SUFeedURL in Config/Info.plist), so publishing the release is what
# ships the update. The GitHub workflow (.github/workflows/release.yml) runs this on
# every v* tag.
#
# Needs the "Keyboard Guru Self-Signed" certificate (scripts/make-signing-cert.sh) and the
# Sparkle signing key: in the login keychain locally, or in $SPARKLE_PRIVATE_KEY on CI.
set -euo pipefail

VERSION=${1:?usage: release.sh <version, e.g. 0.2.0>}
VERSION=${VERSION#v}
[[ $VERSION =~ '^[0-9]+\.[0-9]+\.[0-9]+$' ]] || { echo "version must look like 1.2.3" >&2; exit 1; }

ROOT=${0:A:h:h}
DIST=$ROOT/dist
IDENTITY="Keyboard Guru Self-Signed"
FEED_URL=https://github.com/villegascmarco/keyboard-guru/releases/latest/download/appcast.xml
DOWNLOAD_URL=https://github.com/villegascmarco/keyboard-guru/releases/download/v$VERSION/KeyboardGuru-$VERSION.zip
SPARKLE_VERSION=2.10.1
SPARKLE_SHA256=1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27
# Sparkle orders versions by build number, so it must only grow: count commits.
BUILD=$(git -C "$ROOT" rev-list --count HEAD)

export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
rm -rf "$DIST"; mkdir -p "$DIST"

# Sparkle's command-line tools (sign_update), cached between runs.
TOOLS=${XDG_CACHE_HOME:-$HOME/.cache}/sparkle-$SPARKLE_VERSION
if [[ ! -x $TOOLS/bin/sign_update ]]; then
    mkdir -p "$TOOLS"
    curl -fsSL -o "$TOOLS/sparkle.tar.xz" \
        "https://github.com/sparkle-project/Sparkle/releases/download/$SPARKLE_VERSION/Sparkle-$SPARKLE_VERSION.tar.xz"
    echo "$SPARKLE_SHA256  $TOOLS/sparkle.tar.xz" | shasum -a 256 -c - >/dev/null
    tar -xf "$TOOLS/sparkle.tar.xz" -C "$TOOLS"
fi

echo "Building $VERSION (build $BUILD)…"
# Hardened runtime stays off: without an Apple team ID, its library validation would
# refuse to load Sparkle.framework. It only matters for Apple notarization.
xcodebuild build \
    -project "$ROOT/KeyboardGuru.xcodeproj" -scheme KeyboardGuru -configuration Release \
    -destination 'platform=macOS' -derivedDataPath "$DIST/dd" \
    MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD" \
    CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$IDENTITY" \
    DEVELOPMENT_TEAM= ENABLE_HARDENED_RUNTIME=NO

APP=$DIST/dd/Build/Products/Release/KeyboardGuru.app
codesign --verify --deep --strict "$APP"
codesign -d -r- "$APP" 2>&1 | grep -q 'certificate leaf = H' ||
    { echo "app is not signed with '$IDENTITY'" >&2; exit 1; }

ZIP=$DIST/KeyboardGuru-$VERSION.zip
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"

if [[ -n ${SPARKLE_PRIVATE_KEY:-} ]]; then
    SIGNATURE=$(print -rn -- "$SPARKLE_PRIVATE_KEY" | "$TOOLS/bin/sign_update" --ed-key-file - -p "$ZIP")
else
    SIGNATURE=$("$TOOLS/bin/sign_update" --account keyboard-guru -p "$ZIP")
fi

# The published feed, if there is one yet, so older entries carry over.
curl -fsSL -o "$DIST/previous-appcast.xml" "$FEED_URL" 2>/dev/null || rm -f "$DIST/previous-appcast.xml"

/usr/bin/python3 -I "$ROOT/scripts/appcast.py" \
    --previous "$DIST/previous-appcast.xml" --out "$DIST/appcast.xml" \
    --version "$VERSION" --build "$BUILD" --url "$DOWNLOAD_URL" \
    --length "$(stat -f %z "$ZIP")" --signature "$SIGNATURE"
rm -rf "$DIST/dd" "$DIST/previous-appcast.xml"

echo "Done:"
ls -l "$DIST"
