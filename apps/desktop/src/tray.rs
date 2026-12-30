//! The tray icon: shows what the app is doing, and holds its menu.

use crate::{
    app::App,
    policy::{Event, Status},
};
use std::sync::{
    Arc,
    mpsc::{Receiver, Sender},
};
use tray_icon::{
    Icon, TrayIcon, TrayIconBuilder,
    menu::{Menu, MenuEvent, MenuItem, PredefinedMenuItem},
};

pub enum Message {
    Show(Status),
    Menu(MenuEvent),
}

const SIZE: usize = 32;

/// A microphone. The colour and the ring say the same thing twice, for people who don't
/// see the difference between red and green.
fn draw(status: &Status) -> Vec<u8> {
    let (colour, ring) = match status {
        Status::Ready(_) => ([235, 235, 235], false),
        Status::Recording { .. } => ([240, 70, 60], true),
        Status::Working => ([245, 180, 60], false),
        Status::Problem(_) => ([150, 150, 150], false),
    };
    let struck = matches!(status, Status::Problem(_));
    let mut pixels = Vec::with_capacity(SIZE * SIZE * 4);
    for y in 0..SIZE {
        for x in 0..SIZE {
            let (fx, fy) = (x as f32 - 15.5, y as f32);
            // Capsule, the arc that holds it, the stem and the foot.
            let capsule = (fx * fx + (fy - fy.clamp(9.0, 14.0)).powi(2)).sqrt() < 4.6;
            let around = (fx * fx + (fy - 14.0).powi(2)).sqrt();
            let arc = fy > 14.0 && (6.6..8.8).contains(&around);
            let stem = fx.abs() < 1.3 && (22.0..26.0).contains(&fy);
            let foot = fx.abs() < 5.0 && (25.0..27.5).contains(&fy);
            let circle = (fx * fx + (fy - 15.5).powi(2)).sqrt();
            let ringed = ring && (13.6..15.6).contains(&circle);
            let strike = struck && (fx + fy - 15.5).abs() < 1.6 && circle < 14.0;
            let on = capsule || arc || stem || foot || ringed || strike;
            // Some trays add up what is transparent, so nothing means no colour either.
            let [red, green, blue] = if on { colour } else { [0; 3] };
            pixels.extend([red, green, blue, if on { 255 } else { 0 }]);
        }
    }
    pixels
}

fn icon(status: &Status) -> Result<Icon, String> {
    Icon::from_rgba(draw(status), SIZE as u32, SIZE as u32).map_err(|e| e.to_string())
}

pub fn describe(status: &Status) -> String {
    match status {
        Status::Ready(message) | Status::Problem(message) => message.clone(),
        Status::Recording { hands_free: false } => "Listening. Let go to type.".into(),
        Status::Recording { hands_free: true } => "Listening, hands-free.".into(),
        Status::Working => "Typing what you said.".into(),
    }
}

fn after_copy(current: &Status, result: Result<(), String>) -> Status {
    if matches!(current, Status::Recording { .. } | Status::Working) {
        return current.clone();
    }
    result.map(|()| "Copied.".to_string()).map_or_else(Status::Problem, Status::Ready)
}

#[test]
fn copy_never_hides_live_recording() {
    for hands_free in [true, false] {
        let recording = Status::Recording { hands_free };
        assert_eq!(after_copy(&recording, Ok(())), recording);
        assert_eq!(after_copy(&recording, Err("empty".into())), recording);
    }
    assert_eq!(after_copy(&Status::Working, Ok(())), Status::Working);
}

pub struct Tray {
    status: std::cell::RefCell<Status>,
    icon: TrayIcon,
    line: MenuItem,
    toggle: MenuItem,
    copy: MenuItem,
    settings: MenuItem,
    quit: MenuItem,
}

impl Tray {
    /// Windows needs this and `run` on the same thread.
    pub fn new(messages: Sender<Message>) -> Result<Self, String> {
        let first = Status::Working;
        let line = MenuItem::new("Starting", false, None);
        let toggle = MenuItem::new("Start dictating", true, None);
        let copy = MenuItem::new("Copy last dictation", true, None);
        let settings = MenuItem::new("Settings", true, None);
        let quit = MenuItem::new("Quit Mercurius", true, None);
        let line_between = PredefinedMenuItem::separator();
        let menu = Menu::with_items(&[&line, &line_between, &toggle, &copy, &settings, &quit])
            .map_err(|e| e.to_string())?;
        MenuEvent::set_event_handler(Some(Arc::new(move |event| {
            _ = messages.send(Message::Menu(event));
        })));
        let icon = TrayIconBuilder::new()
            .with_id("mercurius")
            .with_title("Mercurius")
            .with_tooltip("Mercurius")
            .with_icon(icon(&first)?)
            .with_menu(Box::new(menu))
            .build()
            .map_err(|e| format!("The tray icon can't be shown: {e}"))?;
        let status = std::cell::RefCell::new(first);
        Ok(Self { status, icon, line, toggle, copy, settings, quit })
    }

    fn show(&self, status: &Status) {
        self.status.replace(status.clone());
        let message = describe(status);
        let recording = matches!(status, Status::Recording { .. });
        self.line.set_text(&message);
        self.toggle.set_text(if recording { "Finish dictating" } else { "Start dictating" });
        _ = self.icon.set_tooltip(Some(format!("Mercurius: {message}")));
        if let Ok(icon) = icon(status) {
            _ = self.icon.set_icon(Some(icon));
        }
    }

    /// True when it is time to quit.
    pub fn handle(&self, message: Message, app: Option<&App>) -> bool {
        match message {
            Message::Show(status) => self.show(&status),
            Message::Menu(event) if event.id == self.quit.id() => return true,
            Message::Menu(event) if event.id == self.settings.id() => open_settings(),
            Message::Menu(event) => {
                let Some(app) = app else { return false };
                if event.id == self.toggle.id() {
                    _ = app.events.send(Event::Toggle);
                } else if event.id == self.copy.id() {
                    let next = after_copy(&self.status.borrow(), app.copy_last());
                    self.show(&next);
                }
            }
        }
        false
    }

    #[cfg(not(windows))]
    pub fn run(&self, messages: &Receiver<Message>, app: Option<&App>) {
        for message in messages {
            if self.handle(message, app) {
                return;
            }
        }
    }

    /// Windows sends the tray icon's clicks to this thread's message queue.
    #[cfg(windows)]
    pub fn run(&self, messages: &Receiver<Message>, app: Option<&App>) {
        use windows::Win32::UI::WindowsAndMessaging::{
            DispatchMessageW, GetMessageW, MSG, SetTimer, TranslateMessage,
        };
        let mut message = MSG::default();
        // SAFETY: the usual message loop. The timer only wakes it to look at `messages`.
        unsafe {
            SetTimer(None, 0, 50, None);
            while GetMessageW(&mut message, None, 0, 0).as_bool() {
                _ = TranslateMessage(&message);
                DispatchMessageW(&message);
                while let Ok(message) = messages.try_recv() {
                    if self.handle(message, app) {
                        return;
                    }
                }
            }
        }
    }
}

pub fn open_settings() {
    let opened = std::env::current_exe()
        .and_then(|program| std::process::Command::new(program).arg("settings").spawn());
    match opened {
        // Waited for, so it doesn't stay behind as a finished process.
        Ok(mut window) => _ = std::thread::spawn(move || window.wait()),
        Err(why) => eprintln!("Settings can't be opened: {why}"),
    }
}
