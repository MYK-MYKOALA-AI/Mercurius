#!/bin/bash
set -euo pipefail
test -f /.dockerenv
test "$DISPLAY" = :81
unset WAYLAND_DISPLAY
export GDK_BACKEND=x11 NO_AT_BRIDGE=1
work=$(mktemp -d)
export XDG_RUNTIME_DIR=$work
# The test first checks that Space is free, but Openbox takes Alt+Space for its window menu.
sed '/<keybind key="A-space">/,/<\/keybind>/d' /etc/xdg/openbox/rc.xml >"$work/rc.xml"
if cmp -s /etc/xdg/openbox/rc.xml "$work/rc.xml"; then echo "Openbox's Alt+Space binding has moved"; exit 1; fi
openbox --config-file "$work/rc.xml" >"$work/wm.log" 2>&1 & wm=$!
python3 tests/linux/editor.py "$work/text" >"$work/editor.log" 2>&1 & editor=$!
trap 'kill "$editor" "$wm" 2>/dev/null || true; wait || true; rm -rf "$work"' EXIT
for _ in {1..100}; do
    if xdotool search --onlyvisible --name '^Test editor$' windowactivate --sync 2>/dev/null; then break; fi
    sleep .1
done
xdotool getactivewindow getwindowname | grep -Fx 'Test editor'
printf 'previous' | xclip -selection clipboard
timeout 90 cargo test --offline --locked --lib virtual_shortcut_and_paste -- --ignored --nocapture --test-threads=1
grep -F 'first delivery' "$work/text"
