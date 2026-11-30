//! The call whose recording was stopped by hand, remembered through a restart of the app
//! (= the Mac's `StoppedCall`). A tester's log (Windows 0.1.2): stopped at 16:32, the app restarted at
//! 16:37 and 16:39 while the same Slack call went on, and each start recorded it again.
//!
//! Whether a call found after a restart IS the stopped one cannot be known (same program, nobody
//! watching meanwhile), so it is a matter of time: found right after the start (`AT_LAUNCH`) in the
//! same program, and the app saw the stopped call going on less than `REACH` before it started. Wrong
//! one way: a new call is passed over (the card says "recording stopped", Record is one click). Wrong
//! the other way: what the owner chose not to record is recorded — the worse, hence minutes.

/// Seconds after `seen` a call found at the start is taken for the stopped one.
pub const REACH: u64 = 15 * 60;
/// …and only when it is found this soon after the start: a later one began while the app watched.
pub const AT_LAUNCH: u64 = 20;
/// How often `seen` is written again while the stopped call goes on.
pub const BEAT: u64 = 30;

#[derive(Debug, PartialEq)]
pub struct StoppedCall {
    /// The program (`sources` id).
    pub source: String,
    /// When it was stopped, seconds since 1970 (for the log).
    pub stopped: u64,
    /// When the app last saw that call going on with its recording stopped, seconds since 1970.
    pub seen: u64,
}

impl StoppedCall {
    /// Is the call just found in `source` (at `now`, this run started at `launched`) the stopped one?
    pub fn is_still(&self, source: &str, launched: u64, now: u64) -> bool {
        source == self.source
            && now.saturating_sub(launched) <= AT_LAUNCH
            && launched.saturating_sub(self.seen) <= REACH
    }

    /// In the app's data: "slack 1764513145 1764513445" (the program, stopped, seen).
    pub fn to_text(&self) -> String {
        format!("{} {} {}", self.source, self.stopped, self.seen)
    }

    pub fn from_text(text: &str) -> Option<StoppedCall> {
        let mut words = text.split_whitespace();
        let call = StoppedCall { source: words.next()?.to_string(), stopped: words.next()?.parse().ok()?, seen: words.next()?.parse().ok()? };
        words.next().is_none().then_some(call)
    }
}

/// "16:32:25": the time of day of `secs` (since 1970) at `offset` seconds from UTC, as the log shows it.
pub fn clock(secs: u64, offset: i64) -> String {
    let t = (secs as i64 + offset).rem_euclid(86_400);
    format!("{:02}:{:02}:{:02}", t / 3_600, t / 60 % 60, t % 60)
}

#[cfg(test)]
mod tests {
    use super::*;

    const T: u64 = 1_764_513_145;

    fn stopped() -> StoppedCall {
        StoppedCall { source: "slack".into(), stopped: T - 60, seen: T }
    }

    #[test]
    fn the_same_call_after_a_restart_stays_stopped() {
        // The tester's: stopped 16:32:25, restarted 16:37, the call found a few seconds later.
        assert!(stopped().is_still("slack", T + 5 * 60, T + 5 * 60 + 3));
        assert!(stopped().is_still("slack", T + REACH, T + REACH + AT_LAUNCH));
    }

    #[test]
    fn not_after_the_reach_nor_another_program_nor_a_call_found_later() {
        assert!(!stopped().is_still("slack", T + REACH + 1, T + REACH + 2));
        assert!(!stopped().is_still("zoom", T + 60, T + 61));
        assert!(!stopped().is_still("slack", T + 60, T + 60 + AT_LAUNCH + 1));
        // A clock set back since: as if just seen (the safer way to be wrong).
        assert!(stopped().is_still("slack", T - 100, T - 99));
    }

    #[test]
    fn it_is_kept_as_one_line() {
        assert_eq!(StoppedCall::from_text(&stopped().to_text()), Some(stopped()));
        assert_eq!(StoppedCall::from_text("slack 1764513085 1764513145\r\n"), Some(stopped()));
        for broken in ["", "slack", "slack 1", "slack 1 x", "slack -1 2", "slack 1 2 3"] {
            assert_eq!(StoppedCall::from_text(broken), None, "{broken:?}");
        }
    }

    #[test]
    fn the_clock_is_the_local_time_of_day() {
        assert_eq!(clock(T, 0), "14:32:25");
        assert_eq!(clock(T, 2 * 3_600), "16:32:25");
        assert_eq!(clock(T, -15 * 3_600), "23:32:25"); // the day before
    }
}
