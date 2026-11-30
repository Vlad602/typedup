//! One audio stream laid on the recording's clock — the Mac's `MicAlignment` (by timestamps, not by
//! counting samples), applied to both streams: on Windows the other side's stream is not continuous
//! either (loopback sends nothing while nothing plays), so neither can be the file's clock. The clock
//! is the system's (QPC, in 100 ns), index 0 = the recording's start, 48 kHz mono.
//!
//! Each packet goes where its timestamp says: a gap before it is filled with silence, an overlap is cut
//! from its head; within 1 ms nothing moves (the Mac's tolerance). A stream that sends nothing (silence,
//! a stalled device) is padded up to "now" by the recorder, so the tracks keep pace with the call.

use std::collections::VecDeque;

pub const RATE: i64 = 48_000;
const TOLERANCE: i64 = RATE / 1000;
/// Further than this, the timestamps are not on one clock: packets are then just appended (as the
/// Mac turns its alignment off).
const INSANE: i64 = RATE * 10;

/// 100 ns ticks → a sample index (rounded to the nearest).
pub fn index_at(ticks: i64) -> i64 {
    (ticks as i128 * RATE as i128 + 5_000_000).div_euclid(10_000_000) as i64
}

/// A sample index → 100 ns ticks, for the writer's timestamps.
pub fn ticks_at(index: i64) -> i64 {
    (index as i128 * 10_000_000 / RATE as i128) as i64
}

#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct Moves {
    pub filled: u64,
    pub filled_samples: u64,
    pub cut: u64,
    pub cut_samples: u64,
    pub off_clock: bool,
}

#[derive(Debug)]
pub struct Track {
    start: i64,
    queue: VecDeque<i16>,
    /// Index of the sample after the last one placed.
    end: i64,
    pub moves: Moves,
}

impl Track {
    /// `start`: the recording's start, in 100 ns ticks.
    pub fn new(start: i64) -> Self {
        Track { start, queue: VecDeque::new(), end: 0, moves: Moves::default() }
    }

    pub fn end(&self) -> i64 {
        self.end
    }

    /// A packet whose first sample was taken at `time` (100 ns ticks).
    pub fn place(&mut self, time: i64, samples: &[i16]) {
        let at = index_at(time - self.start);
        let d = at - self.end;
        let mut samples = samples;
        if d.abs() > INSANE || self.moves.off_clock {
            self.moves.off_clock = true;
        } else if d > TOLERANCE {
            self.pad(d);
            self.moves.filled += 1;
            self.moves.filled_samples += d as u64;
        } else if d < -TOLERANCE {
            let cut = ((-d) as usize).min(samples.len());
            samples = &samples[cut..];
            self.moves.cut += 1;
            self.moves.cut_samples += cut as u64;
        }
        self.queue.extend(samples);
        self.end += samples.len() as i64;
    }

    /// Silence up to `index` (a stream that has sent nothing for a while).
    pub fn pad_to(&mut self, index: i64) {
        if index > self.end {
            self.pad(index - self.end);
        }
    }

    fn pad(&mut self, count: i64) {
        self.queue.extend(std::iter::repeat_n(0, count as usize));
        self.end += count;
    }

    /// The next `count` samples (all of them must be there: `count` ≤ what was placed and not taken).
    pub fn take(&mut self, count: usize) -> Vec<i16> {
        self.queue.drain(..count).collect()
    }

    pub fn waiting(&self) -> usize {
        self.queue.len()
    }
}

/// The three tracks of one block, as the Mac's file has them: 1 the mix, 2 the microphone, 3 the
/// system sound (the order is a contract). The mix is a plain sum here; echo cancelling and the
/// rest come with WebRTC (stage W2).
pub fn mix(mic: &[i16], system: &[i16]) -> Vec<i16> {
    mic.iter().zip(system).map(|(&m, &s)| (m as i32 + s as i32).clamp(i16::MIN as i32, i16::MAX as i32) as i16).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    const MS: i64 = 10_000; // 100 ns ticks in a millisecond

    #[test]
    fn packets_land_where_their_time_says() {
        let mut t = Track::new(1_000 * MS);
        t.place(1_000 * MS, &[1; 480]); // 0..10 ms
        t.place(1_010 * MS, &[2; 480]); // right after: nothing moves
        assert_eq!((t.end(), t.moves.clone()), (960, Moves::default()));
        t.place(1_030 * MS, &[3; 480]); // starts at 30 ms, the track is at 20: 10 ms of silence first
        assert_eq!(t.end(), 960 + 480 + 480);
        assert_eq!((t.moves.filled, t.moves.filled_samples), (1, 480));
        let all = t.take(t.waiting());
        assert_eq!(&all[955..965], &[2, 2, 2, 2, 2, 0, 0, 0, 0, 0]);
        assert_eq!((all[1439], all[1440]), (0, 3));
    }

    #[test]
    fn an_overlap_is_cut_and_a_small_drift_left_alone() {
        let mut t = Track::new(0);
        t.place(0, &[1; 480]);
        t.place(5 * MS, &[2; 480]); // starts 5 ms early: its first 240 samples overlap
        assert_eq!(t.end(), 480 + 240);
        assert_eq!((t.moves.cut, t.moves.cut_samples), (1, 240));
        t.place(15 * MS + 5_000, &[3; 480]); // 0.5 ms off: within tolerance
        assert_eq!(t.end(), 720 + 480);
        assert_eq!(t.moves.filled, 0);
    }

    #[test]
    fn a_packet_from_before_the_start_keeps_only_what_is_after_it() {
        let mut t = Track::new(100 * MS);
        t.place(95 * MS, &[7; 480]); // 5 ms before the start
        assert_eq!(t.end(), 240);
    }

    #[test]
    fn padding_and_clocks() {
        let mut t = Track::new(0);
        t.pad_to(100);
        t.pad_to(50); // never backwards
        assert_eq!(t.end(), 100);
        t.place(3_600 * 1_000 * MS, &[1; 10]); // an hour away: not one clock, appended as is
        assert!(t.moves.off_clock);
        assert_eq!(t.end(), 110);
        assert_eq!(index_at(10 * MS), 480);
        assert_eq!(ticks_at(480), 10 * MS);
    }

    #[test]
    fn the_mix_is_a_clamped_sum() {
        assert_eq!(mix(&[1, 30_000, -30_000], &[2, 10_000, -10_000]), vec![3, 32_767, -32_768]);
    }
}
