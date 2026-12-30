//! Records the microphone only while asked to. Audio goes straight to the speech thread
//! and is never written to disk.

use crate::{
    policy::{Event, Id},
    speech::Job,
};
use cpal::{
    Data, ErrorKind, FromSample, Host, Sample, SampleFormat, SizedSample, Stream, StreamConfig,
    StreamInstant,
    traits::{DeviceTrait, HostTrait, StreamTrait},
};
use std::{
    sync::{
        Arc, Mutex,
        mpsc::{Sender, channel},
    },
    thread,
    time::{Duration, Instant},
};

/// People let go of the keys on the last syllable.
const TAIL: Duration = Duration::from_millis(80);
/// Sound takes time to arrive, from milliseconds to most of a second. It is waited for, up
/// to this long.
const LATEST: Duration = Duration::from_millis(1000);

pub enum Command {
    Start(Id, String),
    Finish(Id),
    Drop(Id),
}

/// PipeWire and PulseAudio answer within milliseconds when asked directly. Through ALSA,
/// their sound can come most of a second late.
fn host() -> Host {
    #[cfg(target_os = "linux")]
    if let Ok(host) = cpal::host_from_id(cpal::HostId::PulseAudio) {
        return host;
    }
    cpal::default_host()
}

/// An open microphone, and how far its sound has come in.
struct Recording {
    id: Id,
    stream: Stream,
    heard_until: Arc<Mutex<Option<StreamInstant>>>,
}

impl Recording {
    /// Returns when everything up to now has been heard.
    fn catch_up(&self) {
        let wanted = self.stream.now() + TAIL;
        let end = Instant::now() + LATEST;
        while Instant::now() < end && self.heard_until.lock().unwrap().is_none_or(|t| t < wanted) {
            thread::sleep(Duration::from_millis(4));
        }
    }
}

pub fn microphones() -> Vec<String> {
    let names = host().input_devices().map(|devices| {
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
            let mut open: Option<Recording> = None;
            while let Ok(command) = commands.recv() {
                match command {
                    Command::Start(id, name) => {
                        open = None;
                        match record(id, &name, events.clone(), speech.clone()) {
                            Ok(recording) => open = Some(recording),
                            Err(why) => _ = events.send(Event::CaptureFailed(id, why)),
                        }
                    }
                    Command::Finish(id) => {
                        if let Some(recording) = open.take_if(|open| open.id == id) {
                            recording.catch_up();
                        }
                        _ = speech.send(Job::End(id));
                    }
                    Command::Drop(id) => {
                        open.take_if(|open| open.id == id);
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
) -> Result<Recording, String> {
    let host = host();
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

    #[allow(unused_mut)]
    let mut config: StreamConfig = config.into();
    // Without a size, PulseAudio picks one that is far too big for this.
    #[cfg(target_os = "linux")]
    if host.id() == cpal::HostId::PulseAudio {
        config.buffer_size = cpal::BufferSize::Fixed(rate / 50);
    }

    let heard_until = Arc::new(Mutex::new(None));
    let until = Arc::clone(&heard_until);
    let failed = events.clone();
    let mut started = false;
    let stream = device
        .build_input_stream_raw(
            config,
            format,
            move |data, info| {
                if !std::mem::replace(&mut started, true) {
                    _ = events.send(Event::CaptureStarted(id));
                }
                let samples = mono(data, channels);
                let length = Duration::from_secs_f64(samples.len() as f64 / f64::from(rate));
                _ = speech.send(Job::Audio(id, rate, samples));
                *until.lock().unwrap() = Some(info.timestamp().capture + length);
            },
            move |error| {
                // CPAL reports DeviceChanged only after a successful reroute. WASAPI
                // invalidation and device loss are terminal, so finish the buffered take.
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
    Ok(Recording { id, stream, heard_until })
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
