//! The keyboard on X11: hears the shortcut whatever window is in front, and presses the
//! paste keys.

use crate::{
    chord::{Chord, Key, Shortcut},
    policy::Event,
};
use std::{
    sync::{Arc, Mutex, mpsc::Sender},
    thread,
    time::Duration,
};
use x11rb::{
    CURRENT_TIME, NONE,
    connection::Connection as _,
    errors::ReplyError,
    protocol::{
        Event as XEvent,
        xinput::{self, ConnectionExt as _, KeyEventFlags, XIEventMask},
        xproto::{self, AtomEnum, ConnectionExt as _, GrabMode, ModMask, Window},
        xtest::ConnectionExt as _,
    },
    rust_connection::RustConnection,
    wrapper::ConnectionExt as _,
};

const CONTROL_L: u32 = 0xffe3;
const CONTROL_R: u32 = 0xffe4;
const ALT_L: u32 = 0xffe9;
const ALT_R: u32 = 0xffea;
const SHIFT_L: u32 = 0xffe1;
const ESCAPE: u32 = 0xff1b;
const SPACE: u32 = 0x20;
const INSERT: u32 = 0xff63;
const SMALL_V: u32 = 0x76;

/// Terminals use Ctrl+V for something else, so they get Shift+Insert.
const TERMINALS: [&str; 17] = [
    "alacritty",
    "deepin-terminal",
    "foot",
    "ghostty",
    "gnome-terminal",
    "guake",
    "kgx",
    "kitty",
    "konsole",
    "ptyxis",
    "st",
    "terminator",
    "tilix",
    "urxvt",
    "wezterm",
    "xfce4-terminal",
    "xterm",
];

/// The window that will get the text.
#[derive(Clone, Copy)]
pub struct Target {
    pub window: usize,
    pub client: Option<u32>,
    pub paste: PasteKeys,
}

#[derive(Clone, Copy)]
pub struct PasteKeys {
    pub primary: bool,
    codes: Option<(u8, u8)>,
}

/// The keys as they are laid out now: `keysyms[keycode - first]`.
struct Layout {
    first: u8,
    keysyms: Vec<Vec<u32>>,
}

impl Layout {
    fn read(conn: &RustConnection) -> Result<Self, ReplyError> {
        let setup = conn.setup();
        let (first, count) = (setup.min_keycode, setup.max_keycode - setup.min_keycode + 1);
        let map = conn.get_keyboard_mapping(first, count)?.reply()?;
        let per_key = usize::from(map.keysyms_per_keycode).max(1);
        let keysyms = map.keysyms.chunks(per_key).map(<[u32]>::to_vec).collect();
        Ok(Self { first, keysyms })
    }
    fn code(&self, keysym: u32) -> Option<u8> {
        let at = self.keysyms.iter().position(|k| k.first() == Some(&keysym))?;
        Some(self.first + at as u8)
    }
    fn paste(&self, terminal: bool) -> PasteKeys {
        let letter = self.code(SMALL_V).filter(|_| !terminal);
        let codes = match letter {
            Some(v) => self.code(CONTROL_L).map(|control| (control, v)),
            None => self.code(SHIFT_L).zip(self.code(INSERT)),
        };
        PasteKeys { primary: letter.is_none(), codes }
    }

    fn key(&self, code: u32) -> Key {
        let at = (code as usize).checked_sub(self.first.into());
        let keysym = at.and_then(|at| self.keysyms.get(at)?.first());
        match keysym.copied().unwrap_or_default() {
            CONTROL_L => Key::Ctrl,
            CONTROL_R => Key::RightCtrl,
            ALT_L | ALT_R => Key::Alt,
            SPACE => Key::Space,
            ESCAPE => Key::Escape,
            // Shift, locks, Super, Hyper and the keys that switch layouts.
            0 | 0xffe1..=0xffee | 0xfe00..=0xfeff | 0xff7e | 0xff7f => Key::Quiet,
            _ => Key::Other,
        }
    }
}

struct Shared {
    conn: RustConnection,
    root: Window,
    layout: Mutex<Layout>,
    chord: Mutex<Chord>,
    echoes: Mutex<Echoes>,
    xtest: Option<u16>,
    events: Sender<Event>,
}

#[derive(Clone)]
pub struct Keys(Arc<Shared>);

fn x11(error: impl std::fmt::Display) -> String {
    format!("The desktop refused: {error}")
}

impl Keys {
    pub fn listen(events: Sender<Event>, shortcut: Shortcut) -> Result<Self, String> {
        let (conn, screen) =
            x11rb::connect(None).map_err(|e| format!("No desktop to connect to: {e}"))?;
        let root = conn.setup().roots[screen].root;
        // From 2.1 on these events arrive even while another program has grabbed the keys.
        let version = conn.xinput_xi_query_version(2, 2).map_err(x11)?.reply().map_err(x11)?;
        if (version.major_version, version.minor_version) < (2, 1) {
            return Err("This X server is too old to hear a shortcut.".into());
        }
        let mask = XIEventMask::RAW_KEY_PRESS | XIEventMask::RAW_KEY_RELEASE;
        let masters =
            xinput::EventMask { deviceid: xinput::Device::ALL_MASTER.into(), mask: vec![mask] };
        conn.xinput_xi_select_events(root, &[masters]).map_err(x11)?.check().map_err(x11)?;
        let layout = Mutex::new(Layout::read(&conn).map_err(x11)?);
        let chord = Mutex::new(Chord::new(shortcut));
        let devices = conn.xinput_xi_query_device(xinput::Device::ALL).map_err(x11)?;
        let xtest = devices
            .reply()
            .map_err(x11)?
            .infos
            .into_iter()
            .find(|d| d.name == b"Virtual core XTEST keyboard")
            .map(|d| d.deviceid);
        let echoes = Mutex::default();
        let shared = Arc::new(Shared { conn, root, layout, chord, echoes, xtest, events });
        let timer = Arc::downgrade(&shared);
        thread::Builder::new()
            .name("shortcut-check".into())
            .spawn(move || {
                loop {
                    thread::sleep(Duration::from_millis(500));
                    let Some(shared) = timer.upgrade() else { return };
                    shared.check();
                }
            })
            .map_err(|e| e.to_string())?;
        let listener = Arc::clone(&shared);
        thread::Builder::new()
            .name("shortcut".into())
            .spawn(move || {
                // Ends only when the desktop session does.
                while let Ok((event, sequence)) = listener.conn.wait_for_event_with_sequence() {
                    listener.hear(event, sequence);
                }
            })
            .map_err(|e| e.to_string())?;
        Ok(Self(shared))
    }

    pub fn set_shortcut(&self, shortcut: Shortcut) {
        let mut chord = self.0.chord.lock().unwrap();
        self.0.report(chord.reset());
        *chord = Chord::new(shortcut);
    }

    pub fn catch_escape(&self, on: bool) {
        self.0.grab(ESCAPE, on, 0);
    }

    /// False if cancelled first. The shortcut's own keys would turn a paste into something else.
    pub fn wait_until_up(&self, cancelled: &dyn Fn() -> bool) -> Result<bool, String> {
        let conn = &self.0.conn;
        let modifiers = conn.get_modifier_mapping().map_err(x11)?.reply().map_err(x11)?.keycodes;
        // Eight rows: Shift, Lock, Control, then Mod1 to Mod5. A lock may stay on.
        let row = (modifiers.len() / 8).max(1);
        let codes: Vec<u8> = modifiers
            .chunks(row)
            .enumerate()
            .filter(|(i, _)| *i != 1)
            .flat_map(|(_, codes)| codes.iter().copied())
            .filter(|&code| code != 0)
            .collect();
        loop {
            if cancelled() {
                return Ok(false);
            }
            let down = conn.query_keymap().map_err(x11)?.reply().map_err(x11)?.keys;
            if !codes.iter().any(|&c| down[usize::from(c / 8)] & (1 << (c % 8)) != 0) {
                return Ok(true);
            }
            thread::sleep(Duration::from_millis(8));
        }
    }

    pub fn focus(&self) -> Option<usize> {
        let focus = self.0.conn.get_input_focus().ok()?.reply().ok()?.focus;
        (focus > 1 && focus != self.0.root).then_some(focus as usize)
    }

    pub fn target(&self) -> Option<Target> {
        let window = self.focus()?;
        let client = Some(window as u32 & !self.0.conn.setup().resource_id_mask);
        let class = self.active_class().unwrap_or_default();
        let terminal = class.iter().any(|name| TERMINALS.contains(&name.as_str()));
        let paste = self.0.layout.lock().unwrap().paste(terminal);
        Some(Target { window, client, paste })
    }

    fn active_class(&self) -> Option<Vec<String>> {
        let conn = &self.0.conn;
        let name = b"_NET_ACTIVE_WINDOW";
        let active = conn.intern_atom(true, name).ok()?.reply().ok()?.atom;
        let window = conn.get_property(false, self.0.root, active, AtomEnum::WINDOW, 0, 1).ok()?;
        let window = window.reply().ok()?.value32()?.next().filter(|&w| w != NONE)?;
        let class = AtomEnum::WM_CLASS;
        let class = conn.get_property(false, window, class, AtomEnum::STRING, 0, 64).ok()?;
        let class = String::from_utf8_lossy(&class.reply().ok()?.value).to_lowercase();
        Some(class.split('\0').map(|name| name.trim_end_matches("-server").to_string()).collect())
    }

    pub fn paste(&self, target: Target) -> Result<(), String> {
        let layout = self.0.layout.lock().unwrap();
        let keys = layout.paste(target.paste.primary);
        if keys.primary != target.paste.primary || keys.codes != target.paste.codes {
            return Err("The keyboard layout changed.".into());
        }
        let (modifier, key) = keys.codes.ok_or("This keyboard layout has no paste keys.")?;
        let conn = &self.0.conn;
        if self.0.xtest.is_none() {
            return Err("The desktop cannot identify paste keystrokes.".into());
        }
        let mut echoes = self.0.echoes.lock().unwrap();
        for (kind, code) in [
            (xproto::KEY_PRESS_EVENT, modifier),
            (xproto::KEY_PRESS_EVENT, key),
            (xproto::KEY_RELEASE_EVENT, key),
            (xproto::KEY_RELEASE_EVENT, modifier),
        ] {
            let sent = conn.xtest_fake_input(kind, code, CURRENT_TIME, NONE, 0, 0, 0);
            let sequence = sent.map_err(x11)?.sequence_number();
            echoes.expect(sequence, code, kind == xproto::KEY_PRESS_EVENT);
        }
        conn.sync().map_err(x11)
    }
}

impl Shared {
    fn check(&self) {
        let mut chord = self.chord.lock().unwrap();
        if !chord.tracking() {
            return;
        }
        let Ok(request) = self.conn.query_keymap() else { return };
        let Ok(reply) = request.reply() else { return };
        let layout = self.layout.lock().unwrap();
        let event = chord.reconcile(|key| {
            (8..=255u32).any(|code| {
                reply.keys[code as usize / 8] & (1 << (code % 8)) != 0 && layout.key(code) == key
            })
        });
        drop(layout);
        self.report(event);
    }

    fn hear(&self, event: XEvent, sequence: u64) {
        let (source, code, down) = match event {
            XEvent::XinputRawKeyPress(e) if e.flags.contains(KeyEventFlags::KEY_REPEAT) => {
                return;
            }
            XEvent::XinputRawKeyPress(e) => (e.sourceid, e.detail, true),
            XEvent::XinputRawKeyRelease(e) => (e.sourceid, e.detail, false),
            XEvent::MappingNotify(_) => {
                if let Ok(layout) = Layout::read(&self.conn) {
                    // Release the old Space keycode before replacing the layout.
                    let mut chord = self.chord.lock().unwrap();
                    self.report(chord.reset());
                    *self.layout.lock().unwrap() = layout;
                }
                return;
            }
            _ => return,
        };
        let synthetic = Some(source) == self.xtest;
        if self.echoes.lock().unwrap().consume(synthetic, sequence, code, down) {
            return;
        }
        let mut chord = self.chord.lock().unwrap();
        let key = self.layout.lock().unwrap().key(code);
        self.report(chord.key(key, down));
    }

    fn report(&self, event: Option<Event>) {
        // Space only belongs to the shortcut while the shortcut is held.
        if let Some(Event::Held(held)) = event {
            self.grab(SPACE, held, ModMask::CONTROL.into());
        }
        if let Some(event) = event {
            _ = self.events.send(event);
        }
    }

    /// Takes a key away from the app in front while `with` is held, or gives it back. Desktops
    /// often own Alt+Space and Alt+Escape, and X11 refuses a grab for any modifier when another
    /// program has even one of them. So ask for each combination. Where another program has
    /// one, that program keeps it and the shortcut still works.
    fn grab(&self, keysym: u32, on: bool, with: u16) {
        let Some(code) = self.layout.lock().unwrap().code(keysym) else { return };
        if on {
            let mode = GrabMode::ASYNC;
            for held in combinations(with) {
                let sent = self.conn.grab_key(false, self.root, held, code, mode, mode);
                _ = sent.map(|request| request.ignore_error());
            }
        } else {
            let sent = self.conn.ungrab_key(code, self.root, ModMask::ANY);
            _ = sent.map(|request| request.ignore_error());
        }
        _ = self.conn.flush();
    }
}

/// Every mix of the eight modifiers that includes `with`. Caps Lock and Num Lock are among them.
fn combinations(with: u16) -> impl Iterator<Item = ModMask> {
    (0..=0xff).filter(move |held| held & with == with).map(ModMask::from)
}

#[test]
fn space_needs_ctrl_and_escape_needs_nothing() {
    let list = |with| combinations(with).map(u16::from).collect::<Vec<_>>();
    let (space, escape) = (list(ModMask::CONTROL.into()), list(0));
    let (ctrl, alt, lock) = (ModMask::CONTROL, ModMask::M1, ModMask::LOCK);
    assert_eq!((space.len(), escape.len()), (128, 256));
    assert!(space.contains(&ctrl.into()) && space.contains(&(ctrl | alt | lock).into()));
    assert!(!space.contains(&0) && !space.contains(&alt.into()));
    assert!(escape.contains(&0) && escape.contains(&lock.into()));
}

#[test]
fn shift_insert_needs_primary_even_outside_terminals() {
    let mut layout = Layout { first: 8, keysyms: vec![vec![SHIFT_L], vec![INSERT]] };
    let paste = layout.paste(false);
    assert_eq!(paste.codes, Some((8, 9)));
    assert!(paste.primary);
    layout.keysyms.extend([vec![CONTROL_L], vec![SMALL_V]]);
    assert_eq!(layout.paste(false).codes, Some((10, 11)));
    assert!(!layout.paste(false).primary);
    assert!(layout.paste(true).primary);
}

#[derive(Default)]
struct Echoes {
    pending: std::collections::VecDeque<(u64, u32, bool)>,
}

impl Echoes {
    fn expect(&mut self, sequence: u64, code: u8, down: bool) {
        if self.pending.len() == 16 {
            self.pending.pop_front();
        }
        self.pending.push_back((sequence, code.into(), down));
    }

    fn consume(&mut self, synthetic: bool, sequence: u64, code: u32, down: bool) -> bool {
        if !synthetic {
            return false;
        }
        let expected = (sequence, code, down);
        if let Some(index) = self.pending.iter().position(|entry| *entry == expected) {
            self.pending.remove(index);
            return true;
        }
        false
    }
}

#[test]
fn only_the_matching_paste_echo_is_ignored() {
    let mut echoes = Echoes::default();
    echoes.expect(42, 55, true);
    assert!(!echoes.consume(false, 42, 55, true));
    assert!(!echoes.consume(true, 41, 55, true));
    assert!(!echoes.consume(true, 42, 56, true));
    assert!(!echoes.consume(true, 42, 55, false));
    assert!(echoes.consume(true, 42, 55, true));
    assert!(!echoes.consume(true, 42, 55, true));
}

// Local integration branch only. This test needs a dedicated disposable X server.
#[cfg(test)]
#[path = "../../../tests/integration/x11_events.rs"]
mod x11_events;
