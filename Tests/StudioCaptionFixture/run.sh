#!/bin/sh
# Synthesizes two seconds of color bars and a tone. ffmpeg generates fixture only;
# native AVFoundation writes/remuxes/reads the MP4. Does not open a camera, microphone or screen.
set -eu
umask 077
root=$(CDPATH= cd "$(dirname "$0")/../.." && pwd -P)
dir=$(mktemp -d /private/tmp/mercurius-captions-XXXXXXXX)
printf 'Synthetic fixture: %s\n' "$dir"
ffmpeg -nostdin -v error -f lavfi -i 'testsrc2=size=96x64:rate=10' -f lavfi -i 'sine=frequency=440:sample_rate=48000' -t 2 -c:v libx264 -bf 0 -threads 1 -pix_fmt yuv420p -c:a aac -ac 2 -movflags +faststart "$dir/generated-input.mp4"
xcrun swiftc -swift-version 6 -parse-as-library "$root/Sources/CursusVox/StudioTimedTextTrack.swift" "$root/Tests/StudioCaptionFixture/Run.swift" -o "$dir/probe"
ulimit -c 0
"$dir/probe" "$dir"
ffprobe -v error -show_entries stream=index,codec_type,codec_name,time_base,duration -of compact "$dir/master.mp4"
