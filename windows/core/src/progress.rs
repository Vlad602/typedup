//! How far a transcription is: the worker's lines and the share of the whole job (`worker.rs`).
//! The worker writes `progress <side> <side's percent> <overall percent>` on stderr; the app reads it
//! into what the main window shows. Overall: the sides Whisper reads, weighted by their audio length.

const PREFIX: &str = "progress ";

/// The worker's line.
pub fn line(side: &str, percent: u8, overall: u8) -> String {
    format!("{PREFIX}{side} {percent} {overall}")
}

/// (side, side's percent, overall percent) of a worker's line; None: some other line.
pub fn parse(line: &str) -> Option<(&str, u8, u8)> {
    let mut words = line.trim_end().strip_prefix(PREFIX)?.split(' ');
    let side = words.next().filter(|s| !s.is_empty())?;
    let percent: u8 = words.next()?.parse().ok()?;
    let overall: u8 = words.next()?.parse().ok()?;
    (words.next().is_none() && percent <= 100 && overall <= 100).then_some((side, percent, overall))
}

/// The whole job's percent when a side of `seconds` is `percent` done, `before` seconds of sides done
/// ahead of it, `total` seconds of all the sides read.
pub fn overall(before: f64, seconds: f64, total: f64, percent: i32) -> u8 {
    if total <= 0.0 {
        return 0;
    }
    let done = before + seconds * percent.clamp(0, 100) as f64 / 100.0;
    (100.0 * done / total).floor().clamp(0.0, 100.0) as u8
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_line_reads_back() {
        assert_eq!(parse(&line("call", 45, 72)), Some(("call", 45, 72)));
        assert_eq!(parse("progress room 0 0\r"), Some(("room", 0, 0)));
    }

    #[test]
    fn other_lines_are_not_progress() {
        for other in ["by side: talk room 12 s, call 30 s", "progress", "progress call", "progress call 45", "progress call x 3",
            "progress call 101 50", "progress call 45 72 9", "progress  45 72", "room: progress call 45 72"]
        {
            assert_eq!(parse(other), None, "{other}");
        }
    }

    #[test]
    fn sides_weigh_by_their_length() {
        // Room 300 s, call 900 s: the room done is a quarter of the job.
        assert_eq!(overall(0.0, 300.0, 1200.0, 100), 25);
        assert_eq!(overall(0.0, 300.0, 1200.0, 50), 12);
        assert_eq!(overall(300.0, 900.0, 1200.0, 0), 25);
        assert_eq!(overall(300.0, 900.0, 1200.0, 50), 62);
        assert_eq!(overall(300.0, 900.0, 1200.0, 100), 100);
        // One side only: its own percent.
        assert_eq!(overall(0.0, 600.0, 600.0, 45), 45);
    }

    #[test]
    fn odd_numbers_stay_in_range() {
        assert_eq!(overall(0.0, 0.0, 0.0, 50), 0);
        assert_eq!(overall(0.0, 600.0, 600.0, -3), 0);
        assert_eq!(overall(0.0, 600.0, 600.0, 140), 100);
    }
}
