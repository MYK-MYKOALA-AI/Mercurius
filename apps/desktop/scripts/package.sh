#!/bin/bash
# Puts the app and the libraries it needs in one folder under dist/, and packs it.
#
#   scripts/package.sh            for this computer
#   scripts/package.sh windows    for Windows, from Linux
set -euo pipefail
cd "$(dirname "$0")/.."
if [ "${1:-}" = windows ]; then
    target=x86_64-pc-windows-gnu name=mercurius-windows-x64
    files=(mercurius.exe onnxruntime.dll onnxruntime_providers_shared.dll sherpa-onnx-c-api.dll)
else
    target=$(rustc -vV | sed -n 's/^host: //p') name=mercurius-linux-$(uname -m)
    files=(mercurius libonnxruntime.so libsherpa-onnx-c-api.so)
fi
cargo build --release --locked --target "$target"
out=dist/$name
rm -rf "${out:?}"
mkdir -p "$out"
for file in "${files[@]}"; do cp "target/$target/release/$file" "$out/"; done
cp README.md ../../LICENSE "$out/"
if [ "${1:-}" = windows ]; then
    (cd dist && zip -qr "$name.zip" "$name")
else
    tar -C dist -czf "dist/$name.tar.gz" "$name"
fi
ls -lh dist
