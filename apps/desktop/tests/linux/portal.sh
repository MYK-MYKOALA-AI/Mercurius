#!/bin/bash
# The way GNOME works: Wayland without a shared clipboard, so the app uses the X11 one, the
# desktop passes on the shortcut, and the desktop presses the paste keys. Weston and
# portal.py stand in for it.
#
#   tests/linux/portal.sh target/release/mercurius SPEECH.wav
#
# Needs what x11.sh needs, and weston and python3-dbus.
set -u
app=$(realpath "$1") speech=$(realpath "$2")
here=$(dirname "$(realpath "$0")")
work=$(mktemp -d)
started=()
stop() { kill "${started[@]}" 2>/dev/null; wait 2>/dev/null; rm -rf "${work:?}"; }
trap stop EXIT
trap 'exit 1' TERM INT
run() { "$@" >>"$work/$(basename "$1").log" 2>&1 & started+=($!); }

export DISPLAY=:76 XDG_RUNTIME_DIR=$work/run MERCURIUS_SETTINGS=$work/settings.toml HOME=$work/home
export PULSE_SERVER=unix:$work/pulse NO_AT_BRIDGE=1 GDK_BACKEND=x11
unset WAYLAND_DISPLAY
mkdir -p -m 700 "$XDG_RUNTIME_DIR" "$HOME"
printf 'pcm.!default pulse\nctl.!default pulse\n' >"$HOME/.asoundrc"
printf 'model = "%s"\n' "${MODEL:-moonshine-tiny}" >"$MERCURIUS_SETTINGS"

wait_for() { # what, command
    for _ in $(seq 100); do "${@:2}" >/dev/null 2>&1 && return; sleep 0.1; done
    echo "FAIL  $1 didn't start"; tail -n 5 "$work"/*.log; exit 1
}
run Xvfb $DISPLAY -screen 0 1000x700x24
run dbus-daemon --session --nofork --address="unix:path=$work/bus"
export DBUS_SESSION_BUS_ADDRESS=unix:path=$work/bus
run pulseaudio --daemonize=no --exit-idle-time=-1 -n \
    -L "module-native-protocol-unix auth-anonymous=1 socket=$work/pulse" \
    -L "module-null-sink sink_name=room" -L "module-null-sink sink_name=speaker"
run weston --backend=headless-backend.so --socket=wayland-9
wait_for "the desktop" xdotool getdisplaygeometry
wait_for "the sound server" pactl info
wait_for "Weston" test -S "$XDG_RUNTIME_DIR/wayland-9"
pactl set-default-source room.monitor
run openbox
"${PYTHON:-python3}" "$here/portal.py" >"$work/portal.log" 2>&1 & started+=($!)
wait_for "the portal" grep -q ready "$work/portal.log"
run "${PYTHON:-python3}" "$here/editor.py" "$work/editor.txt"
wait_for "the editor" xdotool search --name "Test editor"
WAYLAND_DISPLAY=wayland-9 run "$app"
log=$work/$(basename "$app").log
wait_for "Mercurius" grep -q Ready "$log"
xdotool search --name "Test editor" windowactivate --sync

failed=0
check() { # name, wanted pattern, text
    if grep -qiE -- "$2" <<<"$3"; then echo "ok    $1"; else echo "FAIL  $1: $3"; failed=1; fi
}
key() {
    gdbus call --session --dest org.freedesktop.portal.Desktop --object-path /org/freedesktop/portal/desktop \
        --method test.Keys.Press "$1" "$2" >/dev/null
}
say() { paplay --device=room "$1"; } # and let go at once: the last word must not be lost
quiet() {
    for _ in $(seq 100); do
        tail -1 "$log" | grep -qE "Listening|Typing" || return
        sleep 0.1
    done
}
words=${WORDS:-yellow lamps would light up.*of the brothels}

check "asks the desktop for both shortcuts" "dictate CTRL.*hands-free CTRL" "$(grep bound "$work/portal.log" | tr '\n' ' ')"
printf 'stale selection' | xclip -selection primary
key dictate true; sleep 0.4; say "$speech"; key dictate false; sleep 0.3; quiet; sleep 0.3
check "a held shortcut dictates into an editor" "$words" "$(cat "$work/editor.txt")"
check "Shift+Insert also serves the dictation from PRIMARY" "$words" "$(xclip -o -selection primary)"
check "the bridge keeps dictation on CLIPBOARD" "$words" "$(xclip -o -selection clipboard)"
check "asks for the keyboard only, once" "^devices 1 token None$" "$(grep devices "$work/portal.log")"
kept=$HOME/.local/state/mercurius/keyboard-permission
check "keeps the permission to itself" "^600 remembered$" "$(stat -c %a "$kept") $(cat "$kept")"

gdbus call --session --dest org.freedesktop.portal.Desktop --object-path /org/freedesktop/portal/desktop \
    --method test.Keys.Restart >/dev/null
wait_for "shortcut loss" grep -q "shortcut service stopped" "$log"
wait_for "shortcut recovery" sh -c 'test "$(grep -c "bound dictate" "$1")" -ge 2' sh "$work/portal.log"
wait_for "ready again" grep -q "Shortcut restored" "$log"
sleep 0.3; xdotool key ctrl+a key Delete
key hands-free true; key hands-free false; sleep 0.4; say "$speech"; key hands-free true; sleep 0.3
check "no paste before shortcut release" "^$" "$(cat "$work/editor.txt")"
key hands-free false; sleep 0.3; quiet; sleep 0.3
check "the hands-free shortcut starts and finishes" "$words" "$(cat "$work/editor.txt")"

echo; grep "ms after" "$log"
[ -n "${KEEP_LOG:-}" ] && cp "$log" "$KEEP_LOG"
exit $failed
