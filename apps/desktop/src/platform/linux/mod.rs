mod clipboard;
mod keys;
mod virtual_keys;
mod wayland;

use super::{Connection, Desktop, Text};
use crate::{
    chord::Shortcut,
    policy::{Delivery, Event},
};
use clipboard::Clipboard;
use keys::Keys;
use std::sync::{Arc, mpsc::Sender};

pub fn connect(events: Sender<Event>, shortcut: Shortcut) -> Result<Connection, String> {
    // XWayland also answers on DISPLAY, but it only hears keys meant for its own windows.
    if std::env::var_os("WAYLAND_DISPLAY").is_some() {
        return wayland::connect(events);
    }
    let desktop = X11 { keys: Keys::listen(events, shortcut)?, clipboard: Clipboard::own()? };
    Ok(Connection { desktop: Arc::new(desktop), limits: None })
}

struct X11 {
    keys: Keys,
    clipboard: Clipboard,
}

impl Desktop for X11 {
    fn focus(&self) -> Option<usize> {
        self.keys.focus()
    }
    fn set_shortcut(&self, shortcut: Shortcut) {
        self.keys.set_shortcut(shortcut);
    }
    fn catch_escape(&self, on: bool) {
        self.keys.catch_escape(on);
    }
    fn deliver(&self, text: &Text, cancelled: &dyn Fn() -> bool) -> Result<Delivery, String> {
        if !self.keys.wait_until_up(cancelled)? {
            return Ok(Delivery::Copied("Cancelled.".into()));
        }
        let original = |target: &keys::Target| Some(target.window) == text.guard.window;
        let Some(target) = self.keys.target().filter(original) else {
            self.copy(&text.text)?;
            return Ok(Delivery::Copied("The original window no longer has focus.".into()));
        };
        let keys = self.keys.clone();
        let guard = text.guard.clone();
        self.clipboard.paste(text, target.client, target.paste.primary, move || {
            guard.press(keys.focus(), || keys.paste(target))
        })
    }
    fn copy(&self, text: &str) -> Result<(), String> {
        self.clipboard.copy(text)
    }
}
