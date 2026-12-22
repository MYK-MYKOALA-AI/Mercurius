//! What differs between desktops: hearing the shortcut and putting text in another app.

use crate::{
    chord::Shortcut,
    policy::{Delivery, Event},
};
use std::sync::{Arc, mpsc::Sender};

#[cfg(target_os = "linux")]
mod linux;
#[cfg(target_os = "linux")]
pub use linux::connect;
#[cfg(windows)]
mod windows;
#[cfg(windows)]
pub use windows::connect;

pub trait Desktop: Send + Sync {
    fn set_shortcut(&self, shortcut: Shortcut);
    /// Keep Escape from the app in front while there is something to cancel.
    fn catch_escape(&self, on: bool);
    /// Puts the text where the cursor is. Waits for the shortcut keys to come up first,
    /// and gives up as soon as `cancelled` says so.
    fn deliver(&self, text: &Text, cancelled: &dyn Fn() -> bool) -> Result<Delivery, String>;
    /// Only the clipboard, when the user asks for it.
    fn copy(&self, text: &str) -> Result<(), String>;
}

pub struct Text {
    pub text: String,
    pub restore_clipboard: bool,
}

pub struct Connection {
    pub desktop: Arc<dyn Desktop>,
    /// What does not work on this desktop, in words for the user.
    pub limits: Option<String>,
}

pub type Connect = fn(Sender<Event>, Shortcut) -> Result<Connection, String>;
