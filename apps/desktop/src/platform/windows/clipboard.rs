//! The Windows clipboard. The text is only promised at first, so Windows asks for it when
//! an app pastes. That tells this app that the paste arrived, and only then does it put
//! the old contents back.

use super::keys::press_paste;
use crate::{platform::PasteGuard, policy::Delivery};
use std::{
    cell::RefCell,
    sync::{
        Mutex,
        mpsc::{Receiver, Sender, channel},
    },
    thread,
    time::{Duration, Instant},
};
use windows::{
    Win32::{
        Foundation::{GlobalFree, HANDLE, HGLOBAL, HWND, LPARAM, LRESULT, WPARAM},
        System::{
            DataExchange::{
                CloseClipboard, EmptyClipboard, GetClipboardData, GetClipboardOwner,
                IsClipboardFormatAvailable, OpenClipboard, RegisterClipboardFormatW,
                SetClipboardData,
            },
            LibraryLoader::GetModuleHandleW,
            Memory::{GMEM_MOVEABLE, GlobalAlloc, GlobalLock, GlobalSize, GlobalUnlock},
        },
        UI::WindowsAndMessaging::{
            CreateWindowExW, DefWindowProcW, DispatchMessageW, GetMessageW, HWND_MESSAGE, MSG,
            PM_REMOVE, PeekMessageW, PostMessageW, RegisterClassW, WINDOW_EX_STYLE, WINDOW_STYLE,
            WM_APP, WM_RENDERFORMAT, WNDCLASSW,
        },
    },
    core::{PCWSTR, w},
};

const TEXT: u32 = 13; // CF_UNICODETEXT
const DIB: u32 = 8; // CF_DIB
const FILES: u32 = 15; // CF_HDROP

/// How long the app in front gets to ask for the text.
const PASTE: Duration = Duration::from_millis(1500);
/// Some apps ask twice. The old contents wait a moment longer.
const SETTLE: Duration = Duration::from_millis(300);

enum Command {
    Copy(String),
    Paste { text: String, restore: bool, guard: PasteGuard },
}
type Reply = Result<Delivery, String>;
type Contents = Vec<(u32, Vec<u8>)>;

/// The text promised to the clipboard, and whether anybody has asked for it.
#[derive(Default)]
struct Promise {
    text: Vec<u8>,
    asked: bool,
}
thread_local! {
    static PROMISE: RefCell<Promise> = RefCell::default();
}

pub struct Clipboard {
    window: isize,
    commands: Mutex<(Sender<Command>, Receiver<Reply>)>,
}

fn failed(error: windows::core::Error) -> String {
    format!("The clipboard refused: {}", error.message())
}

impl Clipboard {
    pub fn own() -> Result<Self, String> {
        let (sender, commands) = channel();
        let (replies, receiver) = channel();
        let (ready, started) = channel();
        thread::Builder::new()
            .name("clipboard".into())
            .spawn(move || match create_window() {
                Ok(window) => {
                    _ = ready.send(Ok(window.0 as isize));
                    run(window, &commands, &replies);
                }
                Err(why) => _ = ready.send(Err(failed(why))),
            })
            .map_err(|e| e.to_string())?;
        let window = started.recv().map_err(|e| e.to_string())??;
        Ok(Self { window, commands: Mutex::new((sender, receiver)) })
    }

    fn ask(&self, command: Command) -> Reply {
        let commands = self.commands.lock().unwrap();
        commands.0.send(command).map_err(|_| "The clipboard has stopped.")?;
        // SAFETY: only wakes the clipboard thread; the window lives as long as it does.
        unsafe { PostMessageW(Some(HWND(self.window as _)), WM_APP, WPARAM(0), LPARAM(0)) }
            .map_err(failed)?;
        commands.1.recv().map_err(|_| "The clipboard has stopped.")?
    }

    pub fn copy(&self, text: &str) -> Result<(), String> {
        self.ask(Command::Copy(text.into())).map(|_| ())
    }

    pub fn paste(&self, text: &str, restore: bool, guard: PasteGuard) -> Reply {
        self.ask(Command::Paste { text: text.into(), restore, guard })
    }
}

fn create_window() -> windows::core::Result<HWND> {
    let name = w!("MercuriusClipboard");
    // SAFETY: a window that is never shown, used from this thread only.
    unsafe {
        let module = GetModuleHandleW(None)?;
        let class = WNDCLASSW {
            lpfnWndProc: Some(answer),
            hInstance: module.into(),
            lpszClassName: name,
            ..Default::default()
        };
        RegisterClassW(&class);
        CreateWindowExW(
            WINDOW_EX_STYLE::default(),
            name,
            PCWSTR::null(),
            WINDOW_STYLE::default(),
            0,
            0,
            0,
            0,
            Some(HWND_MESSAGE),
            None,
            Some(module.into()),
            None,
        )
    }
}

extern "system" fn answer(window: HWND, message: u32, w: WPARAM, l: LPARAM) -> LRESULT {
    if message == WM_RENDERFORMAT && w.0 as u32 == TEXT {
        PROMISE.with_borrow_mut(|promise| {
            promise.asked = true;
            // The app that asked holds the clipboard open, so it must not be opened here.
            _ = store(TEXT, &promise.text);
        });
        return LRESULT(0);
    }
    // SAFETY: passes on exactly what came in.
    unsafe { DefWindowProcW(window, message, w, l) }
}

fn run(window: HWND, commands: &Receiver<Command>, replies: &Sender<Reply>) {
    let mut message = MSG::default();
    // SAFETY: the usual message loop.
    while let Some(command) = super::super::next_command(commands, || {
        if !unsafe { GetMessageW(&mut message, None, 0, 0) }.as_bool() {
            return None;
        }
        unsafe { DispatchMessageW(&message) };
        Some(())
    }) {
        let mut before = None;
        let reply = match command {
            Command::Copy(text) => {
                put(window, &[(TEXT, wide(&text))], true).map(|()| Delivery::Sent)
            }
            Command::Paste { text, restore, guard } => {
                let kept = if restore { current(window).map(Some) } else { Ok(None) };
                kept.and_then(|kept| {
                    before = kept.filter(|kept| !kept.is_empty());
                    paste(window, &text, guard)
                })
            }
        };
        let pasted = reply == Ok(Delivery::Pasted);
        if replies.send(reply).is_err() {
            return;
        }
        if let Some(before) = before.filter(|_| pasted) {
            pump(SETTLE, || false);
            // Someone may have copied something else meanwhile.
            if unsafe { GetClipboardOwner() }.is_ok_and(|owner| owner == window) {
                _ = put(window, &before, true);
            }
        }
    }
}

fn paste(window: HWND, text: &str, guard: PasteGuard) -> Reply {
    let text = wide(text);
    PROMISE.set(Promise { text: text.clone(), asked: false });
    put(window, &[(TEXT, Vec::new())], true)?;
    // Clipboard tools ask at once; that is not the paste.
    pump(Duration::from_millis(10), || false);
    if PROMISE.with_borrow(|p| p.asked) {
        PROMISE.with_borrow_mut(|p| p.asked = false);
        put(window, &[(TEXT, Vec::new())], true)?;
    }
    if let Err(why) = guard.press(super::foreground(), press_paste) {
        // A promise alone would disappear if the app closed before a manual paste.
        put(window, &[(TEXT, text)], true)?;
        return Ok(Delivery::Copied(why));
    }
    if pump(PASTE, || PROMISE.with_borrow(|p| p.asked)) {
        return Ok(Delivery::Pasted);
    }
    // Left on the clipboard, for real this time: the words are not lost.
    put(window, &[(TEXT, text)], true)?;
    Ok(Delivery::Copied("The app in front didn't take the paste.".into()))
}

fn pump(time: Duration, done: impl Fn() -> bool) -> bool {
    let end = Instant::now() + time;
    let mut message = MSG::default();
    while Instant::now() < end {
        // SAFETY: the usual message loop, without waiting. Requests from other apps are
        // answered inside PeekMessageW.
        while unsafe { PeekMessageW(&mut message, None, 0, 0, PM_REMOVE) }.as_bool() {
            unsafe { DispatchMessageW(&message) };
        }
        if done() {
            return true;
        }
        thread::sleep(Duration::from_millis(1));
    }
    false
}

fn wide(text: &str) -> Vec<u8> {
    // Windows ends lines with both characters, and text with a zero.
    let text = text.replace('\n', "\r\n");
    text.encode_utf16().chain([0]).flat_map(u16::to_le_bytes).collect()
}

struct Open;
impl Open {
    fn new(window: HWND) -> Result<Self, String> {
        let mut attempts = 0;
        loop {
            // SAFETY: closed again when this value goes.
            match unsafe { OpenClipboard(Some(window)) } {
                Ok(()) => return Ok(Self),
                // Another app has it open for a moment.
                Err(_) if attempts < 50 => attempts += 1,
                Err(why) => return Err(failed(why)),
            }
            thread::sleep(Duration::from_millis(10));
        }
    }
}
impl Drop for Open {
    fn drop(&mut self) {
        // SAFETY: opened by this thread.
        _ = unsafe { CloseClipboard() };
    }
}

/// Everything here lives in one block of memory. `private` keeps it out of the clipboard
/// history and other devices. Empty contents are a promise.
fn put(window: HWND, contents: &[(u32, Vec<u8>)], private: bool) -> Result<(), String> {
    let _open = Open::new(window)?;
    // SAFETY: the clipboard is open.
    unsafe { EmptyClipboard() }.map_err(failed)?;
    for (format, bytes) in contents {
        store(*format, bytes)?;
    }
    if private {
        for name in [
            w!("ExcludeClipboardContentFromMonitorProcessing"),
            w!("CanIncludeInClipboardHistory"),
            w!("CanUploadToCloudClipboard"),
        ] {
            // SAFETY: a constant name. The value 0 means no.
            store(unsafe { RegisterClipboardFormatW(name) }, &0u32.to_le_bytes())?;
        }
    }
    Ok(())
}

fn store(format: u32, bytes: &[u8]) -> Result<(), String> {
    // SAFETY: the clipboard is open, or open for us while it asks for a promise. The block
    // is exactly as long as what is copied into it, and belongs to Windows once accepted.
    unsafe {
        if bytes.is_empty() {
            // Returns no handle for a promise, and that isn't an error.
            _ = SetClipboardData(format, None);
            return Ok(());
        }
        let block = GlobalAlloc(GMEM_MOVEABLE, bytes.len()).map_err(failed)?;
        let to = GlobalLock(block);
        if to.is_null() {
            _ = GlobalFree(Some(block));
            return Err("Out of memory.".into());
        }
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), to.cast(), bytes.len());
        _ = GlobalUnlock(block);
        if let Err(why) = SetClipboardData(format, Some(HANDLE(block.0))) {
            _ = GlobalFree(Some(block));
            return Err(failed(why));
        }
        Ok(())
    }
}

/// Text, formatted text, pictures and copied files.
fn current(window: HWND) -> Result<Contents, String> {
    let _open = Open::new(window)?;
    // SAFETY: the clipboard is open, and each block is only read while it is locked.
    unsafe {
        let html = RegisterClipboardFormatW(w!("HTML Format"));
        let mut contents = Contents::new();
        for format in [html, TEXT, DIB, FILES] {
            if IsClipboardFormatAvailable(format).is_err() {
                continue;
            }
            let Ok(data) = GetClipboardData(format) else { continue };
            let block = HGLOBAL(data.0);
            let from = GlobalLock(block);
            if from.is_null() {
                continue;
            }
            let bytes = std::slice::from_raw_parts(from.cast::<u8>(), GlobalSize(block));
            if !bytes.is_empty() {
                contents.push((format, bytes.to_vec()));
            }
            _ = GlobalUnlock(block);
        }
        Ok(contents)
    }
}
