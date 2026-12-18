//! "Export…": a transcript as Markdown (for notes and tasks) or as SRT or VTT subtitles (for the
//! screen video or any player). A pure function of the recording's name, its heading line and the
//! `.txt` as it is (`transcript::render`), the same as the Mac's `TranscriptExport.swift`: both give
//! the same bytes, checked against the same files (`Fixtures/export`).
//!
//! Everything is cut at ASCII bytes, so both apps cut alike whatever the language of the call.

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Format {
    Markdown,
    Srt,
    Vtt,
}

/// What the save dialog lists, in this order: the format's name (the same in every language) and its file extension.
pub const FORMATS: [(&str, &str); 3] = [("Markdown", "md"), ("SubRip", "srt"), ("WebVTT", "vtt")];

impl Format {
    /// By the extension of the file the save dialog gave; anything else is Markdown.
    pub fn of(extension: &str) -> Format {
        match extension.to_ascii_lowercase().as_str() {
            "srt" => Format::Srt,
            "vtt" => Format::Vtt,
            _ => Format::Markdown,
        }
    }
}

/// A speaker's line: `Name [mm:ss]: text`, `[h:mm:ss]` from an hour on.
struct Spoken<'a> {
    speaker: &'a str,
    /// As written between the brackets.
    time: &'a str,
    seconds: u64,
    text: &'a str,
}

/// The line as a speaker's line, at the first ` [time]: ` in it; none for any other line.
fn spoken(line: &str) -> Option<Spoken<'_>> {
    for (at, _) in line.match_indices(" [").filter(|(at, _)| *at > 0) {
        let rest = &line[at + 2..];
        let close = rest.find(']')?;
        let Some(text) = rest[close + 1..].strip_prefix(": ").filter(|text| !text.is_empty()) else { continue };
        let Some(seconds) = seconds(&rest[..close]) else { continue };
        return Some(Spoken { speaker: &line[..at], time: &rest[..close], seconds, text });
    }
    None
}

/// `mm:ss` or `h:mm:ss` in seconds; none for anything else.
fn seconds(time: &str) -> Option<u64> {
    let number = |digits: &str, most: usize| {
        ((1..=most).contains(&digits.len()) && digits.bytes().all(|b| b.is_ascii_digit())).then(|| digits.parse::<u64>().ok())?
    };
    let two = |digits: &str| number(digits, 2).filter(|n| digits.len() == 2 && *n < 60);
    match time.split(':').collect::<Vec<_>>()[..] {
        [m, s] => Some(two(m)? * 60 + two(s)?),
        [h, m, s] => Some(number(h, 4)? * 3600 + two(m)? * 60 + two(s)?),
        _ => None,
    }
}

/// `00:00:02,000` for SRT, `00:00:02.000` for VTT.
fn clock(seconds: u64, point: char) -> String {
    format!("{:02}:{:02}:{:02}{point}000", seconds / 3600, seconds % 3600 / 60, seconds % 60)
}

/// As WebVTT asks of a cue's text and of a voice's name.
fn escape(text: &str) -> String {
    text.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;")
}

/// The file's text. `text`: the transcript as the `.txt` holds it; `heading`: the line "Copy text"
/// puts under the name ("Nov 30, 2026, 09:00 · 45 min 10 s").
///
/// Markdown keeps every line (a speaker's name in bold). Subtitles keep speakers' lines only: a cue
/// starts at its line's time and ends at the next line's, but no sooner than a second later; the
/// last one stays for five seconds.
pub fn render(format: Format, name: &str, heading: &str, text: &str) -> String {
    // A byte-order mark (a transcript saved again by an old Notepad) is not part of the first name.
    let text = text.strip_prefix('\u{feff}').unwrap_or(text);
    let lines = text.split('\n').map(|line| line.strip_suffix('\r').unwrap_or(line)).filter(|line| !line.is_empty());
    let mut blocks: Vec<String> = Vec::new();
    if format == Format::Markdown {
        blocks.extend([format!("# {name}"), heading.to_string()]);
        blocks.extend(lines.map(|line| match spoken(line) {
            Some(s) => format!("**{}** [{}]: {}", s.speaker, s.time, s.text),
            None => line.to_string(),
        }));
    } else {
        let cues: Vec<Spoken> = lines.filter_map(spoken).collect();
        if format == Format::Vtt {
            blocks.push("WEBVTT".into());
        }
        for (i, cue) in cues.iter().enumerate() {
            let end = cues.get(i + 1).map_or(cue.seconds + 5, |next| next.seconds.max(cue.seconds + 1));
            blocks.push(if format == Format::Srt {
                format!("{}\n{} --> {}\n{}: {}", i + 1, clock(cue.seconds, ','), clock(end, ','), cue.speaker, cue.text)
            } else {
                format!("{} --> {}\n<v {}>{}", clock(cue.seconds, '.'), clock(end, '.'), escape(cue.speaker), escape(cue.text))
            });
        }
    }
    if blocks.is_empty() {
        String::new()
    } else {
        blocks.join("\n\n") + "\n"
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_byte_order_mark_is_not_part_of_the_first_name() {
        for (_, extension) in FORMATS {
            let with = render(Format::of(extension), "n", "h", "\u{feff}Me [00:02]: Hello.");
            assert_eq!(with, render(Format::of(extension), "n", "h", "Me [00:02]: Hello."), "{extension}");
        }
    }

    /// The cases and what each must give are files, read by the Mac's `export-test` too.
    #[test]
    fn gives_what_the_shared_files_say() {
        let folder = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../Fixtures/export");
        let read = |file: String| std::fs::read_to_string(folder.join(&file)).unwrap_or_else(|e| panic!("{file}: {e}"));
        for case in ["plain", "hour", "same-second", "escapes", "other-line", "empty"] {
            let text = read(format!("{case}.txt"));
            for (_, extension) in FORMATS {
                let got = render(Format::of(extension), "Weekly sync", "Nov 30, 2026, 09:00 · 45 min 10 s", &text);
                assert_eq!(got, read(format!("{case}.{extension}")), "{case}.{extension}");
            }
        }
    }

    #[test]
    fn windows_line_ends_change_nothing() {
        let text = "Me [00:02]: Hello.\r\n\r\nSpeaker 2 [00:06]: Hi.\r\n";
        assert_eq!(render(Format::Srt, "", "", text), render(Format::Srt, "", "", &text.replace('\r', "")));
    }

    #[test]
    fn only_a_time_makes_a_speakers_line() {
        for line in ["Me [1:2]: no", "Me [00:61]: no", "Me [00:02]:no", "Me [00:02]: ", " [00:02]: no", "Me [00:02] no", "Me [0:00:02:01]: no"] {
            assert!(spoken(line).is_none(), "{line}");
        }
        let s = spoken("Me [x] [12:00:05]: the [00:01]: rest").unwrap();
        assert_eq!((s.speaker, s.time, s.seconds, s.text), ("Me [x]", "12:00:05", 43205, "the [00:01]: rest"));
    }

    #[test]
    fn the_format_is_the_files_extension() {
        assert_eq!(Format::of("SRT"), Format::Srt);
        assert_eq!(Format::of("vtt"), Format::Vtt);
        assert_eq!(Format::of("md"), Format::Markdown);
        assert_eq!(Format::of(""), Format::Markdown);
    }
}
