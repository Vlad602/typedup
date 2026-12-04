//! Where the recordings are: the folder new ones go to, the default one, and every folder recordings
//! went to before the folder was changed in Settings. No list of recordings beside the files: these
//! folders are the list. A folder not there now (a drive unplugged) is passed over, not an error.

use std::path::{Path, PathBuf};

/// Each folder once, in the order given; the first spelling of a folder is the one kept.
pub fn distinct(folders: impl IntoIterator<Item = PathBuf>) -> Vec<PathBuf> {
    let mut all: Vec<PathBuf> = Vec::new();
    for folder in folders {
        if !all.iter().any(|f| same(f, &folder)) {
            all.push(folder);
        }
    }
    all
}

/// One folder however it is written: Windows paths ignore letter case, and a trailing separator
/// (`D:\Calls\` and `d:\calls`) names the same folder — or one folder's recordings would show twice.
// shortcut: Unicode lowercase, not NTFS's own case table; differs only for rare letters.
fn same(a: &Path, b: &Path) -> bool {
    let key = |p: &Path| p.components().map(|c| c.as_os_str().to_string_lossy().to_lowercase()).collect::<Vec<_>>();
    key(a) == key(b)
}

/// The `.m4a` files directly in these folders (not in folders inside them).
pub fn recordings(folders: &[PathBuf]) -> Vec<PathBuf> {
    folders
        .iter()
        .filter_map(|folder| std::fs::read_dir(folder).ok())
        .flat_map(|entries| entries.flatten().map(|e| e.path()))
        .filter(|p| is_m4a(p))
        .collect()
}

/// A path the window gave back is a recording of ours: an `.m4a` directly in one of these folders.
pub fn holds(folders: &[PathBuf], path: &Path) -> bool {
    is_m4a(path) && path.parent().is_some_and(|parent| folders.iter().any(|f| same(f, parent)))
}

fn is_m4a(path: &Path) -> bool {
    path.extension().is_some_and(|e| e == "m4a")
}

/// The file Windows says a listed recording really is (`resolved`, its final path, "\\?\" taken off)
/// is the listed one: same folder (`same` rules) and same name. Not so through a link, a junction or a
/// `subst` drive: the cleanup then leaves it alone, and it never moves a file it did not list.
pub fn same_place(listed: &Path, resolved: &Path) -> bool {
    let name = |p: &Path| p.file_name().map(|n| n.to_string_lossy().to_lowercase());
    match (listed.parent(), resolved.parent()) {
        (Some(a), Some(b)) => same(a, b) && name(listed).is_some() && name(listed) == name(resolved),
        _ => false,
    }
}

/// The name a new recording gets, without ".m4a" (the Mac's): the local time it starts, "Meeting
/// 2026-11-27, 14.30"; another one in the same minute, "Meeting 2026-11-27, 14.30 (2)" (`copy` 2, 3…).
/// The one definition: `recorder.rs` names files by it, `app_named` knows them by it.
pub fn recording_name(year: u16, month: u16, day: u16, hour: u16, minute: u16, copy: u32) -> String {
    let base = format!("Meeting {year:04}-{month:02}-{day:02}, {hour:02}.{minute:02}");
    if copy < 2 { base } else { format!("{base} ({copy})") }
}

/// The name an imported file's recording gets, without ".m4a" ("Transcribe a file…"): the file's own;
/// one that is `taken`, " (2)", " (3)"… as a new recording's is.
pub fn import_name(stem: &str, taken: impl Fn(&str) -> bool) -> String {
    (1u32..).map(|copy| if copy < 2 { stem.to_string() } else { format!("{stem} ({copy})") }).find(|name| !taken(name)).unwrap()
}

/// A file named by `recording_name`, with ".m4a": a recording the app made itself. "Delete old
/// recordings" touches no other file, whatever else lies in a folder the person chose.
pub fn app_named(path: &Path) -> bool {
    let Some(stem) = path.file_stem().and_then(|s| s.to_str()).filter(|_| is_m4a(path)) else { return false };
    let (base, copy) = match stem.strip_suffix(')').and_then(|s| s.rsplit_once(" (")) {
        // Written as recording_name writes it: "(2)", never "(1)", "(02)" or "(+2)".
        Some((base, n)) => (base, n.parse::<u32>().ok().filter(|&c| c >= 2 && c.to_string() == n)),
        None => (stem, Some(0)),
    };
    // Same shape as recording_name, digit for digit.
    let template = recording_name(0, 0, 0, 0, 0, 0);
    copy.is_some()
        && base.len() == template.len()
        && base.bytes().zip(template.bytes()).all(|(b, t)| if t == b'0' { b.is_ascii_digit() } else { b == t })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn distinct_keeps_the_first_of_each() {
        let p = |s: &str| PathBuf::from(s);
        assert_eq!(distinct([p("/new"), p("/default"), p("/new"), p("/old"), p("/default")]), [p("/new"), p("/default"), p("/old")]);
    }

    #[test]
    fn a_folder_in_other_letters_or_with_a_trailing_separator_is_the_same() {
        let p = |s: &str| PathBuf::from(s);
        assert_eq!(distinct([p("/Calls/Team"), p("/calls/team/"), p("/CALLS/TEAM"), p("/Calls/Other")]), [p("/Calls/Team"), p("/Calls/Other")]);
        assert!(holds(&[p("/Calls/Team")], Path::new("/calls/TEAM/a.m4a")));
        assert!(!holds(&[p("/Calls/Team")], Path::new("/Calls/Teams/a.m4a")));
    }

    #[test]
    fn lists_every_folder_and_passes_over_a_missing_one() {
        let root = std::env::temp_dir().join(format!("typedup-folders-{}", std::process::id()));
        let (old, new, gone) = (root.join("old"), root.join("new"), root.join("gone"));
        std::fs::create_dir_all(old.join("inside")).unwrap();
        std::fs::create_dir_all(&new).unwrap();
        for file in [old.join("a.m4a"), old.join("a.txt"), old.join("inside/b.m4a"), new.join("c.m4a")] {
            std::fs::write(file, b"").unwrap();
        }
        let folders = distinct([new.clone(), gone, old.clone(), new.clone()]);
        let mut found = recordings(&folders);
        found.sort();
        std::fs::remove_dir_all(&root).unwrap();
        assert_eq!(found, [new.join("c.m4a"), old.join("a.m4a")]);
    }

    #[test]
    fn the_file_windows_resolves_must_be_the_listed_one() {
        let p = Path::new;
        assert!(same_place(p("/Calls/Meeting 2026-11-27, 14.30.m4a"), p("/calls/meeting 2026-11-27, 14.30.M4A")));
        assert!(same_place(p("/Calls/a.m4a"), p("/Calls/./a.m4a")));
        // A link or junction leading elsewhere, another name, a parent that is not the folder.
        assert!(!same_place(p("/Calls/a.m4a"), p("/Other/a.m4a")));
        assert!(!same_place(p("/Calls/a.m4a"), p("/Calls/Inside/a.m4a")));
        assert!(!same_place(p("/Calls/a.m4a"), p("/Calls/b.m4a")));
        assert!(!same_place(p("/Calls/a.m4a"), p("/Calls/a.m4a/x")));
        assert!(!same_place(p("/"), p("/")));
    }

    #[test]
    fn knows_the_names_it_gives() {
        assert_eq!(recording_name(2026, 11, 27, 9, 5, 0), "Meeting 2026-11-27, 09.05");
        assert_eq!(recording_name(2026, 11, 27, 9, 5, 1), "Meeting 2026-11-27, 09.05");
        assert_eq!(recording_name(2026, 11, 27, 14, 30, 2), "Meeting 2026-11-27, 14.30 (2)");
        for name in ["Meeting 2026-11-27, 14.30.m4a", "Meeting 2026-11-27, 14.30 (2).m4a", "Meeting 2026-11-27, 14.30 (12).m4a"] {
            assert!(app_named(&Path::new("/calls").join(name)), "{name}");
        }
        for name in [
            "Interview.m4a",
            "Meeting with Anna.m4a",
            "Meeting 2026-11-27, 14.30.txt",
            "Meeting 2026-11-27, 14.30.M4A",
            "Meeting 2026-11-27, 14.30 (1).m4a",
            "Meeting 2026-11-27, 14.30 (02).m4a",
            "Meeting 2026-11-27, 14.30 (x).m4a",
            "Meeting 2026-11-27, 14.30 copy.m4a",
            "Meeting 2026-11-27 14.30.m4a",
            "meeting 2026-11-27, 14.30.m4a",
            "Meeting 2026-1-27, 14.30.m4a",
        ] {
            assert!(!app_named(&Path::new("/calls").join(name)), "{name}");
        }
    }

    #[test]
    fn holds_only_a_recording_directly_in_a_folder() {
        let folders = [PathBuf::from("/old"), PathBuf::from("/new")];
        assert!(holds(&folders, Path::new("/old/a.m4a")));
        assert!(holds(&folders, Path::new("/new/b.m4a")));
        assert!(!holds(&folders, Path::new("/old/a.txt")));
        assert!(!holds(&folders, Path::new("/old/inside/a.m4a")));
        assert!(!holds(&folders, Path::new("/elsewhere/a.m4a")));
        assert!(!holds(&folders, Path::new("/old/../elsewhere/a.m4a")));
    }

    #[test]
    fn an_imported_file_keeps_its_name_or_gets_the_next_free_one() {
        assert_eq!(import_name("Client call", |_| false), "Client call");
        let taken = ["Client call", "Client call (2)"];
        assert_eq!(import_name("Client call", |name| taken.contains(&name)), "Client call (3)");
        // Never a recording of the app's own by its name: "Delete old recordings" leaves it alone.
        assert!(!app_named(Path::new("/r/Client call.m4a")));
    }
}
