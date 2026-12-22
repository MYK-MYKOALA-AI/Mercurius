//! Records the microphone only while asked to. Audio goes straight to the speech thread
//! and is never written to disk.

use crate::{
    policy::{Event, Id},
    speech::Job,
};
use cpal::{
    Data, ErrorKind, FromSample, Sample, SampleFormat, SizedSample, Stream,
    traits::{DeviceTrait, HostTrait, StreamTrait},
};
use std::{
    sync::mpsc::{Sender, channel},
    thread,
    time::Duration,
};

/// People let go of the keys on the last syllable, and sound is still on its way in.
const TAIL: Duration = Duration::from_millis(120);

pub enum Command {
    Start(Id, String),
    Finish(Id),
    Drop(Id),
}

pub fn microphones() -> Vec<String> {
    let names = cpal::default_host().input_devices().map(|devices| {
        devices.filter_map(|d| Some(d.description().ok()?.name().to_string())).collect()
    });
    let mut names: Vec<String> = names.unwrap_or_default();
    names.sort();
    names.dedup();
    names
}

pub fn spawn(events: Sender<Event>, speech: Sender<Job>) -> Sender<Command> {
    let (sender, commands) = channel();
    thread::Builder::new()
        .name("microphone".into())
        .spawn(move || {
            let mut open: Option<(Id, Stream)> = None;
            while let Ok(command) = commands.recv() {
                match command {
                    Command::Start(id, name) => {
                        open = None;
                        match record(id, &name, events.clone(), speech.clone()) {
                            Ok(stream) => open = Some((id, stream)),
                            Err(why) => _ = events.send(Event::CaptureFailed(id, why)),
                        }
                    }
                    Command::Finish(id) => {
                        if open.as_ref().is_some_and(|(current, _)| *current == id) {
                            thread::sleep(TAIL);
                            open = None;
                        }
                        _ = speech.send(Job::End(id));
                    }
                    Command::Drop(id) => {
                        if open.as_ref().is_some_and(|(current, _)| *current == id) {
                            open = None;
                        }
                        _ = speech.send(Job::Drop(id));
                    }
                }
            }
            drop(open);
        })
        .expect("a thread");
    sender
}

fn record(
    id: Id,
    name: &str,
    events: Sender<Event>,
    speech: Sender<Job>,
) -> Result<Stream, String> {
    let host = cpal::default_host();
    let device = if name.is_empty() {
        host.default_input_device().ok_or("No microphone found.")?
    } else {
        // Never another microphone than the one chosen.
        let named = |d: &cpal::Device| d.description().is_ok_and(|x| x.name() == name);
        let mut devices = host.input_devices().map_err(|e| format!("No microphone: {e}"))?;
        devices.find(named).ok_or_else(|| format!("{name} isn't connected."))?
    };
    let config = device.default_input_config().map_err(|e| format!("No microphone: {e}"))?;
    let (format, rate) = (config.sample_format(), config.sample_rate());
    let channels = usize::from(config.channels()).max(1);

    let failed = events.clone();
    let mut started = false;
    let stream = device
        .build_input_stream_raw(
            config.into(),
            format,
            move |data, _| {
                if !std::mem::replace(&mut started, true) {
                    _ = events.send(Event::CaptureStarted(id));
                }
                _ = speech.send(Job::Audio(id, rate, mono(data, channels)));
            },
            move |error| {
                use ErrorKind::{DeviceChanged, RealtimeDenied, Xrun};
                if !matches!(error.kind(), DeviceChanged | RealtimeDenied | Xrun) {
                    let why = format!("The microphone stopped: {error}");
                    _ = failed.send(Event::CaptureFailed(id, why));
                }
            },
            None,
        )
        .map_err(|e| format!("The microphone can't be opened: {e}"))?;
    stream.play().map_err(|e| format!("The microphone can't be started: {e}"))?;
    Ok(stream)
}

fn mono(data: &Data, channels: usize) -> Vec<f32> {
    fn mix<T: SizedSample>(data: &Data, channels: usize) -> Vec<f32>
    where
        f32: FromSample<T>,
    {
        let samples = data.as_slice::<T>().unwrap_or_default();
        let average =
            |frame: &[T]| frame.iter().map(|&s| f32::from_sample(s)).sum::<f32>() / channels as f32;
        samples.chunks_exact(channels).map(average).collect()
    }
    match data.sample_format() {
        SampleFormat::F32 => mix::<f32>(data, channels),
        SampleFormat::F64 => mix::<f64>(data, channels),
        SampleFormat::I8 => mix::<i8>(data, channels),
        SampleFormat::I16 => mix::<i16>(data, channels),
        SampleFormat::I24 => mix::<cpal::I24>(data, channels),
        SampleFormat::I32 => mix::<i32>(data, channels),
        SampleFormat::U8 => mix::<u8>(data, channels),
        SampleFormat::U16 => mix::<u16>(data, channels),
        // Rare enough to be reported as silence ("No speech heard") rather than guessed at.
        _ => vec![0.0; data.len() / channels],
    }
}
