//! The microphone's level in the mix (≈ the Mac's `CallMixer.MicLevel`, which is WebRTC AGC2): a quiet
//! voice is brought up toward the other side, slowly, and only while it speaks. Only the MIX gets this
//! (invariant 13): tracks 2 and 3 stay raw, and the transcription reads the raw sides.
//!
//! A tester's call (Windows 0.1.2): the other side peaked at −10 dBFS, the microphone at −22 dBFS —
//! the owner's own voice was hard to hear in the recording.
//!
//! Per 10 ms frame of the microphone: its level; a frame well above the room's noise floor is speech
//! (digital silence — before the first packet, a stall filled with zeros — does not move the floor,
//! and the floor never goes below `FLOOR_MIN`). No echo cancelling on Windows yet (WebRTC, stage W2):
//! with speakers the microphone hears the other side, so while the other side sounds a frame is the
//! owner's speech only when it is `OVER_FAR` dB louder than the other side — echo is not raised;
//! the speech level, smoothed, gives the gain that would bring it to `TARGET`, between 0 and `MAX`;
//! the gain goes there at most `UP` / `DOWN` dB a frame and is ramped sample by sample, so it never
//! steps. Not speech: the gain stays where it is — a pause or the room is not pumped up. The sum is
//! soft-limited above `KNEE`: a loud voice never clips. Nothing is allocated or locked per sample.

/// The speech level the microphone is brought toward, dBFS RMS.
pub const TARGET: f32 = -20.0;
/// The most it is raised, dB (as AGC2's digital gain).
pub const MAX: f32 = 18.0;
/// 10 ms at 48 kHz.
const FRAME: usize = 480;
/// Rise and fall a frame, dB: 5 dB and 10 dB a second — over seconds of speech, not syllables.
const UP: f32 = 0.05;
const DOWN: f32 = 0.1;
/// A frame is speech when it is this far above the noise floor, and above `QUIETEST`.
const ABOVE_FLOOR: f32 = 10.0;
const QUIETEST: f32 = -55.0;
/// The noise floor follows a quieter frame at once, a louder one at 1 dB a second; never below
/// `FLOOR_MIN`, and a frame under `DIGITAL_ZERO` (1 LSB is −96 dBFS) is not room noise at all.
const FLOOR_RISE: f32 = 0.01;
const FLOOR_MIN: f32 = -70.0;
const DIGITAL_ZERO: f32 = -90.0;
/// While the other side is above `QUIETEST`, the microphone must be this much louder to be speech.
const OVER_FAR: f32 = 6.0;
/// Of the speech level, a frame's share (≈ 0.2 s of speech).
const SMOOTH: f32 = 0.05;
/// Above this (of full scale) the sum is bent smoothly toward full scale, never past it.
const KNEE: f32 = 0.8;

pub struct MicLevel {
    gain: f32,     // linear, now
    step: f32,     // linear, added each sample over this frame
    gain_db: f32,  // where the ramp ends
    floor: f32,    // dBFS
    speech: Option<f32>, // dBFS, smoothed
    power: f32,
    far_power: f32,
    count: usize,
    speech_frames: u64,
    gain_sum: f64, // dB, over speech frames
    gain_max: f32,
}

impl Default for MicLevel {
    fn default() -> Self {
        MicLevel { gain: 1.0, step: 0.0, gain_db: 0.0, floor: 0.0, speech: None, power: 0.0, far_power: 0.0, count: 0, speech_frames: 0, gain_sum: 0.0, gain_max: 0.0 }
    }
}

impl MicLevel {
    /// Track 1 of a block, as the Mac's file has it (1 the mix, 2 the microphone, 3 the system sound —
    /// the order is a contract): the microphone, brought up, plus the other side, soft-limited.
    /// Echo cancelling comes with WebRTC (stage W2).
    pub fn mix(&mut self, mic: &[i16], system: &[i16]) -> Vec<i16> {
        mic.iter()
            .zip(system)
            .map(|(&m, &s)| {
                let (m, s) = (m as f32 / 32_768.0, s as f32 / 32_768.0);
                let out = soft_limit(m * self.gain + s);
                self.gain += self.step;
                self.power += m * m;
                self.far_power += s * s;
                self.count += 1;
                if self.count == FRAME {
                    self.frame();
                }
                (out * 32_768.0).round().clamp(-32_768.0, 32_767.0) as i16
            })
            .collect()
    }

    /// The gain now, dB.
    pub fn gain_db(&self) -> f32 {
        20.0 * self.gain.log10()
    }

    /// Over the recording, dB: the average gain while the microphone spoke, and the most.
    pub fn summary(&self) -> (f32, f32) {
        let average = if self.speech_frames == 0 { 0.0 } else { (self.gain_sum / self.speech_frames as f64) as f32 };
        (average, self.gain_max)
    }

    fn frame(&mut self) {
        let level = 10.0 * (self.power / FRAME as f32 + 1e-12).log10();
        let far = 10.0 * (self.far_power / FRAME as f32 + 1e-12).log10();
        (self.power, self.far_power, self.count) = (0.0, 0.0, 0);
        let speaking = level > QUIETEST && level > self.floor + ABOVE_FLOOR && (far < QUIETEST || level >= far + OVER_FAR);
        if level > DIGITAL_ZERO {
            self.floor = if level < self.floor { level.max(FLOOR_MIN) } else { self.floor + FLOOR_RISE };
        }
        // The ramp to the last goal is done: start the next one from exactly there.
        self.gain = db_to_gain(self.gain_db);
        if speaking {
            let speech = self.speech.map_or(level, |s| s + (level - s) * SMOOTH);
            self.speech = Some(speech);
            let goal = (TARGET - speech).clamp(0.0, MAX);
            self.gain_db += (goal - self.gain_db).clamp(-DOWN, UP);
            self.speech_frames += 1;
            self.gain_sum += self.gain_db as f64;
            self.gain_max = self.gain_max.max(self.gain_db);
        }
        self.step = (db_to_gain(self.gain_db) - self.gain) / FRAME as f32;
    }
}

fn db_to_gain(db: f32) -> f32 {
    10f32.powf(db / 20.0)
}

/// Below `KNEE` as is; above it bent by tanh, which leaves the knee at slope 1 and stays under 1.
fn soft_limit(x: f32) -> f32 {
    let a = x.abs();
    if a <= KNEE {
        return x;
    }
    x.signum() * (KNEE + (1.0 - KNEE) * ((a - KNEE) / (1.0 - KNEE)).tanh())
}

#[cfg(test)]
mod tests {
    use super::*;

    const RATE: usize = 48_000;

    /// "Speech": a 200 Hz tone of `rms` dBFS in syllables (150 ms on, 100 ms off), over room noise
    /// of `noise` dBFS — a pseudo-random hiss, the same every run.
    fn speech(seconds: f32, rms: f32, noise: f32) -> Vec<i16> {
        let (a, n) = (db_to_gain(rms) * 2f32.sqrt(), db_to_gain(noise) * 3f32.sqrt());
        let mut seed = 1u32;
        (0..(seconds * RATE as f32) as usize)
            .map(|i| {
                seed = seed.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
                let hiss = (seed >> 8) as f32 / (1 << 23) as f32 - 1.0;
                let on = (i % 12_000) < 7_200;
                let tone = if on { a * (i as f32 * 200.0 * std::f32::consts::TAU / RATE as f32).sin() } else { 0.0 };
                ((tone + n * hiss) * 32_767.0) as i16
            })
            .collect()
    }

    fn rms_db(x: &[i16]) -> f32 {
        let p = x.iter().map(|&v| (v as f32 / 32_768.0).powi(2)).sum::<f32>() / x.len() as f32;
        10.0 * p.log10()
    }

    fn silent(len: usize) -> Vec<i16> {
        vec![0; len]
    }

    #[test]
    fn quiet_speech_gets_louder() {
        let mic = speech(20.0, -38.0, -70.0);
        let mut level = MicLevel::default();
        let out = level.mix(&mic, &silent(mic.len()));
        let tail = mic.len() - 5 * RATE; // the last 5 s, the gain settled
        let raised = rms_db(&out[tail..]) - rms_db(&mic[tail..]);
        assert!(raised > 15.0, "raised {raised} dB");
        assert!((level.gain_db() - MAX).abs() < 0.01, "gain {}", level.gain_db());
        let (average, max) = level.summary();
        assert!(average > 5.0 && average <= max && (max - MAX).abs() < 0.01, "{average} {max}");
    }

    #[test]
    fn speech_at_the_target_is_raised_only_a_little() {
        let mic = speech(20.0, -24.0, -70.0); // syllables: the RMS while on is the tone's
        let mut level = MicLevel::default();
        level.mix(&mic, &silent(mic.len()));
        assert!(level.gain_db() > 2.0 && level.gain_db() < 6.0, "gain {}", level.gain_db());
    }

    #[test]
    fn silence_and_room_noise_are_not_pumped() {
        let mut level = MicLevel::default();
        let noise = speech(20.0, -200.0, -50.0); // a hiss only, loud for a room
        let out = level.mix(&noise, &silent(noise.len()));
        assert_eq!(level.gain_db(), 0.0);
        assert_eq!(out, noise);
        level.mix(&silent(10 * RATE), &silent(10 * RATE));
        assert_eq!(level.gain_db(), 0.0);
        assert_eq!(level.summary(), (0.0, 0.0));
    }

    #[test]
    fn room_noise_after_digital_silence_is_not_pumped() {
        let mut level = MicLevel::default();
        level.mix(&silent(5 * RATE), &silent(5 * RATE)); // before the first packet, a stall
        let noise = speech(20.0, -200.0, -50.0);
        level.mix(&noise, &silent(noise.len()));
        assert_eq!(level.gain_db(), 0.0);
        assert!(level.floor > -52.0, "floor {}", level.floor);
    }

    #[test]
    fn the_other_side_in_the_microphone_is_not_raised() {
        // Speakers: the microphone hears the other side 15 dB down (echo), no one speaks in the room.
        let far = speech(20.0, -20.0, -70.0);
        let echo: Vec<i16> = far.iter().map(|&v| (v as f32 * db_to_gain(-15.0)) as i16).collect();
        let mut level = MicLevel::default();
        level.mix(&echo, &far);
        assert_eq!(level.gain_db(), 0.0);
        // The owner speaks while the other side is silent: raised.
        let near = speech(10.0, -38.0, -70.0);
        level.mix(&near, &silent(near.len()));
        assert!(level.gain_db() > 10.0, "gain {}", level.gain_db());
    }

    #[test]
    fn a_pause_keeps_the_gain() {
        let mut level = MicLevel::default();
        let mic = speech(10.0, -38.0, -70.0);
        level.mix(&mic, &silent(mic.len()));
        let before = level.gain_db();
        let room = speech(10.0, -200.0, -70.0);
        level.mix(&room, &silent(room.len()));
        assert!((level.gain_db() - before).abs() < 0.01, "{before} → {}", level.gain_db());
    }

    #[test]
    fn loud_speech_is_not_raised_nor_clipped() {
        let mic = speech(10.0, -6.0, -70.0);
        let other = speech(10.0, -4.0, -70.0);
        let mut level = MicLevel::default();
        let out = level.mix(&mic, &other);
        assert_eq!(level.gain_db(), 0.0);
        let (low, high) = (*out.iter().min().unwrap(), *out.iter().max().unwrap());
        assert!(low > i16::MIN && high < i16::MAX, "{low} {high}");
        assert!(high > 30_000, "the limit bends the peaks, it does not halve them: {high}");
        // Under the knee the mix is the plain sum, as before.
        let quiet = level.mix(&[1_000, -2_000], &[500, 500]);
        assert_eq!(quiet, [1_500, -1_500]);
    }

    #[test]
    fn the_gain_changes_smoothly() {
        let mic = speech(20.0, -45.0, -70.0);
        let mut level = MicLevel::default();
        let mut last = level.gain;
        for chunk in mic.chunks(331) {
            // Sample by sample through every block, whatever its length.
            for &v in chunk {
                level.mix(&[v], &[0]);
                assert!((level.gain - last).abs() < 1e-3, "{last} → {}", level.gain);
                last = level.gain;
            }
        }
        assert!(level.gain_db() > 10.0);
    }

    #[test]
    fn the_soft_limit_stays_under_full_scale_and_is_continuous() {
        assert_eq!(soft_limit(0.5), 0.5);
        assert!(soft_limit(5.0) <= 1.0 && soft_limit(-5.0) >= -1.0 && soft_limit(1.0) < 1.0);
        assert!((soft_limit(KNEE + 1e-4) - (KNEE + 1e-4)).abs() < 1e-5);
    }
}
