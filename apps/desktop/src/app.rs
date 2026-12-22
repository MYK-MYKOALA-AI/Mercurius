//! Ties the pieces together: events in, actions out. Nothing here decides anything.

use crate::{
    audio, control,
    platform::{self, Desktop, Text},
    policy::{Action, Delivery, Event, Id, Policy, Status},
    settings::{self, Settings},
    speech::{self, Job},
};
use std::{
    collections::{HashMap, HashSet},
    fs,
    sync::{
        Arc, Mutex,
        mpsc::{Receiver, RecvTimeoutError, Sender, channel},
    },
    thread,
    time::{Duration, Instant, SystemTime},
};

const TICK: Duration = Duration::from_millis(500);
/// Long enough to paste again somewhere else, as on the Mac.
const KEEP_LAST: Duration = Duration::from_secs(600);

/// Runs until `quit`. `show` hears every change worth showing.
pub struct App {
    pub events: Sender<Event>,
    last: Arc<Mutex<Option<(String, Instant)>>>,
    desktop: Arc<dyn Desktop>,
}

impl App {
    pub fn start(show: impl Fn(Status) + Send + Sync + 'static) -> Result<Self, String> {
        let show = Arc::new(show);
        let settings = Settings::load()?;
        let (events, inbox) = channel();
        control::serve(events.clone())?;
        let connection = platform::connect(events.clone(), settings.shortcut)?;
        let desktop = connection.desktop;

        let (limits, ready) = (connection.limits, Arc::clone(&show));
        let speech = speech::spawn(settings.clone(), events.clone(), move |loaded| {
            ready(match loaded {
                Err(why) => Status::Problem(why),
                Ok(()) => Status::Ready(limits.clone().unwrap_or_else(|| "Ready.".into())),
            });
        });
        let last = Arc::new(Mutex::new(None));
        let typist = Typist {
            desktop: Arc::clone(&desktop),
            events: events.clone(),
            dropped: Arc::default(),
            last: Arc::clone(&last),
        };
        let machine = Machine {
            policy: Policy::default(),
            microphone: audio::spawn(events.clone(), speech.clone()),
            speech,
            desktop: Arc::clone(&desktop),
            dropped: Arc::clone(&typist.dropped),
            typist: typist.spawn(),
            show,
            changed: changed(),
            settings,
            released: HashMap::new(),
        };
        thread::Builder::new()
            .name("app".into())
            .spawn(move || machine.run(&inbox))
            .map_err(|e| e.to_string())?;
        Ok(Self { events, last, desktop })
    }

    pub fn copy_last(&self) -> Result<(), String> {
        let mut last = self.last.lock().unwrap();
        if last.as_ref().is_some_and(|(_, at)| at.elapsed() > KEEP_LAST) {
            *last = None;
        }
        let (text, _) = last.as_ref().ok_or("Nothing dictated in the last ten minutes.")?;
        self.desktop.copy(text)
    }
}

type Order = (Id, Text);

/// Types one dictation at a time, in the order they were said.
struct Typist {
    desktop: Arc<dyn Desktop>,
    events: Sender<Event>,
    dropped: Arc<Mutex<HashSet<Id>>>,
    last: Arc<Mutex<Option<(String, Instant)>>>,
}

impl Typist {
    fn spawn(self) -> Sender<Order> {
        let (sender, orders) = channel::<Order>();
        thread::Builder::new()
            .name("typist".into())
            .spawn(move || {
                for (id, text) in orders {
                    let cancelled = || self.dropped.lock().unwrap().contains(&id);
                    if cancelled() {
                        continue;
                    }
                    *self.last.lock().unwrap() = Some((text.text.clone(), Instant::now()));
                    let result = self.desktop.deliver(&text, &cancelled);
                    _ = self.events.send(Event::Delivered(id, result));
                }
            })
            .expect("a thread");
        sender
    }
}

struct Machine<S> {
    policy: Policy,
    microphone: Sender<audio::Command>,
    speech: Sender<Job>,
    desktop: Arc<dyn Desktop>,
    dropped: Arc<Mutex<HashSet<Id>>>,
    typist: Sender<Order>,
    show: Arc<S>,
    changed: Option<SystemTime>,
    settings: Settings,
    released: HashMap<Id, Instant>,
}

fn changed() -> Option<SystemTime> {
    fs::metadata(settings::path()).and_then(|m| m.modified()).ok()
}

impl<S: Fn(Status)> Machine<S> {
    fn run(mut self, inbox: &Receiver<Event>) {
        loop {
            let event = match inbox.recv_timeout(TICK) {
                Ok(event) => event,
                Err(RecvTimeoutError::Timeout) => {
                    self.reload();
                    Event::Tick
                }
                Err(RecvTimeoutError::Disconnected) => return,
            };
            if let Event::Delivered(id, result) = &event {
                let released = self.released.remove(id);
                if let (Some(at), Ok(Delivery::Pasted | Delivery::Sent)) = (released, result) {
                    // Times only. What was said never reaches a log.
                    eprintln!("Typed {} ms after the keys came up.", at.elapsed().as_millis());
                }
            }
            for action in self.policy.on(event, Instant::now()) {
                self.act(action);
            }
            self.desktop.catch_escape(self.policy.is_busy());
        }
    }

    fn act(&mut self, action: Action) {
        match action {
            Action::StartCapture(id) => {
                let microphone = self.settings.microphone.clone();
                _ = self.microphone.send(audio::Command::Start(id, microphone));
            }
            Action::Finish(id) => {
                self.released.insert(id, Instant::now());
                _ = self.microphone.send(audio::Command::Finish(id));
            }
            Action::Drop(id) => {
                self.released.remove(&id);
                self.dropped.lock().unwrap().insert(id);
                _ = self.microphone.send(audio::Command::Drop(id));
            }
            Action::Deliver(id, text) => {
                let restore_clipboard = self.settings.restore_clipboard;
                _ = self.typist.send((id, Text { text, restore_clipboard }));
            }
            Action::Show(status) => (self.show)(status),
        }
    }

    /// The settings window is a program of its own; the file is how it tells this one.
    fn reload(&mut self) {
        let changed = changed();
        if changed == self.changed || self.policy.is_busy() {
            return;
        }
        self.changed = changed;
        match Settings::load() {
            Ok(settings) if settings != self.settings => {
                self.desktop.set_shortcut(settings.shortcut);
                _ = self.speech.send(Job::Settings(Box::new(settings.clone())));
                self.settings = settings;
            }
            Ok(_) => {}
            // The settings in use stay as they are.
            Err(why) => (self.show)(Status::Problem(why)),
        }
    }
}
