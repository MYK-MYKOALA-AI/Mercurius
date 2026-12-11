#!/bin/sh
# Only explicitly named first-party PNGs and their credit enter the signed bundle.
set -eu
src=$1; dst=$2
if [ -L "$src" ]; then exit 1; fi
[ -e "$src" ] || exit 0
[ -d "$src" ] && [ ! -e "$dst" ] && [ ! -L "$dst" ] || exit 1
for theme in amber ocean mint; do
  [ -d "$src/$theme" ] && [ ! -L "$src/$theme" ] || exit 1
  for art in still walk think jump settle; do
    f="$src/$theme/$art.png"; [ -f "$f" ] && [ ! -L "$f" ] || exit 1
  done
done
[ -f "$src/ARTWORK-CREDITS.txt" ] && [ ! -L "$src/ARTWORK-CREDITS.txt" ] || exit 1
mkdir "$dst"
cp "$src/ARTWORK-CREDITS.txt" "$dst/"
for theme in amber ocean mint; do
  mkdir "$dst/$theme"
  for art in still walk think jump settle; do cp "$src/$theme/$art.png" "$dst/$theme/"; done
done
