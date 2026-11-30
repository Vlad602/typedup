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
    fn holds_only_a_recording_directly_in_a_folder() {
        let folders = [PathBuf::from("/old"), PathBuf::from("/new")];
        assert!(holds(&folders, Path::new("/old/a.m4a")));
        assert!(holds(&folders, Path::new("/new/b.m4a")));
        assert!(!holds(&folders, Path::new("/old/a.txt")));
        assert!(!holds(&folders, Path::new("/old/inside/a.m4a")));
        assert!(!holds(&folders, Path::new("/elsewhere/a.m4a")));
        assert!(!holds(&folders, Path::new("/old/../elsewhere/a.m4a")));
    }
}
