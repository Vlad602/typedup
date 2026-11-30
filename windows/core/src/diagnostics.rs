//! The diagnostics file's pure parts (= the Mac's `Diagnostics`, one .txt instead of a zip): the
//! summary's layout, the log files in the order they were written, and what is taken out of them.
//! Nothing the person owns goes in: no audio, no transcripts, no names of recordings or folders.

/// A heading and its rows, as the Mac's `summary.txt` lays them out.
pub fn section(out: &mut String, title: &str, rows: &[(&str, String)]) {
    out.push('\n');
    out.push_str(title);
    out.push('\n');
    for (name, value) in rows {
        out.push_str(&format!("  {name}: {value}\n"));
    }
}

/// The log files of `stem` among `names`, oldest first: the rotated ones (`<stem>_<date>.log`, the
/// date sorts as text, a second one in the same second gets `_1`), then the one being written.
pub fn log_order(stem: &str, names: &[String]) -> Vec<String> {
    let current = format!("{stem}.log");
    let mut old: Vec<String> = names
        .iter()
        .filter(|n| n.starts_with(&format!("{stem}_")) && n.ends_with(".log"))
        .cloned()
        .collect();
    old.sort_by(|a, b| a.trim_end_matches(".log").cmp(b.trim_end_matches(".log")));
    if names.contains(&current) {
        old.push(current);
    }
    old
}

/// The person's own paths out of `text`, longest first (a recordings folder inside the profile goes
/// before the profile): each becomes its placeholder.
pub fn redact(text: &str, paths: &[(String, &str)]) -> String {
    let mut paths: Vec<_> = paths.iter().filter(|(p, _)| p.len() > 3).collect(); // never "C:\"
    paths.sort_by_key(|(p, _)| std::cmp::Reverse(p.len()));
    paths.iter().fold(text.to_string(), |text, (path, placeholder)| text.replace(path.as_str(), placeholder))
}

/// A recording's name as the log may show it: the app's own "Meeting 2026-11-27, 14.30…" (a date,
/// nothing of the person's), any other (renamed by hand) not.
pub fn shown_name(name: &str) -> &str {
    let made_by_app = name
        .strip_prefix("Meeting ")
        .is_some_and(|rest| rest.len() >= 10 && rest.as_bytes()[..4].iter().all(u8::is_ascii_digit) && rest.as_bytes()[4] == b'-');
    if made_by_app {
        name
    } else {
        "a recording renamed by hand"
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rows_under_their_heading() {
        let mut out = String::from("Typed Up diagnostics");
        section(&mut out, "App", &[("Version", "0.1.2".into()), ("Arch", "x86_64".into())]);
        assert_eq!(out, "Typed Up diagnostics\nApp\n  Version: 0.1.2\n  Arch: x86_64\n");
    }

    #[test]
    fn logs_oldest_first_current_last() {
        let names: Vec<String> = [
            "typedup.log",
            "typedup_2026-11-30_10-00-00.log",
            "typedup_2026-11-29_23-59-59.log",
            "typedup_2026-11-30_10-00-00_1.log",
            "other.txt",
            "typedupx.log",
        ]
        .iter()
        .map(|s| s.to_string())
        .collect();
        assert_eq!(
            log_order("typedup", &names),
            [
                "typedup_2026-11-29_23-59-59.log",
                "typedup_2026-11-30_10-00-00.log",
                "typedup_2026-11-30_10-00-00_1.log",
                "typedup.log"
            ]
        );
        assert!(log_order("typedup", &[]).is_empty());
    }

    #[test]
    fn own_paths_out_longest_first() {
        let text = r"C:\Users\anna\Calls\x.m4a: denied; C:\Users\anna\AppData\Local\app\Models";
        let paths = [(r"C:\Users\anna".to_string(), "%USERPROFILE%"), (r"C:\Users\anna\Calls".to_string(), "<recordings folder>"), (r"C:\".to_string(), "?")];
        assert_eq!(redact(text, &paths), r"<recordings folder>\x.m4a: denied; %USERPROFILE%\AppData\Local\app\Models");
    }

    #[test]
    fn only_the_apps_own_names_shown() {
        assert_eq!(shown_name("Meeting 2026-11-27, 14.30.m4a"), "Meeting 2026-11-27, 14.30.m4a");
        assert_eq!(shown_name("Meeting 2026-11-27, 14.30 (2).m4a"), "Meeting 2026-11-27, 14.30 (2).m4a");
        assert_eq!(shown_name("Meeting with Anna.m4a"), "a recording renamed by hand");
        assert_eq!(shown_name("Interview.m4a"), "a recording renamed by hand");
    }
}
