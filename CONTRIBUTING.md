# Contributing

Mercurius has a Mac app and experimental Windows and Linux builds. Report reproducible problems and send small pull requests. Say which OS, hardware, Swift or Rust toolchain, speech engine and editor you tested. Remove transcripts, recordings, keys and personal screenshots from reports.

## Branches and verification

Open feature and fix pull requests against `staging`, not `main`. Review the exact proposed commit and wait for source checks. A merge into `staging` triggers fresh checks on the combined tree. Verify the staged build on the supported Mac and record the exact commit, including manual checks where relevant. Promote the reviewed, tested staging candidate to `main` in a separate pull request; do not push feature changes directly to `main`. A new staging commit invalidates earlier promotion evidence until it is rechecked. Build signing and public releases are separate steps; a green source check is not a signed release.

Run `swift test --jobs 2 --no-parallel`, `python3 Tests/ScriptTests/public_export.test.py`, `python3 Tests/ScriptTests/build.test.py`, `python3 Tests/ScriptTests/site.test.py`, `python3 Tests/ScriptTests/input_safety.test.py` and `python3 scripts/check-public.py`. Native fixtures share AppKit and the main actor, so keep the Swift tests serial. Unit tests do not prove physical shortcuts, microphones, Accessibility insertion or recognition quality. Record those separately.

Keep policy in CursusCore and platform mechanics in CursusVox/CursusPlatform. Keep native paste safety, recording limits, credential handling and Reduce Motion intact. Do not add a network fallback to an explicitly local mode.

Never commit keys, .env files, Keychain exports, signing certificates/private keys, real recordings, application builds, logs or private machine paths. Contributor signing uses your own Apple identity. No default private signing account is provided. Do not widen CI permissions or upload private diagnostics as a convenience.

By contributing original code, you agree to license it under MIT. Original contributed artwork must identify its origin and licence; do not assume a picture found online is free to reuse. Existing artwork and third-party notices retain their separate terms.
