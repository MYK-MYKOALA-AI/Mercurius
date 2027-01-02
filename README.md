<h1><img src="assets/mercurius-sky.png" width="100%" alt="Mercurius — Your voice. Delivered."></h1>

**Open-source voice typing for Mac, Windows and Linux.** Hold a shortcut, speak and release. Mercurius types in the app you’re using. Dictation runs on your computer, without a cloud account or API key. Windows and Linux are experimental.

<p align="center"><a href="#mac"><img src="assets/go-mac.png" width="32%" alt="Install on Mac"></a> <a href="#windows"><img src="assets/go-windows.png" width="32%" alt="Install on Windows"></a> <a href="#linux"><img src="assets/go-linux.png" width="32%" alt="Install on Linux"></a></p>

[First launch](#first-launch) · [Privacy](#local-dictation-and-optional-online-clips) · [Build and test](#build-from-source) · [Contribute](CONTRIBUTING.md) · [MIT licence](LICENSE)

## Install

### Mac

[**Download Mercurius for Mac**](https://github.com/MYK-MYKOALA-AI/Mercurius/releases/latest/download/Mercurius.dmg) (5 MB). You need Apple Silicon and macOS 26 or later.

1. Open the download and drag Mercurius onto **Applications**.
2. Open Mercurius from Applications. Choose **Open** when macOS asks. The app is signed with a Developer ID, and Apple scans it for known malware.
3. Follow [First dictation](#first-dictation), then hold **Fn** in an editor.

Prefer to build it yourself, or built it before? See [Mac setup](#mac-setup).

### Windows and Linux

These are experimental and built from source. [Download the source ZIP](https://github.com/MYK-MYKOALA-AI/Mercurius/archive/refs/heads/main.zip) from the [GitHub repository](https://github.com/MYK-MYKOALA-AI/Mercurius) and extract it. Open Terminal or PowerShell in the folder containing this README. Review the installer first, then copy the command for your system.

Have a [verified Windows or Linux package](apps/desktop/README.md#install-from-a-package)? Check the SHA-256 against the maintainer’s separate checksum before extracting. Stop if it’s missing or different. Use the shorter package instructions. Windows and Linux use a downloaded speech model and lack the Mac popup, password-field checks and clipping. **Avoid dictating secrets.**

### Windows

Windows 10 or 11 x64, 64-bit Python 3.10+ from python.org with the Python launcher, stable Rust 1.95+ for MSVC,
Visual Studio C++ Build Tools, Windows SDK, Windows PowerShell and Windows Script Host.
From PowerShell, run

```powershell
py -3 apps/desktop/scripts/install.py
```

### Linux

Linux x86_64 with glibc, 64-bit Python 3.10+, stable Rust 1.95+, X11 or Wayland,
D-Bus, audio and graphics. On Debian or Ubuntu install `build-essential`, `pkg-config`,
`libasound2-dev`, `libpulse-dev`, `libxkbcommon-x11-0` and `libgl1`.

```sh
python3 apps/desktop/scripts/install.py
```

### First launch

**Mac** asks for each permission in turn. Follow [First dictation](#first-dictation).
Apple may need to download your speech language.

**Linux** installs under `~/.local/opt/mercurius`. Start it with `~/.local/bin/mercurius`.
**Windows** installs under `%LOCALAPPDATA%\Programs\Mercurius`. Open **Mercurius**
from Start. Choose Parakeet v3 (672 MB) or Moonshine Tiny (108 MB) in Settings.
Build dependencies and model downloads need internet access. Dictation stays on
your computer. Hold **Ctrl + Alt** on X11 or Windows. See the
[Wayland shortcuts, package installs and platform limits](apps/desktop/README.md).

**Update** a Mac download by quitting Mercurius, downloading it again and replacing the
copy in Applications. It doesn’t update itself. For a source build, quit the app and
repeat your command from a fresh trusted snapshot.
See [Mac source updates](#update-a-source-build) or
[Linux and Windows updates and removal](apps/desktop/README.md#update-retry-or-uninstall).

[Website](https://mercurius.mykoala.com.au/) · [Contributing](CONTRIBUTING.md) · [Security](SECURITY.md) · [MIT code licence](LICENSE)

## What the Mac app does

While you talk, a small bar shows the latest words at the bottom of the display. On release, Mercurius processes the recording and tries to paste once into the focused editor. Open the winged helmet in the menu bar for your dictations, clips and saved notes. Use Command F to search. Focus a row and use C to copy, P to pin or unpin, and Delete to remove it. Removing a saved note from the list leaves its file alone.

Settings contains the talk and clip shortcuts, microphone, language, My words, local polish, Show Koa and Open at login. My words accepts terms and replacements such as `heard → intended`. The microphone test runs for up to ten seconds and discards its samples. The default clip shortcut is Fn W. Return saves a note, Command C copies and Escape closes the review card.

Hold Fn to talk, or press Fn Space to start hands-free and press it again to finish. Escape cancels. At nine minutes the bar shows a one-minute warning. At ten minutes it finishes the recording automatically. If there is no editable field, look for **Copied. Press ⌘V**.

### Teaching Mercurius a spelling on Mac

Correct a name in the same text field within a minute of pasting. In compatible apps, Mercurius checks the field locally for a stable edit. Choose the current app to keep a replacement there, **Everywhere** to apply it across apps, or **Skip** to dismiss the suggestion. Everywhere can also change an ordinary word. Missed the prompt? Open **Settings → My words** to review suggestions, undo a rule or extend its scope.

Some editors hide their text from macOS. Try **Fix last dictation** in My words to suggest a change manually. This teaches future dictations and leaves the original message alone. If the app cannot identify the editor, only the global option is available. For a recurring error you can also enter an explicit replacement such as `tea three code → T3 Code`. A saved word alone does not guarantee recognition. Replacements apply to matching text after recognition.

Clear restarts such as “Call Alex, no wait, call Sam” can resolve within one dictation. They do not create a permanent rule. The app preserves many ambiguous phrases, so check the result before sending.

## Local dictation and optional online clips

Apple speech runs on this Mac. A language download needs a connection. **Polish with AI** starts off. It uses the Mac’s on-device model when available and keeps the rules result if the model is late or its rewrite fails validation. Terminals and code editors skip polish. Spoken line breaks stay literal in terminals.

Dictation history stays on this Mac for seven days. Pin a dictation to keep it longer. **Clear history…** removes unpinned dictations and any damaged history copy. Saved notes stay in their folder. Unpinned, unsaved clips expire after 48 hours.

**All time** and **Today** count recognised words before cleanup, once on the first successful copy or paste. Recovered recordings count when you copy them. History expiry and Clear history leave the totals intact. Estimated time saved assumes 40 words per minute typing and 120 dictating, or one second saved per word. It excludes editing and processing. Mercurius does not collect timing data for this estimate.

Dictation on your Mac is free. If you used a paid service in a version before 0.2.0, the information button also shows the earliest remaining cost record, unpriced entries and separate credits. The Mac app only reads the old usage file. Earlier versions could prune it to 90 days, so recorded USD is a partial total.

Mercurius keeps up to three failed recordings for ten minutes. **Try again** uses local speech and returns the result to the list for you to copy. While you talk, Mercurius checkpoints audio in five-second blocks. If the app quits unexpectedly, a recent, complete prefix can appear once in the list on reopening. An incomplete final block may be lost. History and recovery files are private to your account and excluded from backups.

The first time you clip a supported source, the card asks before requesting a document export from Google or captions from YouTube. **Allow** and **Not now** are remembered separately for each service. **Not now** uses what Mercurius can read from the window and labels it **Visible part only**. Change either choice under **Settings → Online clips**. Google exports use the current browser’s signed-in session. Caption requests send the video ID to YouTube.

The Mac app ignores old cloud settings and leaves existing Keychain items untouched. Use the same app identity and signing identity when updating to retain macOS approvals. Known password managers and secure input are protected. Custom fields and browser extensions may not identify themselves, so avoid dictating secrets.

The public app uses bundle ID `au.com.mykoala.mercurius`. Internal Swift target and executable names still use CursusVox.

## Mac setup

This section builds Mercurius from source. Most people only need the [download](#mac).

Use one copy at a time. When you move from a source build to the download, quit the old copy and move `~/Applications/Mercurius.app` to the Trash. If the shortcut or pasting then stops working, remove Mercurius from **Accessibility** and **Input Monitoring** in System Settings and allow it again.

You need an Apple Silicon Mac running macOS 26 or later, Xcode with Swift 6.2 or later and a valid Apple Development or Developer ID Application signing identity. Open Xcode once to finish setup. To create a development identity, go to **Xcode → Settings → Accounts**, add your Apple Account and choose **Manage Certificates → + → Apple Development**. If you already have a suitable identity, reuse it.

Read [the installer](scripts/install.sh) before running the command below. It builds and signs Mercurius locally, verifies the staged copy, installs it in `~/Applications/Mercurius.app` and opens it. Set `MERCURIUS_NO_OPEN=1` to skip launching. Set `MERCURIUS_CHANNEL=beta` to install **Mercurius Beta** instead, a separate app with its own settings and permissions. Quit one before using the other because both listen for the same shortcut.

```sh
sh scripts/install.sh
```

If you have multiple identities, set `MERCURIUS_SIGNING_IDENTITY` to the fingerprint of the one you want. By default the installer looks for a single Apple Development identity first, then a Developer ID Application identity. Use the same identity for updates. Changing it can require new macOS permission approvals.

## First dictation

1. Open each permission when prompted in setup. The names match System Settings — **Microphone**, **Speech Recognition**, **Accessibility** and **Input Monitoring**. Return to Mercurius using its Dock icon. Each request needs its own click.
2. Download the speech language if needed. If macOS uses the Globe key for another action, choose **Do Nothing** for **Press 🌐 key to** in Keyboard settings.
3. Try the shortcut in the test field, then finish setup. If all four permissions were already enabled, open an editor to test directly.

Shortcuts pause during a permission handoff and while System Settings is in front. If a permission is missing, use **Finish setup** from the menu bar list.

## Update a source build

These steps are only for a copy you built yourself. To update the download, [replace it in Applications](#first-launch). To switch from the download to a source build, quit Mercurius and move the copy in Applications to the Trash first.

Save any recovered dictation and quit Mercurius from the menu bar. Extract the new trusted source snapshot and run the installer from its root.

```sh
sh scripts/install.sh
```

The installer checks for a running installed copy before the build and again before replacement. If the swap fails, it attempts to restore the previous app. After a successful swap it moves the previous app to the Trash. Keep that copy until you have tested the update.

To uninstall on Mac, quit the app and move just `Mercurius.app` to the Trash. The download lives in Applications. A source build lives in `~/Applications`, beside any separate `Mercurius Beta.app`. This leaves your settings and saved notes alone.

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

The script prints a new `dist/Mercurius.XXXXXXXX/Mercurius.app` path. It does not install or launch the app, read API keys, unlock a Keychain or overwrite an existing installation. If your signing identity is in a separate unlocked Keychain, set `MERCURIUS_SIGNING_KEYCHAIN` to its path. Ad-hoc signing is not supported. It bundles the code, artwork and third-party licence notices in `Contents/Resources/Licences.txt`. This contributor build is not a notarised public release. Maintainers make that with `scripts/release-mac.sh`.

Open that built app yourself, then follow setup. Microphone is needed for recording. Accessibility lets Mercurius paste. The shortcut also needs Input Monitoring. Speech Recognition supports Apple speech and live preview. Browser automation and Screen Recording are only for the associated capture tools. Permissions after a rebuild can depend on your signing identity.

Some Command Line Tools installations fail to find Swift's TestingMacros plugin. Prefer a compatible full Xcode toolchain. If your installed toolchain already contains the plugin, its explicit `-Xswiftc -load-plugin-library -Xswiftc /path/to/libTestingMacros.dylib` flags can resolve discovery. Do not download a random plugin binary.

## Testing and current limits

Only the Mac download is offered as a ready-to-run app. Windows and Linux are experimental. Automated policy, cleanup, capture, upgrade, UI and asset fixtures are included. AppKit fixtures must run serially. Unit tests do not prove microphone recording, physical shortcuts, focus safety, editor delivery, login startup or recognition quality on another Mac.

Apple speech needs an installed, supported language. Paste behaviour depends on editor accessibility support.

For synthetic light and dark PNGs, set `CURSUS_RENDER_UI` to a private output directory and run `swift test --jobs 2 --no-parallel --filter renderSliceOne`. This draws offscreen views in the test process.

When you allow YouTube captions, the app attempts to fetch captions through an undocumented YouTube player endpoint using an iOS client identifier. This is not an official YouTube API integration; it can be refused or stop working when YouTube changes the service. No logged-in YouTube account is used.

The default tests use fixed spell-check results so they work even when the macOS spelling service times out. To test your Mac’s English dictionary as well, run `CURSUS_TEST_SPELL_CHECKER=1 swift test --jobs 2 --no-parallel --filter commonWordsAreRecognisedByTheSpellChecker`.

Private audio/TTS fixtures are intentionally not distributed. The opt-in `CURSUS_TEST_LOCAL_SPEECH` checks need separately authored fixtures and installed Apple speech assets; they are not part of the default reproducible test run. Physical microphone and native delivery checks remain separate from automated tests.

## Koa and visual identity

The small pixel Koa is drawn in Swift. The engraved illustrations appear in setup and the empty list. Show Koa hides both, and Reduce Motion keeps Koa still. Run `sh scripts/make-icon.sh` to rebuild the Mercury icon from `Design/Brand/mercury-icon.svg`. Small tiles use a simplified silhouette.

Code and render scripts use MIT. See the [artwork credits and terms](LICENSE-ARTWORK.md) and [third-party notices](THIRD-PARTY-NOTICES.md) for the separate artwork and font rights. The engraved Koa, flying Mercury and repository artwork have separate terms.

## Development

`Sources/CursusCore` owns policy and cleanup rules; `Sources/CursusVox` and `CursusPlatform` adapt native APIs. `Tests` contains deterministic fixtures. `apps/web` is a dependency-free static site with no login or backend. Its home page counts visits with PostHog through `apps/web/assets/visits.js`: a pageview and clicks on links that leave the site, with no cookies, browser storage, person profiles or recordings. Only fixed page names, a known referring site or "other", known campaign sources and media, and the host of a clicked link are sent. It sends nothing on any other origin or when Do Not Track or Global Privacy Control is on. The 404 page counts nothing. The key in that file is PostHog's public, write-only project key. You can preview those static files with any local static server.

### Website demos

The [live site](https://mercurius.mykoala.com.au/#demo) shows three labelled Mac beta replays. The checked-in site offers a written example and a playable quiz without any recordings. Maintainers can run the following from the repository root with the three approved silent clips in a separate folder.

```sh
python3 scripts/export-demo.py --videos "$VIDEO_DIR"
```

The exporter checks each file against a pinned SHA-256 and stages a fresh site with same-origin media enabled. Never substitute personal recordings. Review any future media separately.

Please submit small, reproducible issues and pull requests. Strip private transcripts, recordings, credentials and screenshots before sharing. For confidential reports, follow [SECURITY.md](SECURITY.md).

Mercurius is free software. This project is independent of Wispr, Superwhisper, Google, YouTube and Apple. No third party endorses it.
