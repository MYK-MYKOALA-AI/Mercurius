mod clipboard;
mod keys;

use super::{Connection, Desktop, Text};
use crate::{
    chord::Shortcut,
    policy::{Delivery, Event},
};
use clipboard::Clipboard;
use keys::Keys;
use std::sync::{Arc, mpsc::Sender};

pub fn connect(events: Sender<Event>, shortcut: Shortcut) -> Result<Connection, String> {
    let desktop = Windows { keys: Keys::listen(events, shortcut)?, clipboard: Clipboard::own()? };
    Ok(Connection { desktop: Arc::new(desktop), limits: None })
}

struct Windows {
    keys: Keys,
    clipboard: Clipboard,
}

fn foreground() -> Option<usize> {
    // SAFETY: reads the foreground handle without dereferencing it.
    let window = unsafe { windows::Win32::UI::WindowsAndMessaging::GetForegroundWindow() };
    (!window.0.is_null()).then_some(window.0 as usize)
}

impl Desktop for Windows {
    fn focus(&self) -> Option<usize> {
        foreground()
    }
    fn set_shortcut(&self, shortcut: Shortcut) {
        self.keys.set_shortcut(shortcut);
    }
    fn catch_escape(&self, on: bool) {
        self.keys.catch_escape(on);
    }
    fn deliver(&self, text: &Text, cancelled: &dyn Fn() -> bool) -> Result<Delivery, String> {
        if !keys::wait_until_up(cancelled) {
            return Ok(Delivery::Copied("Cancelled.".into()));
        }
        self.clipboard.paste(&text.text, text.restore_clipboard, text.guard.clone())
    }
    fn copy(&self, text: &str) -> Result<(), String> {
        self.clipboard.copy(text)
    }
}
