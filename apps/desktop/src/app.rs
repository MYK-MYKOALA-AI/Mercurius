//! Ties the pieces together: events in, actions out. Nothing here decides anything.

use crate::{
    audio, control,
    platform::{self, Desktop, PasteGuard, Text},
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
    last: Last,
    desktop: Arc<dyn Desktop>,
}

impl App {
    pub fn start(show: impl Fn(Status) + Send + Sync + 'static) -> Result<Self, String> {
        let show = Arc::new(show);
        let initial_change = changed();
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
        let last = Last::default();
        let typist = Typist {
            desktop: Arc::clone(&desktop),
            events: events.clone(),
            last: Arc::clone(&last),
        };
        let machine = Machine {
            policy: Policy::default(),
            microphone: audio::spawn(events.clone(), speech.clone()),
            speech,
            desktop: Arc::clone(&desktop),
            dropped: Arc::default(),
            typist: typist.spawn(),
            show,
            changed: initial_change,
            settings,
            released: HashMap::new(),
            targets: HashMap::new(),
            escape: false,
            last: Arc::clone(&last),
        };
        thread::Builder::new()
            .name("app".into())
            .spawn(move || machine.run(&inbox))
            .map_err(|e| e.to_string())?;
        Ok(Self { events, last, desktop })
    }

    pub fn copy_last(&self) -> Result<(), String> {
        let last = self.last.lock().unwrap();
        let (text, _) = last.as_ref().ok_or("Nothing dictated in the last ten minutes.")?;
        self.desktop.copy(text)
    }
}

type Order = (Id, Text);
/// The last dictation, and when it was typed.
type Last = Arc<Mutex<Option<(String, Instant)>>>;

/// Types one dictation at a time, in the order they were said.
struct Typist {
    desktop: Arc<dyn Desktop>,
    events: Sender<Event>,
    last: Last,
}

impl Typist {
    fn spawn(self) -> Sender<Order> {
        let (sender, orders) = channel::<Order>();
        thread::Builder::new()
            .name("typist".into())
            .spawn(move || {
                for (id, text) in orders {
                    let cancelled = &*text.guard.cancelled;
                    if cancelled() {
                        continue;
                    }
                    *self.last.lock().unwrap() = Some((text.text.clone(), Instant::now()));
                    let result = self.desktop.deliver(&text, cancelled);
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
    targets: HashMap<Id, usize>,
    /// Whether Escape is being kept from other apps.
    escape: bool,
    last: Last,
}

#[test]
fn destination_is_chosen_on_finish_before_transcription() {
    use crate::chord::Shortcut;
    use std::sync::atomic::{AtomicUsize, Ordering};

    struct Screen(AtomicUsize);
    impl Desktop for Screen {
        fn focus(&self) -> Option<usize> {
            Some(self.0.load(Ordering::Relaxed))
        }
        fn set_shortcut(&self, _: Shortcut) {}
        fn catch_escape(&self, _: bool) {}
        fn deliver(&self, _: &Text, _: &dyn Fn() -> bool) -> Result<Delivery, String> {
            unreachable!()
        }
        fn copy(&self, _: &str) -> Result<(), String> {
            unreachable!()
        }
    }

    let screen = Arc::new(Screen(AtomicUsize::new(11)));
    let (typist, orders) = channel();
    let mut machine = Machine {
        policy: Policy::default(),
        microphone: channel().0,
        speech: channel().0,
        desktop: screen.clone(),
        dropped: Arc::default(),
        typist,
        show: Arc::new(|_: Status| {}),
        changed: None,
        settings: Settings::default(),
        released: HashMap::new(),
        targets: HashMap::new(),
        escape: false,
        last: Arc::default(),
    };
    machine.act(Action::StartCapture(1));
    screen.0.store(22, Ordering::Relaxed);
    machine.act(Action::Finish(1));
    screen.0.store(33, Ordering::Relaxed);
    machine.act(Action::Deliver(1, "words".into()));
    let (_, text) = orders.try_recv().unwrap();
    assert_eq!(text.guard.window, Some(22));
    assert!(text.guard.press(Some(33), || panic!("wrong window")).is_err());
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
                    self.last.lock().unwrap().take_if(|(_, at)| at.elapsed() > KEEP_LAST);
                    Event::Tick
                }
                Err(RecvTimeoutError::Disconnected) => return,
            };
            if let Event::Heard(id, heard) = &event
                && heard.as_ref().map_or(true, |text| text.trim().is_empty())
            {
                self.targets.remove(id);
            }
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
            let busy = self.policy.is_busy();
            if std::mem::replace(&mut self.escape, busy) != busy {
                self.desktop.catch_escape(busy);
            }
        }
    }

    fn act(&mut self, action: Action) {
        match action {
            Action::StartCapture(id) => {
                let microphone = self.settings.microphone.clone();
                _ = self.microphone.send(audio::Command::Start(id, microphone));
            }
            Action::Finish(id) => {
                self.desktop.stopped();
                // The user may choose a destination while speaking, including hands-free.
                if let Some(window) = self.desktop.focus() {
                    self.targets.insert(id, window);
                }
                self.released.insert(id, Instant::now());
                _ = self.microphone.send(audio::Command::Finish(id));
            }
            Action::Drop(id) => {
                self.targets.remove(&id);
                self.released.remove(&id);
                self.dropped.lock().unwrap().insert(id);
                _ = self.microphone.send(audio::Command::Drop(id));
            }
            Action::Deliver(id, text) => {
                let restore_clipboard = self.settings.restore_clipboard;
                let dropped = Arc::clone(&self.dropped);
                let guard = PasteGuard {
                    window: self.targets.remove(&id),
                    cancelled: Arc::new(move || dropped.lock().unwrap().contains(&id)),
                };
                _ = self.typist.send((id, Text { text, restore_clipboard, guard }));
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
            Ok(settings) => {
                if settings.shortcut != self.settings.shortcut {
                    self.desktop.set_shortcut(settings.shortcut);
                }
                apply_settings(&mut self.settings, settings, &self.speech);
            }
            // The settings in use stay as they are.
            Err(why) => (self.show)(Status::Problem(why)),
        }
    }
}

fn apply_settings(current: &mut Settings, settings: Settings, speech: &Sender<Job>) {
    // A download saves unchanged settings. The worker retries a missing recognizer
    // and keeps a healthy one when the selected model is unchanged.
    _ = speech.send(Job::Settings(Box::new(settings.clone())));
    *current = settings;
}

#[test]
fn first_download_retries_speech_with_unchanged_settings() {
    let (speech, jobs) = channel();
    let mut current = Settings::default();
    // The settings window saves the same values after downloading the default model.
    apply_settings(&mut current, Settings::default(), &speech);
    assert!(matches!(jobs.try_recv(), Ok(Job::Settings(settings)) if *settings == current));
}
