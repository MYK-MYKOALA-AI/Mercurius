#!/bin/sh
# One-command install from source: builds Mercurius, signs it with your own Apple identity and
# puts it in ~/Applications. MERCURIUS_CHANNEL=beta installs the separate "Mercurius Beta" instead. The script reads no API keys and uploads nothing. It replaces only a
# previous Mercurius build at ~/Applications/Mercurius.app (checked by bundle ID), which goes to
# your Trash after the new copy is verified.
set -eu
TASK_ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd -P)
cd "$TASK_ROOT"
case "${MERCURIUS_CHANNEL:-stable}" in
    stable) TASK_NAME=Mercurius; TASK_BUNDLE_ID=au.com.mykoala.mercurius ;;
    beta) TASK_NAME='Mercurius Beta'; TASK_BUNDLE_ID=au.com.mykoala.mercurius.beta ;;
    *) printf '%s\n' 'MERCURIUS_CHANNEL must be stable or beta.' >&2; exit 1 ;;
esac
export MERCURIUS_CHANNEL="${MERCURIUS_CHANNEL:-stable}"
say() { printf '%s\n' "$*" >&2; }
[ "$(uname -m)" = arm64 ] || { say 'Mercurius needs an Apple Silicon Mac.'; exit 1; }
TASK_MAJOR=$(sw_vers -productVersion | cut -d. -f1)
[ "$TASK_MAJOR" -ge 26 ] 2>/dev/null || { say 'Mercurius needs macOS 26 or later.'; exit 1; }
xcrun --find swift >/dev/null 2>&1 || {
    say 'Install Xcode from the App Store, open it once to finish setup, then run this again.'
    exit 1
}
# ps reports a single path separator even when HOME has trailing slashes.
while [ "$HOME" != / ] && [ "${HOME%/}" != "$HOME" ]; do HOME=${HOME%/}; done
TASK_DEST="$HOME/Applications/$TASK_NAME.app"
TASK_EXECUTABLE="$TASK_DEST/Contents/MacOS/CursusVox"
# Only a previous Mercurius build may sit at the destination; checked now and again just before
# the swap, because the build takes minutes.
check_destination() {
    if [ -L "$TASK_DEST" ] || { [ -e "$TASK_DEST" ] && [ ! -d "$TASK_DEST" ]; }; then
        say "$TASK_DEST is not a Mercurius build; move it away and run this again."
        exit 1
    fi
    if [ -d "$TASK_DEST" ]; then
        TASK_EXISTING=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$TASK_DEST/Contents/Info.plist" 2>/dev/null || true)
        [ "$TASK_EXISTING" = "$TASK_BUNDLE_ID" ] || {
            say "$TASK_DEST is not a Mercurius build; move it away and run this again."
            exit 1
        }
        # Recovery can exist only in memory. Never terminate a user's session.
        TASK_PROCESSES=$(ps -axo comm=) || {
            say 'Mercurius could not check whether the app is running. No changes made.'
            exit 1
        }
        if printf '%s\n' "$TASK_PROCESSES" | grep -Fqx "$TASK_EXECUTABLE"; then
            say 'Mercurius is running. Save any recovered dictation, quit from the menu bar, then run this again.'
            exit 1
        fi
    fi
}
check_destination
mkdir -p "$HOME/Applications"
TASK_LOCK="$HOME/Applications/.$TASK_NAME-install.lock"
mkdir "$TASK_LOCK" 2>/dev/null || {
    say "Another Mercurius install is running. If none is, remove $TASK_LOCK and run this again."
    exit 1
}
TASK_STAGE=
TASK_CLEAN_BUILD=
cleanup() {
    # Interrupted mid-swap: put the previous copy back, or say where it is.
    if [ -n "$TASK_STAGE" ] && [ -d "$TASK_STAGE/previous.app" ]; then
        if [ ! -e "$TASK_DEST" ] && [ ! -L "$TASK_DEST" ] && mv "$TASK_STAGE/previous.app" "$TASK_DEST"; then
            say 'Stopped part way; your previous Mercurius is back where it was.'
        else
            say "Stopped part way. Your previous Mercurius is at $TASK_STAGE/previous.app"
            TASK_STAGE=
        fi
    fi
    [ -z "$TASK_STAGE" ] || rm -rf "$TASK_STAGE/$TASK_NAME.app"
    [ -z "$TASK_STAGE" ] || rmdir "$TASK_STAGE" 2>/dev/null || true
    [ -z "$TASK_CLEAN_BUILD" ] || rm -rf "$TASK_CLEAN_BUILD"
    rmdir "$TASK_LOCK" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
if [ -z "${MERCURIUS_SIGNING_IDENTITY:-}" ]; then
    # Your own certificate, found by its fingerprint. A free Apple ID in Xcode is enough.
    TASK_IDENTITIES=$(security find-identity -v -p codesigning 2>/dev/null || true)
    for TASK_KIND in 'Apple Development' 'Developer ID Application'; do
        TASK_FOUND=$(printf '%s\n' "$TASK_IDENTITIES" | sed -n "s/^ *[0-9][0-9]*) \([0-9A-F]\{40\}\) \"$TASK_KIND: .*\"\$/\1/p" | sort -u)
        TASK_COUNT=$(printf '%s' "$TASK_FOUND" | grep -c . || true)
        if [ "$TASK_COUNT" -eq 1 ]; then
            MERCURIUS_SIGNING_IDENTITY=$TASK_FOUND
            break
        elif [ "$TASK_COUNT" -gt 1 ]; then
            say "You have more than one $TASK_KIND certificate. Pick one and run:"
            say "  MERCURIUS_SIGNING_IDENTITY=<fingerprint> sh scripts/install.sh"
            printf '%s\n' "$TASK_IDENTITIES" | grep "\"$TASK_KIND: " >&2 || true
            exit 1
        fi
    done
    [ -n "${MERCURIUS_SIGNING_IDENTITY:-}" ] || {
        say 'No Apple signing certificate found. To create an Apple Development certificate, open:'
        say '  Xcode > Settings > Accounts > add your Apple ID > Manage Certificates > + > Apple Development'
        say 'Then run this again.'
        exit 1
    }
    export MERCURIUS_SIGNING_IDENTITY
fi
TASK_BUILT=$(sh scripts/build-app.sh)
TASK_APP=$(printf '%s\n' "$TASK_BUILT" | tail -n 1)
[ -d "$TASK_APP" ] || { say 'The build did not produce an app.'; exit 1; }
# The build folder is deleted below, so accept only dist/Mercurius.<random>/Mercurius.app in this checkout.
TASK_OUT=$(dirname -- "$TASK_APP")
TASK_OUT_NAME=${TASK_OUT#"$TASK_ROOT/dist/"}
case "$TASK_OUT" in "$TASK_ROOT/dist/Mercurius."?*) ;; *) TASK_OUT_NAME=/ ;; esac
case "$TASK_OUT_NAME" in */*|*..*) say "Unexpected build output: $TASK_APP"; exit 1 ;; esac
[ "$(basename -- "$TASK_APP")" = "$TASK_NAME.app" ] && [ ! -L "$TASK_OUT" ] && [ ! -L "$TASK_APP" ] || {
    say "Unexpected build output: $TASK_APP"
    exit 1
}
# Only the validated output directory belongs to this install attempt.
TASK_CLEAN_BUILD=$TASK_OUT
# Stage next to the destination and verify there, so a failed copy never touches the installed app.
TASK_STAGE=$(mktemp -d "$HOME/Applications/.$TASK_NAME-install.XXXXXXXX")
ditto "$TASK_APP" "$TASK_STAGE/$TASK_NAME.app"
codesign --verify --strict "$TASK_STAGE/$TASK_NAME.app"
rm -rf "$TASK_OUT"
TASK_CLEAN_BUILD=
TASK_STAGED_ID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$TASK_STAGE/$TASK_NAME.app/Contents/Info.plist" 2>/dev/null || true)
[ "$TASK_STAGED_ID" = "$TASK_BUNDLE_ID" ] || {
    say 'Built app has the wrong bundle identifier; nothing was installed.'
    exit 1
}
check_destination
if [ -d "$TASK_DEST" ]; then
    # A failed swap restores the previous copy via the exit trap.
    mv "$TASK_DEST" "$TASK_STAGE/previous.app"
    if ! mv "$TASK_STAGE/$TASK_NAME.app" "$TASK_DEST"; then
        say 'Could not put the new copy in place.'
        exit 1
    fi
    mkdir -p "$HOME/.Trash"
    TASK_TRASHED="$HOME/.Trash/$TASK_NAME $(date +%Y-%m-%d-%H%M%S)-$$.app"
    mv "$TASK_STAGE/previous.app" "$TASK_TRASHED" || {
        say "Installed, but the previous copy could not go to the Trash; it is at $TASK_STAGE/previous.app"
        TASK_STAGE=
    }
else
    mv "$TASK_STAGE/$TASK_NAME.app" "$TASK_DEST"
fi
printf '%s\n' "Installed $TASK_DEST"
if [ "${MERCURIUS_NO_OPEN:-}" != 1 ]; then
    open "$TASK_DEST"
    printf '%s\n' 'Dictation runs on this Mac and needs no API key. In setup, allow Microphone, Speech Recognition, Accessibility and Input Monitoring one at a time.'
fi
