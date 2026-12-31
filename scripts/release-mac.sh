#!/bin/sh
# Maintainers only. Builds Mercurius from a clean commit, has Apple notarise it, and makes a disk
# image that opens on other people's Macs. It never publishes, installs or opens anything.
#
#   MERCURIUS_SIGNING_IDENTITY   your Developer ID Application identity
#   MERCURIUS_NOTARY_KEY         path to an App Store Connect API key, outside this folder
#   MERCURIUS_NOTARY_KEY_ID      its key ID
#   MERCURIUS_NOTARY_ISSUER      its issuer ID
#
# The app is uploaded to Apple, which scans it for malware.
set -eu
TASK_ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd -P)
cd "$TASK_ROOT"
stop() { printf '%s\n' "$*" >&2; exit 1; }
: "${MERCURIUS_SIGNING_IDENTITY:?Set your Developer ID Application identity.}"
: "${MERCURIUS_NOTARY_KEY:?Set the path to your App Store Connect API key.}"
: "${MERCURIUS_NOTARY_KEY_ID:?Set the key ID.}"
: "${MERCURIUS_NOTARY_ISSUER:?Set the issuer ID.}"
[ -f "$MERCURIUS_NOTARY_KEY" ] || stop 'The App Store Connect API key file is missing.'
[ "$(git rev-parse --show-toplevel 2>/dev/null || true)" = "$TASK_ROOT" ] || stop 'Release from a git clone.'
TASK_CHANGES=$(git status --porcelain --untracked-files=normal)
[ -z "$TASK_CHANGES" ] || stop 'Commit or remove your changes first. A release must match one commit.'

TASK_BUILT=$(MERCURIUS_CHANNEL=stable MERCURIUS_RELEASE=1 sh scripts/build-app.sh)
TASK_APP=$(printf '%s\n' "$TASK_BUILT" | tail -n 1)
[ -d "$TASK_APP" ] || stop 'The build did not produce an app.'
TASK_OUT=$(dirname -- "$TASK_APP")
case "$TASK_OUT" in *..*|"$TASK_ROOT/dist/Mercurius."*/*) stop "Unexpected build output: $TASK_APP" ;; "$TASK_ROOT/dist/Mercurius."?*) ;; *) stop "Unexpected build output: $TASK_APP" ;; esac
# A refused disk image looks just like a good one, so nothing survives a failed release.
trap 'rm -rf "$TASK_OUT"' EXIT
trap 'exit 1' HUP INT TERM
TASK_VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$TASK_APP/Contents/Info.plist")
TASK_DMG="$TASK_OUT/Mercurius-$TASK_VERSION.dmg"

# An Apple Development signature passes codesign but is refused on every other Mac.
TASK_SIGNATURE=$(codesign --display --verbose=2 "$TASK_APP" 2>&1)
case "$TASK_SIGNATURE" in *'Authority=Developer ID Application: '*) ;; *) stop 'Sign with a Developer ID Application identity.' ;; esac
case "$TASK_SIGNATURE" in *'(runtime)'*) ;; *) stop 'The app is missing the hardened runtime.' ;; esac
codesign --display --entitlements - --xml "$TASK_APP" > "$TASK_OUT/rights.plist" 2>/dev/null
TASK_RIGHTS=$(plutil -convert json -o - "$TASK_OUT/rights.plist")
rm -f "$TASK_OUT/rights.plist"
[ "$TASK_RIGHTS" = '{"com.apple.security.device.audio-input":true}' ] || stop "The app asks for the wrong rights: $TASK_RIGHTS"

# notarytool can exit 0 for a refused upload, so read the verdict itself.
notarise() {
    TASK_VERDICT="$TASK_OUT/notary.json"
    xcrun notarytool submit "$1" --key "$MERCURIUS_NOTARY_KEY" --key-id "$MERCURIUS_NOTARY_KEY_ID" \
        --issuer "$MERCURIUS_NOTARY_ISSUER" --wait --timeout 30m --output-format json > "$TASK_VERDICT" || true
    TASK_STATUS=$(plutil -extract status raw -o - "$TASK_VERDICT" 2>/dev/null || true)
    TASK_ID=$(plutil -extract id raw -o - "$TASK_VERDICT" 2>/dev/null || true)
    [ "$TASK_STATUS" = Accepted ] || stop "Apple did not accept $(basename -- "$1"): ${TASK_STATUS:-no answer}. Submission: ${TASK_ID:-none}. Read it with: xcrun notarytool log"
    rm -f "$TASK_VERDICT"
}

# Staple the app as well as the disk image, so it also opens offline once copied out.
ditto -c -k --keepParent "$TASK_APP" "$TASK_OUT/upload.zip"
notarise "$TASK_OUT/upload.zip"
rm -f "$TASK_OUT/upload.zip"
xcrun stapler staple -q "$TASK_APP"

mkdir "$TASK_OUT/image"
ditto "$TASK_APP" "$TASK_OUT/image/Mercurius.app"
ln -s /Applications "$TASK_OUT/image/Applications"
hdiutil create -quiet -fs HFS+ -format UDZO -volname Mercurius -srcfolder "$TASK_OUT/image" "$TASK_DMG"
rm -rf "$TASK_OUT/image"
set -- --sign "$MERCURIUS_SIGNING_IDENTITY" --timestamp
[ -z "${MERCURIUS_SIGNING_KEYCHAIN:-}" ] || set -- "$@" --keychain "$MERCURIUS_SIGNING_KEYCHAIN"
codesign "$@" "$TASK_DMG"
notarise "$TASK_DMG"
xcrun stapler staple -q "$TASK_DMG"

# Ask Gatekeeper the question every downloader's Mac will ask.
codesign --verify --deep --strict "$TASK_APP"
codesign --verify --strict "$TASK_DMG"
xcrun stapler validate -q "$TASK_APP"
xcrun stapler validate -q "$TASK_DMG"
spctl --assess --type execute "$TASK_APP"
spctl --assess --type open --context context:primary-signature "$TASK_DMG"
trap - EXIT HUP INT TERM
printf 'Built from %s. Nothing was published.\n' "$(git rev-parse HEAD)"
shasum -a 256 "$TASK_DMG"
