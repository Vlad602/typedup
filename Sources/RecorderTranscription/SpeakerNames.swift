import Foundation

/// Names instead of "Speaker N" (plan 0.2): the owner on the room's main voice — by the name from
/// Settings, or as "Me" in their language without one (`ownerLabel`, shown by the caller) — and
/// other people's names where the conversation itself shows them: someone is spoken to by name and
/// that person talks next. Everything else stays "Speaker N".
///
/// Why so narrow (2026-11-05, 38 calls): handing a small model the whole transcript gave names
/// with made-up evidence and one confident wrong name. Here the model only answers closed questions
/// about one word and five lines around it; who is spoken to is decided by turn-taking, not by
/// the model; and the checks below throw out what the model gets wrong most: "Сирус." between full
/// stops, "его, Андрея" (an oblique case is never an address in Russian), a name repeated after
/// someone mentioned it, a song, someone in the other person's room.
///
/// The owner never gets a name from the model: an address the owner answers may be meant for
/// someone off the call. Without the owner's name those answers still count, unseen — a name the
/// owner answered to is theirs as far as the call shows, so nobody else gets it without twice the
/// votes. Measured on the 38 calls (2026-11-09): with the owner's name and without it the same 5
/// names, all right, 0 wrong, 1 missed; ~6–7 s of model time per call on average.
///
/// Pure logic: the model sits behind `NameOracle`, so the rules run with a fake one in
/// `names-test --check`.
public enum SpeakerNames {
    /// One transcript line: `speaker` is the raw id ("room:S1", "call:S2", or "Speaker 1").
    public struct Line: Sendable {
        public var speaker: String
        public var start: Double
        public var text: String
        public init(speaker: String, start: Double, text: String) {
            self.speaker = speaker
            self.start = start
            self.text = text
        }
    }

    public enum Kind: String, Sendable { case address, selfIntro = "self", about }

    /// What the model is asked. Each answer is about one word in one place.
    public protocol NameOracle {
        /// Is `word` (as it stands in `line`) a person's first name; and its nominative.
        func firstName(_ word: String, inLine line: String) -> (isName: Bool, nominative: String)
        /// In `window` (five lines, the marked one with ">> "), is the name an address, a
        /// self-introduction, or about someone.
        func kind(of name: String, window: String) -> Kind
        /// Second, differently worded question: is the marked line spoken TO the name.
        func spokenTo(_ name: String, window: String) -> Bool
    }

    public struct Result: Sendable {
        /// Speaker id → name. Speakers without a name are absent.
        public var names: [String: String] = [:]
        public var questions = 0
        /// One line per place considered, for the log (no transcript text in it).
        public var notes: [String] = []
    }

    /// `owner`: the room's main voice, and the name the owner gave in Settings — nil when none was
    /// given: the owner then gets no name here at all (the caller shows `ownerLabel`), and the
    /// names the owner answered to stay off everyone else.
    /// `language`: the side's language code for a speaker id (nil = unknown).
    public static func resolve(lines: [Line], owner: (speaker: String, name: String?)?,
                               language: (String) -> String?, oracle: NameOracle) -> Result {
        var result = Result()
        let unnamedOwner = owner.flatMap { $0.name == nil ? $0.speaker : nil }
        var speakers: [String] = []
        for l in lines where !speakers.contains(l.speaker) { speakers.append(l.speaker) }
        var lower = Set<String>()
        for l in lines { for w in words(l.text) where w.first?.isLowercase == true { lower.insert(w) } }

        var lex: [String: (isName: Bool, nominative: String)] = [:]
        var votes: [String: [String: Int]] = [:]       // speaker → name key → votes
        var firm: [String: [String: Int]] = [:]        // address votes (answered by turn-taking)
        var shown: [String: [String: Int]] = [:]       // name key → display forms
        var voted = Set<String>()                       // one vote per (line, speaker, name)
        var seenLines: [String: Int] = [:]

        for (i, line) in lines.enumerated() {
            seenLines[line.speaker, default: 0] += 1
            let lineWords = words(line.text)
            for match in capitalized(line.text) {
                let w = match.word
                if lower.contains(w.lowercased()) || lineWords.count <= 1 { continue }
                let canAddress = setOff(line.text, match.range)
                let canSelf = seenLines[line.speaker, default: 0] <= 3 && line.start <= 120
                if !canAddress && !canSelf { continue }
                if lex[w] == nil {
                    lex[w] = oracle.firstName(w, inLine: line.text)
                    result.questions += 1
                }
                guard let lx = lex[w], lx.isName else { continue }
                let nominative = lx.nominative.isEmpty ? w : lx.nominative

                var others = speakers.filter { $0 != line.speaker }
                if let owner, let name = owner.name, key(w).prefix(3) != key(name).prefix(3) {
                    others.removeAll { $0 == owner.speaker }   // not the owner's name: not spoken to them
                }
                // Without the owner's name the owner stays among those it could be said to: their
                // answer is a vote that is never shown, only keeps that name off the others.
                if others.isEmpty && !canSelf { continue }   // nobody it could be said to
                let window = Self.window(lines, around: i)
                let kind = oracle.kind(of: w, window: window)
                result.questions += 1
                let next = i + 1 < lines.count ? lines[i + 1].speaker : nil

                var who: String?
                var note: String
                switch kind {
                case .address:
                    if !canAddress { note = "not set off" }
                    else if !callingForm(w, nominative, language(line.speaker)) { note = "not a calling form" }
                    else if let next, others.contains(next) {
                        result.questions += 1
                        if oracle.spokenTo(w, window: window) { who = next; note = next == unnamedOwner ? "vote (owner)" : "vote" }
                        else { note = "check: not spoken to" }
                    } else { note = "nobody else answers next" }
                case .selfIntro:
                    if canSelf { who = line.speaker; note = "vote (self)" } else { note = "self-intro late" }
                case .about:
                    note = "about"
                }
                if let who {
                    let k = key(nominative)
                    if voted.insert("\(i)|\(who)|\(k)").inserted {
                        votes[who, default: [:]][k, default: 0] += 1
                        shown[k, default: [:]][nominative, default: 0] += 1
                        if kind == .address { firm[who, default: [:]][k, default: 0] += 1 }
                    } else { note = "same line, counted once" }
                }
                result.notes.append("[\(TranscriptCombiner.mmss(line.start))] \(kind.rawValue): \(note)")
            }
        }

        // A speaker gets a name on 2 agreeing votes with no rival, on one address when the owner's
        // voice is known (turn-taking then tells the owner's answers from the others'), or on 3+
        // votes with 3x the rival. An owner without a name of their own gets none from here.
        var chosen: [String: String] = [:]
        for (s, c) in votes where s != unnamedOwner {
            let ranked = c.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            let (k1, n1) = ranked[0]
            let n2 = ranked.count > 1 ? ranked[1].value : 0
            let oneFirm = owner != nil && (firm[s]?[k1] ?? 0) >= 1
            if (n2 == 0 && (n1 >= 2 || oneFirm)) || (n1 >= 3 && n1 >= 3 * n2) { chosen[s] = k1 }
        }
        // One name never goes to two speakers: the clear majority keeps it, or nobody does. An
        // owner without a name holds every name they answered to (or gave): as far as this call
        // shows, it is theirs — someone else keeps it only with twice the owner's votes.
        let ownerVotes = unnamedOwner.flatMap { votes[$0] } ?? [:]
        var byKey: [String: [String]] = [:]
        for (s, k) in chosen { byKey[k, default: []].append(s) }
        for (k, ss) in byKey {
            let sorted = ss.sorted { (votes[$0]?[k] ?? 0) > (votes[$1]?[k] ?? 0) }
            let rival = max(ss.count > 1 ? (votes[sorted[1]]?[k] ?? 0) : 0, ownerVotes[k] ?? 0)
            let keep = (votes[sorted[0]]?[k] ?? 0) >= 2 * rival ? sorted[0] : nil
            for s in ss where s != keep { chosen[s] = nil }
        }
        for (s, k) in chosen {
            let form = shown[k]?.max { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }?.key ?? k
            result.names[s] = displayForm(form)
        }
        if let owner, let name = owner.name {
            result.names = result.names.filter { key($0.value).prefix(3) != key(name).prefix(3) }
            result.names[owner.speaker] = name
        }
        return result
    }

    /// How the owner is shown without a name of their own: "Me" in the language their side spoke
    /// (Whisper's code: "ru" → "Я"). A language not in the list → "Me".
    public static func ownerLabel(language: String?) -> String {
        language.flatMap { ownerLabels[$0.lowercased()] } ?? "Me"
    }

    private static let ownerLabels: [String: String] = [
        "en": "Me", "ru": "Я", "uk": "Я", "be": "Я", "bg": "Аз", "mk": "Јас", "kk": "Мен",
        "de": "Ich", "fr": "Moi", "es": "Yo", "it": "Io", "pt": "Eu", "ro": "Eu", "ca": "Jo",
        "nl": "Ik", "af": "Ek", "sv": "Jag", "no": "Jeg", "nn": "Jeg", "da": "Jeg", "is": "Ég",
        "fi": "Minä", "et": "Mina", "lv": "Es", "lt": "Aš", "pl": "Ja", "cs": "Já", "sk": "Ja",
        "sl": "Jaz", "hr": "Ja", "bs": "Ja", "hu": "Én", "tr": "Ben", "az": "Mən", "uz": "Men",
        "el": "Εγώ", "ka": "მე", "hy": "Ես", "he": "אני", "ar": "أنا", "fa": "من", "ur": "میں",
        "hi": "मैं", "bn": "আমি", "ja": "私", "zh": "我", "yue": "我", "ko": "나", "vi": "Tôi",
        "th": "ฉัน", "id": "Saya", "ms": "Saya", "tl": "Ako", "sw": "Mimi",
    ]

    /// The room's main voice: the room speaker with the most words. nil if the room never spoke.
    public static func roomMainVoice(_ lines: [Line]) -> String? {
        var count: [String: Int] = [:]
        for l in lines where l.speaker.hasPrefix("room:") { count[l.speaker, default: 0] += words(l.text).count }
        return count.max { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }?.key
    }

    // MARK: - Mechanical checks

    /// The five lines the model sees, the line in question marked.
    static func window(_ lines: [Line], around i: Int) -> String {
        var speakers: [String] = []
        for l in lines where !speakers.contains(l.speaker) { speakers.append(l.speaker) }
        let label = { (s: String) in "Speaker \((speakers.firstIndex(of: s) ?? 0) + 1)" }
        let lo = max(0, i - 2), hi = min(lines.count, i + 3)
        let body = (lo..<hi).map { j in (j == i ? ">> " : "   ") + "\(label(lines[j].speaker)): \(lines[j].text)" }
        return "Speakers on the call: " + speakers.map(label).joined(separator: ", ") + "\n\n" + body.joined(separator: "\n")
    }

    /// Set off the way an address is written: punctuation on both sides, a comma on at least one
    /// ("Саша, глянь", "спасибо, Сань"). A bare "Сирус." between full stops is a list or noise.
    static func setOff(_ text: String, _ range: Range<String.Index>) -> Bool {
        let before = text[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
        let after = text[range.upperBound...].trimmingCharacters(in: .whitespaces)
        let left = before.isEmpty || ",.!?…:;—-".contains(before.last!)
        let right = after.isEmpty || ",.!?…".contains(after.first!)
        let comma = before.last == "," || after.first == ","
        return left && right && comma
    }

    /// Russian addresses use the nominative or its truncated vocative (Саня → Сань, Саша → Саш),
    /// never an oblique case (Андрея, Игорем). Other languages: the same stem is enough.
    static func callingForm(_ word: String, _ nominative: String, _ language: String?) -> Bool {
        let w = fold(word), n = fold(nominative)
        if w == n { return true }
        guard language == "ru" else { return w.prefix(3) == n.prefix(3) }
        guard let last = n.last, "аяо".contains(last) else { return false }
        let stem = String(n.dropLast())
        return w == stem || w == stem + "ь"
    }

    /// Grouping key of a name: its first letters (Серёжа and Серёга, Саня and Сань meet).
    static func key(_ name: String) -> String {
        let n = fold(name)
        return String(n.prefix(max(3, n.count - 2)))
    }

    private static func fold(_ s: String) -> String {
        s.lowercased().replacingOccurrences(of: "ё", with: "е")
    }

    /// Words of a line (letters first, then letters, digits, apostrophes, hyphens).
    static func words(_ text: String) -> [String] {
        matches(wordPattern, in: text).map(\.word)
    }

    /// Capitalized words: the only candidates — a name is written with a capital.
    static func capitalized(_ text: String) -> [(word: String, range: Range<String.Index>)] {
        matches(capitalPattern, in: text)
    }

    private static let wordPattern = try! NSRegularExpression(pattern: "[^\\W\\d_][\\w'’-]*")
    private static let capitalPattern = try! NSRegularExpression(pattern: "[A-ZА-ЯЁІЇЄҐ][a-zа-яёіїєґ'’-]+")

    private static func matches(_ re: NSRegularExpression, in text: String) -> [(word: String, range: Range<String.Index>)] {
        re.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { m in
            Range(m.range, in: text).map { (String(text[$0]), $0) }
        }
    }

    /// The model tends to keep a cut-short Russian address as is ("Сань"); in a list of names it
    /// reads better whole ("Саня"). Only for forms in this short list of common names — anything
    /// else stays as the model gave it, and so does a name that is already whole ("Влад" is not a
    /// cut-short "Влада", "Стас" not "Стася").
    static func displayForm(_ name: String) -> String {
        guard let last = name.last, !"аяоеиыуюэ".contains(last.lowercased()),
              !shortNames.contains(fold(name)), !wholeNames.contains(fold(name)) else { return name }
        let candidates = last == "ь" ? [String(name.dropLast()) + "я"] : [name + "а", name + "я"]
        return candidates.first { shortNames.contains(fold($0)) } ?? name
    }

    /// Whole names that look like a cut-short form of one in `shortNames`.
    private static let wholeNames: Set<String> = ["влад", "олесь"]

    private static let shortNames: Set<String> = Set("""
        саша саня сеня леша леха лёша лёха женя дима митя миша паша петя вася ваня коля толя
        федя гриша гоша гена жора костя тема тёма слава стас стася влада вова лева лёва рома
        сережа серега серёжа серёга юра яша боря витя виталя веня миля даня илья саша лена
        таня оля аня катя маша даша наташа света ира вика надя люда люба юля настя ксюша галя
        валя тося тася зоя нина вера соня поля лиза алена алёна марина полина кристина дина
        лиля аля варя ярик славик тоня олеся
        """.split(whereSeparator: \.isWhitespace).map { $0.replacingOccurrences(of: "ё", with: "е") })
}
