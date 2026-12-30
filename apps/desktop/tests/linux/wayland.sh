#!/bin/bash
# The same as x11.sh on a virtual Sway desktop, where the shortcut is a key bound in the
# compositor's settings. GNOME and KDE pass the shortcut on in another way that only a real
# desktop can test.
#
#   tests/linux/wayland.sh target/release/mercurius SPEECH.wav
#
# Needs what x11.sh needs, and sway, foot, wtype and wl-clipboard.
set -u
app=$(realpath "$1") speech=$(realpath "$2")
here=$(dirname "$(realpath "$0")")
work=$(mktemp -d)
started=()
stop() { kill "${started[@]}" 2>/dev/null; wait 2>/dev/null; rm -rf "${work:?}"; }
trap stop EXIT
trap 'exit 1' TERM INT
run() { "$@" >>"$work/$(basename "$1").log" 2>&1 & started+=($!); }

export XDG_RUNTIME_DIR=$work/run MERCURIUS_SETTINGS=$work/settings.toml HOME=$work/home
export PULSE_SERVER=unix:$work/pulse NO_AT_BRIDGE=1 GDK_BACKEND=wayland
export WLR_BACKENDS=headless WLR_RENDERER=pixman WLR_LIBINPUT_NO_DEVICES=1
unset DISPLAY WAYLAND_DISPLAY
mkdir -p -m 700 "$XDG_RUNTIME_DIR" "$HOME"
printf 'pcm.!default pulse\nctl.!default pulse\n' >"$HOME/.asoundrc"
printf 'model = "%s"\n' "${MODEL:-moonshine-tiny}" >"$MERCURIUS_SETTINGS"
cat >"$work/sway.conf" <<CONF
xwayland disable
output HEADLESS-1 resolution 1000x700
bindsym --no-repeat Ctrl+Alt+space exec $app start
bindsym --release Ctrl+Alt+space exec $app stop
bar {
    status_command while echo Mercurius test; do sleep 10; done
    tray_output *
}
CONF

run dbus-daemon --session --nofork --address="unix:path=$work/bus"
export DBUS_SESSION_BUS_ADDRESS=unix:path=$work/bus
run pulseaudio --daemonize=no --exit-idle-time=-1 -n \
    -L "module-native-protocol-unix auth-anonymous=1 socket=$work/pulse" \
    -L "module-null-sink sink_name=room" -L "module-null-sink sink_name=speaker"
wait_for() { # what, command
    for _ in $(seq 100); do "${@:2}" >/dev/null 2>&1 && return; sleep 0.1; done
    echo "FAIL  $1 didn't start"; tail -n 5 "$work"/*.log; exit 1
}
wait_for "the sound server" pactl info
pactl set-default-source room.monitor
run sway -c "$work/sway.conf"
find_sway() {
    SWAYSOCK=$(ls "$XDG_RUNTIME_DIR"/sway-ipc.*.sock) && export SWAYSOCK && swaymsg -t get_version
}
wait_for "the desktop" find_sway
WAYLAND_DISPLAY=$(basename "$(ls "$XDG_RUNTIME_DIR"/wayland-? | head -1)"); export WAYLAND_DISPLAY
run "${PYTHON:-python3}" "$here/editor.py" "$work/editor.txt"
run foot -T "Test terminal" sh -c "cat > $work/terminal.txt"
run "$app"
log=$work/$(basename "$app").log
wait_for "Mercurius" grep -q "toggle" "$log"
focus() { swaymsg "[title=\"$1\"] focus" | grep -q '"success": true' && sleep 0.3; }
# A keyboard that stays plugged in: without one, apps miss the first key of every new one.
run wtype -k Shift_L -s 600000 -k Shift_L
wait_for "the editor" focus "Test editor"
wait_for "the terminal" focus "Test terminal"

failed=0
check() { # name, wanted pattern, text
    if grep -qiE -- "$2" <<<"$3"; then echo "ok    $1"; else echo "FAIL  $1: $3"; failed=1; fi
}
say() { paplay --device=room "$1"; } # and let go at once: the last word must not be lost
quiet() { # until the app has nothing left to do
    for _ in $(seq 100); do
        tail -1 "$log" | grep -qE "Listening|Typing" || return
        sleep 0.1
    done
}
words=${WORDS:-yellow lamps would light up.*of the brothels}

check "says that this desktop needs a key bound to a command" "mercurius toggle" "$(tail -1 "$log")"
echo -n "copied before" | wl-copy
focus "Test editor"
wtype -M ctrl -M alt -P space -s 8000 -p space -m alt -m ctrl & sleep 0.5; say "$speech"; wait $!; sleep 0.3; quiet
check "a held key bound in the compositor dictates into an editor" "$words" "$(cat "$work/editor.txt")"
sleep 1.5
check "the clipboard is put back" "^copied before$" "$(wl-paste -n)"
[ -n "${SCREENSHOT:-}" ] && grim "$SCREENSHOT"

# #131. Native Wayland, with the image advertised first.
focus "Test editor"; wtype -M ctrl -k a -m ctrl -k Delete
run "$here/../integration/cells"
wait_for "mixed clipboard owner" focus "Fixture cells"
wtype -k c; sleep 0.25
formats=$(wl-paste -l)
check "Wayland offers an image" "image/png" "$formats"
check "Wayland offers text" "text/plain" "$formats"
check "Wayland original cells" $'^alpha\tbeta$' "$(wl-paste -n --type text/plain)"
focus "Test editor"
"$app" start; sleep 0.5; say "$speech"; "$app" stop; sleep 0.3; quiet; sleep 1.5
check "Wayland pasted the dictation" "$words" "$(cat "$work/editor.txt")"
check "Wayland restored cells as text" $'^alpha\tbeta$' "$(wl-paste -n --type text/plain)"

printf '\211PNG\r\n\032\n\000\377' >"$work/image"
wl-copy --type image/png <"$work/image"
printf 'selected before' | wl-copy --primary
focus "Test terminal"
"$app" toggle; sleep 0.4; say "$speech"; "$app" toggle; sleep 0.3; quiet
wtype -k Return; sleep 0.3
check "types into a terminal" "$words" "$(cat "$work/terminal.txt")"
sleep 1.5
wl-paste -n --type image/png >"$work/restored"
if ! cmp "$work/image" "$work/restored"; then echo "FAIL  clipboard image changed"; failed=1; fi
check "primary selection restored" "^selected before$" "$(wl-paste --primary -n)"

"$app" start; sleep 0.4; "$app" cancel; sleep 0.3
check "\"mercurius cancel\" cancels" "Cancelled" "$(tail -1 "$log")"

menu() { gdbus call --session --dest "$tray" --object-path /MenuBar --method "com.canonical.dbusmenu.$1" "${@:2}"; }
tray=$(gdbus call --session --dest org.freedesktop.DBus --object-path / --method org.freedesktop.DBus.ListNames | grep -o "org.kde.StatusNotifierItem[^']*")
items=$(menu GetLayout 0 -- -1 '[]')
check "the tray menu is there" "Copy last dictation.*Settings.*Quit Mercurius" "$items"
item() { grep -oP "\((?:int32 )?\K\d+(?=, \{[^}]*'label': <'$1')" <<<"$items"; }
menu Event "$(item "Copy last dictation")" clicked '<0>' 0 >/dev/null; sleep 1.5
check "the tray can copy the last dictation" "$words" "$(wl-paste -n)"
menu Event "$(item "Quit Mercurius")" clicked '<0>' 0 >/dev/null; sleep 0.5
check "the tray can quit the app" "isn't running" "$("$app" cancel 2>&1)"

echo; grep "ms after" "$log"
[ -n "${KEEP_LOG:-}" ] && cp "$log" "$KEEP_LOG"
exit $failed
