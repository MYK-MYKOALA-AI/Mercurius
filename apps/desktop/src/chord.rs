//! Turns raw key presses into shortcut events. Each platform's listener reports the keys
//! it sees; what they mean is decided here.

use crate::policy::Event;
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Key {
    Ctrl,
    RightCtrl,
    Alt,
    Space,
    Escape,
    /// Shift, Super and the locks: part of no shortcut here, and no sign of another one.
    Quiet,
    Other,
}

/// The keys to hold. Neither Linux nor Windows can see a laptop's Fn key.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Shortcut {
    #[default]
    CtrlAlt,
    RightCtrl,
}

impl Shortcut {
    pub const ALL: [Self; 2] = [Self::CtrlAlt, Self::RightCtrl];
    pub fn label(self) -> &'static str {
        match self {
            Self::CtrlAlt => "Ctrl + Alt",
            Self::RightCtrl => "Right Ctrl",
        }
    }
}

#[derive(Default)]
pub struct Chord {
    pub shortcut: Shortcut,
    ctrl: bool,
    right_ctrl: bool,
    alt: bool,
    held: bool,
}

impl Chord {
    pub fn new(shortcut: Shortcut) -> Self {
        Self { shortcut, ..Self::default() }
    }

    pub fn key(&mut self, key: Key, down: bool) -> Option<Event> {
        match key {
            Key::Ctrl => self.ctrl = down,
            Key::RightCtrl => self.right_ctrl = down,
            Key::Alt => self.alt = down,
            Key::Space if down && self.held => return Some(Event::Space),
            Key::Escape if down => return Some(Event::Escape),
            Key::Other if down && self.held => return Some(Event::OtherKey),
            _ => return None,
        }
        let ctrl = self.ctrl || self.right_ctrl;
        let held = match self.shortcut {
            Shortcut::CtrlAlt => ctrl && self.alt,
            Shortcut::RightCtrl => self.right_ctrl,
        };
        (std::mem::replace(&mut self.held, held) != held).then_some(Event::Held(held))
    }

    pub fn tracking(&self) -> bool {
        self.ctrl || self.right_ctrl || self.alt
    }

    /// Reconcile missed releases without treating a query as a new key press.
    pub fn reconcile(&mut self, down: impl Fn(Key) -> bool) -> Option<Event> {
        self.ctrl &= down(Key::Ctrl);
        self.right_ctrl &= down(Key::RightCtrl);
        self.alt &= down(Key::Alt);
        let held = match self.shortcut {
            Shortcut::CtrlAlt => (self.ctrl || self.right_ctrl) && self.alt,
            Shortcut::RightCtrl => self.right_ctrl,
        };
        if self.held && !held { self.reset() } else { None }
    }

    /// The listener lost track (a lock screen, another session): nothing is down any more.
    pub fn reset(&mut self) -> Option<Event> {
        let held = self.held;
        *self = Self::new(self.shortcut);
        held.then_some(Event::Held(false))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn both_keys_in_either_order_and_one_release() {
        let mut c = Chord::default();
        assert_eq!(c.key(Key::Alt, true), None);
        assert_eq!(c.key(Key::RightCtrl, true), Some(Event::Held(true)));
        assert_eq!(c.key(Key::RightCtrl, true), None);
        assert_eq!(c.key(Key::Quiet, true), None);
        assert_eq!(c.key(Key::Space, true), Some(Event::Space));
        assert_eq!(c.key(Key::Space, false), None);
        assert_eq!(c.key(Key::Alt, false), Some(Event::Held(false)));
        assert_eq!(c.key(Key::RightCtrl, false), None);
    }

    #[test]
    fn typing_without_the_shortcut_means_nothing() {
        let mut c = Chord::default();
        assert_eq!(c.key(Key::Other, true), None);
        assert_eq!(c.key(Key::Space, true), None);
        assert_eq!(c.key(Key::Escape, true), Some(Event::Escape));
        c.key(Key::Ctrl, true);
        c.key(Key::Alt, true);
        assert_eq!(c.key(Key::Other, true), Some(Event::OtherKey));
    }

    #[test]
    fn missed_release_gives_space_back_once() {
        let mut chord = Chord::default();
        chord.key(Key::Ctrl, true);
        assert_eq!(chord.key(Key::Alt, true), Some(Event::Held(true)));
        assert_eq!(chord.reconcile(|_| true), None);
        assert_eq!(chord.reconcile(|key| key == Key::Ctrl), Some(Event::Held(false)));
        assert_eq!(chord.reconcile(|_| false), None);
        assert_eq!(chord.key(Key::Space, true), None);
        assert_eq!(chord.key(Key::Alt, true), None);
    }

    #[test]
    fn right_ctrl_alone() {
        let mut c = Chord::new(Shortcut::RightCtrl);
        assert_eq!(c.key(Key::Ctrl, true), None);
        assert_eq!(c.key(Key::Alt, true), None);
        assert_eq!(c.key(Key::RightCtrl, true), Some(Event::Held(true)));
        assert_eq!(c.reset(), Some(Event::Held(false)));
        assert_eq!(c.reset(), None);
    }
}
