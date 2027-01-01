# Mercurius for Linux and Windows

Speak and release the shortcut to type in the focused app. This early version
transcribes locally. **Avoid password fields and secrets.** Read
[where it works](#where-it-works) before relying on insertion.

## Install from source

Extract the [source ZIP](https://github.com/MYK-MYKOALA-AI/Mercurius/archive/refs/heads/main.zip) and open a terminal at the source
root (the folder containing `apps`). Review the scripts first. Use your regular account, without sudo
or administrator privileges.

Both systems need 64-bit Python 3.10+ and stable native Rust 1.95+ with Cargo.
The build downloads locked crates and verifies a pinned speech library archive.
Allow disk space for a fresh release build each time.

| System | Extra requirements | Run from the source root |
| --- | --- | --- |
| Linux x86_64 with glibc | X11 or Wayland, D-Bus, working audio and graphics. On Debian or Ubuntu have `build-essential`, `pkg-config`, `libasound2-dev`, `libpulse-dev`, `libxkbcommon-x11-0` and `libgl1` installed | `python3 apps/desktop/scripts/install.py` |
| Windows 10 or 11 x64 | Python from python.org with the Python launcher, Rust MSVC toolchain, Visual Studio C++ Build Tools with the Windows SDK, Windows PowerShell and Windows Script Host | `py -3 apps/desktop/scripts/install.py` |

## Install from a package

If you received a trusted, platform-specific test package, compare its SHA-256
with the value communicated separately by the maintainer **before extracting**.
Use `sha256sum` on Linux or `Get-FileHash -Algorithm SHA256` in PowerShell with
the archive path. Stop if the expected value is missing or different. No
public package is offered yet.

Extract into a new folder and open the directory containing `install.py`.
Use 64-bit Python 3.10+ (from python.org on Windows) and the same desktop runtime requirements as above.
You can skip Rust, compilers and development headers. The package installer
checks the payload manifest and works offline.

**Linux** in Terminal

```sh
python3 install.py
```

**Windows** in PowerShell

```powershell
py -3 install.py
```

## Start Mercurius

- Linux stores versions under `~/.local/opt/mercurius`. Run `~/.local/bin/mercurius`.
  The installer leaves your PATH and shell files alone.
- Windows stores versions under `%LOCALAPPDATA%\Programs\Mercurius`. Open
  **Mercurius** from your Start menu.

Neither installer starts recording or opens the app. On first launch, pick a
model in Settings. The download needs an internet connection. Audio and
transcripts stay on this computer. On X11 and Windows, focus an ordinary text
field and hold **Ctrl + Alt** while speaking. Wayland needs the setup below.

## Update, retry or uninstall

Quit Mercurius from the tray, extract the next trusted snapshot or verified
package and repeat its install command. Each install creates a new version and
switches the launcher only after validation. A running instance keeps using the
old version until you quit and restart. Settings and models are left in place.

If a build or verification fails, correct the reported problem and retry.
For a lock warning, first confirm no other installer is running. Remove only
the empty `.mercurius-install.lock` directory beside the install folder if it
is stale. If a launcher or directory is unrecognised, inspect it and preserve
any unrelated files before retrying.

To uninstall, quit first. Remove only the installer’s `~/.local/bin/mercurius`
link or **Mercurius** Start menu shortcut, then the matching `version-…`
folders containing `manifest.json` and `.launcher` under the install location.
After an interruption, a `.staging-…` directory or a version without a
`.launcher` record may remain. The installer leaves these untouched. Check that
no process is using them and verify their contents before manual cleanup.
Keep any unrelated files. Leave the settings and model directories alone,
especially `%LOCALAPPDATA%\mercurius`, which holds Windows models.

## Use it

| Keys | What happens |
| --- | --- |
| Hold Ctrl + Alt | Records while you hold, types when you let go |
| Ctrl + Alt + Space | Carries on hands-free. The same keys finish it |
| Escape | Forgets what you are saying |

The tray icon has **Copy last dictation**, **Settings** and **Quit**. Starting the app again
opens Settings too, for desktops that show no tray icons. If no app takes the text, it stays
on the clipboard. Settings has the shortcut (Right Ctrl instead), the speech model, the
microphone and your own words.

The app downloads the speech model you choose and verifies it locally.

| Model | Languages | Download | Licence |
| --- | --- | --- | --- |
| Parakeet v3 | 25 European languages | 672 MB | CC BY 4.0, NVIDIA |
| Moonshine Tiny | English | 108 MB | MIT, Useful Sensors |

## Where it works

| Desktop | Shortcut | Typing | Checked |
| --- | --- | --- | --- |
| Linux, X11 | Ctrl + Alt | Yes. The old clipboard comes back once the app has taken the text | On a virtual desktop |
| Linux, Sway and other wlroots compositors | Bind a key, below | Yes. The old clipboard comes back after a second | On a virtual Sway |
| Linux, GNOME 48 or KDE Plasma on Wayland | Ctrl + Alt + Space, asked for once | Yes, after you allow it once. On GNOME the text stays on the clipboard | Against a stand-in only |
| Windows 10 and 11 | Ctrl + Alt | Yes. The old clipboard comes back once the app has taken the text | In Wine only |

With clipboard restoration enabled, X11 and wlroots keep a copy of the previous item on each
selection it needs. The limit is 32 MiB per item and can be smaller on X11. If an item
cannot be saved safely, use **Copy last dictation** to replace it yourself.

On Windows and X11, choose a window before you finish talking. If focus changes after
you stop, the words stay on the clipboard for manual paste. Wayland does not let the app
check the destination window. On Windows it can't type into apps that run as administrator.

On Sway, in `~/.config/sway/config`:

```
bindsym --no-repeat Ctrl+Alt+space exec ~/.local/bin/mercurius start
bindsym --release Ctrl+Alt+space exec ~/.local/bin/mercurius stop
```

## Build a test package

From `apps/desktop` on Linux, run `sh scripts/package.sh` for Linux or
`sh scripts/package.sh windows` to cross-build with MinGW and the
`x86_64-pc-windows-gnu` Rust target. On Windows, use `py -3 scripts/release.py`
for MSVC. Find the folder and archive in `dist`. Communicate the printed
archive SHA-256 separately. These local builds are unsigned.

To prepare both native archives in advance, run
`python3 scripts/archives.py NEW_DIRECTORY` with a new directory name.
Set `SHERPA_ONNX_ARCHIVE_DIR` to its absolute path for subsequent builds.
Each installer or package build verifies the selected archive again.
Offline source builds also require cached Rust dependencies.

## Test it

```sh
python3 -B tests/archives.py
python3 -B tests/package.py
python3 -B tests/install.py
cargo test --locked
cargo build --locked --release
tests/linux/x11.sh target/release/mercurius SPEECH.wav LONG.wav
tests/linux/wayland.sh target/release/mercurius SPEECH.wav
tests/linux/portal.sh target/release/mercurius SPEECH.wav
tests/windows/wine.sh PATH/mercurius.exe SPEECH.wav
```

The Python tests use temporary homes and inert tools on a POSIX host. The desktop
shell scripts run the real app on a virtual desktop with a virtual microphone and read back
what arrives in a real editor and terminal. The recordings come with the Moonshine download,
in `test_wavs`: `0.wav` and `1.wav`. The **Desktop dictation** workflow runs these scripts on
GitHub's hosted runners with a debug build, inside the container that `tests/integration/guest.sh` sets up.

`Tests/Shared/cleanup-cases.json` holds the clean-up rules to the Mac app's. Swift and Rust
both read it, so a rule changed on one side fails the other.

## How it fits together

`policy.rs` decides everything and touches nothing: events and the time go in, actions come
out. `app.rs` carries them out. `audio.rs` records, `speech.rs` transcribes while you are
still talking, `cleanup.rs` and `vocabulary.rs` tidy the text, and `platform/` holds what
differs between desktops: hearing the shortcut and typing.

## What is missing

Compared with the Mac app: words on screen while you talk, the recording popup, cleanup by a
language model, per-app styles, snippets, undoing a dictation, meeting notes and ElevenLabs
speech. Password fields aren't recognised, so don't dictate into one. Clipping and start
at sign-in are unavailable. Native Windows, GNOME and KDE behaviour still needs verification.
