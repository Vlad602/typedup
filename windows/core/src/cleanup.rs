//! "Delete old recordings" (Settings): which recordings are old enough to go to the Recycle Bin. The
//! Mac's `OldRecordings`, same ages and same rule; the app (`cleanup.rs`) moves the files.

use std::path::{Path, PathBuf};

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

/// The recordings to move: `due` among the files the app named itself (`folders::app_named`, an
/// `.m4a` called "Meeting YYYY-MM-DD, HH.MM"); any other file, `.txt` included, is never chosen — a
/// transcript goes only beside its chosen recording. `files`: (path, start in ms since 1970).
pub fn old_recordings(files: &[(PathBuf, u64)], days: u32, now_ms: u64, keep: &[PathBuf]) -> Vec<PathBuf> {
    let ours: Vec<(PathBuf, u64)> = files.iter().filter(|(path, _)| crate::folders::app_named(path)).cloned().collect();
    due(&ours, days, now_ms, keep)
}

/// A file "Delete old recordings" moved to the Recycle Bin: (path, size in bytes, when in ms since
/// 1970). Put back from there, it keeps its old start and would go again within the hour; known by path
/// and size, it is left alone (the Mac's `OldRecordings.Trashed`).
pub type Trashed = (PathBuf, u64, u64);

pub const REMEMBER_DAYS: u64 = 120;

/// The list without what is older than `REMEMBER_DAYS`.
pub fn pruned(trashed: Vec<Trashed>, now_ms: u64) -> Vec<Trashed> {
    let cutoff = now_ms.saturating_sub(REMEMBER_DAYS * DAY_MS);
    trashed.into_iter().filter(|(_, _, at)| *at >= cutoff).collect()
}

/// This file went to the Recycle Bin by the cleanup before (and was put back since).
pub fn was_trashed(path: &Path, size: u64, trashed: &[Trashed]) -> bool {
    trashed.iter().any(|(p, s, _)| p == path && *s == size)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_file_put_back_is_known_and_forgotten_after_120_days() {
        let trashed = vec![(PathBuf::from("/r/a.m4a"), 100, ago(10.0)), (PathBuf::from("/r/b.m4a"), 200, ago(121.0))];
        assert!(was_trashed(Path::new("/r/a.m4a"), 100, &trashed));
        assert!(!was_trashed(Path::new("/r/a.m4a"), 101, &trashed)); // same name, another file
        assert!(!was_trashed(Path::new("/r/c.m4a"), 100, &trashed));
        assert_eq!(pruned(trashed.clone(), NOW), [trashed[0].clone()]);
    }

    #[test]
    fn only_files_the_app_named_itself() {
        let old = ago(30.0);
        let at = |name: &str| PathBuf::from(r"D:\Calls").join(name);
        let files = [
            (at("Meeting 2026-10-01, 09.00.m4a"), old),
            (at("Meeting 2026-10-01, 09.00 (2).m4a"), old),
            (at("Interview.m4a"), old),
            (at("Meeting with Anna.m4a"), old),
            (at("Meeting 2026-10-02, 10.00.txt"), old), // a transcript whose recording is gone
            (at("Meeting 2026-11-29, 09.00.m4a"), ago(1.0)),
        ];
        assert_eq!(old_recordings(&files, 7, NOW, &[]), [at("Meeting 2026-10-01, 09.00.m4a"), at("Meeting 2026-10-01, 09.00 (2).m4a")]);
        assert_eq!(old_recordings(&files, 7, NOW, &[at("Meeting 2026-10-01, 09.00.m4a")]), [at("Meeting 2026-10-01, 09.00 (2).m4a")]);
        assert!(old_recordings(&files, 0, NOW, &[]).is_empty());
    }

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
