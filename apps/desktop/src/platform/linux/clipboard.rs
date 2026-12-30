//! The X11 clipboard. This app answers for it itself, so it knows whether the app in front
//! really asked for the text, and only then puts the old contents back.

use crate::{platform::Text, policy::Delivery};
use std::{
    sync::{
        Arc, Mutex,
        mpsc::{Receiver, Sender, channel},
    },
    thread,
    time::{Duration, Instant},
};
use x11rb::{
    COPY_DEPTH_FROM_PARENT, CURRENT_TIME, NONE,
    connection::{Connection as _, RequestConnection as _},
    protocol::{
        Event,
        xproto::{
            Atom, AtomEnum, ClientMessageEvent, ConnectionExt as _, CreateWindowAux, EventMask,
            PropMode, Property, SELECTION_NOTIFY_EVENT, SelectionNotifyEvent,
            SelectionRequestEvent, Window, WindowClass,
        },
    },
    rust_connection::RustConnection,
    wrapper::ConnectionExt as _,
};

/// How long the app in front gets to ask for the text.
const PASTE: Duration = Duration::from_millis(1500);
/// Some apps ask twice. The old contents wait until they have gone quiet.
const SETTLE: Duration = Duration::from_millis(150);
/// How long the old owner gets to hand its contents over.
const HAND_OVER: Duration = Duration::from_millis(300);
const LARGEST_KEPT: usize = 32 * 1024 * 1024;

const KEEP: &str = "Clipboard left untouched. Use Copy last dictation to replace it.";

fn restore_after_read(restore: bool, client: Option<u32>) -> bool {
    // On the portal bridge a clipboard manager can read before the destination.
    restore && client.is_some()
}

#[test]
fn bridge_reads_cannot_confirm_a_paste() {
    assert!(!restore_after_read(true, None));
    assert!(restore_after_read(true, Some(42)));
}

fn can_restore(bytes: usize, request_size: usize) -> bool {
    bytes <= LARGEST_KEPT && bytes <= request_size.saturating_sub(64)
}

#[test]
fn never_take_an_x_selection_too_large_to_serve_again() {
    assert!(can_restore(960, 1024));
    assert!(!can_restore(961, 1024));
    assert!(!can_restore(LARGEST_KEPT + 1, usize::MAX));
}

fn preferred(offered: &[[u8; 4]], text: &[Atom], image: Atom) -> Option<Atom> {
    text.iter().copied().chain([image]).find(|kind| offered.contains(&kind.to_ne_bytes()))
}

#[test]
fn spreadsheet_offers_text_before_image() {
    let offered = [8u32.to_ne_bytes(), 7u32.to_ne_bytes()];
    assert_eq!(preferred(&offered, &[6, 7], 8), Some(7));
    assert_eq!(preferred(&offered, &[6], 8), Some(8));
    assert_eq!(preferred(&offered, &[6], 5), None);
}

x11rb::atom_manager! {
    Atoms: AtomsCookie {
        CLIPBOARD, TARGETS, UTF8_STRING, TEXT, INCR, MERCURIUS,
        PLAIN: b"text/plain;charset=utf-8",
        SIMPLE: b"text/plain",
        PNG: b"image/png",
        // Asks clipboard histories not to keep dictated text.
        SECRET: b"x-kde-passwordManagerHint",
    }
}

type PressKeys = Box<dyn FnOnce() -> Result<(), String> + Send>;
enum Command {
    Copy(String),
    Paste { text: String, restore: bool, client: Option<u32>, primary: bool, press: PressKeys },
}
type Reply = Result<Delivery, String>;

/// Something the clipboard can hold, as handed over by its last owner.
#[derive(Clone, PartialEq)]
struct Contents {
    kind: Atom,
    bytes: Vec<u8>,
    dictated: bool,
}

pub struct Clipboard {
    conn: Arc<RustConnection>,
    window: Window,
    wake: Atom,
    commands: Mutex<(Sender<Command>, Receiver<Reply>)>,
}

fn x11(error: impl std::fmt::Display) -> String {
    format!("The clipboard refused: {error}")
}

impl Clipboard {
    pub fn own() -> Result<Self, String> {
        let (conn, screen) =
            x11rb::connect(None).map_err(|e| format!("No desktop to connect to: {e}"))?;
        let conn = Arc::new(conn);
        let window = conn.generate_id().map_err(x11)?;
        let root = conn.setup().roots[screen].root;
        let changes = CreateWindowAux::new().event_mask(EventMask::PROPERTY_CHANGE);
        conn.create_window(
            COPY_DEPTH_FROM_PARENT,
            window,
            root,
            0,
            0,
            1,
            1,
            0,
            WindowClass::INPUT_OUTPUT,
            0,
            &changes,
        )
        .map_err(x11)?
        .check()
        .map_err(x11)?;
        let atoms = Atoms::new(&*conn).map_err(x11)?.reply().map_err(x11)?;

        let (sender, commands) = channel();
        let (replies, receiver) = channel();
        let owner = Owner { conn: Arc::clone(&conn), window, atoms, regular: None, primary: None };
        thread::Builder::new()
            .name("clipboard".into())
            .spawn(move || owner.run(&commands, &replies))
            .map_err(|e| e.to_string())?;
        let commands = Mutex::new((sender, receiver));
        Ok(Self { conn, window, wake: atoms.MERCURIUS, commands })
    }

    fn ask(&self, command: Command) -> Reply {
        let commands = self.commands.lock().unwrap();
        commands.0.send(command).map_err(|_| "The clipboard has stopped.")?;
        let wake = ClientMessageEvent::new(32, self.window, self.wake, [0; 5]);
        self.conn.send_event(false, self.window, EventMask::NO_EVENT, wake).map_err(x11)?;
        self.conn.flush().map_err(x11)?;
        commands.1.recv().map_err(|_| "The clipboard has stopped.")?
    }

    pub fn copy(&self, text: &str) -> Result<(), String> {
        self.ask(Command::Copy(text.into())).map(|_| ())
    }

    pub fn paste(
        &self,
        text: &Text,
        client: Option<u32>,
        primary: bool,
        press: impl FnOnce() -> Result<(), String> + Send + 'static,
    ) -> Reply {
        let press = Box::new(press);
        let (text, restore) = (text.text.clone(), text.restore_clipboard);
        self.ask(Command::Paste { text, restore, client, primary, press })
    }
}

struct Owner {
    conn: Arc<RustConnection>,
    window: Window,
    atoms: Atoms,
    regular: Option<Contents>,
    primary: Option<Contents>,
}

impl Owner {
    /// Answers other apps for as long as this one runs: what was put back is served from here.
    fn run(mut self, commands: &Receiver<Command>, replies: &Sender<Reply>) {
        while let Some(command) = super::super::next_command(commands, || {
            let event = self.conn.wait_for_event().ok()?;
            self.answer(&event);
            Some(())
        }) {
            let mut before = Vec::new();
            let mut mine: Box<dyn Fn(Window) -> bool> = Box::new(|_| true);
            let reply = match command {
                Command::Copy(text) => self.offer(text, false).map(|()| Delivery::Sent),
                Command::Paste { text, restore, client, primary, press } => {
                    let mask = self.conn.setup().resource_id_mask;
                    mine = Box::new(move |by| client.is_none_or(|client| by & !mask == client));
                    let restore = restore_after_read(restore, client);
                    let saved = if restore { self.save(primary, &mut before) } else { Ok(()) };
                    saved.and_then(|()| self.paste(text, primary, press, &mine))
                }
            };
            let pasted = reply == Ok(Delivery::Pasted);
            // The text is in place; tidying up can wait until nobody is waiting for it.
            if replies.send(reply).is_err() {
                return;
            }
            if pasted && self.put_back(before, &mine).is_err() {
                return;
            }
        }
    }

    /// Shift+Insert may read either selection, even outside terminals.
    fn offer(&mut self, text: String, primary: bool) -> Result<(), String> {
        if !can_restore(text.len(), self.conn.maximum_request_bytes()) {
            return Err(KEEP.into());
        }
        let text = self.dictated(text);
        if primary {
            self.set(AtomEnum::PRIMARY.into(), Some(text.clone()))?;
        }
        self.set(self.atoms.CLIPBOARD, Some(text))
    }

    fn dictated(&self, text: String) -> Contents {
        Contents { kind: self.atoms.UTF8_STRING, bytes: text.into_bytes(), dictated: true }
    }

    /// `mine` recognises the windows of the app in front.
    fn paste(
        &mut self,
        text: String,
        primary: bool,
        press: PressKeys,
        mine: &dyn Fn(Window) -> bool,
    ) -> Reply {
        self.offer(text, primary)?;
        // Clipboard histories ask at once; that is not the paste.
        self.pump(Duration::from_millis(10), |_| false)?;
        if let Err(why) = press() {
            return Ok(Delivery::Copied(why));
        }
        Ok(if self.pump(PASTE, mine)? {
            Delivery::Pasted
        } else {
            // Left on the clipboard: the words are not lost.
            Delivery::Copied("The app in front didn't take the paste.".into())
        })
    }

    fn save(
        &mut self,
        primary: bool,
        before: &mut Vec<(Atom, Window, Option<Contents>)>,
    ) -> Result<(), String> {
        let mut selections = vec![self.atoms.CLIPBOARD];
        if primary {
            selections.push(AtomEnum::PRIMARY.into());
        }
        for selection in selections {
            let owner = self.owner(selection)?;
            let contents = self.current(selection, owner)?;
            before.push((selection, owner, contents));
        }
        for (selection, owner, _) in before {
            if self.owner(*selection)? != *owner {
                return Err(KEEP.into());
            }
        }
        Ok(())
    }

    fn put_back(
        &mut self,
        before: Vec<(Atom, Window, Option<Contents>)>,
        mine: &dyn Fn(Window) -> bool,
    ) -> Result<(), String> {
        while self.pump(SETTLE, mine)? {}
        // Someone may have copied something else meanwhile.
        for (selection, _, saved) in before {
            if self.owner(selection)? != self.window {
                continue;
            }
            if let Some(contents) = saved {
                self.set(selection, Some(contents))?;
            } else {
                *self.slot(selection) = None;
                self.conn.set_selection_owner(NONE, selection, CURRENT_TIME).map_err(x11)?;
                self.conn.sync().map_err(x11)?;
            }
        }
        Ok(())
    }

    fn slot(&mut self, selection: Atom) -> &mut Option<Contents> {
        if selection == self.atoms.CLIPBOARD { &mut self.regular } else { &mut self.primary }
    }

    fn set(&mut self, selection: Atom, contents: Option<Contents>) -> Result<(), String> {
        *self.slot(selection) = contents;
        self.conn.set_selection_owner(self.window, selection, CURRENT_TIME).map_err(x11)?;
        self.conn.sync().map_err(x11)
    }

    /// Answers other apps until `done` recognises one of them, or time runs out.
    fn pump(&mut self, time: Duration, done: impl Fn(Window) -> bool) -> Result<bool, String> {
        let end = Instant::now() + time;
        while Instant::now() < end {
            match self.conn.poll_for_event().map_err(x11)? {
                Some(event) => {
                    if self.answer(&event).is_some_and(&done) {
                        return Ok(true);
                    }
                }
                None => thread::sleep(Duration::from_millis(1)),
            }
        }
        Ok(false)
    }

    /// The window that was handed the contents, if that is what the event was about.
    fn answer(&mut self, event: &Event) -> Option<Window> {
        match event {
            Event::SelectionClear(lost) => *self.slot(lost.selection) = None,
            Event::SelectionRequest(request) => {
                let property = self.hand_over(request).unwrap_or(None);
                let notify = SelectionNotifyEvent {
                    response_type: SELECTION_NOTIFY_EVENT,
                    sequence: 0,
                    time: request.time,
                    requestor: request.requestor,
                    selection: request.selection,
                    target: request.target,
                    property: property.unwrap_or(NONE),
                };
                let to = request.requestor;
                _ = self.conn.send_event(false, to, EventMask::NO_EVENT, notify);
                _ = self.conn.flush();
                let read = property.is_some()
                    && request.target != self.atoms.TARGETS
                    && request.target != self.atoms.SECRET;
                return read.then_some(to);
            }
            _ => {}
        }
        None
    }

    fn hand_over(&mut self, request: &SelectionRequestEvent) -> Result<Option<Atom>, String> {
        let atoms = self.atoms;
        let Some(contents) = self.slot(request.selection).clone() else { return Ok(None) };
        // Very old apps leave the property out and mean the target.
        let property = if request.property == NONE { request.target } else { request.property };
        let text = [atoms.UTF8_STRING, atoms.PLAIN, atoms.TEXT];
        let is_text = contents.kind == atoms.UTF8_STRING;
        let to = request.requestor;
        let sent = if request.target == atoms.TARGETS {
            let mut kinds = vec![atoms.TARGETS];
            if is_text {
                kinds.extend(text)
            } else {
                kinds.push(contents.kind)
            }
            if contents.dictated {
                kinds.push(atoms.SECRET);
            }
            self.conn.change_property32(PropMode::REPLACE, to, property, AtomEnum::ATOM, &kinds)
        } else if request.target == atoms.SECRET && contents.dictated {
            let kind = atoms.SECRET;
            self.conn.change_property8(PropMode::REPLACE, to, property, kind, b"secret")
        } else if request.target == contents.kind || (is_text && text.contains(&request.target)) {
            if !can_restore(contents.bytes.len(), self.conn.maximum_request_bytes()) {
                return Ok(None);
            }
            let kind = if request.target == atoms.TEXT { contents.kind } else { request.target };
            self.conn.change_property8(PropMode::REPLACE, to, property, kind, &contents.bytes)
        } else {
            return Ok(None);
        };
        // The other app may have closed in the meantime.
        Ok(sent.map_err(x11)?.check().is_ok().then_some(property))
    }

    fn owner(&self, selection: Atom) -> Result<Window, String> {
        Ok(self.conn.get_selection_owner(selection).map_err(x11)?.reply().map_err(x11)?.owner)
    }

    fn current(&mut self, selection: Atom, owner: Window) -> Result<Option<Contents>, String> {
        if owner == self.window {
            // Dictated text that was left there on purpose stays worth keeping.
            return Ok(self.slot(selection).clone());
        }
        if owner == NONE {
            return Ok(None);
        }
        let kinds = self.convert(selection, self.atoms.TARGETS)?.ok_or(KEEP)?;
        let a = self.atoms;
        let text = [a.UTF8_STRING, a.PLAIN, a.SIMPLE, AtomEnum::STRING.into(), a.TEXT];
        let kind = preferred(kinds.as_chunks::<4>().0, &text, a.PNG).ok_or(KEEP)?;
        let bytes = self.convert(selection, kind)?.ok_or(KEEP)?;
        Ok(Some(Contents { kind, bytes, dictated: false }))
    }

    fn convert(&mut self, selection: Atom, target: Atom) -> Result<Option<Vec<u8>>, String> {
        let (window, property) = (self.window, self.atoms.MERCURIUS);
        self.conn.delete_property(window, property).map_err(x11)?;
        self.conn
            .convert_selection(window, selection, target, property, CURRENT_TIME)
            .map_err(x11)?;
        self.conn.flush().map_err(x11)?;
        let told = self.wait(|e| {
            matches!(e, Event::SelectionNotify(e) if e.target == target && e.selection == selection)
        })?;
        if !matches!(told, Some(Event::SelectionNotify(e)) if e.property != NONE) {
            return Ok(None);
        }
        let (kind, first) = self.take_property()?;
        if kind != self.atoms.INCR {
            return Ok(Some(first));
        }
        // Too big for one go: it comes in pieces, and an empty one is the end.
        let mut whole = Vec::new();
        loop {
            let arrived = self.wait(|e| {
                matches!(e, Event::PropertyNotify(e)
                if e.atom == property && e.state == Property::NEW_VALUE)
            })?;
            let piece = if arrived.is_some() { self.take_property()?.1 } else { return Ok(None) };
            if piece.is_empty() {
                return Ok(Some(whole));
            }
            let size = whole.len() + piece.len();
            if !can_restore(size, self.conn.maximum_request_bytes()) {
                return Err(KEEP.into());
            }
            whole.extend(piece);
        }
    }

    fn take_property(&self) -> Result<(Atom, Vec<u8>), String> {
        let (window, property) = (self.window, self.atoms.MERCURIUS);
        let value = self
            .conn
            .get_property(true, window, property, AtomEnum::ANY, 0, (LARGEST_KEPT / 4) as u32)
            .map_err(x11)?
            .reply()
            .map_err(x11)?;
        let fits = can_restore(value.value.len(), self.conn.maximum_request_bytes());
        if value.bytes_after != 0 || !fits {
            return Err(KEEP.into());
        }
        Ok((value.type_, value.value))
    }

    fn wait(&mut self, wanted: impl Fn(&Event) -> bool) -> Result<Option<Event>, String> {
        let end = Instant::now() + HAND_OVER;
        while Instant::now() < end {
            match self.conn.poll_for_event().map_err(x11)? {
                Some(event) if wanted(&event) => return Ok(Some(event)),
                Some(event) => _ = self.answer(&event),
                None => thread::sleep(Duration::from_millis(1)),
            }
        }
        Ok(None)
    }
}
