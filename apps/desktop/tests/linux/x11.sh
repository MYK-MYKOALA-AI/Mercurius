#!/bin/bash
# Dictates into real windows on a virtual X11 desktop: real key presses, a virtual
# microphone playing recorded speech, the real speech model and the real clipboard.
#
#   tests/linux/x11.sh target/release/mercurius SPEECH.wav LONG.wav
#
# Needs a speech model ("mercurius download moonshine-tiny"), xvfb, openbox, pulseaudio,
# libasound2-plugins, libxkbcommon-x11-0, xdotool, xclip, xterm, dbus and python3-gi with GTK 3.
set -u
app=$(realpath "$1") speech=$(realpath "$2") long=$(realpath "$3")
here=$(dirname "$(realpath "$0")")
work=$(mktemp -d)
started=()
stop() { kill "${started[@]}" 2>/dev/null; wait 2>/dev/null; rm -rf "${work:?}"; }
trap stop EXIT
trap 'exit 1' TERM INT
run() { "$@" >>"$work/$(basename "$1").log" 2>&1 & started+=($!); }

export DISPLAY=:77 XDG_RUNTIME_DIR=$work/run MERCURIUS_SETTINGS=$work/settings.toml HOME=$work/home
export PULSE_SERVER=unix:$work/pulse NO_AT_BRIDGE=1
unset WAYLAND_DISPLAY
mkdir -p -m 700 "$XDG_RUNTIME_DIR" "$HOME"
printf 'pcm.!default pulse\nctl.!default pulse\n' >"$HOME/.asoundrc"
printf 'model = "%s"\n' "${MODEL:-moonshine-tiny}" >"$MERCURIUS_SETTINGS"

run Xvfb $DISPLAY -screen 0 1000x700x24
run dbus-daemon --session --nofork --address="unix:path=$work/bus"
export DBUS_SESSION_BUS_ADDRESS=unix:path=$work/bus
run pulseaudio --daemonize=no --exit-idle-time=-1 -n \
    -L "module-native-protocol-unix auth-anonymous=1 socket=$work/pulse" \
    -L "module-null-sink sink_name=room" -L "module-null-sink sink_name=speaker"
wait_for() { # what, command
    for _ in $(seq 100); do "${@:2}" >/dev/null 2>&1 && return; sleep 0.1; done
    echo "FAIL  $1 didn't start"; tail -n 5 "$work"/*.log; exit 1
}
wait_for "the desktop" xdotool getdisplaygeometry
wait_for "the sound server" pactl info
pactl set-default-source room.monitor
run openbox
run "${PYTHON:-python3}" "$here/editor.py" "$work/editor.txt"
run xterm -T "Test terminal" -e "cat > $work/terminal.txt"
run "$app"
log=$work/$(basename "$app").log
wait_for "Mercurius" grep -q Ready "$log"
wait_for "the editor" xdotool search --name "Test editor"
wait_for "the terminal" xdotool search --name "Test terminal"

failed=0
check() { # name, wanted pattern, text
    if grep -qiE -- "$2" <<<"$3"; then echo "ok    $1"; else echo "FAIL  $1: $3"; failed=1; fi
}
focus() { xdotool search --name "$1" windowactivate --sync; sleep 0.2; }
say() { paplay --device=room "$1"; } # and let go at once: the last word must not be lost
quiet() { # until the app has nothing left to do
    for _ in $(seq 150); do
        tail -1 "$log" | grep -qE "Listening|Typing" || return
        sleep 0.1
    done
}
dictate() { xdotool keydown ctrl keydown alt; sleep 0.4; say "$1"; xdotool keyup alt keyup ctrl; sleep 0.3; quiet; }
clear_editor() { focus "Test editor"; xdotool key ctrl+a key Delete; sleep 0.2; }

words=${WORDS:-yellow lamps would light up.*of the brothels}

echo -n "copied before" | xclip -selection clipboard
clear_editor; dictate "$speech"
check "hold, talk, let go types into an editor" "$words" "$(cat "$work/editor.txt")"
sleep 0.3
check "the clipboard is put back" "^copied before$" "$(xclip -o -selection clipboard)"
check "the app in front took the paste" "^Typed\.$" "$(grep -E '^(Typed\.|Copied;|Paste)' "$log" | tail -1)"

# #107. Hold both deliveries behind a modifier until the second recording
# is transcribed. They reach the owner back-to-back during restoration.
clear_editor
printf 'before burst' | xclip -selection clipboard
xdotool keydown Shift_L
for take in 1 2; do
    "$app" start; sleep 0.5; say "$speech"; "$app" stop; sleep 0.5
done
sleep 2
check "both deliveries wait for modifier release" "^$" "$(cat "$work/editor.txt")"
xdotool keyup Shift_L
two_pastes() { [ "$(grep -io 'yellow lamps' "$work/editor.txt" | wc -l)" -eq 2 ]; }
wait_for "both queued dictations" two_pastes
sleep 0.5
check "two complete dictations arrived" "^2$" "$(grep -io 'of the brothels' "$work/editor.txt" | wc -l)"
check "restore after the burst" "^before burst$" "$(xclip -o -selection clipboard)"

# #131. Check the two advertised formats before testing which one survives.
clear_editor
run "$here/../integration/cells"
wait_for "mixed clipboard owner" xdotool search --name "Fixture cells"
focus "Fixture cells"; xdotool key c; sleep 0.25
formats=$(xclip -o -selection clipboard -t TARGETS)
check "X11 offers an image" "image/png" "$formats"
check "X11 offers text" "UTF8_STRING" "$formats"
check "X11 original cells" $'^alpha\tbeta$' "$(xclip -o -selection clipboard -t UTF8_STRING)"
focus "Test editor"; dictate "$speech"; sleep 0.4
check "X11 pasted the dictation" "$words" "$(cat "$work/editor.txt")"
check "X11 restored cells as text" $'^alpha\tbeta$' "$(xclip -o -selection clipboard -t UTF8_STRING)"

printf '\211PNG\r\n\032\n\000\377' >"$work/image"
xclip -selection clipboard -t image/png <"$work/image"
printf 'selected before' | xclip -selection primary
focus "Test terminal"; dictate "$speech"; xdotool key Return; sleep 0.3
xclip -selection clipboard -t image/png -o >"$work/restored"
if ! cmp "$work/image" "$work/restored"; then echo "FAIL  clipboard image changed"; failed=1; fi
check "primary selection restored" "^selected before$" "$(xclip -selection primary -o)"
check "types into a terminal" "$words" "$(cat "$work/terminal.txt")"

clear_editor
xdotool keydown ctrl keydown alt; sleep 0.3; xdotool key space; sleep 0.1; xdotool keyup alt keyup ctrl
say "$speech"
check "hands-free carries on without the keys" "hands-free" "$(tail -1 "$log")"
xdotool keydown ctrl keydown alt; sleep 0.1; xdotool key space; sleep 0.1; xdotool keyup alt keyup ctrl
sleep 0.3; quiet
check "and Space finishes it" "^[^ ].*$words" "$(cat "$work/editor.txt")"

clear_editor; before=$(grep -c "^Typed\.$" "$log")
xdotool keydown ctrl keydown alt; sleep 0.3; say "$speech"; xdotool key Escape; sleep 0.2; xdotool keyup alt keyup ctrl
sleep 1.5
check "Escape cancels" "^$before$" "$(grep -c "^Typed\.$" "$log")"
check "and types nothing" "^$" "$(cat "$work/editor.txt")"

xdotool keydown ctrl keydown alt; sleep 0.05; xdotool keyup alt keyup ctrl; sleep 0.4
check "a tap is ignored" "Too short" "$(tail -1 "$log")"
xdotool keydown ctrl keydown alt; sleep 0.4; xdotool key t; sleep 0.1; xdotool keyup alt keyup ctrl; sleep 0.4
check "another Ctrl+Alt shortcut is left alone" "another shortcut" "$(tail -1 "$log")"
focus "Test editor"; xdotool key a key space key b; sleep 0.3
check "ordinary Space still types" "^a b$" "$(cat "$work/editor.txt")"

clear_editor; focus "Test terminal"
xdotool keydown ctrl keydown alt; sleep 0.4; say "$speech"; focus "Test editor"
xdotool keyup alt keyup ctrl; sleep 0.3; quiet
check "moving before release types into the chosen editor" "$words" "$(cat "$work/editor.txt")"

clear_editor; focus "Test terminal"
"$app" start; sleep 0.4; say "$speech"; focus "Test editor"; "$app" stop; sleep 0.3; quiet
check "hands-free chooses the window at stop" "$words" "$(cat "$work/editor.txt")"

# Hold Shift so delivery waits while focus moves after the stop.
clear_editor; focus "Test terminal"
"$app" start; sleep 0.4; say "$speech"; xdotool keydown Shift_L; "$app" stop
wait_for "transcription" sh -c 'tail -1 "$1" | grep -q "^Typing"' sh "$log"
sleep 0.3; focus "Test editor"; xdotool keyup Shift_L; sleep 0.3; quiet
check "moving after stop leaves the new editor alone" "^$" "$(cat "$work/editor.txt")"
check "the words are available for manual paste" "$words" "$(xclip -o -selection clipboard)"
check "the app reports the fallback" "Copied; press Ctrl" "$(tail -1 "$log")"

clear_editor; dictate "$long"
check "a long dictation arrives whole" "${LONG_WORDS:-lovely child.*blessed soul}" "$(tr '\n' ' ' <"$work/editor.txt")"

clear_editor; "$app" toggle; sleep 0.4; say "$speech"; "$app" toggle; sleep 0.3; quiet
check "\"mercurius toggle\" works from a key bound elsewhere" "$words" "$(cat "$work/editor.txt")"

run "$app"
wait_for "a second copy, as Settings" xdotool search --name "Mercurius settings"
check "starting it again opens Settings" "1" "$(xdotool search --name "Mercurius settings" | wc -l)"
kill "${started[-1]}"

printf '[replacements]\n"yellow lamps" = "GREEN LAMPS"\n' >>"$MERCURIUS_SETTINGS"
sed -i '1i shortcut = "right-ctrl"' "$MERCURIUS_SETTINGS"; sleep 1.5
clear_editor
xdotool keydown Control_R; sleep 0.4; say "$speech"; xdotool keyup Control_R; sleep 0.3; quiet
check "changed settings are used at once" "the GREEN LAMPS would" "$(cat "$work/editor.txt")"
sed -i 1d "$MERCURIUS_SETTINGS"; sleep 1.5

xdotool search --name "Test editor" windowunmap; focus "Test terminal"
xdotool search --name "Test terminal" windowunmap; sleep 0.5
echo -n "older" | xclip -selection clipboard
dictate "$speech"
check "with nowhere to type, the words stay on the clipboard" "GREEN LAMPS" "$(xclip -o -selection clipboard)"
check "and the app says so" "Copied; press Ctrl" "$(tail -1 "$log")"

echo; grep "ms after" "$log"
[ -n "${KEEP_LOG:-}" ] && cp "$log" "$KEEP_LOG"
exit $failed
