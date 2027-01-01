#!/bin/bash
# Runs the Windows build in Wine and dictates into Notepad. Wine is not Windows: this shows
# that the shortcut, microphone, speech model, paste and clipboard code run and agree with
# each other. It says nothing about a real PC's permissions, drivers or antivirus.
#
#   tests/windows/wine.sh PATH/mercurius.exe SPEECH.wav
#
# Needs a speech model, a 64-bit Wine, xvfb, openbox, pulseaudio, xdotool and xclip.
set -u
app=$(realpath "$1") speech=$(realpath "$2")
work=$(mktemp -d)
wine=${WINE:-wine}
prefix=${WINEPREFIX:-$work/wine}
models=${MERCURIUS_MODELS:-$HOME/.local/share/mercurius/models}
started=()
stop() { kill "${started[@]}" 2>/dev/null; wait 2>/dev/null; rm -rf "${work:?}"; }
trap stop EXIT
trap 'exit 1' TERM INT
run() { "$@" >>"$work/$(basename "$1").log" 2>&1 & started+=($!); }

export DISPLAY=:79 PULSE_SERVER=unix:$work/pulse
mkdir -p "$work/home"
printf 'model = "%s"\n' "${MODEL:-moonshine-tiny}" >"$work/settings.toml"
# A short environment: some Wine builds crash on a very long one. On processors with AMX,
# Wine doesn't ask Linux for permission to use it as Windows would, and the speech library
# then crashes; WINE_PRELOAD can name a library that asks, built from amx.c.
windows=(env -i HOME="$work/home" PATH="$PATH" DISPLAY=$DISPLAY PULSE_SERVER="$PULSE_SERVER"
    LD_PRELOAD="${WINE_PRELOAD:-}"
    WINEPREFIX="$prefix" WINEDEBUG=-all WINEDLLOVERRIDES="mscoree,mshtml="
    MERCURIUS_SETTINGS="Z:$work/settings.toml" MERCURIUS_MODELS="Z:$models")

wait_for() { # what, command
    for _ in $(seq 200); do "${@:2}" >/dev/null 2>&1 && return; sleep 0.1; done
    echo "FAIL  $1 didn't start"; tail -n 5 "$work"/*.log; exit 1
}
run Xvfb $DISPLAY -screen 0 1000x700x24
run pulseaudio --daemonize=no --exit-idle-time=-1 -n \
    -L "module-native-protocol-unix auth-anonymous=1 socket=$work/pulse" \
    -L "module-null-sink sink_name=room" -L "module-null-sink sink_name=speaker"
wait_for "the desktop" xdotool getdisplaygeometry
wait_for "the sound server" pactl info
pactl set-default-source room.monitor
run openbox
log=$work/app.log
"${windows[@]}" "$wine" notepad >"$work/notepad.log" 2>&1 & started+=($!)
wait_for "Notepad" xdotool search --name Notepad
"${windows[@]}" "$wine" "$app" >"$log" 2>&1 & started+=($!)
wait_for "Mercurius" grep -q Ready "$log"
xdotool search --name Notepad windowactivate --sync; sleep 1

failed=0
check() { # name, wanted pattern, text
    if grep -qiE -- "$2" <<<"$3"; then echo "ok    $1"; else echo "FAIL  $1: $3"; failed=1; fi
}
say() { paplay --device=room "$1"; } # and let go at once: the last word must not be lost
quiet() {
    for _ in $(seq 150); do
        tail -1 "$log" | grep -qE "Listening|Typing" || return
        sleep 0.1
    done
}
# Notepad's own copy, read from the X11 clipboard that Wine shares.
typed() { xdotool key ctrl+a; sleep 0.2; xdotool key ctrl+c; sleep 0.5; xclip -o -selection clipboard; }
clear_notepad() { xdotool key ctrl+a; sleep 0.1; xdotool key Delete; sleep 0.2; }
words=${WORDS:-yellow lamps would light up.*of the brothels}

echo -n "copied before" | xclip -selection clipboard; sleep 0.5
xdotool keydown ctrl keydown alt; sleep 0.5; say "$speech"; xdotool keyup alt keyup ctrl; sleep 0.3; quiet
check "the app in front took the paste" "^Typed\." "$(tail -1 "$log")"
sleep 1
check "the clipboard is put back" "^copied before$" "$(xclip -o -selection clipboard)"
check "hold, talk, let go types into Notepad" "$words" "$(typed)"

clear_notepad
xdotool keydown ctrl keydown alt; sleep 0.3; xdotool key space; sleep 0.1; xdotool keyup alt keyup ctrl
say "$speech"
check "hands-free carries on without the keys" "hands-free" "$(tail -1 "$log")"
xdotool keydown ctrl keydown alt; sleep 0.1; xdotool key space; sleep 0.1; xdotool keyup alt keyup ctrl
sleep 0.3; quiet; sleep 0.5
check "and Space finishes it, typing no space" "^[^ ].*$words" "$(typed)"

clear_notepad
xdotool keydown ctrl keydown alt; sleep 0.5; xdotool key Escape; sleep 0.2; xdotool keyup alt keyup ctrl; sleep 0.5
check "Escape cancels" "Cancelled" "$(tail -1 "$log")"
xdotool keydown ctrl keydown alt; sleep 0.05; xdotool keyup alt keyup ctrl; sleep 0.4
check "a tap is ignored" "Too short" "$(tail -1 "$log")"
xdotool key a key space key b; sleep 0.3
check "ordinary Space still types" "^a b$" "$(typed)"
[ -n "${SCREENSHOT:-}" ] && import -window root "$SCREENSHOT"

echo; grep "ms after" "$log"
[ -n "${KEEP_LOG:-}" ] && cp "$log" "$KEEP_LOG"
exit $failed
