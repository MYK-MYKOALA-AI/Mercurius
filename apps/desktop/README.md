# Mercurius for Linux and Windows

Hold **Ctrl + Alt**, talk, let go. What you said is typed where the cursor is. Speech is
turned into text on your computer; nothing is sent anywhere.

This is an early version. It has the core of the Mac app, not all of it: see
[What is missing](#what-is-missing).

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

The first start opens Settings to download a speech model. The download is the only time the
app uses the network.

| Model | Languages | Download | Licence |
| --- | --- | --- | --- |
| Parakeet v3 | 25 European languages | 488 MB | CC BY 4.0, NVIDIA |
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
bindsym --no-repeat Ctrl+Alt+space exec mercurius start
bindsym --release Ctrl+Alt+space exec mercurius stop
```

## Build it

Needs Rust 1.95 or later. On Debian and Ubuntu:

```sh
sudo apt install build-essential pkg-config libasound2-dev
sudo apt install libxkbcommon-x11-0   # to run it
cd apps/desktop
cargo build --release
./target/release/mercurius
```

`scripts/package.sh` puts the program and its libraries in one folder. To build for Windows
on Linux, add `mingw-w64` and `rustup target add x86_64-pc-windows-gnu`.

## Test it

```sh
cargo test
tests/linux/x11.sh target/release/mercurius SPEECH.wav LONG.wav
tests/linux/wayland.sh target/release/mercurius SPEECH.wav
tests/linux/portal.sh target/release/mercurius SPEECH.wav
tests/windows/wine.sh PATH/mercurius.exe SPEECH.wav
```

The scripts run the real app on a virtual desktop with a virtual microphone, and read back
what arrives in a real editor and terminal. The recordings come with the Moonshine download,
in `test_wavs`: `0.wav` and `1.wav`.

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
speech. Password fields aren't recognised, so don't dictate into one. There is no installer
and no start at sign-in yet.
