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
    fn focus(&self) -> Option<usize> {
        None
    }
    fn stopped(&self) {}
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
    pub guard: PasteGuard,
}

pub struct Connection {
    pub desktop: Arc<dyn Desktop>,
    /// What does not work on this desktop, in words for the user.
    pub limits: Option<String>,
}

pub type Connect = fn(Sender<Event>, Shortcut) -> Result<Connection, String>;

/// Wait for a clipboard command, servicing native events on the owner thread.
fn next_command<T>(
    commands: &std::sync::mpsc::Receiver<T>,
    mut wait: impl FnMut() -> Option<()>,
) -> Option<T> {
    loop {
        // A previous paste may have consumed the wake while restoring the clipboard.
        match commands.try_recv() {
            Ok(command) => return Some(command),
            Err(std::sync::mpsc::TryRecvError::Empty) => wait()?,
            Err(std::sync::mpsc::TryRecvError::Disconnected) => return None,
        }
    }
}

#[test]
fn copy_queued_during_restore_needs_no_second_wake() {
    let (send, commands) = std::sync::mpsc::channel();
    send.send("paste").unwrap();
    assert_eq!(next_command(&commands, || Some(())), Some("paste"));
    // The native pump has already dispatched the wake during the settling period.
    send.send("copy").unwrap();
    assert_eq!(next_command(&commands, || None), Some("copy"));
}

/// Last check on the clipboard thread, after preparing the text.
#[derive(Clone)]
pub struct PasteGuard {
    pub window: Option<usize>,
    pub cancelled: Arc<dyn Fn() -> bool + Send + Sync>,
}

impl PasteGuard {
    pub fn press(
        &self,
        current: Option<usize>,
        press: impl FnOnce() -> Result<(), String>,
    ) -> Result<(), String> {
        if self.window.is_none() || current != self.window {
            return Err("The original window no longer has focus.".into());
        }
        if (self.cancelled)() {
            return Err("Paste cancelled.".into());
        }
        press()
    }
}

#[test]
fn changed_or_unknown_window_blocks_paste() {
    let mut guard = PasteGuard { window: Some(42), cancelled: Arc::new(|| false) };
    assert_eq!(guard.press(Some(42), || Ok(())), Ok(()));
    assert!(guard.press(Some(43), || panic!("typed in another window")).is_err());
    assert!(guard.press(None, || panic!("typed without focus")).is_err());
    guard.window = None;
    assert!(guard.press(None, || panic!("typed into an unknown window")).is_err());
}

#[test]
fn escape_after_clipboard_setup_blocks_paste() {
    use std::sync::atomic::{AtomicBool, Ordering};

    let escape = Arc::new(AtomicBool::new(false));
    let flag = Arc::clone(&escape);
    let guard =
        PasteGuard { window: Some(42), cancelled: Arc::new(move || flag.load(Ordering::SeqCst)) };
    escape.store(true, Ordering::SeqCst);
    assert!(guard.press(Some(42), || panic!("typed after Escape")).is_err());
}
