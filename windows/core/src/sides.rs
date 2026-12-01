//! Which side of a call speaks when — the Mac's `CallSides` — and the choices around speech
//! recognition that do not depend on the recognizer, from the Mac's `Transcriber`: where the language
//! is sampled and when it is locked, which segments are silence's hallucinations, the owner's label.
//! Tracks 2 (the microphone: the room) and 3 (the system sound: the call) are read apart, so the
//! side of every word is known by construction (the Mac's rule 14; why: `CallSides.swift`).
//!
//! Until W2 the microphone is taken as it is, not cleaned of the other side's echo (the Mac runs it
//! through WebRTC first): through speakers the room side also hears the call. With headphones the
//! two are apart already.

/// 10 ms frames, as on the Mac.
pub const FRAME_SECONDS: f64 = 0.01;
const FRAME: usize = 480; // at 48 kHz
const PER_FRAME_16K: usize = 160;
/// The low-pass in front of 48 → 16 kHz: a windowed sinc, cut at 7.2 kHz (16 kHz keeps up to 8).
const TAPS: usize = 63;

/// The level of each 10 ms frame of a 48 kHz track, as it is read.
#[derive(Default)]
pub struct Levels {
    /// Mean square of each frame.
    pub power: Vec<f32>,
    sum: f32,
    in_frame: usize,
}

impl Levels {
    pub fn push(&mut self, samples: &[f32]) {
        for &x in samples {
            self.sum += x * x;
            self.in_frame += 1;
            if self.in_frame == FRAME {
                self.power.push(self.sum / FRAME as f32);
                (self.sum, self.in_frame) = (0.0, 0);
            }
        }
    }
}

/// Which of a recording's outer tracks, in the order a reader lists them, is the mix: the one whose
/// level the other two add up to (the mix is their sum, `writer.rs`). Arguments: the levels of the
/// three as listed. True: the first is. Media Foundation lists a file's tracks in an order of its own
/// (the reverse of the file's, 2026-11-27) and says nothing that ties them to the file's — the room,
/// track 2, is the middle one either way. Files of 0.1.0–0.1.1 list the mix last; from 0.1.2 on the
/// mix is written last on disk, so it is listed first (`writer.rs`). Where both fit alike (one side silent all along, so the mix
/// is the other side), either answer gives the same text.
pub fn first_is_mix(first: &[f32], middle: &[f32], last: &[f32]) -> bool {
    let misfit = |mix: &[f32], a: &[f32], b: &[f32]| {
        let (mut off, mut total) = (0f64, 0f64);
        for ((&m, &a), &b) in mix.iter().zip(a).zip(b) {
            off += (m as f64 - a as f64 - b as f64).abs();
            total += m as f64;
        }
        off / total.max(1e-12)
    };
    misfit(first, middle, last) < misfit(last, first, middle)
}

/// One side's track as it is read: the level of each 10 ms frame and the sound at 16 kHz for
/// Whisper (~230 MB an hour, as on the Mac).
pub struct Side {
    /// The level of each 10 ms frame.
    pub levels: Levels,
    /// The sound at 16 kHz.
    pub samples: Vec<f32>,
    /// Above it a frame counts as speech; None: no speech on this track. Set by `finish`.
    pub threshold: Option<f32>,
    /// After `shorten`: where each kept stretch starts, (in `samples`, in the track), in samples.
    map: Vec<(usize, usize)>,
    taps: Vec<f32>,
    /// The last input samples the filter still needs, then the new ones.
    history: Vec<f32>,
    /// Where in `history` the next 16 kHz sample's window ends.
    next: usize,
}

impl Default for Side {
    fn default() -> Self {
        Self::new()
    }
}

impl Side {
    pub fn new() -> Side {
        let cutoff = 7_200.0 / 48_000.0;
        let middle = (TAPS - 1) as f64 / 2.0;
        let mut taps: Vec<f64> = (0..TAPS)
            .map(|i| {
                let x = i as f64 - middle;
                let sinc = if x == 0.0 { 2.0 * cutoff } else { (std::f64::consts::TAU * cutoff * x).sin() / (std::f64::consts::PI * x) };
                let t = std::f64::consts::TAU * i as f64 / (TAPS - 1) as f64;
                sinc * (0.42 - 0.5 * t.cos() + 0.08 * (2.0 * t).cos()) // Blackman
            })
            .collect();
        let gain: f64 = taps.iter().sum();
        taps.iter_mut().for_each(|t| *t /= gain);
        Side {
            levels: Levels::default(),
            samples: Vec::new(),
            threshold: None,
            map: Vec::new(),
            taps: taps.into_iter().map(|t| t as f32).collect(),
            history: vec![0.0; TAPS - 1],
            next: TAPS - 1,
        }
    }

    /// The next stretch of the track, 48 kHz.
    pub fn push(&mut self, samples: &[f32]) {
        self.levels.push(samples);
        self.history.extend_from_slice(samples);
        while self.next < self.history.len() {
            let window = &self.history[self.next + 1 - TAPS..=self.next];
            self.samples.push(window.iter().zip(&self.taps).map(|(x, t)| x * t).sum());
            self.next += 3;
        }
        let used = self.next + 1 - TAPS;
        self.history.drain(..used);
        self.next -= used;
    }

    /// The whole track is in: decides whether it holds speech.
    pub fn finish(&mut self) {
        self.threshold = speech_threshold(&self.levels.power);
    }

    /// Whether this side has at least 0.2 s of speech within 1 s of [start, end]: what Whisper wrote
    /// over a side's silence is a hallucination. The pad is wide: Whisper's times can be a second off.
    pub fn has_speech(&self, start: f64, end: f64) -> bool {
        const PAD: f64 = 1.0;
        const MINIMUM: f64 = 0.2;
        let Some(t) = self.threshold else { return false };
        let a = ((start - PAD) / FRAME_SECONDS).max(0.0) as usize;
        let b = (((end + PAD) / FRAME_SECONDS).ceil().max(0.0) as usize).min(self.levels.power.len());
        a < b && self.levels.power[a..b].iter().filter(|&&p| p > t).count() as f64 * FRAME_SECONDS >= MINIMUM
    }

    /// Only the stretches where this side speaks (±0.2 s), back to back — for finding its language:
    /// on a side that talks 10% of the time the 30 s probes would land mostly on silence, and silence
    /// answers confidently in any language.
    pub fn speech_only(&self) -> Vec<f32> {
        const PAD: usize = 20;
        let Some(t) = self.threshold else { return Vec::new() };
        let mut keep = vec![false; self.levels.power.len()];
        for (f, _) in self.levels.power.iter().enumerate().filter(|&(_, &p)| p > t) {
            keep[f.saturating_sub(PAD)..=(f + PAD).min(self.levels.power.len() - 1)].fill(true);
        }
        let mut out = Vec::new();
        for (f, _) in keep.iter().enumerate().filter(|&(_, &k)| k) {
            let a = (f * PER_FRAME_16K).min(self.samples.len());
            out.extend_from_slice(&self.samples[a..(a + PER_FRAME_16K).min(self.samples.len())]);
        }
        out
    }

    /// Drops the side's long silences: Whisper reads its speech with a second of what surrounds it,
    /// in order. Each side is quiet while the other one talks, and every 30 s Whisper reads costs a
    /// pass of the model, silence or not. In place: no second copy of the track. `track_time` puts
    /// Whisper's times back on the track; `has_speech` and `talk_seconds` still read the whole track.
    pub fn shorten(&mut self) {
        const PAD: usize = 100; // frames: 1 s each way, so a pause under 2 s stays whole
        let Some(t) = self.threshold else { return };
        if !self.map.is_empty() {
            return; // once: the frames' places are the whole track's
        }
        let n = self.levels.power.len();
        let mut keep = vec![false; n];
        for (f, _) in self.levels.power.iter().enumerate().filter(|&(_, &p)| p > t) {
            keep[f.saturating_sub(PAD)..=(f + PAD).min(n - 1)].fill(true);
        }
        let mut written = 0;
        for f in (0..n).filter(|&f| keep[f]) {
            let a = (f * PER_FRAME_16K).min(self.samples.len());
            let b = (a + PER_FRAME_16K).min(self.samples.len());
            if f == 0 || !keep[f - 1] {
                self.map.push((written, a));
            }
            self.samples.copy_within(a..b, written); // written <= a: frames only ever move back
            written += b - a;
        }
        self.samples.truncate(written); // no shrink_to_fit: it may copy, a second track at once
    }

    /// A time in what Whisper read (seconds) on the whole track; unchanged before `shorten`.
    pub fn track_time(&self, t: f64) -> f64 {
        let rate = PER_FRAME_16K as f64 / FRAME_SECONDS;
        let at = t.max(0.0) * rate;
        let i = self.map.partition_point(|&(short, _)| short as f64 <= at).saturating_sub(1);
        self.map.get(i).map_or(t, |&(short, track)| (track as f64 + at - short as f64) / rate)
    }

    /// Seconds of speech, for the log.
    pub fn talk_seconds(&self) -> f64 {
        self.threshold.map_or(0, |t| self.levels.power.iter().filter(|&&p| p > t).count()) as f64 * FRAME_SECONDS
    }

    /// What Whisper reads: the whole track, or after `shorten` its speech.
    pub fn seconds(&self) -> f64 {
        self.samples.len() as f64 / (PER_FRAME_16K as f64 / FRAME_SECONDS)
    }
}

/// Halfway (in dB) between a track's noise floor and its speech level, or None when the track has
/// no speech: under a second of signal, less than 20 dB between the two, or the loud end below
/// −65 dBFS. Digital silence (the system track between talkers) is not the floor.
pub fn speech_threshold(power: &[f32]) -> Option<f32> {
    let mut db: Vec<f32> = power.iter().filter(|&&p| p > 1e-11).map(|p| 10.0 * p.log10()).collect();
    if db.len() < 100 {
        return None;
    }
    db.sort_by(f32::total_cmp);
    let floor = db[db.len() / 10];
    let loud = db[(db.len() - 1).min(db.len() * 995 / 1000)]; // speech at least 0.5% of the time
    (loud - floor >= 20.0 && loud > -65.0).then(|| 10f32.powf((floor + loud) / 2.0 / 10.0))
}

/// 30 s windows (Whisper looks at no more) spread over the recording, loud enough to hold speech:
/// not the opening — the microphone is live before anyone speaks. The bar is relative to the whole
/// file's level; if nothing clears it, the loudest probed window. Each window once: on a short side
/// they coincide, and every probe is a pass of the model's encoder (the Mac probes them all).
pub fn probe_windows(samples: &[f32]) -> Vec<&[f32]> {
    const LENGTH: usize = 30 * 16_000;
    let overall = rms(samples);
    if overall <= 0.0 {
        return Vec::new();
    }
    let (mut loud, mut loudest_quiet): (Vec<&[f32]>, Option<(f32, &[f32])>) = (Vec::new(), None);
    let mut starts = Vec::new();
    for fraction in [0.05, 0.2, 0.35, 0.5, 0.65, 0.8] {
        let start = ((samples.len() as f64 * fraction) as usize).min(samples.len().saturating_sub(LENGTH));
        if starts.contains(&start) {
            continue;
        }
        starts.push(start);
        let window = &samples[start..(start + LENGTH).min(samples.len())];
        let level = rms(window);
        if level >= overall * 0.4 {
            loud.push(window);
        } else if loudest_quiet.is_none_or(|(l, _)| level > l) {
            loudest_quiet = Some((level, window));
        }
    }
    match loudest_quiet {
        Some((_, window)) if loud.is_empty() => vec![window],
        _ => loud,
    }
}

/// The language to hold for the whole side, from what each window said (code, probability), and a
/// note for the log. A window under 0.5 does not vote; a language is held only when 60% of the votes
/// agree — a call that really switches languages is served better by Whisper's own detection.
pub fn vote(detected: &[(String, f32)]) -> (Option<String>, String) {
    let mut votes: Vec<(&str, usize, f32)> = Vec::new();
    for (language, p) in detected.iter().filter(|(_, p)| *p >= 0.5) {
        match votes.iter_mut().find(|(l, _, _)| *l == language.as_str()) {
            Some((_, n, best)) => (*n, *best) = (*n + 1, best.max(*p)),
            None => votes.push((language.as_str(), 1, *p)),
        }
    }
    let total: usize = votes.iter().map(|v| v.1).sum();
    // The earliest wins a tie: the same input always gives the same language.
    let Some(&(winner, n, p)) = votes.iter().fold(None, |best: Option<&(&str, usize, f32)>, v| match best {
        Some(b) if b.1 >= v.1 => Some(b),
        _ => Some(v),
    }) else {
        return (None, format!("undecided across {} window(s)", detected.len()));
    };
    if (n as f64) < total as f64 * 0.6 {
        let all: Vec<String> = votes.iter().map(|(l, n, _)| format!("{l} {n}")).collect();
        return (None, format!("windows disagree ({})", all.join(", ")));
    }
    (Some(winner.to_string()), format!("locked {winner} ({n}/{total} windows, p={p:.2})"))
}

/// Enough probes to stop: every window so far sure (0.8 or more) of one language, and either two of
/// them or one that agrees with the other side. Each probe is a pass of the model's encoder, and most
/// calls keep one language; `vote` then holds the same language the remaining windows would rarely change.
pub fn settled(detected: &[(String, f32)], other: Option<&str>) -> bool {
    let Some((first, _)) = detected.first() else { return false };
    detected.iter().all(|(l, p)| l == first && *p >= 0.8) && (detected.len() >= 2 || other == Some(first.as_str()))
}

/// Phrases Whisper writes over silence and noise (from subtitle credits it learned on), matched in
/// short segments only, so speech that mentions subtitles stays.
const HALLUCINATIONS: [&str; 18] = [
    "субтитры делал", "субтитры сделал", "субтитры создавал", "редактор субтитров",
    "dimatorzok", "продолжение следует", "спасибо за просмотр", "подписывайтесь на канал",
    "thank you for watching", "thanks for watching", "please subscribe", "amara.org",
    "дякую за перегляд", "дякую за увагу", "субтитри створив", "редактор субтитрів",
    "продовження далі", "підписуйтесь на канал",
];

/// A segment that is almost certainly not speech: the model itself is sure there is none and still
/// wrote something, or a short one is a known credit line.
pub fn is_hallucination(text: &str, words: usize, no_speech: f32) -> bool {
    let text = text.to_lowercase();
    no_speech > 0.85 || (words <= 12 && HALLUCINATIONS.iter().any(|h| text.contains(h)))
}

/// How the owner is shown without a name of their own: "Me" in the language their side spoke
/// (Whisper's code); a language not in the list → "Me".
pub fn owner_label(language: Option<&str>) -> &'static str {
    const LABELS: [(&str, &str); 54] = [
        ("en", "Me"), ("ru", "Я"), ("uk", "Я"), ("be", "Я"), ("bg", "Аз"), ("mk", "Јас"), ("kk", "Мен"),
        ("de", "Ich"), ("fr", "Moi"), ("es", "Yo"), ("it", "Io"), ("pt", "Eu"), ("ro", "Eu"), ("ca", "Jo"),
        ("nl", "Ik"), ("af", "Ek"), ("sv", "Jag"), ("no", "Jeg"), ("nn", "Jeg"), ("da", "Jeg"), ("is", "Ég"),
        ("fi", "Minä"), ("et", "Mina"), ("lv", "Es"), ("lt", "Aš"), ("pl", "Ja"), ("cs", "Já"), ("sk", "Ja"),
        ("sl", "Jaz"), ("hr", "Ja"), ("bs", "Ja"), ("hu", "Én"), ("tr", "Ben"), ("az", "Mən"), ("uz", "Men"),
        ("el", "Εγώ"), ("ka", "მე"), ("hy", "Ես"), ("he", "אני"), ("ar", "أنا"), ("fa", "من"), ("ur", "میں"),
        ("hi", "मैं"), ("bn", "আমি"), ("ja", "私"), ("zh", "我"), ("yue", "我"), ("ko", "나"), ("vi", "Tôi"),
        ("th", "ฉัน"), ("id", "Saya"), ("ms", "Saya"), ("tl", "Ako"), ("sw", "Mimi"),
    ];
    let language = language.map(str::to_lowercase);
    LABELS.iter().find(|(code, _)| Some(*code) == language.as_deref()).map_or("Me", |(_, label)| label)
}

/// "Vocabulary" from Settings as Whisper's prompt: one list, a comma between the words however they
/// were typed (lines or commas), without control characters (a command line and C can't carry them),
/// whole words up to 500 characters: Whisper keeps only about 220 tokens of a prompt, and a command line
/// has its limit too.
pub fn prompt(vocabulary: &str) -> String {
    const MOST: usize = 500;
    let mut list = String::new();
    let words = vocabulary.split(|c: char| c == ',' || c.is_control()).map(str::trim).filter(|w| !w.is_empty());
    for word in words {
        let separator = if list.is_empty() { "" } else { ", " };
        if list.chars().count() + separator.len() + word.chars().count() > MOST {
            break;
        }
        list.push_str(separator);
        list.push_str(word);
    }
    list
}

fn rms(samples: &[f32]) -> f32 {
    if samples.is_empty() {
        return 0.0;
    }
    (samples.iter().map(|&x| x as f64 * x as f64).sum::<f64>() / samples.len() as f64).sqrt() as f32
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tone(hz: f64, seconds: f64, amplitude: f32) -> Vec<f32> {
        (0..(seconds * 48_000.0) as usize).map(|i| (i as f64 * hz * std::f64::consts::TAU / 48_000.0).sin() as f32 * amplitude).collect()
    }

    fn side(chunks: &[Vec<f32>]) -> Side {
        let mut s = Side::new();
        for c in chunks {
            s.push(c);
        }
        s.finish();
        s
    }

    #[test]
    fn down_to_16k_keeps_speech_and_drops_what_would_fold_back() {
        // In uneven pieces: the filter carries over between them.
        let one_k = tone(1_000.0, 1.0, 0.5);
        let mut s = Side::new();
        for piece in one_k.chunks(777) {
            s.push(piece);
        }
        assert_eq!(s.samples.len(), 16_000);
        let level = rms(&s.samples[1_000..]);
        assert!((level - 0.5 / 2f32.sqrt()).abs() < 0.01, "1 kHz passes: {level}");
        let mut high = Side::new();
        high.push(&tone(12_000.0, 1.0, 0.5));
        assert!(rms(&high.samples[1_000..]) < 0.005, "12 kHz would fold to 4 kHz");
    }

    #[test]
    fn speech_is_found_against_the_noise_floor_and_silence_is_not_speech() {
        // 20 s of room noise at −70 dBFS with 2 s of talk at about −20.
        let noise: Vec<f32> = (0..20 * 48_000).map(|i| if i % 2 == 0 { 0.0003 } else { -0.0003 }).collect();
        let s = side(&[noise.clone(), tone(300.0, 2.0, 0.1), noise.clone()]);
        assert!(s.threshold.is_some());
        assert!(s.has_speech(20.5, 21.0));
        assert!(!s.has_speech(5.0, 8.0), "noise alone");
        assert!(s.has_speech(22.5, 23.0), "within the pad");
        assert!((s.talk_seconds() - 2.0).abs() < 0.05);
        // 2 s of talk ±0.2 s, at 16 kHz.
        assert!((s.speech_only().len() as f64 / 16_000.0 - 2.4).abs() < 0.03);
        // Only noise; and digital silence with a quiet hum: no speech.
        assert!(side(&[noise.clone(), noise]).threshold.is_none());
        assert!(side(&[vec![0.0; 48_000 * 10], tone(300.0, 2.0, 0.0001)]).threshold.is_none());
    }

    #[test]
    fn long_silences_are_dropped_and_times_go_back_on_the_track() {
        // Talk at 10–12 s and 40–41 s of a minute of room noise.
        let noise = |s: f64| -> Vec<f32> { (0..(s * 48_000.0) as usize).map(|i| if i % 2 == 0 { 0.0003 } else { -0.0003 }).collect() };
        let mut s = side(&[noise(10.0), tone(300.0, 2.0, 0.1), noise(28.0), tone(300.0, 1.0, 0.1), noise(19.0)]);
        assert_eq!(s.track_time(5.0), 5.0, "not shortened yet");
        s.shorten();
        // Each talk ±1 s: 4 s and 3 s.
        assert!((s.seconds() - 7.0).abs() < 0.05, "{}", s.seconds());
        assert!((s.track_time(0.0) - 9.0).abs() < 0.02);
        assert!((s.track_time(2.0) - 11.0).abs() < 0.02, "inside the first stretch");
        assert!((s.track_time(5.0) - 40.0).abs() < 0.02, "1 s into the second stretch");
        assert!(s.has_speech(40.2, 40.5), "the whole track still decides what is speech");
    }

    #[test]
    fn probing_stops_once_the_language_is_clear() {
        let ru = |p: f32| ("ru".to_string(), p);
        assert!(!settled(&[], Some("ru")));
        assert!(!settled(&[ru(0.95)], None), "one window alone");
        assert!(settled(&[ru(0.95)], Some("ru")), "agrees with the other side");
        assert!(!settled(&[ru(0.95)], Some("en")));
        assert!(settled(&[ru(0.9), ru(0.85)], None));
        assert!(!settled(&[ru(0.9), ru(0.6)], None), "one unsure window");
        assert!(!settled(&[ru(0.9), ("en".to_string(), 0.9)], None), "they disagree");
    }

    #[test]
    fn the_language_is_probed_where_there_is_sound() {
        let mut samples = vec![0.0f32; 16_000 * 200];
        assert!(probe_windows(&samples).is_empty(), "nothing at all");
        // Talk only in the second half: the windows from there, not the silent start.
        samples[16_000 * 100..].iter_mut().enumerate().for_each(|(i, x)| *x = ((i % 50) as f32 - 25.0) / 100.0);
        let windows = probe_windows(&samples);
        assert_eq!(windows.len(), 3, "0.5, 0.65 and 0.8 of the way");
        assert!(windows.iter().all(|w| w.len() == 16_000 * 30));
        // A short one: one window of what there is, probed once.
        assert_eq!(probe_windows(&[0.1; 16_000]).len(), 1);
    }

    #[test]
    fn a_language_is_held_only_when_the_windows_agree() {
        let d = |v: &[(&str, f32)]| v.iter().map(|(l, p)| (l.to_string(), *p)).collect::<Vec<_>>();
        assert_eq!(vote(&d(&[("uk", 0.9), ("uk", 0.95), ("en", 0.6)])).0.as_deref(), Some("uk"));
        assert_eq!(vote(&d(&[("ru", 0.9), ("en", 0.9)])).0, None, "1 : 1");
        assert_eq!(vote(&d(&[("en", 0.4), ("ru", 0.45)])).0, None, "nobody sure");
        assert_eq!(vote(&d(&[("en", 0.3), ("ru", 0.8)])).0.as_deref(), Some("ru"), "an unsure window does not vote");
        assert_eq!(vote(&[]).1, "undecided across 0 window(s)");
    }

    #[test]
    fn the_mix_is_the_track_the_other_two_add_up_to() {
        // Levels per frame: the room talks, then the call; the mix is their sum (with a little codec noise).
        let room: Vec<f32> = (0..400).map(|i| if i < 200 { 0.01 } else { 0.0001 }).collect();
        let call: Vec<f32> = (0..400).map(|i| if i < 200 { 0.0 } else { 0.02 }).collect();
        let mix: Vec<f32> = room.iter().zip(&call).map(|(r, c)| (r + c) * 1.05).collect();
        assert!(first_is_mix(&mix, &room, &call), "written order");
        assert!(!first_is_mix(&call, &room, &mix), "Media Foundation's order: reversed");
    }

    #[test]
    fn silence_hallucinations_and_the_owners_label() {
        assert!(is_hallucination(" Продолжение следует...", 2, 0.1));
        assert!(is_hallucination(" Hello there.", 2, 0.9));
        assert!(!is_hallucination(" Thanks for watching the demo with me, now the numbers we discussed last week about the quarter.", 17, 0.1));
        assert_eq!(owner_label(Some("ru")), "Я");
        assert_eq!(owner_label(Some("EN")), "Me");
        assert_eq!(owner_label(Some("xx")), "Me");
        assert_eq!(owner_label(None), "Me");
    }

    #[test]
    fn prompt_is_one_list() {
        assert_eq!(prompt(" Acme ,Kubernetes\r\n\nOlena Petrenko,\t, "), "Acme, Kubernetes, Olena Petrenko");
        assert_eq!(prompt("a\0b"), "a, b");
        assert_eq!(prompt(" \n , "), "");
        let long = prompt(&"Кvitka, ".repeat(100));
        assert!(long.chars().count() <= 500 && long.ends_with("Кvitka"), "cut at a whole word: {long}");
    }
}
