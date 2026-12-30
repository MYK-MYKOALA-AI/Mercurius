<p align="center"><img src="assets/mercurius-logo.webp" width="112" height="112" alt="Mercurius — Mercury in a winged helmet"></p>

# Mercurius

**Hold Fn, speak and release to write in the app you’re using.**

Mercurius is an open-source Mac dictation app from [MyKoala](https://mykoala.com.au/). Use Apple's on-device speech without a key, or bring your own OpenRouter or ElevenLabs key for cloud speech.

**Source preview for Apple Silicon and macOS 26+.** There is no prebuilt app to download yet. [Install from source](#install) with Xcode and your own signing identity. [Try your first dictation](#first-dictation) after installation.

[Website](https://mercurius.mykoala.com.au/) · [Contributing](CONTRIBUTING.md) · [Security](SECURITY.md) · [MIT code licence](LICENSE)

[![Mercurius website preview](assets/website-preview.webp)](https://mercurius.mykoala.com.au/)

*Website design preview. The live site carries the current publication-status wording; this image is not a native-app demo.*

## What it does

As you speak, Koa and a waveform appear beside the live words. The popup stays put when you move the mouse. Mercurius keeps the detected text box clear. If the editor fills the screen, the popup moves to the edge away from the line you're typing on, or hides when that line can't be found. On release, Mercurius transcribes the recording, applies your cleanup choices and tries to paste the final text into the focused editor. If it cannot paste, check Activity for recovery options.

You can add dictionary terms and explicit replacements, choose per-app styles, review history and usage, and switch between Flux, Alloy and Matrix in Appearance. Web clipping and screen text capture need separate permissions. The Screen Studio recording views are a [design proposal](Design/Screen-Studio/recording-views.md).

These are implemented features, not a claim of compatibility with every editor or parity with every dictation product. Accuracy, latency and provider availability depend on the engine, language, hardware and account.

## Local and cloud processing

| Mode | What leaves your Mac | Provider charges |
|---|---|---|
| On-device speech, cloud cleanup off | No dictation audio or transcript. The app can still fetch the public model catalogue and check credits for a saved ElevenLabs key | No speech/cleanup API charge |
| On-device speech with cloud cleanup | Transcript, app context and dictionary hints go to OpenRouter | Your selected cleanup model |
| OpenRouter speech | Audio goes to OpenRouter and the selected provider. Grok also receives dictionary hints. Gemini one-step receives dictionary hints and up to 25 replacement pairs, even with cleanup off. Separate cleanup sends the transcript, app name and dictionary to OpenRouter | Your transcription and optional cleanup models |
| ElevenLabs Scribe (v3 by default, v2 selectable) | Audio and dictionary keyterms go to ElevenLabs; optional cleanup goes to OpenRouter | Your ElevenLabs credits/billing plus optional cleanup |

**ElevenLabs backup.** If you save both keys, standard OpenRouter speech can send the recording and dictionary hints to ElevenLabs Scribe when the OpenRouter models fail with HTTP 404 or 5xx in under three seconds. A manual retry can also use Scribe after these errors without the three-second limit. ElevenLabs retention and credit charges apply. This backup does not run for on-device speech or Gemini one-step.

Provider retention and free-model training policies apply. The app requests denied data collection for normal OpenRouter routes; free catalogue routes can require different terms. Read the in-app labels before selecting one.

Mercurius skips automatic paste and correction learning in known password manager apps. It leaves the dictation on the clipboard when copying is allowed. Secure input can block recording and copying altogether. Ordinary browser fields still work. Browser extensions, custom password fields and unrecognised apps may not identify themselves as protected, so avoid dictating secrets.

Each user saves their own keys into macOS Keychain through an explicit Save action. No working API key, developer Keychain, signing credential or private account configuration is included here. Avoid putting keys in command arguments or source files.

The public source uses bundle ID `au.com.mykoala.mercurius` and separate Keychain/log/outbox namespaces. It does not read a developer's prototype keys or settings. Internal Swift target/executable names still use CursusVox. Data folders use Mercurius names; there is no automatic migration from the private prototype.

## Install

You need an Apple Silicon Mac running macOS 26 or later, Xcode with Swift 6.2 or later and a valid Apple Development or Developer ID Application signing identity. Open Xcode once to finish setup. To create a development identity, go to **Xcode → Settings → Accounts**, add your Apple Account and choose **Manage Certificates → + → Apple Development**. If you already have a suitable identity, reuse it.

Read [the installer](scripts/install.sh) before running the commands below. It builds and signs Mercurius locally, verifies the staged copy, installs it in `~/Applications/Mercurius.app` and opens it. Set `MERCURIUS_NO_OPEN=1` to skip launching.

```sh
git clone https://github.com/MYK-MYKOALA-AI/Mercurius.git
cd Mercurius
sh scripts/install.sh
```

If you have multiple identities, set `MERCURIUS_SIGNING_IDENTITY` to the fingerprint of the one you want. By default the installer looks for a single Apple Development identity first, then a Developer ID Application identity. Use the same identity for updates. Changing it can require new macOS permission and Keychain approvals.

## First dictation

1. Choose **Use this Mac for free** to select local speech without cloud cleanup. For cloud speech, choose **Add API key…**, save your own key and select the matching provider in Settings.
2. Allow **Microphone**. Allow **On-device speech** for Apple speech and live words. Check **Speech language** if local recognition is unavailable.
3. For the global shortcut, enable **Accessibility** and **Input Monitoring** for Mercurius, one at a time. Accessibility also lets Mercurius paste. If macOS uses the Globe key for another action, set **Press 🌐 key to** to **Do Nothing** in Keyboard settings.
4. Return to your editor and click a blank text field. Hold **Fn**, say a sentence, then release. With live preview enabled, the words update inside the popup while you speak. Check the final text in your editor.

If a prompt does not appear, choose **Continue setup** when shown, then **Open Settings** beside the missing permission. Shortcuts pause during a request and while System Settings is in front. If you were dictating, Mercurius transcribes what you said and keeps it in Activity. Return to the editor before testing. If macOS stops the shortcut listener, Mercurius restarts it. If that keeps failing, the menu bar icon gets a slash and the checklist shows **Keyboard shortcuts paused**. Choose **Retry**.

## Update an existing install

Save any recovered dictation and quit Mercurius from the menu bar. Run these commands from a clean clone on `main`.

```sh
git pull --ff-only
sh scripts/install.sh
```

The installer checks for a running installed copy before the build and again before replacement. If the swap fails, it attempts to restore the previous app. After a successful swap it moves the previous app to the Trash. Keep that copy until you have tested the update.

## Build from source

The Swift 6.2 package has no external dependencies. You can test and compile the executable without a signing identity. Creating the app bundle requires one. Run these checks from the repository root with Python 3 and Node.js available for the script and website tests.

```sh
swift test --jobs 2 --no-parallel
python3 Tests/ScriptTests/public_export.test.py
python3 Tests/ScriptTests/build.test.py
python3 Tests/ScriptTests/site.test.py
python3 Tests/ScriptTests/input_safety.test.py
python3 scripts/check-public.py
```

Maintainers can also pass a private word list (names, machine names) that must never be published: `MERCURIUS_PRIVATE_TERMS=/path/outside/the/repo.txt python3 scripts/check-public.py`. Keep that file out of the repository.

Set `MERCURIUS_SIGNING_IDENTITY` to your own identity, then run the build script.

```sh
sh scripts/build-app.sh
```

The script prints a new `dist/Mercurius.XXXXXXXX/Mercurius.app` path. It does not install or launch the app, read API keys, unlock a Keychain or overwrite an existing installation. If your signing identity is in a separate unlocked Keychain, set `MERCURIUS_SIGNING_KEYCHAIN` to its path. Ad-hoc signing is not supported. It bundles the code, artwork and third-party licence notices in `Contents/Resources/Licences.txt`. This contributor build is not a notarised public release.

Open that built app yourself, then follow setup. Microphone is needed for recording. Accessibility lets Mercurius paste. The shortcut also needs Input Monitoring. Speech Recognition supports Apple speech and live preview. Browser automation and Screen Recording are only for the associated capture tools. Permissions after a rebuild can depend on your signing identity.

Some Command Line Tools installations fail to find Swift's TestingMacros plugin. Prefer a compatible full Xcode toolchain. If your installed toolchain already contains the plugin, its explicit `-Xswiftc -load-plugin-library -Xswiftc /path/to/libTestingMacros.dylib` flags can resolve discovery. Do not download a random plugin binary.

## Testing and current limits

This preview is intended for local developer testing. Automated policy, cleanup, capture, credential, UI and asset fixtures are included. AppKit fixtures must run serially. Unit tests do not prove microphone recording, physical shortcuts, focus safety, editor delivery, login startup or recognition quality on another Mac.

Current limits include 60-second dictation recordings, model-dependent automatic cloud language detection (multilingual accuracy not yet validated), Apple Silicon/macOS 26+, and varying editor Accessibility support. Test final insertion and clipboard fallback in each editor you use.

When you clip a YouTube page, the app attempts to fetch captions through an undocumented YouTube player endpoint using an iOS client identifier. This is not an official YouTube API integration; it can be refused or stop working when YouTube changes the service. No logged-in YouTube account is used.

The default tests use fixed spell-check results so they work even when the macOS spelling service times out. To test your Mac’s English dictionary as well, run `CURSUS_TEST_SPELL_CHECKER=1 swift test --jobs 2 --no-parallel --filter commonWordsAreRecognisedByTheSpellChecker`.

Private audio/TTS fixtures are intentionally not distributed. The opt-in `CURSUS_TEST_LOCAL_SPEECH` checks need separately authored fixtures and installed Apple speech assets; they are not part of the default reproducible test run. Live-provider, physical microphone and native delivery checks are not CI acceptance. Do not enable live-provider tests without controlling your own account costs.

Usage totals can be approximate when a provider omits charges. ElevenLabs credit balance is account-wide. Budget warnings are not a hard spending cap, and token-priced audio costs may need additional price-unit qualification.

## Koa and visual identity

Koa is one plush grey koala with a cream muzzle and orange headset. The app selects seven transparent 24 fps clips: entrance, calm listening, expressive listening, thinking, success, error and shrug. These total about 1.34 MB and decode once into small frames. System Reduce Motion and Still keep Koa still. Walking and speech-synchronised talking are not implemented.

`Design/Koa/koa_build.py` rebuilds the character and clips in Blender 5.2. `--save` creates an editable master with all seven actions and a 208-frame timeline. Generated `.blend` files stay untracked because Blender can retain local workstation metadata. The included master-check script validates the saved poses. `Design/Koa/encode.swift` encodes complete frame sets through AVFoundation.

Code and render scripts use MIT. Original Koa/Mercurius artwork is CC BY 4.0; trademark rights are reserved. The website's historical Mercury illustration is a public-domain 1528 etching from the Met. [Artwork credits and terms](LICENSE-ARTWORK.md) and [third-party notices](THIRD-PARTY-NOTICES.md) identify the separate rights. The self-hosted website fonts have separate [SIL Open Font License notices](apps/web/assets/fonts/README.md).

## Development

`Sources/CursusCore` owns policy and cleanup rules; `Sources/CursusVox` and `CursusPlatform` adapt native APIs. `Tests` contains deterministic fixtures. `apps/web` is a dependency-free static site with no login or backend. Its home page counts visits with PostHog through `apps/web/assets/visits.js`: a pageview and clicks on links that leave the site, with no cookies, browser storage, person profiles or recordings. Only fixed page names, a known referring site or "other", known campaign sources and media, and the host of a clicked link are sent. It sends nothing on any other origin or when Do Not Track or Global Privacy Control is on. The 404 page counts nothing. The key in that file is PostHog's public, write-only project key. You can preview those static files with any local static server.

Please submit small, reproducible issues and pull requests. Strip private transcripts, recordings, credentials and screenshots before sharing. For confidential reports, follow [SECURITY.md](SECURITY.md).

Mercurius is free software; external APIs can cost money. This project is independent of Wispr, Superwhisper, OpenRouter, ElevenLabs and Apple. No third party endorses it.
