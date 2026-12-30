#!/bin/sh
# Builds a local developer app; never installs it or reads provider credentials.
# MERCURIUS_CHANNEL=beta builds "Mercurius Beta", a separate app with its own settings and permissions.
set -eu
TASK_ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd -P)
cd "$TASK_ROOT"
case "${MERCURIUS_CHANNEL:-stable}" in
    stable) TASK_NAME=Mercurius; TASK_BUNDLE_ID=au.com.mykoala.mercurius ;;
    beta) TASK_NAME='Mercurius Beta'; TASK_BUNDLE_ID=au.com.mykoala.mercurius.beta ;;
    *) printf '%s\n' 'MERCURIUS_CHANNEL must be stable or beta.' >&2; exit 1 ;;
esac
[ "$(uname -m)" = arm64 ] || { printf '%s\n' 'Requires an Apple Silicon Mac.' >&2; exit 1; }
: "${MERCURIUS_SIGNING_IDENTITY:?Set your own Apple Development or Developer ID Application signing identity.}"
[ "$MERCURIUS_SIGNING_IDENTITY" != - ] || { printf '%s\n' 'Use your own Apple signing identity; ad-hoc signing is not supported.' >&2; exit 1; }
for TASK_RESOURCE in Info.plist PrivacyInfo.xcprivacy AppIcon.icns Licences.txt cursus-clip.js PixelifySans.ttf OFL-PixelifySans.txt Koa/koa-hello-512.png Koa/koa-listen-512.png Koa/koa-happy-512.png Koa/koa-think-512.png; do
    [ -f "Resources/$TASK_RESOURCE" ] && [ ! -L "Resources/$TASK_RESOURCE" ] || { printf '%s\n' "Missing or symlinked resource: $TASK_RESOURCE" >&2; exit 1; }
done
[ ! -L dist ] || { printf '%s\n' 'dist must not be a symlink.' >&2; exit 1; }
mkdir -p dist
TASK_OUTPUT=$(mktemp -d "$TASK_ROOT/dist/Mercurius.XXXXXXXX")
TASK_APP="$TASK_OUTPUT/$TASK_NAME.app"
trap 'rm -rf "$TASK_OUTPUT"' EXIT HUP INT TERM
xcrun swift build --jobs 2 --configuration release --arch arm64 --product CursusVox
TASK_BIN=$(xcrun swift build --configuration release --arch arm64 --show-bin-path)
[ -f "$TASK_BIN/CursusVox" ] || { printf '%s\n' 'Release binary is missing.' >&2; exit 1; }
# grep exits 0 on a match, 1 on none and 2 on a read error; only 1 is clean.
TASK_HOOKS=0
LC_ALL=C /usr/bin/grep -aFq -- --self-test- "$TASK_BIN/CursusVox" || TASK_HOOKS=$?
[ "$TASK_HOOKS" -ne 0 ] || { printf '%s\n' 'Release binary still contains debug-only self-test hooks.' >&2; exit 1; }
[ "$TASK_HOOKS" -eq 1 ] || { printf '%s\n' 'Could not read the release binary.' >&2; exit 1; }
mkdir -p "$TASK_APP/Contents/MacOS" "$TASK_APP/Contents/Resources/Koa"
cp "$TASK_BIN/CursusVox" "$TASK_APP/Contents/MacOS/CursusVox"
cp Resources/Info.plist "$TASK_APP/Contents/Info.plist"
if [ "$TASK_NAME" != Mercurius ]; then
    /usr/bin/plutil -replace CFBundleIdentifier -string "$TASK_BUNDLE_ID" "$TASK_APP/Contents/Info.plist"
    /usr/bin/plutil -replace CFBundleName -string "$TASK_NAME" "$TASK_APP/Contents/Info.plist"
    /usr/bin/plutil -replace CFBundleDisplayName -string "$TASK_NAME" "$TASK_APP/Contents/Info.plist"
fi
TASK_REVISION=source-archive
if [ "$(git rev-parse --show-toplevel 2>/dev/null || true)" = "$TASK_ROOT" ]; then
    TASK_REVISION=$(git rev-parse --short=12 HEAD)
    if [ -n "$(git status --porcelain --untracked-files=normal)" ]; then TASK_REVISION="$TASK_REVISION-dirty"; fi
fi
/usr/libexec/PlistBuddy -c "Add :CursusSourceRevision string $TASK_REVISION" "$TASK_APP/Contents/Info.plist"
for TASK_RESOURCE in PrivacyInfo.xcprivacy AppIcon.icns Licences.txt cursus-clip.js PixelifySans.ttf OFL-PixelifySans.txt Koa/koa-hello-512.png Koa/koa-listen-512.png Koa/koa-happy-512.png Koa/koa-think-512.png; do
    cp "Resources/$TASK_RESOURCE" "$TASK_APP/Contents/Resources/$TASK_RESOURCE"
done
plutil -lint "$TASK_APP/Contents/Info.plist" "$TASK_APP/Contents/Resources/PrivacyInfo.xcprivacy"
if [ -n "${MERCURIUS_SIGNING_KEYCHAIN:-}" ]; then
    codesign --force --sign "$MERCURIUS_SIGNING_IDENTITY" --keychain "$MERCURIUS_SIGNING_KEYCHAIN" "$TASK_APP"
else
    codesign --force --sign "$MERCURIUS_SIGNING_IDENTITY" "$TASK_APP"
fi
codesign --verify --deep --strict "$TASK_APP"
trap - EXIT HUP INT TERM
printf '%s\n' "$TASK_APP"
