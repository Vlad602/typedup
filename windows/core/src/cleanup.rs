//! "Delete old recordings" (Settings): which recordings are old enough to go to the Recycle Bin. The
//! Mac's `OldRecordings`, same ages and same rule; the app (`cleanup.rs`) moves the files.

/// The ages offered, in days. Anything else (none = off) selects nothing.
pub const AGES: [u32; 4] = [7, 14, 30, 90];

const DAY_MS: u64 = 86_400_000;

/// The recordings that started more than `days` days before `now_ms`, leaving out `keep` (being
/// transcribed, waiting for it). Times in milliseconds since 1970. Oldest first.
pub fn due<T: Clone + PartialEq>(recordings: &[(T, u64)], days: u32, now_ms: u64, keep: &[T]) -> Vec<T> {
    if !AGES.contains(&days) {
        return Vec::new();
    }
    let Some(cutoff) = now_ms.checked_sub(days as u64 * DAY_MS) else { return Vec::new() };
    let mut old: Vec<&(T, u64)> = recordings.iter().filter(|(id, started)| *started < cutoff && !keep.contains(id)).collect();
    old.sort_by_key(|(_, started)| *started);
    old.into_iter().map(|(id, _)| id.clone()).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    const NOW: u64 = 1_800_000_000_000;
    fn ago(days: f64) -> u64 {
        NOW - (days * DAY_MS as f64) as u64
    }
    fn list() -> Vec<(&'static str, u64)> {
        vec![
            ("today", ago(0.1)),
            ("six", ago(6.9)),
            ("seven-exact", ago(7.0)),
            ("seven-and-a-bit", ago(7.01)),
            ("ten", ago(10.0)),
            ("forty", ago(40.0)),
            ("future", NOW + 3_600_000), // a clock set back since: never old
        ]
    }

    #[test]
    fn only_older_than_the_cutoff_oldest_first() {
        assert_eq!(due(&list(), 7, NOW, &[]), ["forty", "ten", "seven-and-a-bit"]);
        assert_eq!(due(&list(), 14, NOW, &[]), ["forty"]);
        assert_eq!(due(&list(), 30, NOW, &[]), ["forty"]);
        assert!(due(&list(), 90, NOW, &[]).is_empty());
    }

    #[test]
    fn an_age_not_offered_selects_nothing() {
        assert!(due(&list(), 0, NOW, &[]).is_empty());
        assert!(due(&list(), 1, NOW, &[]).is_empty());
        assert!(due(&list(), 7, 1_000, &[]).is_empty()); // a clock near 1970
    }

    #[test]
    fn kept_ones_are_left() {
        assert_eq!(due(&list(), 7, NOW, &["ten", "forty"]), ["seven-and-a-bit"]);
    }
}
