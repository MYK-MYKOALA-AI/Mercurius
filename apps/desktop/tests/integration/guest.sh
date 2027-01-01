#!/bin/bash
# One phase per invocation inside the disposable Ubuntu container.
set -euo pipefail
[[ -f /.dockerenv && ! -S /var/run/docker.sock && -z ${DISPLAY:-} && -z ${WAYLAND_DISPLAY:-} ]]
[[ ! -e /dev/snd && ! -e /dev/dri && -f /input/source.tar.gz ]]
[[ $(uname -m) == x86_64 ]]
phase=${1:?expected phase}
if [[ $phase == packages ]]; then
    [[ $EUID == 0 ]]
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y --no-install-recommends ca-certificates curl xz-utils bzip2 time \
        build-essential pkg-config libasound2-dev libasound2-plugins libpulse-dev \
        libxkbcommon-x11-0 libxkbcommon-dev libgtk-3-dev libgl1-mesa-dri libegl1 \
        libgl1 libx11-xcb1 libxcb-xkb1 libxcb-shape0 libxcb-xfixes0 libxcb-render0 \
        xvfb xauth openbox xterm xclip xdotool dbus dbus-x11 libglib2.0-bin \
        pulseaudio pulseaudio-utils python3 python3-gi python3-dbus gir1.2-gtk-3.0 \
        sway foot wtype wl-clipboard weston grim fonts-dejavu-core xfonts-base \
        gcc-mingw-w64-x86-64-posix g++-mingw-w64-x86-64-posix wine64 wine libwine \
        fonts-wine libasound2t64 libpulse0 zip unzip
    exit
fi
[[ $EUID == 1000 && $HOME == /home/ubuntu ]]
export PATH="$HOME/.cargo/bin:$PATH" CARGO_BUILD_JOBS=2 CARGO_INCREMENTAL=0
export CARGO_PROFILE_DEV_DEBUG=0 CARGO_PROFILE_TEST_DEBUG=0
export LIBGL_ALWAYS_SOFTWARE=1 GALLIUM_DRIVER=llvmpipe LP_NUM_THREADS=2
export MERCURIUS_MODELS="$HOME/models" MERCURIUS_SETTINGS="$HOME/settings.toml"
export CARGO_TARGET_X86_64_PC_WINDOWS_GNU_LINKER=x86_64-w64-mingw32-gcc-posix
export CC_x86_64_pc_windows_gnu=x86_64-w64-mingw32-gcc-posix
export CXX_x86_64_pc_windows_gnu=x86_64-w64-mingw32-g++-posix
src="$HOME/src"
if [[ $phase == tools ]]; then
    cd "$HOME"
    mkdir -p "$src" "$MERCURIUS_MODELS"
    tar -xzf /input/source.tar.gz --no-same-owner -C "$src"
    curl --fail --silent --show-error --location --retry 2 -o rustup-init \
        https://static.rust-lang.org/rustup/archive/1.28.2/x86_64-unknown-linux-gnu/rustup-init
    echo '20a06e644b0d9bd2fbdbfd52d42540bdde820ea7df86e92e533c073da0cdd43c  rustup-init' | sha256sum -c -
    chmod 700 rustup-init
    ./rustup-init -y --no-modify-path --profile minimal --default-toolchain 1.101.0
    rustup component add clippy rustfmt
    rustup target add x86_64-pc-windows-gnu
    rustc -Vv
    cargo -V
    cd "$src/apps/desktop"
    # shellcheck disable=SC2046
    cc -O2 tests/integration/cells.c -o tests/integration/cells $(pkg-config --cflags --libs gtk+-3.0)
    exit
fi
cd "$src/apps/desktop"
app="$PWD/target/debug/mercurius"
win="$PWD/target/x86_64-pc-windows-gnu/debug"
samples="$MERCURIUS_MODELS/sherpa-onnx-moonshine-tiny-en-int8/test_wavs"
short="$samples/0.wav"
long="$samples/1.wav"
case "$phase" in
    test) cargo test --locked --jobs 2 ;;
    clippy) cargo clippy --locked --jobs 2 --all-targets -- -D warnings ;;
    linux) cargo build --locked --jobs 2 --bin mercurius ;;
    windows)
        cargo build --locked --jobs 2 --target x86_64-pc-windows-gnu --bin mercurius
        for file in mercurius.exe onnxruntime.dll onnxruntime_providers_shared.dll sherpa-onnx-c-api.dll; do
            test -s "$win/$file"
        done ;;
    packages-test) python3 -B tests/package.py ;;
    moonshine)
        "$app" download moonshine-tiny
        test -s "$short" && test -s "$long"
        printf 'model = "moonshine-tiny"\n' >"$MERCURIUS_SETTINGS"
        "$app" transcribe "$short" | grep -i 'yellow lamps'
        ;;
    x11)
        # The X11 run precedes the standalone model check. Bootstrap its public
        # speech fixtures from the same verified archive on a fresh container.
        if [[ ! -s $short || ! -s $long ]]; then "$app" download moonshine-tiny; fi
        test -s "$short" && test -s "$long"
        timeout -k 10 420 bash tests/linux/x11.sh "$app" "$short" "$long" ;;
    x11-events)
        timeout -k 10 180 xvfb-run -n 81 -s '-screen 0 1000x700x24 -nolisten tcp' \
            dbus-run-session -- bash tests/integration/x11-events.sh ;;
    wayland) timeout -k 10 300 bash tests/linux/wayland.sh "$app" "$short" ;;
    portal) timeout -k 10 300 bash tests/linux/portal.sh "$app" "$short" ;;
    wine)
        export WINE=/usr/lib/wine/wine64
        test -x "$WINE"
        export WINE_PRELOAD="$HOME/amx.so"
        cc -O2 -shared -fPIC tests/windows/amx.c -o "$WINE_PRELOAD"
        timeout -k 10 360 bash tests/windows/wine.sh "$win/mercurius.exe" "$short" ;;
    parakeet)
        # Separate, empty directory on every attempt. Only the public test audio is reused.
        test -s "$short"
        tmp=$(mktemp -d)
        trap 'rm -rf "${tmp:?}"' EXIT
        export MERCURIUS_MODELS="$tmp/models" MERCURIUS_SETTINGS="$tmp/settings.toml"
        mkdir "$MERCURIUS_MODELS"
        printf 'model = "parakeet-v3"\n' >"$MERCURIUS_SETTINGS"
        "$app" models | grep -E '^parakeet-v3 +not installed'
        /usr/bin/time -f 'download peak RSS %M KiB, elapsed %e s' "$app" download parakeet-v3
        "$app" models | grep -E '^parakeet-v3 +installed'
        sha256sum "$MERCURIUS_MODELS"/sherpa-*/*onnx "$MERCURIUS_MODELS"/sherpa-*/tokens.txt
        /usr/bin/time -f 'transcription peak RSS %M KiB, elapsed %e s' \
            "$app" transcribe "$short" | tee "$tmp/transcript"
        grep -qi 'yellow lamps' "$tmp/transcript"
        ;;
    *) echo "Unknown phase: $phase" >&2; exit 2 ;;
esac
