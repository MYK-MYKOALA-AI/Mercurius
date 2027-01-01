//! Turns audio into cleaned-up text on its own thread. Audio arrives while the user is
//! still talking, so most of a long dictation is done before the keys come up.

use crate::{
    cleanup,
    models::Model,
    policy::{Event, Id},
    settings::Settings,
    split,
    vocabulary::Vocabulary,
};
use sherpa_onnx::{LinearResampler, OfflineRecognizer};
use std::{
    collections::HashMap,
    sync::mpsc::{Receiver, Sender, channel},
    thread,
};

/// What a model writes for sound it has no word for.
const UNKNOWN: &str = "<unk>";
/// What the user sees there instead, so that missing words don't go unnoticed.
const GAP: &str = "…";

fn mark_unknown(text: String) -> Result<String, String> {
    if !text.contains(UNKNOWN) {
        return Ok(text);
    }
    let mut text = text.replace(UNKNOWN, GAP);
    for gaps in ["… …", "……"] {
        while text.contains(gaps) {
            text = text.replace(gaps, GAP);
        }
    }
    if !text.contains(char::is_alphanumeric) {
        return Err("Couldn't make out the words. Try again.".into());
    }
    Ok(text)
}

pub enum Job {
    Settings(Box<Settings>),
    Audio(Id, u32, Vec<f32>),
    End(Id),
    Drop(Id),
}

/// One recording so far: sound still to be heard, at the models' rate, and the text of
/// what came before it.
#[derive(Default)]
struct Take {
    resampler: Option<LinearResampler>,
    samples: Vec<f32>,
    text: Vec<String>,
}

impl Take {
    fn finish(
        mut self,
        mut hear: impl FnMut(&[f32]) -> Result<String, String>,
    ) -> Result<String, String> {
        // The end message may be in the same batch as minutes of queued audio.
        // Slice in place so a long backlog is not copied again for each cut.
        let mut pending = self.samples.as_slice();
        while let Some(at) = split::cut(pending) {
            let (ready, rest) = pending.split_at(at);
            self.text.push(hear(ready)?);
            pending = rest;
        }
        self.text.push(hear(pending)?);
        self.text.retain(|t| !t.is_empty());
        Ok(self.text.join(" "))
    }

    fn add(&mut self, rate: u32, samples: &[f32]) -> Result<(), String> {
        if self.resampler.is_none() {
            let made = LinearResampler::create(rate as i32, split::RATE as i32);
            let made = made.ok_or("This microphone's sound can't be used.")?;
            // shortcut: sherpa-onnx 2.0.4 leaves its history uncleared when the first delivery is
            // shorter than its filter, and mixes that memory into the recording. 10 ms of silence
            // fills it. Remove once it ships kaldi-native-fbank 1.24.0.
            self.samples.extend(made.resample(&vec![0.0; rate as usize / 100], false));
            self.resampler = Some(made);
        }
        let resampler = self.resampler.as_ref().expect("just made");
        self.samples.extend(resampler.resample(samples, false));
        Ok(())
    }
}

pub struct Transcriber {
    recognizer: Result<OfflineRecognizer, String>,
    model: String,
    words: Vocabulary,
}

impl Transcriber {
    pub fn new(settings: &Settings) -> Self {
        let mut transcriber = Self {
            recognizer: Err("No speech model loaded.".into()),
            model: String::new(),
            words: Vocabulary::default(),
        };
        transcriber.configure(settings);
        transcriber
    }

    fn configure(&mut self, settings: &Settings) {
        self.words = settings.vocabulary();
        if self.recognizer.is_err() || self.model != settings.model {
            self.model = settings.model.clone();
            self.recognizer = load(&settings.model);
        }
    }

    pub fn ready(&self) -> Result<(), String> {
        self.recognizer.as_ref().map(|_| ()).map_err(Clone::clone)
    }

    fn hear(&self, samples: &[f32]) -> Result<String, String> {
        let recognizer = self.recognizer.as_ref().map_err(Clone::clone)?;
        if split::is_silent(samples) {
            return Ok(String::new());
        }
        let stream = recognizer.create_stream();
        stream.accept_waveform(split::RATE as i32, samples);
        recognizer.decode(&stream);
        let result = stream.get_result().ok_or("The speech model gave no answer.")?;
        Ok(result.text.trim().to_string())
    }

    /// Everything at once, for a file.
    pub fn transcribe(&self, samples: &[f32], rate: u32) -> Result<String, String> {
        let mut take = Take::default();
        take.add(rate, samples)?;
        self.complete(take)
    }

    fn advance(&self, take: &mut Take) -> Result<bool, String> {
        let Some(at) = split::cut(&take.samples) else { return Ok(false) };
        let rest = take.samples.split_off(at);
        let ready = std::mem::replace(&mut take.samples, rest);
        take.text.push(self.hear(&ready)?);
        Ok(true)
    }

    fn complete(&self, mut take: Take) -> Result<String, String> {
        let resampler = take.resampler.as_ref().ok_or("The microphone sent no sound.")?;
        take.samples.extend(resampler.resample(&[], true));
        let text = mark_unknown(take.finish(|samples| self.hear(samples))?)?;
        let language = (self.model == "moonshine-tiny").then_some("en");
        Ok(cleanup::clean(&text, &self.words, language))
    }
}

fn load(id: &str) -> Result<OfflineRecognizer, String> {
    let model = Model::find(id).ok_or("Choose a speech model in Settings.")?;
    if !model.is_installed() {
        return Err(format!("Download {} in Settings to start dictating.", model.name));
    }
    OfflineRecognizer::create(&model.config())
        .ok_or_else(|| format!("{} can't be loaded. Download it again in Settings.", model.name))
}

/// `loaded` hears whether dictation can start each time the settings change.
pub fn spawn(
    settings: Settings,
    events: Sender<Event>,
    loaded: impl Fn(Result<(), String>) + Send + 'static,
) -> Sender<Job> {
    let (sender, jobs) = channel();
    thread::Builder::new()
        .name("speech".into())
        .spawn(move || {
            let transcriber = Transcriber::new(&settings);
            loaded(transcriber.ready());
            run(transcriber, &jobs, &events, &loaded);
        })
        .expect("a thread");
    sender
}

fn run(
    mut transcriber: Transcriber,
    jobs: &Receiver<Job>,
    events: &Sender<Event>,
    loaded: &dyn Fn(Result<(), String>),
) {
    let mut takes: HashMap<Id, Result<Take, String>> = HashMap::new();
    while let Ok(first) = jobs.recv() {
        // Take in everything that has arrived first: a cancel must not wait behind audio.
        for job in std::iter::once(first).chain(jobs.try_iter()).collect::<Vec<_>>() {
            match job {
                Job::Settings(settings) => {
                    transcriber.configure(&settings);
                    loaded(transcriber.ready());
                }
                Job::Audio(id, rate, samples) => {
                    let take = takes.entry(id).or_insert_with(|| Ok(Take::default()));
                    if let Ok(open) = take
                        && let Err(why) = open.add(rate, &samples)
                    {
                        *take = Err(why);
                    }
                }
                Job::Drop(id) => {
                    takes.remove(&id);
                }
                Job::End(id) => {
                    let take = takes.remove(&id).unwrap_or_else(|| Ok(Take::default()));
                    let heard = take.and_then(|take| transcriber.complete(take));
                    if events.send(Event::Heard(id, heard)).is_err() {
                        return;
                    }
                }
            }
        }
        for take in takes.values_mut() {
            if let Ok(open) = take
                && let Err(why) = transcriber.advance(open)
            {
                *take = Err(why);
            }
        }
    }
}

#[test]
fn finishing_a_backlog_preserves_every_sample_in_bounded_chunks() {
    let samples = (0..61 * split::RATE).map(|i| i as f32).collect();
    let take = Take { samples, text: vec!["prefix".into()], ..Take::default() };
    let mut seen = 0;
    let result = take
        .finish(|chunk| {
            assert!(chunk.len() <= 28 * split::RATE);
            for &sample in chunk {
                assert_eq!(sample, seen as f32);
                seen += 1;
            }
            Ok(seen.to_string())
        })
        .unwrap();
    assert_eq!(seen, 61 * split::RATE);
    assert!(result.starts_with("prefix "));
    assert!(result.ends_with(&seen.to_string()));
}

#[test]
fn unknown_sound_is_a_visible_gap() {
    let shown = |text: &str| mark_unknown(text.into());
    assert_eq!(shown("Wait…… what?").unwrap(), "Wait…… what?");
    assert_eq!(shown("Meet me <unk><unk><unk> nine.").unwrap(), "Meet me … nine.");
    assert_eq!(shown("Meet me. <unk> <unk><unk> <unk>").unwrap(), "Meet me. …");
    assert!(shown(&UNKNOWN.repeat(42)).is_err());
    assert!(shown("<unk> <unk>.").is_err());
}

#[test]
fn a_tiny_first_delivery_brings_nothing_but_its_own_sound() {
    for rate in [8_000, 16_000, 44_100, 48_000, 96_000] {
        for first in 1..40 {
            // Memory the resampler is about to be given must not reach the recording.
            for size in 1..160 {
                drop(std::hint::black_box(vec![1.0e30_f32; size]));
            }
            let mut take = Take::default();
            take.add(rate, &vec![0.0; first]).unwrap();
            take.add(rate, &vec![0.0; rate as usize / 50]).unwrap();
            let heard = take.samples.iter().all(|&s| s == 0.0);
            assert!(heard, "{first} samples at {rate} Hz: {:?}", &take.samples[..8]);
        }
    }
}
