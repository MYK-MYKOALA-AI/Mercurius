//! Wayland keeps programs from hearing each other's keys, so the desktop has to pass the
//! shortcut on: through its shortcut settings (GNOME, KDE), or as a command bound in the
//! compositor's own settings (Sway and others).

use super::{clipboard::Clipboard, virtual_keys};
use crate::{
    chord::Shortcut,
    platform::{Connection, Desktop, Text},
    policy::{Delivery, Event},
};
use ashpd::desktop::{
    PersistMode, Session,
    global_shortcuts::{GlobalShortcuts, NewShortcut},
    remote_desktop::{DeviceType, KeyState, RemoteDesktop, SelectDevicesOptions},
};
use futures_util::StreamExt;
use std::{
    fs::{self, OpenOptions},
    io::{Read, Write},
    os::unix::fs::OpenOptionsExt,
    path::PathBuf,
    sync::{
        Arc, Mutex,
        atomic::{AtomicU8, Ordering},
        mpsc::{Receiver, Sender, channel},
    },
    thread::{self, JoinHandle},
    time::{Duration, Instant},
};
use wl_clipboard_rs::{
    copy::{self, ClipboardType, MimeType, Options, Source},
    paste,
};

/// Nothing says when the app in front has read the clipboard, so it gets this long.
const PASTE: Duration = Duration::from_millis(1200);
const SHIFT_L: i32 = 0xffe1;
const INSERT: i32 = 0xff63;

const HOLD: &str = "dictate";
const HANDS_FREE: &str = "hands-free";

pub fn connect(events: Sender<Event>) -> Result<Connection, String> {
    let (ready, heard) = channel();
    let held = Arc::new(ShortcutState::default());
    let keys = Arc::clone(&held);
    thread::Builder::new()
        .name("shortcut".into())
        .spawn(move || listen(&events, &ready, &keys))
        .map_err(|e| e.to_string())?;
    // Nothing to hear if the thread ended: this desktop has no such service.
    let limits = heard.recv().is_err().then(|| {
        "This desktop can't pass on the shortcut. Bind a key to \"mercurius toggle\" in its \
         settings."
            .into()
    });
    let (writer, typist) =
        match paste::get_mime_types(paste::ClipboardType::Regular, paste::Seat::Unspecified) {
            Err(paste::Error::MissingProtocol { .. }) => {
                // GNOME shares the clipboard with X11 apps instead.
                (Writer::X11(Clipboard::own()?), Typist::Portal(Portal::start()))
            }
            _ if virtual_keys::supported() => (Writer::Wayland, Typist::VirtualKeys),
            _ => (Writer::Wayland, Typist::Portal(Portal::start())),
        };
    Ok(Connection {
        desktop: Arc::new(Wayland { writer, typist, held, restoring: Mutex::default() }),
        limits,
    })
}

fn runtime() -> Result<tokio::runtime::Runtime, String> {
    tokio::runtime::Builder::new_current_thread().enable_all().build().map_err(|e| e.to_string())
}

#[derive(Default)]
struct ShortcutState {
    down: AtomicU8,
    released: Mutex<Option<Instant>>,
}

impl ShortcutState {
    fn release(&self, bit: u8) {
        *self.released.lock().unwrap() = Some(Instant::now());
        self.down.fetch_and(!bit, Ordering::Release);
    }
}

fn listen(events: &Sender<Event>, ready: &Sender<()>, held: &ShortcutState) {
    supervise(events, |bound| {
        runtime().and_then(|r| {
            let result = r.block_on(portal_shortcuts(events, ready, bound, held));
            held.release(u8::MAX);
            result.map_err(|e| e.to_string())
        })
    });
}

#[derive(Clone, Copy, PartialEq)]
enum State {
    Missing,
    Binding,
    Bound,
}

fn supervise(events: &Sender<Event>, mut session: impl FnMut(&mut State) -> Result<(), String>) {
    let mut reconnecting = false;
    loop {
        let mut state = State::Missing;
        let result = session(&mut state);
        match state {
            State::Missing if !reconnecting || result.is_ok() => return,
            State::Missing => {}
            State::Binding => {
                // Never reopen a permission prompt after the user declines it.
                let why = "Shortcut unavailable. Allow it in Settings or bind mercurius toggle.";
                _ = events.send(Event::ShortcutLost(why.into()));
                return;
            }
            State::Bound => {
                let why = result.err().unwrap_or_else(|| "The shortcut service stopped.".into());
                if events.send(Event::ShortcutLost(why)).is_err() {
                    return;
                }
            }
        }
        reconnecting = true;
        thread::sleep(Duration::from_secs(2));
    }
}

async fn portal_shortcuts(
    events: &Sender<Event>,
    ready: &Sender<()>,
    bound: &mut State,
    held: &ShortcutState,
) -> ashpd::Result<()> {
    let bus = ashpd::zbus::Connection::session().await?;
    let portal = GlobalShortcuts::with_connection(bus.clone()).await?;
    let service = ashpd::zbus::Proxy::new(
        &bus,
        "org.freedesktop.portal.Desktop",
        "/org/freedesktop/portal/desktop",
        "org.freedesktop.portal.GlobalShortcuts",
    )
    .await?;
    let mut owners = Box::pin(service.receive_owner_changed().await?).fuse();
    // Constructing a D-Bus proxy can succeed without a running portal. A real
    // session (or a response refusing it) distinguishes that from binding failure.
    let session = match portal.create_session(Default::default()).await {
        Err(error @ ashpd::Error::Response(_)) => {
            *bound = State::Binding;
            _ = ready.send(());
            return Err(error);
        }
        other => other?,
    };
    *bound = State::Binding;
    let reconnecting = ready.send(()).is_err();
    let wanted = [
        NewShortcut::new(HOLD, "Hold to dictate").preferred_trigger("CTRL+ALT+space"),
        NewShortcut::new(HANDS_FREE, "Start or finish hands-free dictation")
            .preferred_trigger("CTRL+ALT+Return"),
    ];
    let mut closed = Box::pin(session.receive_closed().await?).fuse();
    let mut pressed = Box::pin(portal.receive_activated().await?).fuse();
    let mut released = Box::pin(portal.receive_deactivated().await?).fuse();
    portal.bind_shortcuts(&session, &wanted, None, Default::default()).await?.response()?;
    *bound = State::Bound;
    if reconnecting {
        _ = events.send(Event::ShortcutRestored);
    }
    loop {
        let event = futures_util::select_biased! {
            _ = owners.next() => return Ok(()),
            _ = closed.next() => return Ok(()),
            key = pressed.next() => match key {
                Some(key) if key.shortcut_id() == HOLD => {
                    held.down.fetch_or(1, Ordering::Release);
                    Event::Held(true)
                }
                Some(key) if key.shortcut_id() == HANDS_FREE => {
                    held.down.fetch_or(2, Ordering::Release);
                    Event::Toggle
                }
                Some(_) => continue,
                None => return Ok(()),
            },
            key = released.next() => match key {
                Some(key) if key.shortcut_id() == HOLD => {
                    held.release(1);
                    Event::Held(false)
                }
                Some(key) if key.shortcut_id() == HANDS_FREE => {
                    held.release(2);
                    continue;
                }
                Some(_) => continue,
                None => return Ok(()),
            },
        };
        if events.send(event).is_err() {
            *bound = State::Missing;
            return Ok(());
        }
    }
}

fn release_delay(elapsed: Duration) -> Duration {
    Duration::from_millis(100).saturating_sub(elapsed)
}

#[test]
fn transcription_counts_towards_release_delay() {
    assert_eq!(release_delay(Duration::from_secs(1)), Duration::ZERO);
    assert_eq!(release_delay(Duration::from_millis(80)), Duration::from_millis(20));
}

enum Writer {
    Wayland,
    X11(Clipboard),
}
enum Typist {
    VirtualKeys,
    Portal(Portal),
}
struct Wayland {
    held: Arc<ShortcutState>,
    writer: Writer,
    typist: Typist,
    restoring: Mutex<Option<JoinHandle<()>>>,
}

impl Desktop for Wayland {
    /// Chosen in the desktop's own settings.
    fn set_shortcut(&self, _: Shortcut) {}
    fn catch_escape(&self, _: bool) {}
    fn stopped(&self) {
        *self.held.released.lock().unwrap() = Some(Instant::now());
    }

    fn deliver(&self, text: &Text, cancelled: &dyn Fn() -> bool) -> Result<Delivery, String> {
        // The compositor reports shortcut release, not the individual modifiers.
        if cancelled() {
            return Ok(Delivery::Copied("Cancelled.".into()));
        }
        self.wait_until_restored();
        for _ in 0..50 {
            if self.held.down.load(Ordering::Acquire) == 0 || cancelled() {
                break;
            }
            thread::sleep(Duration::from_millis(20));
        }
        let released = *self.held.released.lock().unwrap();
        if let Some(at) = released {
            let delay = release_delay(at.elapsed());
            if !delay.is_zero() {
                thread::sleep(delay);
            }
        }
        if cancelled() {
            return Ok(Delivery::Copied("Cancelled.".into()));
        }
        if self.held.down.load(Ordering::Acquire) != 0 {
            if text.restore_clipboard {
                return Err(KEEP.into());
            }
            self.copy(&text.text)?;
            return Ok(Delivery::Copied("The shortcut is still down.".into()));
        }
        // Shift+Insert works in terminals and editors alike, whichever clipboard they read.
        match &self.writer {
            Writer::X11(clipboard) => {
                let Typist::Portal(portal) = &self.typist else { unreachable!() };
                let portal = portal.clone();
                clipboard.paste(text, None, true, move || portal.press())
            }
            Writer::Wayland => {
                let before = if text.restore_clipboard { Some(snapshot()?) } else { None };
                put(&text.text)?;
                if let Err(why) = self.press() {
                    return Ok(Delivery::Copied(why));
                }
                if let Some(before) = before {
                    let text = text.text.clone();
                    let restore = thread::spawn(move || {
                        thread::sleep(PASTE);
                        for (selection, saved) in before {
                            if let Ok(Some(now)) = kept(selection)
                                && now.bytes == text.as_bytes()
                            {
                                _ = put_back(selection, saved);
                            }
                        }
                    });
                    *self.restoring.lock().unwrap() = Some(restore);
                }
                Ok(Delivery::Sent)
            }
        }
    }

    fn copy(&self, text: &str) -> Result<(), String> {
        self.wait_until_restored();
        match &self.writer {
            Writer::X11(clipboard) => clipboard.copy(text),
            Writer::Wayland => {
                let mut options = Options::new();
                options.sensitive(true);
                write(options, text)
            }
        }
    }
}

impl Wayland {
    /// Otherwise the last dictation could be taken for what was copied before it, or a new
    /// copy be overwritten.
    fn wait_until_restored(&self) {
        if let Some(restoring) = self.restoring.lock().unwrap().take() {
            _ = restoring.join();
        }
    }

    fn press(&self) -> Result<(), String> {
        match &self.typist {
            Typist::Portal(portal) => portal.press(),
            Typist::VirtualKeys => virtual_keys::press_paste(),
        }
    }
}

const KEEP: &str = "Clipboard left untouched. Use Copy last dictation to replace it.";
const LIMIT: usize = 32 * 1024 * 1024;

struct Saved {
    bytes: Vec<u8>,
    mime: String,
}

type Selection = paste::ClipboardType;

fn snapshot() -> Result<[(Selection, Option<Saved>); 2], String> {
    let regular = Selection::Regular;
    let primary = Selection::Primary;
    Ok([(regular, kept(regular)?), (primary, kept(primary)?)])
}

fn kept(selection: Selection) -> Result<Option<Saved>, String> {
    let seat = paste::Seat::Unspecified;
    let types = match paste::get_mime_types(selection, seat) {
        Ok(types) => types,
        Err(paste::Error::ClipboardEmpty) => return Ok(None),
        Err(_) => return Err(KEEP.into()),
    };
    let mime = preferred(&types);
    let (pipe, mime) = paste::get_contents(selection, seat, mime).map_err(|_| KEEP)?;
    let bytes = read_saved(pipe, LIMIT)?;
    Ok(Some(Saved { bytes, mime }))
}

fn preferred(types: &std::collections::HashSet<String>) -> paste::MimeType<'_> {
    if types.iter().any(|s| wl_clipboard_rs::utils::is_text(s)) {
        paste::MimeType::Text
    } else if let Some(image) = types.iter().find(|s| s.starts_with("image/")) {
        paste::MimeType::Specific(image)
    } else {
        paste::MimeType::Any
    }
}

#[test]
fn spreadsheet_keeps_text_when_an_image_is_also_offered() {
    let types = ["image/png", "text/plain;charset=utf-8"].map(String::from).into();
    assert_eq!(preferred(&types), paste::MimeType::Text);
    let cells = ["image/png", "text/tab-separated-values"].map(String::from).into();
    assert_eq!(preferred(&cells), paste::MimeType::Text);
}

fn read_saved(pipe: impl Read, limit: usize) -> Result<Vec<u8>, String> {
    let mut bytes = Vec::new();
    pipe.take(limit as u64 + 1).read_to_end(&mut bytes).map_err(|_| KEEP)?;
    if bytes.len() > limit {
        return Err(KEEP.into());
    }
    Ok(bytes)
}

#[test]
fn images_round_trip_and_oversize_is_refused_before_copy() {
    let png = b"\x89PNG\r\n\x1a\n";
    assert_eq!(read_saved(&png[..], 8).unwrap(), png);
    assert!(read_saved(&b"too large"[..], 8).is_err());
}

fn put(text: &str) -> Result<(), String> {
    let mut options = Options::new();
    // Marked so that clipboard histories leave it out.
    options.clipboard(ClipboardType::Both).sensitive(true);
    write(options, text)
}

fn put_back(selection: Selection, saved: Option<Saved>) -> Result<(), copy::Error> {
    let target = match selection {
        Selection::Regular => ClipboardType::Regular,
        Selection::Primary => ClipboardType::Primary,
    };
    let Some(saved) = saved else { return copy::clear(target, copy::Seat::All) };
    let mut options = Options::new();
    options.clipboard(target);
    let source = Source::Bytes(saved.bytes.into_boxed_slice());
    copy::copy(options, source, MimeType::Specific(saved.mime))
}

fn write(options: Options, text: &str) -> Result<(), String> {
    let source = Source::Bytes(text.as_bytes().into());
    copy::copy(options, source, MimeType::Text).map_err(|e| format!("The clipboard refused: {e}"))
}

/// Presses keys through the desktop, which asks the user once for permission.
#[derive(Clone)]
struct Portal {
    presses: Sender<Sender<Result<(), String>>>,
}

impl Portal {
    fn start() -> Self {
        let (presses, wanted) = channel();
        thread::spawn(move || portal_keys(&wanted));
        Self { presses }
    }

    fn press(&self) -> Result<(), String> {
        let (reply, answer) = channel();
        let stopped = "The desktop doesn't let this app paste.";
        self.presses.send(reply).map_err(|_| stopped)?;
        answer.recv().map_err(|_| stopped)?
    }
}

fn portal_keys(wanted: &Receiver<Sender<Result<(), String>>>) {
    let Ok(runtime) = runtime() else { return };
    let mut open: Option<(RemoteDesktop, Session<RemoteDesktop>)> = None;
    while let Ok(reply) = wanted.recv() {
        let result = runtime.block_on(async {
            // Asked for at the first paste, so the question makes sense when it appears.
            if open.is_none() {
                open = Some(open_keyboard().await?);
            }
            let (portal, session) = open.as_ref().unwrap();
            for (key, state) in [
                (SHIFT_L, KeyState::Pressed),
                (INSERT, KeyState::Pressed),
                (INSERT, KeyState::Released),
                (SHIFT_L, KeyState::Released),
            ] {
                portal.notify_keyboard_keysym(session, key, state, Default::default()).await?;
            }
            ashpd::Result::Ok(())
        });
        if result.is_err() {
            open = None;
        }
        let result = result.map_err(|e| format!("The desktop doesn't let this app paste: {e}."));
        _ = reply.send(result);
    }
}

fn permission() -> PathBuf {
    dirs::state_dir().unwrap_or_default().join("mercurius").join("keyboard-permission")
}

async fn open_keyboard() -> ashpd::Result<(RemoteDesktop, Session<RemoteDesktop>)> {
    let portal = RemoteDesktop::new().await?;
    let session = portal.create_session(Default::default()).await?;
    let before = fs::read_to_string(permission()).ok();
    let options = SelectDevicesOptions::default()
        .set_devices(DeviceType::KEYBOARD)
        .set_persist_mode(PersistMode::ExplicitlyRevoked)
        .set_restore_token(before.as_deref());
    portal.select_devices(&session, options).await?.response()?;
    let granted = portal.start(&session, None, Default::default()).await?.response()?;
    if let Some(token) = granted.restore_token() {
        // If it can't be kept, the desktop only asks again next time.
        _ = keep(token);
    }
    Ok((portal, session))
}

fn keep(token: &str) -> std::io::Result<()> {
    let path = permission();
    fs::create_dir_all(path.parent().unwrap_or(&path))?;
    // It lets a program press keys, so only this user may read it.
    let mut file =
        OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(path)?;
    file.write_all(token.as_bytes())
}

#[test]
fn closed_shortcut_session_reports_loss_and_reconnects() {
    let (events, inbox) = channel();
    let mut attempts = 0;
    supervise(&events, |bound| {
        attempts += 1;
        *bound = if attempts == 1 { State::Bound } else { State::Missing };
        Ok(())
    });
    assert!(matches!(inbox.try_recv(), Ok(Event::ShortcutLost(_))));
    assert_eq!(attempts, 2);
}

#[test]
fn present_portal_reports_binding_refusal() {
    let (events, inbox) = channel();
    supervise(&events, |state| {
        *state = State::Binding;
        Err("permission refused".into())
    });
    let lost = matches!(inbox.try_recv(), Ok(Event::ShortcutLost(msg)) if msg.contains("toggle"));
    assert!(lost);
}

#[test]
fn unavailable_portal_leaves_initial_model_message_alone() {
    let (events, inbox) = channel();
    supervise(&events, |_| Err("missing portal".into()));
    assert!(inbox.try_recv().is_err());
}
