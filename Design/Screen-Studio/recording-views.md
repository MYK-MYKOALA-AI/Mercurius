# Screen Studio: switch recording views

**Status:** Proposal only. [Screen Studio #17](https://github.com/MYK-MYKOALA-AI/Mercurius/pull/17) and the follow-on camera, microphone, and verified-save work are prerequisites. This plan does not enable live recording or change Fn+R.

## First recording

1. Choose one window or one full display. To show one browser tab, open it in its own window; this isn't tab-only capture.
2. Optionally choose one camera and one mic, each off by default. Show the exact selections and an explanation before Record: switching views changes what's in the movie, not which selected devices are on.
3. With a camera selected, pick a starting view; suggest **Screen + me** with movable top-right inset. Without one, use **Just screen** and explain that the other views require choosing a camera before recording.
4. Record one take. For a YouTube demo, start with **Just me**, switch to **Screen + me** for the demo, then back to **Just me**. Use **Just screen** when the inset obscures anything. Stop once and offer **Play** or **Show in Finder**.
5. Keep the one verified MP4 easy to find under the chosen recordings location. Optional voice and captions are separate capabilities. If available, they align to the same timeline; no invented captions, duplicate video, or hidden raw capture file.

| View | Stored in the video | Still active, if explicitly selected |
| --- | --- | --- |
| Just screen | Screen or window, no face | Screen, camera, mic |
| Screen + me | Screen or window with movable camera inset | Screen, camera, mic |
| Just me | Camera only, no screen pixels | Screen, camera, mic |

The last column is intentional: view switches are not sensor mutes. Keep capture indicators visible for every active input, including an input not in the output. Stop ends recording of all inputs; no automatic camera acquisition, replacement device, broadened screen filter, or background resume. If the UI cannot make this difference clear, do not ship switching.

## Interaction and implementation

- Use three labeled, keyboard-focusable buttons with an accessible selected state. Keep Stop visible and operable independently. Color is never the sole state signal. Show actual output status only after the requested view was encoded; use plain pending/unavailable feedback. No global view hotkeys in the first version.
- Lock Original, 16:9, or 9:16 and the encoded dimensions before Record. Keep the entire screen in frame; use matte padding rather than cropping. Fit the camera in **Just me**; the explicitly framed inset may center-crop. Inset movement stays within the encoded safe area and does not change the cut timing.
- Freeze the admitted source identities for the session. A view intent is session-scoped and the latest valid request before an accepted frame wins. Apply it at the output frame boundary, recording its actual presentation time if a receipt is kept. Old callbacks cannot mutate a new take.
- Use one writer and clock, preserving the established first accepted screen-frame origin and the selected mic's continuous timebase. A bounded output cadence may reuse a fresh authorized frame only within a tested freshness policy. If reliable cadence in **Just me** needs a new clock, prototype and prove that separately rather than depending on incidental screen changes. No fabricated samples or stale pixels to hide errors.
- An unavailable requested view is refused. A selected source failing during recording must be surfaced under the recorder's existing stop/error policy, with no surprise switch or new capture. Show saved only after verifying and publishing the file. Keep any recoverable partial private and don't promise recovery until demonstrated.

## Build and verification gates

1. Land and verify the base recorder, explicit input consent, and portable save first. Keep the implementation in a separate staging-targeted change. This document does not merge or imply the base is ready.
2. Implement pure view decisions and frame-boundary handling, then controls. Test denied/unselected sources, stale generation, repeated clicks, rapid switches, and Stop during a pending cut.
3. Generate distinct screen/camera frames and a voice tone. Decode frames on both sides of each cut and verify all three layouts, no hidden-source pixels or stale frames, continuous monotonic voice/video timing, one output and unchanged canvas for Original, 16:9 and 9:16. Verify captions still line up if enabled. Test a static screen, late devices, permission loss, and no audio or camera choices.
4. Render conceptual and actual UI evidence separately. Check keyboard-only and VoiceOver. On an explicitly authorised setup, have a first-time user record a short intro/demo/outro and play the exported MP4 outside Mercurius. Test camera/device disconnect, screen sleep, an extended take, interrupted Stop and failed save. Never record real inputs in automated tests.
5. Review the exact implementation head, run required hosted and native checks, and follow the staging-to-main promotion policy. Do not treat a checked-in plan or synthetic tests as real capture evidence.

Out of scope: browser-tab capture, streaming, automatic switching, remote upload, cloud transcription, an NLE, editable isolated video layers, new system-audio routes, and changes to default recording permissions.
