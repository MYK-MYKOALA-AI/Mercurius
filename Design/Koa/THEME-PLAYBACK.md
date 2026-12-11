# Koa theme strips

These are transparent PNG strips, not a second renderer or video codec. The stored theme IDs stay `amber` (Flux), `ocean` (Alloy), and `mint` (Matrix). The original seven MOVs remain unchanged and cover installations without a complete theme pack. Only the recording pill selects the themed artwork; other Koa surfaces retain their original clips.

The existing visible-state timer selects a 144 × 144 crop. Only one current gesture strip and one still can be cached per visible themed view. The largest strip is 6912 × 144 pixels (48 RGBA poses, about 3.8 MiB of pixel data before platform overhead). Decoding is serialized off the main actor. Closing or hiding the pill drops the additional cache. Still and macOS Reduce Motion request only the fixed resting image; a policy change cancels pending motion and ignores late results. No new timer, window, mouse event, microphone use, or screen access.

A gesture plays once on entry to its underlying mood. Expressive entry steps; Gentle settles. During continuing listening, only the existing smoothed voice can nudge the resting pose, by at most one point. Thinking lasts at most two seconds. A confirmed success may jump in Expressive and lands before the quick result disappears; uncertain or failed delivery never jumps. The transcript, waveform, state labels, caret clearance and hit testing are unchanged.

## Assets and reproducibility

The runtime artwork is `Resources/Koa/ThemeSets/{amber,ocean,mint}/{still,walk,think,jump,settle}.png` plus the artwork attribution. No runtime downloads or private keys. The native app uses the PNGs directly, so no HEVC alpha encoder is needed. To render the editable rig from scratch, run the following once per theme using Blender and Pillow (the filed review used Blender 4.3.2; different Blender/CPU versions need not produce bit-identical shading):

```sh
for theme in Flux Alloy Matrix; do
  blender --background --threads 3 --python-exit-code 1 \
    --python Design/Koa/koa_motion_sets.py -- --theme "$theme" \
    --out "work/frames/$theme" --size 192 --samples 18 || exit 1
done
python3 Design/Koa/pack_theme_strips.py work/frames work/ThemeSets
```

A completed re-render is a new art candidate; check and review it before replacing published assets. From checkout, synthetic source and packaging tests need no real capture:
```sh
python3 Tests/ScriptTests/koa_theme_pack.test.py
python3 scripts/check-public.py
swift test --filter koaTheme
```

Native ImageIO decode and offscreen presentation should additionally be verified on a Mac for all three theme selections, including fallback, Still/Reduce Motion, and non-celebratory errors. This source package is not an install, signed release, or physical-device receipt. Artwork by MyKoala, modifications under CC BY 4.0; see the included credit file and repository artwork licence.
