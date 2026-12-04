//! A word Whisper repeats over noise ("и и и и и и" where the microphone held only a laptop's fan):
//! of 4 or more of the same word in a row the first stays. The same for a phrase of 2 or 3 words.
//! "In a row" is close in time: the next word starts less than a second after the previous ends,
//! so four "Да." to four questions stay. A side has no voices here yet, so the same word said by
//! several people of one side within a second of each other is still taken for one run.
//! The Mac's rule (`RepeatedWords.swift`), with the same results, checked against the same files
//! (`Fixtures/repeated-words`). For the words of ONE side, in order, before lines are made of them.

use crate::transcript::Word;

/// Three in a row is speech ("да, да, да"); from four on it is taken for noise.
const MIN_REPEATS: usize = 4;
const MAX_PHRASE: usize = 3;
/// A pause this long between two words ends the run, seconds.
const MAX_PAUSE: f64 = 1.0;

/// What Whisper puts around a word. Not "+" or "#": "C++" and "C#" are different words.
const AROUND: &[char] = &[
    ' ', '\t', '.', ',', '!', '?', '…', ':', ';', '"', '\'', '«', '»', '“', '”', '„', '‘', '’', '(', ')', '[', ']', '{', '}',
    '-', '–', '—',
];

/// Digits said in words are a number being read out ("пять пять пять пять"), never noise.
const DIGIT_WORDS: &[&str] = &[
    "zero", "oh", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
    "ноль", "нуль", "один", "два", "три", "четыре", "пять", "шесть", "семь", "восемь", "девять",
    "чотири", "п'ять", "п’ять", "пʼять", "шість", "сім", "вісім", "дев'ять", "дев’ять", "девʼять",
];

/// The punctuation that closes the word.
fn tail(text: &str) -> &str {
    &text[text.trim_end_matches(AROUND).len()..]
}

/// The word as it is compared: nothing around it, each character lower-cased on its own
/// (`str::to_lowercase` follows context, the Greek final sigma; the Mac's rule does not).
fn key(text: &str) -> String {
    text.trim_matches(AROUND).chars().flat_map(char::to_lowercase).collect()
}

fn can_repeat(key: &str) -> bool {
    !key.is_empty() && !key.chars().any(char::is_numeric) && !DIGIT_WORDS.contains(&key)
}

/// One pass over words that follow each other at once. The last word that stays takes the closing
/// punctuation of the run ("Нет, нет, нет, нет." gives "Нет."), so a sentence still ends where it ended.
fn pass(items: &[(Word, String)]) -> Vec<(Word, String)> {
    let mut out: Vec<(Word, String)> = Vec::with_capacity(items.len());
    let mut i = 0;
    while i < items.len() {
        // The shortest phrase first: "и и и и и и" is one word six times, not "и и" three times.
        let run = (1..=MAX_PHRASE).find_map(|p| {
            if i + p > items.len() || !items[i..i + p].iter().all(|(_, k)| can_repeat(k)) {
                return None;
            }
            let mut n = 1;
            while i + (n + 1) * p <= items.len() && (0..p).all(|j| items[i + n * p + j].1 == items[i + j].1) {
                n += 1;
            }
            (n >= MIN_REPEATS).then_some((p, n))
        });
        let Some((p, n)) = run else {
            out.push(items[i].clone());
            i += 1;
            continue;
        };
        out.extend_from_slice(&items[i..i + p]);
        let closing = tail(&items[i + n * p - 1].0.text);
        if let Some((last, _)) = out.last_mut() {
            last.text.truncate(last.text.len() - tail(&last.text).len());
            last.text.push_str(closing);
        }
        i += n * p;
    }
    out
}

/// The words without the repeats; the ones that stay keep their times. A word with a digit, or a
/// digit said in words, is never noise.
pub fn drop_repeats(words: Vec<Word>) -> Vec<Word> {
    fn settle(items: &mut Vec<(Word, String)>, out: &mut Vec<Word>) {
        // To the end: "и и и и да" four times is "и да" four times after one pass, once after two.
        loop {
            let next = pass(items);
            if next.len() == items.len() {
                break;
            }
            *items = next;
        }
        out.extend(items.drain(..).map(|(word, _)| word));
    }
    let mut out: Vec<Word> = Vec::with_capacity(words.len());
    let mut items: Vec<(Word, String)> = Vec::new();
    let mut last_end = 0.0;
    for word in words {
        if !items.is_empty() && word.start - last_end >= MAX_PAUSE {
            settle(&mut items, &mut out);
        }
        last_end = word.end;
        let key = key(&word.text);
        items.push((word, key));
    }
    settle(&mut items, &mut out);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A case's file: a word a line, `start<tab>word`; a word lasts 0.2 s.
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
            "numbers-and-laughter", "word-after-the-run", "close-in-time", "digits-in-words", "word-punctuation",
            "to-the-end", "greek-sigma", "decomposed-accent",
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
        assert_eq!(drop_repeats(words("0\tи\n0.4\tи\n0.8\tи\n1.2\tи\n1.6\tи\n")).len(), 1);
    }
}
