#!/bin/sh
# Makes a release of Dayhand for macOS that other Macs accept: builds the app for Apple silicon and Intel, signs it
# with the Developer ID and the hardened runtime, has Apple notarize it, staples the ticket, packs it and adds it to
# the appcast that installed apps read. It publishes nothing: the archive and appcast.xml wait in
# macos/dist/release-<version>/, and that folder exists only when every step passed.
#
#   DAYHAND_VERSION=X.Y.Z scripts/release-app.sh               # a release, from a clean checkout
#   DAYHAND_VERSION=X.Y.Z scripts/release-app.sh --rehearsal   # the same steps with no certificate, key or Apple
#
# A release needs, all from the maintainer (docs/macos.md#releasing); secrets stay in the login Keychain:
#   DAYHAND_SIGN_IDENTITY        the certificate's name, "Developer ID Application: <name> (<team>)"
#   DAYHAND_NOTARY_PROFILE       the profile saved with `xcrun notarytool store-credentials`
#   DAYHAND_SPARKLE_PUBLIC_KEY   the public EdDSA key `generate_keys` printed
# Optional:
#   DAYHAND_SPARKLE_KEY_FILE     the private EdDSA key in a file instead of the Keychain
#   DAYHAND_RELEASE_NOTES        an .html, .md or .txt file for the update window
#   DAYHAND_CHANNEL              "preview": only Macs that include preview versions see it
#   DAYHAND_APPCAST_URL          where installed apps look for updates; the archive is published next to it
#   DAYHAND_BUILD                the build number (default: the commit count); it has to rise with every release
#
# A rehearsal signs ad hoc, skips Apple, and makes a throwaway EdDSA key in dist/rehearsal.key, shared by later
# rehearsals so that one can update to the next. Its app has its own bundle id, keeps its plan in dist/rehearsal-data
# and its sign-in in memory, and does not open dayhand:// links, so it never touches the Dayhand on this Mac. It
# reads an appcast only when DAYHAND_APPCAST_URL names one.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SPARKLE="$ROOT/.build/artifacts/sparkle/Sparkle/bin"
NAME="Dayhand Planner"
BUNDLE_ID=io.github.maiarowsky.dayhand

fail() {
  echo "release-app: $*" >&2
  exit 1
}

REHEARSAL=0
case "${1:-}" in
  "") ;;
  --rehearsal) REHEARSAL=1 ;;
  *) fail "unknown option $1 (only --rehearsal)" ;;
esac

VERSION=${DAYHAND_VERSION:-}
printf '%s' "$VERSION" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$' || fail "set DAYHAND_VERSION to X.Y.Z"
APPCAST_URL=${DAYHAND_APPCAST_URL:-}
if [ -z "$APPCAST_URL" ]; then
  if [ "$REHEARSAL" = 1 ]; then
    APPCAST_URL=http://127.0.0.1/appcast.xml
  else
    APPCAST_URL=https://github.com/maiarowsky/dayhand/releases/download/dayhand-macos-appcast/appcast.xml
  fi
fi
[ "${APPCAST_URL##*/}" = appcast.xml ] || fail "DAYHAND_APPCAST_URL must end in /appcast.xml"
NOTES=${DAYHAND_RELEASE_NOTES:-}
if [ -n "$NOTES" ]; then
  [ -f "$NOTES" ] || fail "no release notes at $NOTES"
  case "$NOTES" in *.html | *.md | *.txt) ;; *) fail "release notes must be .html, .md or .txt" ;; esac
fi
KEY_FILE=${DAYHAND_SPARKLE_KEY_FILE:-}
[ -z "$KEY_FILE" ] || [ -f "$KEY_FILE" ] || fail "no private EdDSA key at $KEY_FILE"

if [ "$REHEARSAL" = 1 ]; then
  OUT="$ROOT/dist/rehearsal-$VERSION"
  IDENTITY=-
  BUNDLE_ID=$BUNDLE_ID.rehearsal
  mkdir -p "$ROOT/dist"
  if [ -z "$KEY_FILE" ]; then
    KEY_FILE="$ROOT/dist/rehearsal.key"
    [ -f "$KEY_FILE" ] || (umask 077 && openssl rand -base64 32 > "$KEY_FILE")
  fi
  # Sparkle's key file is the 32-byte Ed25519 seed in base64; the public key follows from it.
  PUBLIC_KEY=${DAYHAND_SPARKLE_PUBLIC_KEY:-$(swift - "$KEY_FILE" <<'EOF'
import CryptoKit
import Foundation
let text = try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8)
let seed = Data(base64Encoded: text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? Data()
print(try Curve25519.Signing.PrivateKey(rawRepresentation: seed).publicKey.rawRepresentation.base64EncodedString())
EOF
  )}
else
  OUT="$ROOT/dist/release-$VERSION"
  IDENTITY=${DAYHAND_SIGN_IDENTITY:-}
  PROFILE=${DAYHAND_NOTARY_PROFILE:-}
  PUBLIC_KEY=${DAYHAND_SPARKLE_PUBLIC_KEY:-}
  case "$IDENTITY" in
    "Developer ID Application: "*) ;;
    *) fail "set DAYHAND_SIGN_IDENTITY to a \"Developer ID Application: …\" certificate" ;;
  esac
  [ -n "$PROFILE" ] || fail "set DAYHAND_NOTARY_PROFILE to the notarytool profile"
  [ -n "$PUBLIC_KEY" ] || fail "set DAYHAND_SPARKLE_PUBLIC_KEY to the public EdDSA key"
  [ -z "$(git -C "$ROOT" status --porcelain)" ] || fail "the checkout has uncommitted changes"
  # The build number is the commit count, which a shallow clone gets wrong.
  [ "$(git -C "$ROOT" rev-parse --is-shallow-repository)" = false ] || fail "the checkout is a shallow clone"
  security find-identity -v -p codesigning | grep -Fq "\"$IDENTITY\"" || fail "no valid certificate \"$IDENTITY\" in the Keychain"
  xcrun notarytool history --keychain-profile "$PROFILE" >/dev/null || fail "Apple does not accept the notarytool profile $PROFILE"
fi

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
trap 'exit 1' INT TERM
UPDATES="$WORK/updates"
mkdir "$UPDATES"

BUILD_NUMBER=${DAYHAND_BUILD:-$(git -C "$ROOT" rev-list --count HEAD)}
printf '%s' "$BUILD_NUMBER" | grep -Eq '^[0-9]+$' || fail "DAYHAND_BUILD must be a whole number"
ARCHIVE="$UPDATES/Dayhand-Planner-$VERSION.zip"

# generate_appcast adds to the appcast it finds, so earlier versions stay listed.
if [ "$REHEARSAL" = 0 ] || [ -n "${DAYHAND_APPCAST_URL:-}" ]; then
  status=$(curl -sSL -o "$WORK/published.xml" -w '%{http_code}' "$APPCAST_URL") || fail "could not read $APPCAST_URL"
  case "$status" in
    200) mv "$WORK/published.xml" "$UPDATES/appcast.xml" ;;
    404) echo "No appcast is published at $APPCAST_URL yet: this is its first version." ;;
    *) fail "$APPCAST_URL answered $status" ;;
  esac
fi
# Before the build and Apple, because generate_appcast accepts both: an older build would never be offered, and a
# repeated one changes the published entry in place, which keeps its channel, so a preview would never become stable.
if [ -f "$UPDATES/appcast.xml" ]; then
  python3 -I - "$UPDATES/appcast.xml" "$BUILD_NUMBER" "${ARCHIVE##*/}" <<'EOF' || fail "this version cannot follow the published ones"
import sys
import xml.etree.ElementTree as ElementTree
sparkle = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
path, build, archive = sys.argv[1], int(sys.argv[2]), sys.argv[3]
for item in ElementTree.parse(path).iter("item"):
    published = int(item.findtext(sparkle + "version"))
    if published >= build:
        sys.exit(f"build {published} is already published; this build is {build} and has to be newer")
    if item.find("enclosure").get("url").rsplit("/", 1)[-1] == archive:
        sys.exit(f"{archive} is already published; choose another DAYHAND_VERSION")
EOF
fi

APP="$WORK/$NAME.app"
DAYHAND_CONFIGURATION=release DAYHAND_ARCHS="arm64 x86_64" DAYHAND_VERSION="$VERSION" DAYHAND_BUILD="$BUILD_NUMBER" \
  DAYHAND_APPCAST_URL="$APPCAST_URL" DAYHAND_SPARKLE_PUBLIC_KEY="$PUBLIC_KEY" DAYHAND_APP_OUT="$APP" \
  "$ROOT/scripts/build-app.sh"
PLIST="$APP/Contents/Info.plist"

if [ "$REHEARSAL" = 1 ]; then
  plutil -replace CFBundleIdentifier -string "$BUNDLE_ID" "$PLIST"
  plutil -remove CFBundleURLTypes "$PLIST"
  # In Info.plist rather than the environment, so that it still holds when Sparkle starts the updated app.
  plutil -insert LSEnvironment -xml "<dict/>" "$PLIST"
  plutil -insert LSEnvironment.DAYHAND_DATA_DIR -string "$ROOT/dist/rehearsal-data" "$PLIST"
  plutil -insert LSEnvironment.DAYHAND_CREDENTIALS -string memory "$PLIST"
fi

# Signs with the hardened runtime. An ad hoc signature has no team, and the runtime loads Sparkle.framework only from
# the app's own team, so a rehearsal has to turn that check off.
sign() {
  if [ "$REHEARSAL" = 1 ]; then
    codesign --force --sign - --options runtime --timestamp=none "$@"
  else
    codesign --force --sign "$IDENTITY" --options runtime --timestamp "$@"
  fi
}
# Inside out: each signature seals the ones inside it.
FRAMEWORK="$APP/Contents/Frameworks/Sparkle.framework"
sign "$FRAMEWORK/Versions/B/XPCServices/Installer.xpc"
sign --preserve-metadata=entitlements "$FRAMEWORK/Versions/B/XPCServices/Downloader.xpc"
sign "$FRAMEWORK/Versions/B/Autoupdate"
sign "$FRAMEWORK/Versions/B/Updater.app"
sign "$FRAMEWORK"
if [ "$REHEARSAL" = 1 ]; then
  plutil -create xml1 "$WORK/rehearsal.entitlements"
  plutil -insert 'com\.apple\.security\.cs\.disable-library-validation' -bool true "$WORK/rehearsal.entitlements"
  sign --entitlements "$WORK/rehearsal.entitlements" "$APP"
else
  sign "$APP"
fi
codesign --verify --deep --strict "$APP" || fail "the signature is not valid"

if [ "$REHEARSAL" = 0 ]; then
  ditto -c -k --keepParent "$APP" "$WORK/notarize.zip"
  # notarytool can exit with 0 when Apple refuses the app, so the status decides.
  xcrun notarytool submit "$WORK/notarize.zip" --keychain-profile "$PROFILE" --wait --output-format json > "$WORK/notary.json" ||
    fail "the app could not be sent to Apple: $(cat "$WORK/notary.json")"
  notarized=$(plutil -extract status raw "$WORK/notary.json") || notarized=unknown
  if [ "$notarized" != Accepted ]; then
    id=$(plutil -extract id raw "$WORK/notary.json") || id="<id>"
    fail "Apple did not notarize the app ($notarized). Why: xcrun notarytool log $id --keychain-profile \"$PROFILE\""
  fi
  xcrun stapler staple "$APP"
  xcrun stapler validate "$APP"
  spctl --assess --type execute --verbose=2 "$APP" > "$WORK/gatekeeper.txt" 2>&1 ||
    fail "Gatekeeper refuses the app: $(cat "$WORK/gatekeeper.txt")"
  grep -Fq "source=Notarized Developer ID" "$WORK/gatekeeper.txt" ||
    fail "Gatekeeper does not see a notarized app: $(cat "$WORK/gatekeeper.txt")"
fi
ditto -c -k --keepParent "$APP" "$ARCHIVE"

[ -z "$NOTES" ] || cp "$NOTES" "${ARCHIVE%.zip}.${NOTES##*.}"
set -- --embed-release-notes --maximum-versions 0 --download-url-prefix "${APPCAST_URL%appcast.xml}"
[ -z "${DAYHAND_CHANNEL:-}" ] || set -- "$@" --channel "$DAYHAND_CHANNEL"
[ -z "$KEY_FILE" ] || set -- "$@" --ed-key-file "$KEY_FILE"
"$SPARKLE/generate_appcast" "$@" "$UPDATES"

# generate_appcast only warns about a private key that does not match the app's public one.
python3 -I - "$UPDATES/appcast.xml" "$BUILD_NUMBER" <<'EOF' || fail "the appcast is not fit to publish"
import sys
import xml.etree.ElementTree as ElementTree
sparkle = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
path, build = sys.argv[1], sys.argv[2]
signed = [
    item.find("enclosure").get(sparkle + "edSignature")
    for item in ElementTree.parse(path).iter("item")
    if item.findtext(sparkle + "version") == build
]
if not signed:
    sys.exit(f"build {build} is missing from the appcast")
if not all(signed):
    sys.exit("the archive has no EdDSA signature: the private key does not match DAYHAND_SPARKLE_PUBLIC_KEY")
EOF

mkdir -p "$ROOT/dist"
rm -rf "$OUT"
mv "$UPDATES" "$OUT"
echo "Ready in $OUT ($VERSION, build $BUILD_NUMBER, $([ "$REHEARSAL" = 1 ] && echo rehearsal || echo "signed and notarized"))"
