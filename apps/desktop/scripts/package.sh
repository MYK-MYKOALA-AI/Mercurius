#!/bin/sh
# Run natively on Linux, or pass windows to cross-build with MinGW.
set -eu
exec python3 "$(dirname "$0")/release.py" "$@"
