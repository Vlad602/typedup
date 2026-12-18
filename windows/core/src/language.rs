//! The app's language: English, Russian or Ukrainian. The English sentence is the key; `strings.json`
//! has the other two, for the windows (ui/language.js) and for what Rust says itself (the tray, the
//! status, Windows' dialogs). A sentence missing there is shown in English.
//!
//! `{}` in a sentence is filled in order, so a translation keeps that order; numbers stand apart from
//! the words they count ("Файлов: 3"), so there are no plural forms.

use serde_json::{Map, Value};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::LazyLock;

pub const LANGUAGES: [&str; 3] = ["en", "ru", "uk"];

static TABLE: LazyLock<Map<String, Value>> =
    LazyLock::new(|| serde_json::from_str(include_str!("strings.json")).expect("strings.json reads"));
static CURRENT: AtomicUsize = AtomicUsize::new(0);

/// The language in use from now on: the one chosen in Settings, or Windows' own (its LANGID), or English.
pub fn choose(chosen: Option<&str>, windows: u16) {
    CURRENT.store(index(chosen, windows), Ordering::Relaxed);
}

fn index(chosen: Option<&str>, windows: u16) -> usize {
    chosen.and_then(|c| LANGUAGES.iter().position(|l| *l == c)).unwrap_or(match windows & 0x3ff {
        0x19 => 1,
        0x22 => 2,
        _ => 0,
    })
}

pub fn current() -> &'static str {
    LANGUAGES[CURRENT.load(Ordering::Relaxed)]
}

/// The sentence in the language in use.
pub fn tr(english: &'static str) -> &'static str {
    within(current(), english)
}

/// The same with its `{}` filled in, in order.
pub fn fill(english: &'static str, values: &[&dyn std::fmt::Display]) -> String {
    let mut parts = tr(english).split("{}");
    let mut out = parts.next().unwrap_or_default().to_string();
    for (i, part) in parts.enumerate() {
        out += &values.get(i).map(|v| v.to_string()).unwrap_or_default();
        out += part;
    }
    out
}

fn within(language: &str, english: &'static str) -> &'static str {
    TABLE.get(english).and_then(|t| t[language].as_str()).unwrap_or(english)
}

/// Every sentence in the language in use, for the windows; empty for English.
pub fn words() -> Map<String, Value> {
    TABLE.iter().filter_map(|(english, t)| Some((english.clone(), t.get(current())?.clone()))).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_language_chosen_then_windows_then_english() {
        assert_eq!(index(Some("uk"), 0x0419), 2);
        assert_eq!(index(None, 0x0419), 1);
        assert_eq!(index(None, 0x0422), 2);
        assert_eq!(index(None, 0x0409), 0);
        assert_eq!(index(Some("xx"), 0x0407), 0);
    }

    #[test]
    fn filled_in_order() {
        assert_eq!(fill("{} min {} s", &[&12, &"05"]), "12 min 05 s");
        assert_eq!(within("ru", "Stop"), "Остановить");
        assert_eq!(within("uk", "no such sentence"), "no such sentence");
    }

    #[test]
    fn both_languages_have_every_sentence_with_its_places() {
        for (english, t) in TABLE.iter() {
            for language in &LANGUAGES[1..] {
                let text = t[*language].as_str().unwrap_or_else(|| panic!("{language}: {english}"));
                assert!(!text.is_empty(), "{language}: {english}");
                assert_eq!(text.matches("{}").count(), english.matches("{}").count(), "{language}: {english}");
            }
            assert_eq!(t.as_object().unwrap().len(), 2, "{english}");
        }
    }

    /// What follows each `start` in `text`, up to `end`.
    fn after<'a>(text: &'a str, start: &'a str, end: char) -> impl Iterator<Item = &'a str> {
        text.split(start).skip(1).filter_map(move |rest| rest.split(end).next())
    }

    /// The app's own sources: each sentence they show is in the table, and the table has no other.
    #[test]
    fn the_table_has_what_the_app_says() {
        let app = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../app");
        let files = |dir: &str, extension: &str| -> Vec<String> {
            std::fs::read_dir(app.join(dir))
                .unwrap()
                .map(|f| f.unwrap().path())
                .filter(|p| p.extension().is_some_and(|e| e == extension))
                .map(|p| std::fs::read_to_string(p).unwrap())
                .collect()
        };
        let mut said: Vec<String> = Vec::new();
        for rust in files("src-tauri/src", "rs") {
            let rust = rust.replace("push_str(", "");
            said.extend(after(&rust, "tr(\"", '"').chain(after(&rust, "fill(\"", '"')).map(String::from));
        }
        for script in files("ui", "js") {
            said.extend(after(&script, " t('", '\'').chain(after(&script, "(t('", '\'')).chain(after(&script, "{t('", '\'')).map(String::from));
        }
        for page in files("ui", "html") {
            let body = page.split("<title>").nth(1).unwrap();
            for attribute in ["aria-label=\"", " title=\"", "placeholder=\""] {
                said.extend(after(body, attribute, '"').map(String::from));
            }
            said.extend(format!(">{body}").split('>').filter_map(|s| s.split('<').next()).map(|s| s.trim().to_string()));
        }
        // Names, and each language in its own words.
        said.retain(|s| !["", "Typed Up", "English", "Русский", "Українська"].contains(&s.as_str()));
        for sentence in &said {
            assert!(TABLE.contains_key(sentence), "not in strings.json: {sentence}");
        }
        for sentence in TABLE.keys() {
            assert!(said.contains(sentence), "said nowhere: {sentence}");
        }
    }
}
