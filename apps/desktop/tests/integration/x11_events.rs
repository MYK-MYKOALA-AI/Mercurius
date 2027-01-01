use super::{ESCAPE, Event, Key, Keys, ModMask, SPACE, Shortcut};
use crate::{
    platform::{Desktop, PasteGuard, Text, linux::X11, linux::clipboard::Clipboard},
    policy::{Action, Delivery, Policy},
};
use std::{
    process::Command,
    sync::{Arc, Mutex, mpsc::channel},
    thread,
    time::{Duration, Instant},
};
use x11rb::{
    errors::ReplyError,
    protocol::xproto::{ConnectionExt as _, GrabMode},
    wrapper::ConnectionExt as _,
};

fn key(args: &[&str]) {
    assert!(Command::new("xdotool").args(args).status().unwrap().success());
}

#[test]
#[ignore = "exclusive to the disposable integration display"]
fn virtual_shortcut_and_paste() {
    assert_eq!(std::env::var("DISPLAY").as_deref(), Ok(":81"));
    assert!(std::path::Path::new("/.dockerenv").exists());
    let (tx, rx) = channel();
    let keys = Keys::listen(tx, Shortcut::RightCtrl).unwrap();
    let shared = &keys.0;
    let space = shared.layout.lock().unwrap().code(SPACE).unwrap();
    let (probe, _) = x11rb::connect(None).unwrap();
    let ctrl = ModMask::CONTROL;
    let grab = || {
        let mode = GrabMode::ASYNC;
        probe.grab_key(false, shared.root, ctrl, space, mode, mode).unwrap().check()
    };
    let release = || probe.ungrab_key(space, shared.root, ctrl).unwrap().check().unwrap();
    let receive = || rx.recv_timeout(Duration::from_secs(3)).unwrap();

    // The desktop owns Alt+Space and Alt+Escape. Without them this proves nothing.
    let escape = shared.layout.lock().unwrap().code(ESCAPE).unwrap();
    let (free, alt) = (ModMask::from(0u16), ModMask::M1);
    let probe_key = |held: ModMask, code: u8| {
        let mode = GrabMode::ASYNC;
        let taken = probe.grab_key(false, shared.root, held, code, mode, mode).unwrap().check();
        if taken.is_ok() {
            probe.ungrab_key(code, shared.root, held).unwrap().check().unwrap();
        }
        taken.is_ok()
    };
    assert!(!probe_key(alt, space) && !probe_key(alt, escape));

    // Escape cancels hands-free, when no other key is held.
    for on in [true, false] {
        keys.catch_escape(on);
        shared.conn.sync().unwrap();
        assert_eq!(probe_key(free, escape), !on);
        assert_eq!(probe_key(ModMask::LOCK, escape), !on);
    }
    println!("PASS Escape alone is taken for hands-free and given back");

    // #125. Seed just the missing key-up condition. The real server has no key
    // down. Check the actual passive grab from a second client on both sides.
    grab().unwrap();
    release();
    for settings_change in [false, true] {
        {
            let mut chord = shared.chord.lock().unwrap();
            shared.report(chord.key(Key::RightCtrl, true));
            shared.conn.sync().unwrap();
            assert_eq!(receive(), Event::Held(true));
            assert!(matches!(grab(), Err(ReplyError::X11Error(_))));
        }
        if settings_change {
            keys.set_shortcut(Shortcut::CtrlAlt);
        }
        assert_eq!(receive(), Event::Held(false));
        shared.conn.sync().unwrap();
        grab().unwrap();
        release();
    }
    println!("PASS #125 timer and shortcut change each released the Space grab");
    keys.set_shortcut(Shortcut::RightCtrl);

    // #127. Start the second hold at the last possible point before the first
    // delivery sends Ctrl+V. Feed actual XI2 events through recording policy.
    let desktop = X11 { keys, clipboard: Clipboard::own().unwrap() };
    let window = desktop.focus().expect("the synthetic editor has focus");
    let state = Arc::new(Mutex::new(Policy::default()));
    let second = Arc::clone(&state);
    let events = Arc::new(Mutex::new(rx));
    let during = Arc::clone(&events);
    let guard = PasteGuard {
        window: Some(window),
        cancelled: Arc::new(move || {
            key(&["keydown", "Control_R"]);
            let held = during.lock().unwrap().recv_timeout(Duration::from_secs(3)).unwrap();
            assert_eq!(held, Event::Held(true));
            let mut policy = second.lock().unwrap();
            assert_eq!(policy.on(held, Instant::now()), [Action::StartCapture(1)]);
            _ = policy.on(Event::CaptureStarted(1), Instant::now());
            false
        }),
    };
    let text = Text { text: "first delivery".into(), restore_clipboard: true, guard };
    let delivered = desktop.deliver(&text, &|| false);
    thread::sleep(Duration::from_millis(350));
    key(&["keyup", "Control_R"]);
    assert_eq!(delivered, Ok(Delivery::Pasted));
    let events = events.lock().unwrap();
    let next = || events.recv_timeout(Duration::from_secs(3)).unwrap();
    let mut policy = state.lock().unwrap();
    let event = next();
    let actions = policy.on(event, Instant::now());
    assert!(actions.contains(&Action::Finish(1)), "{actions:?}");
    // A key from another client during a hold must still cancel it.
    key(&["keydown", "Control_R", "key", "b", "keyup", "Control_R"]);
    assert_eq!(policy.on(next(), Instant::now()), [Action::StartCapture(2)]);
    assert!(policy.on(next(), Instant::now()).contains(&Action::Drop(2)));
    println!("PASS #127 own paste kept the new hold alive and an independent key cancelled it");
}
