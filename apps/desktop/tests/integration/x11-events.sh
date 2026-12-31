#!/bin/bash
set -euo pipefail
test -f /.dockerenv
test "$DISPLAY" = :81
unset WAYLAND_DISPLAY
export GDK_BACKEND=x11 NO_AT_BRIDGE=1
work=$(mktemp -d)
export XDG_RUNTIME_DIR=$work
# Openbox takes Alt+Space for its window menu, as many desktops do. Keep it that way:
# Mercurius must still get Space while its own shortcut is held.
grep -q '<keybind key="A-space">' /etc/xdg/openbox/rc.xml
openbox >"$work/wm.log" 2>&1 & wm=$!
python3 tests/linux/editor.py "$work/text" >"$work/editor.log" 2>&1 & editor=$!
trap 'kill "$editor" "$wm" 2>/dev/null || true; wait || true; rm -rf "$work"' EXIT
for _ in {1..100}; do
    # The editor can appear before Openbox is ready to activate it, so ask which window is active.
    xdotool search --onlyvisible --name '^Test editor$' windowactivate 2>/dev/null || true
    if [[ $(xdotool getactivewindow getwindowname 2>/dev/null) == 'Test editor' ]]; then break; fi
    sleep .1
done
xdotool getactivewindow getwindowname | grep -Fx 'Test editor'
printf 'previous' | xclip -selection clipboard
timeout 90 cargo test --offline --locked --lib virtual_shortcut_and_paste -- --ignored --nocapture --test-threads=1
grep -F 'first delivery' "$work/text"
