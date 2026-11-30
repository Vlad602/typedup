//! "Who said what": words from speech recognition merged with the voices found in the audio, and
//! the transcript text — ported one to one from the Mac (`TranscriptCombiner.swift`), because both
//! apps write the same `.txt` and the same people and scripts read it:
//!
//! ```text
//! Me [00:07]: Loud and clear.
//!
//! Speaker 2 [01:12]: …
//! ```
//!
//! One deliberate difference: where the Mac breaks a tie by a dictionary's (random) order, this
//! picks the earliest — the same input always gives the same text.

/// One recognized word (or a whole segment, as a fallback) with its time span. `text` keeps the
/// recognizer's own spacing (words usually start with a space), so joining reproduces the text.
#[derive(Debug, Clone, PartialEq)]
pub struct Word {
    pub text: String,
    pub start: f64,
    pub end: f64,
}

/// One stretch of one voice (seconds).
#[derive(Debug, Clone, PartialEq)]
pub struct Turn {
    pub start: f64,
    pub end: f64,
    pub speaker: String,
}

/// One line of the transcript: words in a row by one speaker.
#[derive(Debug, Clone, PartialEq)]
pub struct Line {
    /// The voice's id; "Speaker N" or a name is put in by `render`.
    pub speaker: String,
    pub start: f64,
    pub text: String,
}

const MAX_WORDS_IN_SENTENCE: usize = 50;

fn ends_sentence(text: &str) -> bool {
    matches!(text.trim().chars().last(), Some('.' | '?' | '!' | '…'))
}

/// Words and voices merged the whisperX way: each word to the voice that overlaps it most; speaker
/// switches only at sentence ends (a stray word is given to the sentence's majority); words in a
/// row by one speaker make one line.
pub fn combine(words: &[Word], turns: &[Turn]) -> Vec<Line> {
    if words.is_empty() {
        return Vec::new();
    }
    let mut turns = turns.to_vec();
    turns.sort_by(|a, b| a.start.total_cmp(&b.start));
    let mut speakers: Vec<String> = words.iter().map(|w| assign_speaker(w.start, w.end, &turns)).collect();
    realign(words, &mut speakers);
    let mut lines: Vec<Line> = Vec::new();
    for (w, speaker) in words.iter().zip(speakers) {
        match lines.last_mut() {
            Some(line) if line.speaker == speaker => line.text.push_str(&w.text),
            _ => lines.push(Line { speaker, start: w.start, text: w.text.clone() }),
        }
    }
    lines
}

/// Lines of ONE side of a call (its own track, transcribed on its own), each word already carrying
/// its speaker: realigned within the side, and broken wherever the speaker pauses longer than `gap`
/// seconds, so the other side's lines can slot in between.
pub fn side_lines(words: &[Word], speakers: &[String], gap: f64) -> Vec<Line> {
    if words.is_empty() || words.len() != speakers.len() {
        return Vec::new();
    }
    let mut speakers = speakers.to_vec();
    realign(words, &mut speakers);
    let mut lines: Vec<Line> = Vec::new();
    let mut last_end = f64::MIN;
    for (w, speaker) in words.iter().zip(speakers) {
        match lines.last_mut() {
            Some(line) if line.speaker == speaker && w.start - last_end <= gap => line.text.push_str(&w.text),
            _ => lines.push(Line { speaker, start: w.start, text: w.text.clone() }),
        }
        last_end = last_end.max(w.end);
    }
    lines
}

/// Lines of all sides in time order; neighbours by the same speaker are joined. Where both sides
/// talk at once, each keeps its own line, ordered by when it began (ties: in the order given).
pub fn interleave(lines: &[Line]) -> Vec<Line> {
    let mut ordered = lines.to_vec();
    ordered.sort_by(|a, b| a.start.total_cmp(&b.start)); // stable: equal starts keep their order
    let mut out: Vec<Line> = Vec::new();
    for line in ordered {
        match out.last_mut() {
            Some(last) if last.speaker == line.speaker => last.text.push_str(&line.text),
            _ => out.push(line),
        }
    }
    out
}

/// The transcript text. `names`: speaker id → name shown instead of "Speaker N"; numbers are still
/// counted over every speaker in order of appearance, so an unnamed one keeps its number.
pub fn render(lines: &[Line], names: &std::collections::HashMap<String, String>) -> String {
    let mut numbers: Vec<String> = Vec::new();
    let mut blocks = Vec::new();
    for line in lines {
        let text = line.text.trim();
        if text.is_empty() {
            continue;
        }
        let n = match numbers.iter().position(|id| *id == line.speaker) {
            Some(i) => i + 1,
            None => {
                numbers.push(line.speaker.clone());
                numbers.len()
            }
        };
        let label = names.get(&line.speaker).cloned().unwrap_or_else(|| format!("Speaker {n}"));
        blocks.push(format!("{label} [{}]: {text}", mmss(line.start)));
    }
    if blocks.is_empty() {
        String::new()
    } else {
        blocks.join("\n\n") + "\n"
    }
}

/// `[mm:ss]`, or `[h:mm:ss]` from an hour on; seconds rounded down.
pub fn mmss(seconds: f64) -> String {
    let total = seconds.max(0.0).floor() as u64;
    let (h, m, s) = (total / 3600, (total % 3600) / 60, total % 60);
    if h > 0 {
        format!("{h}:{m:02}:{s:02}")
    } else {
        format!("{m:02}:{s:02}")
    }
}

/// The voice overlapping the word most; with no overlap (silence, a boundary off by a little) the
/// voice whose middle is nearest, so edge words are never lost. `turns` sorted by start.
pub fn assign_speaker(start: f64, end: f64, turns: &[Turn]) -> String {
    if turns.is_empty() {
        return "?".into();
    }
    let mut scores: Vec<(&str, f64)> = Vec::new();
    for turn in turns {
        let overlap = (end.min(turn.end) - start.max(turn.start)).max(0.0);
        if overlap > 0.0 {
            match scores.iter_mut().find(|(s, _)| *s == turn.speaker) {
                Some((_, total)) => *total += overlap,
                None => scores.push((&turn.speaker, overlap)),
            }
        }
    }
    // Earliest wins a tie: strictly greater only.
    if let Some(&(best, _)) = scores.iter().fold(None, |best: Option<&(&str, f64)>, s| match best {
        Some(b) if b.1 >= s.1 => Some(b),
        _ => Some(s),
    }) {
        return best.to_string();
    }
    let mid = (start + end) / 2.0;
    let mut nearest = &turns[0];
    for turn in turns {
        if ((turn.start + turn.end) / 2.0 - mid).abs() < ((nearest.start + nearest.end) / 2.0 - mid).abs() {
            nearest = turn;
        }
    }
    nearest.speaker.clone()
}

fn realign(words: &[Word], speakers: &mut [String]) {
    for i in 1..words.len() {
        if speakers[i] == speakers[i - 1] || ends_sentence(&words[i - 1].text) {
            continue;
        }
        // The current sentence: from the previous word to the next one that ends a sentence
        // (capped, so a run-on cannot grow for ever).
        let mut j = i;
        while j < words.len() && j - i < MAX_WORDS_IN_SENTENCE && !ends_sentence(&words[j].text) {
            j += 1;
        }
        let range = (i - 1)..=j.min(words.len() - 1);
        let size = range.clone().count();
        let mut counts: Vec<(String, usize)> = Vec::new();
        for k in range.clone() {
            match counts.iter_mut().find(|(s, _)| *s == speakers[k]) {
                Some((_, c)) => *c += 1,
                None => counts.push((speakers[k].clone(), 1)),
            }
        }
        if let Some((dominant, count)) = counts.iter().max_by_key(|(_, c)| *c) {
            if *count > size / 2 {
                let dominant = dominant.clone();
                for k in range {
                    speakers[k] = dominant.clone();
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;

    fn w(text: &str, start: f64, end: f64) -> Word {
        Word { text: text.into(), start, end }
    }
    fn t(start: f64, end: f64, speaker: &str) -> Turn {
        Turn { start, end, speaker: speaker.into() }
    }

    #[test]
    fn time_stamps_are_minutes_and_seconds_then_hours() {
        assert_eq!(mmss(7.9), "00:07");
        assert_eq!(mmss(72.0), "01:12");
        assert_eq!(mmss(3600.0 + 61.0), "1:01:01");
        assert_eq!(mmss(-3.0), "00:00");
    }

    #[test]
    fn the_text_is_the_macs_format_with_names_and_kept_numbers() {
        let lines = vec![
            Line { speaker: "a".into(), start: 4.0, text: " Can you hear me?".into() },
            Line { speaker: "b".into(), start: 7.2, text: " Loud and clear.".into() },
            Line { speaker: "c".into(), start: 32.0, text: " I can have it ready by Tuesday.".into() },
            Line { speaker: "x".into(), start: 40.0, text: "   ".into() },
        ];
        let names = HashMap::from([("a".to_string(), "Me".to_string()), ("b".to_string(), "Dana".to_string())]);
        assert_eq!(
            render(&lines, &names),
            "Me [00:04]: Can you hear me?\n\nDana [00:07]: Loud and clear.\n\nSpeaker 3 [00:32]: I can have it ready by Tuesday.\n"
        );
        assert_eq!(render(&[], &names), "");
    }

    #[test]
    fn each_word_goes_to_the_voice_that_overlaps_it_most_or_the_nearest() {
        let turns = [t(0.0, 2.0, "a"), t(2.0, 5.0, "b")];
        assert_eq!(assign_speaker(1.5, 2.6, &turns), "b"); // 0.5 s of a, 0.6 s of b
        assert_eq!(assign_speaker(9.0, 9.5, &turns), "b"); // after both: nearest middle
        assert_eq!(assign_speaker(1.0, 3.0, &[t(0.0, 2.0, "a"), t(2.0, 4.0, "b")]), "a"); // a tie: the earlier
        assert_eq!(assign_speaker(1.0, 2.0, &[]), "?");
    }

    #[test]
    fn a_stray_word_in_a_sentence_goes_to_the_sentences_speaker() {
        let words = [w(" Yes", 0.0, 0.3), w(" first", 0.3, 0.6), w(" thing", 0.6, 0.9), w(" the", 0.9, 1.0), w(" date.", 1.0, 1.4)];
        // The voice tracker flips one word to b in the middle of a's sentence.
        let turns = [t(0.0, 0.6, "a"), t(0.6, 0.9, "b"), t(0.9, 2.0, "a")];
        let lines = combine(&words, &turns);
        assert_eq!(lines, vec![Line { speaker: "a".into(), start: 0.0, text: " Yes first thing the date.".into() }]);
    }

    #[test]
    fn a_switch_at_a_sentence_end_stays() {
        let words = [w(" Ready?", 0.0, 0.5), w(" Yes.", 1.0, 1.3)];
        let lines = combine(&words, &[t(0.0, 0.6, "a"), t(0.9, 1.5, "b")]);
        assert_eq!(lines.iter().map(|l| l.speaker.as_str()).collect::<Vec<_>>(), ["a", "b"]);
    }

    #[test]
    fn one_sides_lines_break_at_long_pauses_and_sides_interleave_by_time() {
        let me = side_lines(&[w(" Hi.", 0.0, 0.4), w(" Still", 10.0, 10.3), w(" there?", 10.3, 10.8)], &["me".into(), "me".into(), "me".into()], 1.5);
        assert_eq!(me.len(), 2, "a 9.6 s pause breaks the line");
        let them = side_lines(&[w(" Hello.", 2.0, 2.5)], &["s1".into()], 1.5);
        let all = interleave(&[me, them].concat());
        assert_eq!(
            all.iter().map(|l| (l.speaker.as_str(), l.text.as_str())).collect::<Vec<_>>(),
            [("me", " Hi."), ("s1", " Hello."), ("me", " Still there?")]
        );
        assert!(side_lines(&[w(" x", 0.0, 1.0)], &[], 1.5).is_empty(), "words and speakers must pair up");
    }
}
