import Foundation

/// A word Whisper repeats over noise ("и и и и и и" where the microphone held only a laptop's fan):
/// of 4 or more of the same word in a row the first stays. The same for a phrase of 2 or 3 words.
/// "In a row" is close in time (the next word starts less than a second after the previous ends)
/// and, where voices are told apart, within one voice: four "Да." to four questions stay, and so does
/// one word said by several people in turn.
/// Windows' rule (`windows/core/src/repeats.rs`), with the same results, checked against the same
/// files (`Fixtures/repeated-words`). For the words of ONE track, in order.
public enum RepeatedWords {
    /// Three in a row is speech ("да, да, да"); from four on it is taken for noise.
    static let minRepeats = 4
    static let maxPhrase = 3
    /// A pause this long between two words ends the run, seconds.
    static let maxPause = 1.0

    /// What Whisper puts around a word. Not "+" or "#": "C++" and "C#" are different words.
    private static let around = Set(" \t.,!?…:;\"'«»“”„‘’()[]{}-–—".unicodeScalars)

    /// Digits said in words are a number being read out ("пять пять пять пять"), never noise.
    private static let digitWords = Set([
        "zero", "oh", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
        "ноль", "нуль", "один", "два", "три", "четыре", "пять", "шесть", "семь", "восемь", "девять",
        "чотири", "п'ять", "п’ять", "пʼять", "шість", "сім", "вісім", "дев'ять", "дев’ять", "девʼять",
    ].map { Array($0.unicodeScalars) })

    // What Rust's `char::is_numeric` looks at, so both apps agree on "a word with a digit".
    private static func isNumber(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .decimalNumber, .letterNumber, .otherNumber: return true
        default: return false
        }
    }

    private static func string(_ scalars: ArraySlice<Unicode.Scalar>) -> String {
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars)
        return String(view)
    }

    /// The word up to the punctuation that closes it, and that punctuation.
    private static func split(_ text: String) -> (body: String, tail: String) {
        let scalars = Array(text.unicodeScalars)
        let end = (scalars.lastIndex(where: { !around.contains($0) }) ?? -1) + 1
        return (string(scalars[..<end]), string(scalars[end...]))
    }

    /// The word as it is compared: nothing around it, each scalar lower-cased on its own. An array
    /// of scalars and not a String: Swift's Strings are equal when they only look the same, and
    /// lower-casing a whole String follows context (the Greek final sigma) — Rust's does neither.
    private static func key(_ text: String) -> [Unicode.Scalar] {
        let scalars = Array(text.unicodeScalars)
        guard let first = scalars.firstIndex(where: { !around.contains($0) }),
              let last = scalars.lastIndex(where: { !around.contains($0) }) else { return [] }
        return scalars[first...last].flatMap { Array($0.properties.lowercaseMapping.unicodeScalars) }
    }

    private static func canRepeat(_ key: [Unicode.Scalar]) -> Bool {
        !key.isEmpty && !key.contains(where: isNumber) && !digitWords.contains(key)
    }

    private typealias Item = (index: Int, text: String, key: [Unicode.Scalar])

    /// One pass over words that follow each other at once. The last word that stays takes the
    /// closing punctuation of the run ("Нет, нет, нет, нет." gives "Нет."), so a sentence still ends
    /// where it ended.
    private static func pass(_ items: [Item]) -> [Item] {
        var out: [Item] = []
        out.reserveCapacity(items.count)
        var i = 0
        while i < items.count {
            // The shortest phrase first: "и и и и и и" is one word six times, not "и и" three times.
            var run: (phrase: Int, times: Int)?
            for p in 1...maxPhrase where i + p <= items.count && items[i..<i + p].allSatisfy({ canRepeat($0.key) }) {
                var n = 1
                while i + (n + 1) * p <= items.count, (0..<p).allSatisfy({ items[i + n * p + $0].key == items[i + $0].key }) {
                    n += 1
                }
                if n >= minRepeats {
                    run = (p, n)
                    break
                }
            }
            guard let run else {
                out.append(items[i])
                i += 1
                continue
            }
            out.append(contentsOf: items[i..<i + run.phrase])
            let end = i + run.phrase * run.times
            out[out.count - 1].text = split(out[out.count - 1].text).body + split(items[end - 1].text).tail
            i = end
        }
        return out
    }

    /// The words that stay: where each stood in `words`, and its text (its time is its own).
    /// `voices`: who said each word, where that is known — a run never crosses from one voice to
    /// another. A word with a digit, or a digit said in words, is never noise.
    public static func drop(_ words: [(text: String, start: Double, end: Double)], voices: [String]? = nil) -> [(index: Int, text: String)] {
        var out: [(index: Int, text: String)] = []
        out.reserveCapacity(words.count)
        var items: [Item] = []
        func settle() {
            // To the end: "и и и и да" four times is "и да" four times after one pass, once after two.
            while true {
                let next = pass(items)
                if next.count == items.count { break }
                items = next
            }
            out.append(contentsOf: items.map { ($0.index, $0.text) })
            items.removeAll(keepingCapacity: true)
        }
        for (i, word) in words.enumerated() {
            if i > 0, word.start - words[i - 1].end >= maxPause || (voices.map { $0[i] != $0[i - 1] } ?? false) { settle() }
            items.append((i, word.text, key(word.text)))
        }
        settle()
        return out
    }
}
