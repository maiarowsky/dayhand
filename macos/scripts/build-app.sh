#!/bin/sh
# Builds Dayhand.app into macos/dist/ from the Swift package: a release build of the Dayhand product, the
# Info.plist from Bundle/, Sparkle.framework, and the resource bundles SwiftPM made. The app is for the Mac that built
# it; scripts/release-app.sh turns it into one that other Macs accept (Developer ID, notarization, appcast).
#
#   scripts/build-app.sh            # release build into dist/Dayhand.app
#   DAYHAND_CONFIGURATION=debug scripts/build-app.sh
#   DAYHAND_APP_OUT=<path>.app scripts/build-app.sh     # somewhere else; an app already there is replaced
#   DAYHAND_ARCHS="arm64 x86_64" scripts/build-app.sh   # for Apple silicon and Intel (default: this Mac's)
#
# Updates (docs/macos.md#updates): the app checks DAYHAND_APPCAST_URL (by default the appcast of the project's
# GitHub Releases) only when DAYHAND_SPARKLE_PUBLIC_KEY holds the public EdDSA key of the release key pair. Without
# it, which is the default, the app never checks and Settings says updates are not available in this build.
#
# Builds run under `nice` and one at a time on this machine (the shared lock of the iOS and macOS builds).
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CONFIGURATION=${DAYHAND_CONFIGURATION:-release}
VERSION=${DAYHAND_VERSION:-0.4.0}
BUILD_NUMBER=${DAYHAND_BUILD:-$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 1)}
LOCK=${DAYHAND_BUILD_LOCK:-/private/tmp/mussh-ios-build.lock}
APPCAST_URL=${DAYHAND_APPCAST_URL:-https://github.com/maiarowsky/dayhand/releases/download/dayhand-macos-appcast/appcast.xml}
SPARKLE_PUBLIC_KEY=${DAYHAND_SPARKLE_PUBLIC_KEY:-}
APP=${DAYHAND_APP_OUT:-$ROOT/dist/Dayhand.app}
case "$APP" in
  /*.app) ;;
  *)
    echo "DAYHAND_APP_OUT must be the full path of an .app." >&2
    exit 1
    ;;
esac

if [ -n "$SPARKLE_PUBLIC_KEY" ] && [ "$(printf '%s' "$SPARKLE_PUBLIC_KEY" | base64 -D 2>/dev/null | wc -c | tr -d ' ')" != 32 ]; then
  echo "DAYHAND_SPARKLE_PUBLIC_KEY is not a public EdDSA key (32 bytes in base64, as generate_keys prints it)." >&2
  exit 1
fi

set -- -c "$CONFIGURATION"
for arch in ${DAYHAND_ARCHS:-}; do set -- "$@" --arch "$arch"; done

cd "$ROOT"
nice -n 15 lockf "$LOCK" swift build "$@" --product Dayhand
BIN_DIR=$(swift build "$@" --show-bin-path)

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$BIN_DIR/Dayhand" "$APP/Contents/MacOS/Dayhand"
# The binary finds it through its rpath @executable_path/../Frameworks (Package.swift).
ditto "$BIN_DIR/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"
PLIST="$APP/Contents/Info.plist"
sed -e "s/__VERSION__/$VERSION/" -e "s/__BUILD__/$BUILD_NUMBER/" Bundle/Info.plist > "$PLIST"
plutil -replace SUFeedURL -string "$APPCAST_URL" "$PLIST"
if [ -n "$SPARKLE_PUBLIC_KEY" ]; then
  plutil -replace SUPublicEDKey -string "$SPARKLE_PUBLIC_KEY" "$PLIST"
else
  plutil -remove SUPublicEDKey "$PLIST"
fi
printf 'APPL????' > "$APP/Contents/PkgInfo"

# Where a package looks for its resources depends on the build system that generated its accessor: Swift Build (the
# default in Xcode 27, products in .build/out) looks in Contents/Resources, which a signature can seal; the older
# native one looks only next to Contents, which codesign refuses, so such a build runs here but cannot be released.
case "$BIN_DIR" in
  */out/Products/*) RESOURCES="$APP/Contents/Resources" ;;
  *) RESOURCES="$APP" ;;
esac
for bundle in "$BIN_DIR"/*.bundle; do
  [ -e "$bundle" ] || continue
  cp -R "$bundle" "$RESOURCES/"
done

plutil -lint "$APP/Contents/Info.plist" >/dev/null
echo "Built $APP ($VERSION, build $BUILD_NUMBER, $CONFIGURATION, updates $([ -n "$SPARKLE_PUBLIC_KEY" ] && echo "from $APPCAST_URL" || echo off))"
echo "Run: open \"$APP\""
