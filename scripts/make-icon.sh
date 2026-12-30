#!/bin/sh
# Rebuilds Resources/AppIcon.icns from Design/Brand/mercury-icon.svg. Run from the repo root.
set -eu
TASK_WORK=$(mktemp -d); trap 'rm -rf "$TASK_WORK"' EXIT
swift scripts/make-icon.swift "$TASK_WORK/icon.png" "$TASK_WORK/small.png"
render_icon() {
    input="$TASK_WORK/icon.png"
    if [ "$1" -le 48 ]; then input="$TASK_WORK/small.png"; fi
    sips -z "$1" "$1" "$input" --out "$2" >/dev/null
}
mkdir "$TASK_WORK/AppIcon.iconset"
for TASK_SIZE in 16 32 128 256 512; do
    render_icon $TASK_SIZE "$TASK_WORK/AppIcon.iconset/icon_${TASK_SIZE}x${TASK_SIZE}.png"
    TASK_DOUBLE=$((TASK_SIZE * 2))
    render_icon $TASK_DOUBLE "$TASK_WORK/AppIcon.iconset/icon_${TASK_SIZE}x${TASK_SIZE}@2x.png"
done
iconutil -c icns "$TASK_WORK/AppIcon.iconset" -o Resources/AppIcon.icns
python3 scripts/strip-artwork-metadata.py Resources/AppIcon.icns
if [ "$#" -gt 0 ]; then
    cp "$TASK_WORK/icon.png" "$1"
fi
