//! A word Whisper repeats over noise ("и и и и и и" where the microphone held only a laptop's fan):
//! of 4 or more of the same word in a row the first stays. The same for a phrase of 2 or 3 words.
//! The Mac's rule (`RepeatedWords.swift`), with the same results, checked against the same files
//! (`Fixtures/repeated-words`). For the words of ONE side, in order, before lines are made of them.

use crate::transcript::Word;

/// Three in a row is speech ("да, да, да"); from four on it is taken for noise.
const MIN_REPEATS: usize = 4;
const MAX_PHRASE: usize = 3;

/// What follows the word's last letter or digit: its closing punctuation.
fn tail(text: &str) -> &str {
    &text[text.trim_end_matches(|c: char| !c.is_alphanumeric()).len()..]
}

/// The word as it is compared: no case, no punctuation around it.
fn key(text: &str) -> String {
    text.trim_matches(|c: char| !c.is_alphanumeric()).to_lowercase()
}

/// The words without the repeats; the ones that stay keep their times. The last word that stays
/// takes the closing punctuation of the run ("Нет, нет, нет, нет." gives "Нет."), so a sentence
/// still ends where it ended. A word with a digit is never noise: "5 5 5 5" is a number being read out.
pub fn drop_repeats(words: Vec<Word>) -> Vec<Word> {
    let keys: Vec<String> = words.iter().map(|w| key(&w.text)).collect();
    let can_repeat = |k: &String| !k.is_empty() && !k.chars().any(char::is_numeric);
    let mut out: Vec<Word> = Vec::with_capacity(words.len());
    let mut i = 0;
    while i < words.len() {
        // The shortest phrase first: "и и и и и и" is one word six times, not "и и" three times.
        let run = (1..=MAX_PHRASE).find_map(|p| {
            if i + p > keys.len() || !keys[i..i + p].iter().all(can_repeat) {
                return None;
            }
            let mut n = 1;
            while i + (n + 1) * p <= keys.len() && keys[i + n * p..i + (n + 1) * p] == keys[i..i + p] {
                n += 1;
            }
            (n >= MIN_REPEATS).then_some((p, n))
        });
        let Some((p, n)) = run else {
            out.push(words[i].clone());
            i += 1;
            continue;
        };
        out.extend_from_slice(&words[i..i + p]);
        let closing = tail(&words[i + n * p - 1].text);
        if let Some(last) = out.last_mut() {
            last.text.truncate(last.text.len() - tail(&last.text).len());
            last.text.push_str(closing);
        }
        i += n * p;
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A case's file: a word a line, `start<tab>word`.
    fn words(text: &str) -> Vec<Word> {
        text.lines()
            .map(|line| {
                let (start, word) = line.split_once('\t').unwrap_or_else(|| panic!("no tab: {line}"));
                let start: f64 = start.parse().unwrap_or_else(|e| panic!("{line}: {e}"));
                Word { text: format!(" {word}"), start, end: start + 0.2 }
            })
            .collect()
    }

    /// The Mac's checks (`Sources/repeats-test`) read the same files.
    #[test]
    fn the_cases_both_apps_share() {
        let folder = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../Fixtures/repeated-words");
        let read = |file: String| std::fs::read_to_string(folder.join(&file)).unwrap_or_else(|e| panic!("{file}: {e}"));
        let cases = [
            "noise-at-the-end", "noise-at-the-start", "three-stay", "two-word-phrase", "three-word-phrase",
            "broken-run", "case-and-punctuation", "across-two-lines", "whole-side", "closing-punctuation",
            "numbers-and-laughter", "word-after-the-run",
        ];
        for name in cases {
            let kept = drop_repeats(words(&read(format!("{name}.txt"))));
            let got: String = kept.iter().map(|w| format!("{:.2}\t{}\n", w.start, w.text.trim())).collect();
            assert_eq!(got, read(format!("{name}.kept.txt")), "{name}");
        }
    }

    #[test]
    fn nothing_in_nothing_out_and_a_side_is_never_emptied() {
        assert!(drop_repeats(Vec::new()).is_empty());
        assert_eq!(drop_repeats(words("0\tи\n1\tи\n2\tи\n3\tи\n4\tи\n")).len(), 1);
    }
}
