//! The keyboard on Windows: a low-level hook hears the shortcut whatever window is in
//! front, except windows that run as administrator.

use crate::{
    chord::{Chord, Key, Shortcut},
    policy::Event,
};
use std::{
    cell::RefCell,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
        mpsc::{Sender, channel},
    },
    thread,
    time::Duration,
};
use windows::Win32::{
    Foundation::{LPARAM, LRESULT, WPARAM},
    System::LibraryLoader::GetModuleHandleW,
    UI::{
        Input::KeyboardAndMouse::{
            GetAsyncKeyState, INPUT, INPUT_0, INPUT_KEYBOARD, KEYBD_EVENT_FLAGS, KEYBDINPUT,
            KEYEVENTF_KEYUP, SendInput, VIRTUAL_KEY, VK_CAPITAL, VK_CONTROL, VK_ESCAPE,
            VK_LCONTROL, VK_LMENU, VK_LSHIFT, VK_LWIN, VK_MENU, VK_NUMLOCK, VK_RCONTROL, VK_RMENU,
            VK_RSHIFT, VK_RWIN, VK_SCROLL, VK_SHIFT, VK_SPACE, VK_V,
        },
        WindowsAndMessaging::{
            CallNextHookEx, GetMessageW, HC_ACTION, KBDLLHOOKSTRUCT, MSG, SetTimer,
            SetWindowsHookExW, WH_KEYBOARD_LL, WM_KEYDOWN, WM_SYSKEYDOWN, WM_TIMER,
        },
    },
};

/// Marks the keys this app presses itself.
const OURS: usize = 0x4d45_5243;
/// AltGr arrives as Ctrl and Alt. Its Ctrl has this scan code, and nobody pressed it.
const ALT_GR_CTRL: u32 = 0x21d;

struct Shared {
    chord: Mutex<Chord>,
    catch_escape: AtomicBool,
}

struct Hook {
    shared: Arc<Shared>,
    events: Sender<Event>,
    /// Keys kept from the app in front, whose release has to be kept from it as well.
    swallowed: Vec<u32>,
}

thread_local! {
    static HOOK: RefCell<Option<Hook>> = const { RefCell::new(None) };
}

pub struct Keys(Arc<Shared>);

impl Keys {
    pub fn listen(events: Sender<Event>, shortcut: Shortcut) -> Result<Self, String> {
        let shared = Arc::new(Shared {
            chord: Mutex::new(Chord::new(shortcut)),
            catch_escape: AtomicBool::new(false),
        });
        let hook = Hook { shared: Arc::clone(&shared), events, swallowed: Vec::new() };
        let (ready, started) = channel();
        thread::Builder::new()
            .name("shortcut".into())
            .spawn(move || run(hook, &ready))
            .map_err(|e| e.to_string())?;
        started.recv().map_err(|e| e.to_string())??;
        Ok(Self(shared))
    }

    pub fn set_shortcut(&self, shortcut: Shortcut) {
        *self.0.chord.lock().unwrap() = Chord::new(shortcut);
    }

    pub fn catch_escape(&self, on: bool) {
        self.0.catch_escape.store(on, Ordering::Relaxed);
    }
}

fn run(hook: Hook, ready: &Sender<Result<(), String>>) {
    HOOK.set(Some(hook));
    // SAFETY: the hook runs on this thread, inside the message loop below.
    unsafe {
        let installed = GetModuleHandleW(None).and_then(|module| {
            SetWindowsHookExW(WH_KEYBOARD_LL, Some(heard), Some(module.into()), 0)
        });
        let result = installed.map(|_| ()).map_err(|e| format!("No shortcut: {}", e.message()));
        let failed = result.is_err();
        _ = ready.send(result);
        if failed {
            return;
        }
        SetTimer(None, 0, 500, None);
        let mut message = MSG::default();
        while GetMessageW(&mut message, None, 0, 0).as_bool() {
            if message.message == WM_TIMER {
                HOOK.with_borrow(|hook| hook.as_ref().map(Hook::check));
            }
        }
    }
}

extern "system" fn heard(code: i32, message: WPARAM, data: LPARAM) -> LRESULT {
    if code == HC_ACTION as i32 {
        // SAFETY: Windows passes this structure whenever the code is HC_ACTION.
        let key = unsafe { &*(data.0 as *const KBDLLHOOKSTRUCT) };
        let down = matches!(message.0 as u32, WM_KEYDOWN | WM_SYSKEYDOWN);
        let ours = key.dwExtraInfo == OURS || key.scanCode == ALT_GR_CTRL;
        let swallow = !ours
            && HOOK.with_borrow_mut(|hook| {
                hook.as_mut().is_some_and(|hook| hook.key(key.vkCode, down))
            });
        if swallow {
            return LRESULT(1);
        }
    }
    // SAFETY: passes on exactly what came in.
    unsafe { CallNextHookEx(None, code, message, data) }
}

impl Hook {
    /// True to keep the key from the app in front. Must be quick: every key waits for it.
    fn key(&mut self, code: u32, down: bool) -> bool {
        let event = self.shared.chord.lock().unwrap().key(name(code), down);
        let ours = match event {
            Some(Event::Space) => true,
            Some(Event::Escape) => self.shared.catch_escape.load(Ordering::Relaxed),
            _ => false,
        };
        if let Some(event) = event {
            _ = self.events.send(event);
        }
        if ours && !self.swallowed.contains(&code) {
            self.swallowed.push(code);
        }
        let swallow = self.swallowed.contains(&code);
        if !down {
            self.swallowed.retain(|&c| c != code);
        }
        swallow
    }

    /// The lock screen takes the keyboard away with keys still down, and their release is
    /// never heard here.
    fn check(&self) {
        if !any_down(&[VK_CONTROL, VK_MENU])
            && let Some(event) = self.shared.chord.lock().unwrap().reset()
        {
            _ = self.events.send(event);
        }
    }
}

fn name(code: u32) -> Key {
    match VIRTUAL_KEY(code as u16) {
        VK_LCONTROL => Key::Ctrl,
        VK_RCONTROL => Key::RightCtrl,
        VK_LMENU | VK_RMENU => Key::Alt,
        VK_SPACE => Key::Space,
        VK_ESCAPE => Key::Escape,
        VK_LSHIFT | VK_RSHIFT | VK_LWIN | VK_RWIN | VK_CAPITAL | VK_NUMLOCK | VK_SCROLL => {
            Key::Quiet
        }
        _ => Key::Other,
    }
}

fn any_down(keys: &[VIRTUAL_KEY]) -> bool {
    // SAFETY: reads the state of a key. The sign bit means it is down now.
    keys.iter().any(|key| unsafe { GetAsyncKeyState(i32::from(key.0)) } < 0)
}

/// False if cancelled first. The shortcut's own keys would turn a paste into something else.
pub fn wait_until_up(cancelled: &dyn Fn() -> bool) -> bool {
    while !cancelled() {
        if !any_down(&[VK_CONTROL, VK_MENU, VK_SHIFT, VK_LWIN, VK_RWIN]) {
            return true;
        }
        thread::sleep(Duration::from_millis(8));
    }
    false
}

pub fn press_paste() -> Result<(), String> {
    let key = |key: VIRTUAL_KEY, flags: KEYBD_EVENT_FLAGS| INPUT {
        r#type: INPUT_KEYBOARD,
        Anonymous: INPUT_0 {
            ki: KEYBDINPUT { wVk: key, wScan: 0, dwFlags: flags, time: 0, dwExtraInfo: OURS },
        },
    };
    let down = KEYBD_EVENT_FLAGS::default();
    let keys = [
        key(VK_CONTROL, down),
        key(VK_V, down),
        key(VK_V, KEYEVENTF_KEYUP),
        key(VK_CONTROL, KEYEVENTF_KEYUP),
    ];
    // SAFETY: the size is that of the structures passed.
    let sent = unsafe { SendInput(&keys, size_of::<INPUT>() as i32) };
    if sent as usize == keys.len() {
        Ok(())
    } else {
        Err("Windows didn't accept the paste.".into())
    }
}
