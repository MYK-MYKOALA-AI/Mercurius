//! When to record, stop, drop or type. No clocks, devices or threads in here: the app
//! passes the time in and carries out the actions, so every rule can be tested.

use std::time::{Duration, Instant};

/// Shorter holds are dropped: the keys were used for something else.
pub const MINIMUM_HOLD: Duration = Duration::from_millis(250);
pub const LONGEST: Duration = Duration::from_secs(20 * 60);
/// A microphone that has not started by now is not going to.
pub const STARTUP: Duration = Duration::from_secs(15);

pub type Id = u64;

#[derive(Debug, Clone, PartialEq)]
pub enum Event {
    /// The shortcut went down or up.
    Held(bool),
    /// Space while the shortcut is held: carry on hands-free, or finish.
    Space,
    /// Another key while the shortcut is held: it was someone else's shortcut.
    OtherKey,
    Escape,
    /// Nobody can let go of the keys any more.
    ShortcutLost(String),
    ShortcutRestored,
    /// Tray and command line.
    Start,
    Stop,
    Toggle,
    CaptureStarted(Id),
    CaptureFailed(Id, String),
    /// Everything said in this recording, cleaned up. Empty if nothing was heard.
    Heard(Id, Result<String, String>),
    Delivered(Id, Result<Delivery, String>),
    Tick,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Delivery {
    /// The app in front asked for the text.
    Pasted,
    /// The paste key was sent; nothing says whether it was used.
    Sent,
    /// Only on the clipboard, and why.
    Copied(String),
}

#[derive(Debug, Clone, PartialEq)]
pub enum Action {
    StartCapture(Id),
    /// Stop recording and transcribe.
    Finish(Id),
    /// Forget the recording and anything heard in it.
    Drop(Id),
    Deliver(Id, String),
    Show(Status),
}

#[derive(Debug, Clone, PartialEq)]
pub enum Status {
    Ready(String),
    Recording { hands_free: bool },
    Working,
    Problem(String),
}

#[derive(Debug, Clone, Copy, PartialEq)]
struct Capture {
    id: Id,
    hands_free: bool,
    since: Instant,
    started: bool,
}

/// One recording at a time, but a new one may start while the last is still being
/// typed: `waiting` keeps those in the order they were said.
#[derive(Default)]
pub struct Policy {
    last_id: Id,
    held: bool,
    /// The keys must come up before they can start another recording.
    blocked: bool,
    capture: Option<Capture>,
    waiting: Vec<Id>,
}

impl Policy {
    /// Escape belongs to the app in front unless there is something to cancel.
    pub fn is_busy(&self) -> bool {
        self.capture.is_some() || !self.waiting.is_empty()
    }
    pub fn is_recording(&self) -> bool {
        self.capture.is_some()
    }

    pub fn on(&mut self, event: Event, now: Instant) -> Vec<Action> {
        match event {
            Event::Held(true) => {
                let fresh = !std::mem::replace(&mut self.held, true);
                if fresh && !self.blocked && self.capture.is_none() {
                    return self.start(false, now);
                }
            }
            Event::Held(false) => {
                (self.held, self.blocked) = (false, false);
                if let Some(capture) = self.capture.filter(|c| !c.hands_free) {
                    if !capture.started || now.duration_since(capture.since) < MINIMUM_HOLD {
                        return self.discard("Too short. Hold the keys while you talk.");
                    }
                    return self.finish();
                }
            }
            Event::Space if self.held && !self.blocked => match &mut self.capture {
                Some(capture) if !capture.hands_free => {
                    capture.hands_free = true;
                    self.blocked = true;
                    if capture.started {
                        return vec![Action::Show(Status::Recording { hands_free: true })];
                    }
                }
                Some(_) => {
                    self.blocked = true;
                    return self.finish();
                }
                None => {}
            },
            Event::Space => {}
            Event::OtherKey => {
                if self.held && self.capture.is_some_and(|c| !c.hands_free) {
                    self.blocked = true;
                    return self.discard("Cancelled: those keys were used for another shortcut.");
                }
            }
            Event::Escape => return self.cancel(),
            Event::ShortcutRestored if !self.is_busy() => {
                return vec![Action::Show(Status::Ready("Shortcut restored.".into()))];
            }
            Event::ShortcutRestored => {}
            Event::ShortcutLost(why) => {
                (self.held, self.blocked) = (false, false);
                // What was said is typed, not lost.
                let mut actions = self.finish();
                actions.push(Action::Show(Status::Problem(why)));
                return actions;
            }
            Event::Start if self.capture.is_none() => return self.start(true, now),
            Event::Start => {}
            Event::Stop => return self.finish(),
            Event::Toggle => {
                return if self.capture.is_some() { self.finish() } else { self.start(true, now) };
            }
            Event::CaptureStarted(id) => {
                if let Some(capture) = self.capture.as_mut().filter(|c| c.id == id) {
                    (capture.started, capture.since) = (true, now);
                    let hands_free = capture.hands_free;
                    return vec![Action::Show(Status::Recording { hands_free })];
                }
            }
            Event::CaptureFailed(id, why) => {
                if let Some(capture) = self.capture.filter(|c| c.id == id) {
                    self.blocked = self.held;
                    let mut actions = if capture.started {
                        self.finish()
                    } else {
                        self.capture = None;
                        vec![Action::Drop(id)]
                    };
                    actions.push(Action::Show(Status::Problem(why)));
                    return actions;
                }
            }
            Event::Heard(id, heard) if self.waiting.contains(&id) => match heard {
                Ok(text) if text.trim().is_empty() => return self.done(id, "No speech heard."),
                Ok(text) => return vec![Action::Deliver(id, text)],
                Err(why) => {
                    self.waiting.retain(|&w| w != id);
                    return vec![Action::Show(Status::Problem(why))];
                }
            },
            Event::Heard(..) => {}
            // A cancelled one has been reported as cancelled.
            Event::Delivered(id, _) if !self.waiting.contains(&id) => {}
            Event::Delivered(id, result) => {
                let message = match result {
                    Ok(Delivery::Pasted) => "Typed.".to_string(),
                    Ok(Delivery::Sent) => "Paste sent.".to_string(),
                    Ok(Delivery::Copied(why)) => format!("Copied; press Ctrl+V. {why}"),
                    Err(why) => {
                        self.waiting.retain(|&w| w != id);
                        return vec![Action::Show(Status::Problem(why))];
                    }
                };
                return self.done(id, &message);
            }
            Event::Tick => {
                if let Some(capture) = self.capture {
                    let age = now.duration_since(capture.since);
                    if !capture.started && age >= STARTUP {
                        let why = "The microphone did not start.".to_string();
                        return self.on(Event::CaptureFailed(capture.id, why), now);
                    }
                    if capture.started && age >= LONGEST {
                        self.blocked = self.held;
                        return self.finish();
                    }
                }
            }
        }
        Vec::new()
    }

    fn start(&mut self, hands_free: bool, now: Instant) -> Vec<Action> {
        self.last_id += 1;
        let id = self.last_id;
        self.capture = Some(Capture { id, hands_free, since: now, started: false });
        vec![Action::StartCapture(id)]
    }

    fn finish(&mut self) -> Vec<Action> {
        let Some(capture) = self.capture.take() else { return Vec::new() };
        self.waiting.push(capture.id);
        vec![Action::Finish(capture.id), Action::Show(Status::Working)]
    }

    fn discard(&mut self, why: &str) -> Vec<Action> {
        let Some(capture) = self.capture.take() else { return Vec::new() };
        vec![Action::Drop(capture.id), Action::Show(self.resting(why))]
    }

    /// Escape takes back everything that has not been typed yet.
    fn cancel(&mut self) -> Vec<Action> {
        if !self.is_busy() {
            return Vec::new();
        }
        self.blocked = self.held;
        let open = self.capture.take().map(|c| c.id);
        let mut actions: Vec<_> = self.waiting.drain(..).chain(open).map(Action::Drop).collect();
        actions.push(Action::Show(Status::Ready("Cancelled.".into())));
        actions
    }

    fn done(&mut self, id: Id, message: &str) -> Vec<Action> {
        self.waiting.retain(|&w| w != id);
        // A recording under way keeps its own status.
        if self.capture.is_some() {
            return Vec::new();
        }
        vec![Action::Show(self.resting(message))]
    }

    fn resting(&self, message: &str) -> Status {
        if self.waiting.is_empty() { Status::Ready(message.into()) } else { Status::Working }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Bench {
        policy: Policy,
        now: Instant,
    }
    impl Bench {
        fn new() -> Self {
            Self { policy: Policy::default(), now: Instant::now() }
        }
        fn on(&mut self, event: Event) -> Vec<Action> {
            self.policy.on(event, self.now)
        }
        fn wait(&mut self, ms: u64) {
            self.now += Duration::from_millis(ms);
        }
        /// Hold the shortcut, talk for a second.
        fn talk(&mut self, id: Id) {
            assert_eq!(self.on(Event::Held(true)), [Action::StartCapture(id)]);
            self.on(Event::CaptureStarted(id));
            self.wait(1000);
        }
    }
    fn heard(id: Id, text: &str) -> Event {
        Event::Heard(id, Ok(text.into()))
    }
    fn finish(id: Id) -> Vec<Action> {
        vec![Action::Finish(id), Action::Show(Status::Working)]
    }
    fn dropped(actions: &[Action]) -> Vec<Id> {
        let id = |a: &Action| if let Action::Drop(id) = a { Some(*id) } else { None };
        actions.iter().filter_map(id).collect()
    }

    #[test]
    fn hold_talk_release_types() {
        let mut b = Bench::new();
        b.talk(1);
        assert_eq!(b.on(Event::Held(false)), finish(1));
        assert_eq!(b.on(heard(1, "Hello.")), [Action::Deliver(1, "Hello.".into())]);
        let shown = b.on(Event::Delivered(1, Ok(Delivery::Pasted)));
        assert_eq!(shown, [Action::Show(Status::Ready("Typed.".into()))]);
        assert!(!b.policy.is_busy());
    }

    #[test]
    fn a_tap_records_nothing() {
        let mut b = Bench::new();
        b.on(Event::Held(true));
        b.on(Event::CaptureStarted(1));
        b.wait(100);
        assert_eq!(dropped(&b.on(Event::Held(false))), [1]);
        // Released before the microphone was ready.
        b.on(Event::Held(true));
        b.wait(400);
        assert_eq!(dropped(&b.on(Event::Held(false))), [2]);
        assert_eq!(b.on(heard(2, "late")), []);
    }

    #[test]
    fn space_goes_hands_free_and_space_again_finishes() {
        let mut b = Bench::new();
        b.talk(1);
        assert_eq!(b.on(Event::Space), [Action::Show(Status::Recording { hands_free: true })]);
        assert_eq!(b.on(Event::Held(false)), []);
        b.wait(5000);
        // Ordinary typing and other shortcuts leave a hands-free recording alone.
        assert_eq!(b.on(Event::OtherKey), []);
        assert_eq!(b.on(Event::Held(true)), []);
        assert_eq!(b.on(Event::Space), finish(1));
        // The same press must not start another one.
        assert_eq!(b.on(Event::Held(true)), []);
        assert_eq!(b.on(Event::Held(false)), []);
        assert_eq!(b.on(Event::Held(true)), [Action::StartCapture(2)]);
    }

    #[test]
    fn space_before_the_microphone_is_ready_still_counts() {
        let mut b = Bench::new();
        b.on(Event::Held(true));
        b.on(Event::Space);
        assert_eq!(b.on(Event::Held(false)), []);
        let shown = b.on(Event::CaptureStarted(1));
        assert_eq!(shown, [Action::Show(Status::Recording { hands_free: true })]);
    }

    #[test]
    fn another_shortcut_on_the_same_keys_cancels() {
        let mut b = Bench::new();
        b.talk(1);
        assert_eq!(dropped(&b.on(Event::OtherKey)), [1]);
        assert_eq!(b.on(Event::Held(true)), []);
        assert_eq!(b.on(Event::Held(false)), []);
        assert_eq!(b.on(Event::Held(true)), [Action::StartCapture(2)]);
    }

    #[test]
    fn reconnect_clears_the_shortcut_error() {
        let mut b = Bench::new();
        b.on(Event::ShortcutLost("Gone.".into()));
        let ready = Action::Show(Status::Ready("Shortcut restored.".into()));
        assert_eq!(b.on(Event::ShortcutRestored), [ready]);
    }

    #[test]
    fn escape_cancels_the_recording_and_what_is_waiting() {
        let mut b = Bench::new();
        assert_eq!(b.on(Event::Escape), []);
        b.talk(1);
        b.on(Event::Held(false));
        b.talk(2);
        assert_eq!(dropped(&b.on(Event::Escape)), [1, 2]);
        assert_eq!(b.on(heard(1, "gone")), []);
        assert_eq!(b.on(Event::Delivered(1, Ok(Delivery::Copied("Cancelled.".into())))), []);
        assert!(!b.policy.is_busy());
    }

    #[test]
    fn a_second_dictation_can_start_while_the_first_is_typed() {
        let mut b = Bench::new();
        b.talk(1);
        b.on(Event::Held(false));
        b.talk(2);
        assert_eq!(b.on(heard(1, "One.")), [Action::Deliver(1, "One.".into())]);
        // The first one finishing does not hide that the second is recording.
        assert_eq!(b.on(Event::Delivered(1, Ok(Delivery::Pasted))), []);
        assert_eq!(b.on(Event::Held(false)), finish(2));
    }

    #[test]
    fn a_dead_microphone_says_so() {
        let mut b = Bench::new();
        b.on(Event::Held(true));
        assert_eq!(b.on(Event::Tick), []);
        b.wait(15_000);
        assert_eq!(dropped(&b.on(Event::Tick)), [1]);
        b.on(Event::Held(false));
        b.on(Event::Held(true));
        let shown = b.on(Event::CaptureFailed(2, "No microphone.".into()));
        assert!(shown.contains(&Action::Show(Status::Problem("No microphone.".into()))));
    }

    #[test]
    fn a_microphone_lost_mid_sentence_is_not_silent() {
        let mut b = Bench::new();
        b.talk(1);
        let shown = b.on(Event::CaptureFailed(1, "Unplugged.".into()));
        assert!(shown.contains(&Action::Show(Status::Problem("Unplugged.".into()))));
        assert!(shown.contains(&Action::Finish(1)));
        assert!(dropped(&shown).is_empty());
        assert_eq!(b.on(heard(1, "Already said.")), [Action::Deliver(1, "Already said.".into())]);
        assert_eq!(b.on(Event::Held(false)), []);
    }

    #[test]
    fn losing_the_shortcut_types_what_was_said_and_says_so() {
        let mut b = Bench::new();
        let problem = Action::Show(Status::Problem("Gone.".into()));
        assert_eq!(b.on(Event::ShortcutLost("Gone.".into())), vec![problem.clone()]);
        b.talk(1);
        let mut wanted = finish(1);
        wanted.push(problem);
        assert_eq!(b.on(Event::ShortcutLost("Gone.".into())), wanted);
    }

    #[test]
    fn the_longest_dictation_is_typed_not_lost() {
        let mut b = Bench::new();
        b.on(Event::Toggle);
        b.on(Event::CaptureStarted(1));
        b.now += LONGEST - Duration::from_secs(1);
        assert_eq!(b.on(Event::Tick), []);
        b.wait(1000);
        assert_eq!(b.on(Event::Tick), finish(1));
    }

    #[test]
    fn silence_and_failures_are_reported() {
        let mut b = Bench::new();
        b.talk(1);
        b.on(Event::Stop);
        let shown = b.on(heard(1, "  "));
        assert_eq!(shown, [Action::Show(Status::Ready("No speech heard.".into()))]);
        b.on(Event::Held(false));
        b.talk(2);
        b.on(Event::Held(false));
        let shown = b.on(Event::Heard(2, Err("Model missing.".into())));
        assert_eq!(shown, [Action::Show(Status::Problem("Model missing.".into()))]);
        assert!(!b.policy.is_busy());
    }
}
