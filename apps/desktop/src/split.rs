//! Finds pauses, so a long dictation is transcribed while it is still being said and
//! only the last few seconds are left when the keys come up.

/// What the speech models take, in samples a second.
pub const RATE: usize = 16_000;
/// Shorter stretches wait: cutting often costs punctuation and capitals.
const SOFT_SECONDS: usize = 12;
/// The recogniser slows down and drops words on very long stretches, so cut by here.
const HARD_SECONDS: usize = 28;
const FRAMES_PER_SECOND: usize = 50;
/// A breath between sentences rather than a gap between words.
const PAUSE_FRAMES: usize = 20;
/// Below this even the loudest moment is room noise (about -50 dBFS).
const SILENCE: f32 = 0.003;

fn levels(samples: &[f32]) -> Vec<f32> {
    let rms =
        |frame: &[f32]| (frame.iter().map(|s| s * s).sum::<f32>() / frame.len() as f32).sqrt();
    samples.chunks(RATE / FRAMES_PER_SECOND).map(rms).collect()
}

/// Recognisers make words up from silence, so silence never reaches them.
pub fn is_silent(samples: &[f32]) -> bool {
    levels(samples).into_iter().all(|level| level < SILENCE)
}

/// Where the first part of a long recording can be cut off and transcribed.
pub fn cut(samples: &[f32]) -> Option<usize> {
    if samples.len() < SOFT_SECONDS * RATE {
        return None;
    }
    // More may have come in than one stretch can hold.
    let samples = &samples[..samples.len().min(HARD_SECONDS * RATE)];
    let levels = levels(samples);
    let mut sorted = levels.clone();
    sorted.sort_by(f32::total_cmp);
    let (floor, speech) = (sorted[sorted.len() / 10], sorted[sorted.len() * 9 / 10]);
    let quiet = floor + (speech - floor) * 0.1;

    // The last pause, after enough speech to make sense by itself.
    let earliest = SOFT_SECONDS / 2 * FRAMES_PER_SECOND;
    let mut run = 0;
    let mut pause = None;
    for (index, &level) in levels.iter().enumerate().skip(earliest) {
        run = if level <= quiet { run + 1 } else { 0 };
        if run >= PAUSE_FRAMES {
            pause = Some(index + 1 - run / 2);
        }
    }
    let frame = RATE / FRAMES_PER_SECOND;
    if let Some(pause) = pause {
        return Some(pause * frame);
    }
    if samples.len() < HARD_SECONDS * RATE {
        return None;
    }
    // Nobody paused: the quietest fifth of a second in the last ten.
    let from = levels.len() - 10 * FRAMES_PER_SECOND;
    let windows = levels[from..].windows(FRAMES_PER_SECOND / 5).enumerate();
    let loudness = |w: &[f32]| w.iter().sum::<f32>();
    let (at, _) = windows.min_by(|a, b| loudness(a.1).total_cmp(&loudness(b.1)))?;
    Some((from + at + FRAMES_PER_SECOND / 10) * frame)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tone(seconds: f32, level: f32) -> Vec<f32> {
        let count = (seconds * RATE as f32) as usize;
        (0..count).map(|i| (i as f32 * 0.2).sin() * level).collect()
    }
    fn seconds(samples: usize) -> f32 {
        samples as f32 / RATE as f32
    }

    #[test]
    fn short_dictations_stay_whole() {
        let speech = [tone(5.0, 0.3), tone(1.0, 0.001), tone(5.0, 0.3)].concat();
        assert_eq!(cut(&speech), None);
    }

    #[test]
    fn long_ones_are_cut_inside_the_last_pause() {
        let pause = tone(0.6, 0.001);
        let speech =
            [tone(7.0, 0.3), pause.clone(), tone(4.0, 0.3), pause, tone(2.0, 0.3)].concat();
        let at = seconds(cut(&speech).unwrap());
        assert!((11.7..12.1).contains(&at), "{at}");
    }

    #[test]
    fn a_gap_between_words_is_not_a_pause() {
        let words = [tone(0.4, 0.3), tone(0.1, 0.001)].concat();
        assert_eq!(cut(&words.repeat(40)), None);
        let at = cut(&words.repeat(60)).unwrap();
        assert!(seconds(at) > 18.0);
    }

    #[test]
    fn a_backlog_is_cut_into_stretches_the_model_can_take() {
        let speech = [tone(5.0, 0.3), tone(0.6, 0.001)].concat().repeat(12);
        let at = seconds(cut(&speech).unwrap());
        assert!((20.0..28.0).contains(&at), "{at}");
    }

    #[test]
    fn silence_is_not_speech() {
        assert!(is_silent(&tone(2.0, 0.002)));
        assert!(is_silent(&[]));
        assert!(!is_silent(&[tone(2.0, 0.001), tone(0.2, 0.05)].concat()));
    }
}
