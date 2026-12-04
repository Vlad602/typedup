import Foundation

/// A word Whisper repeats over noise ("и и и и и и" where the microphone held only a laptop's fan):
/// of 4 or more of the same word in a row the first stays. The same for a phrase of 2 or 3 words.
/// Windows' rule (`windows/core/src/repeats.rs`), with the same results, checked against the same
/// files (`Fixtures/repeated-words`). For the words of ONE track, in order, before lines are made of them.
public enum RepeatedWords {
    /// Three in a row is speech ("да, да, да"); from four on it is taken for noise.
    static let minRepeats = 4
    static let maxPhrase = 3

    // Scalars, not Characters, and these two properties: what Rust's `char::is_alphanumeric` and
    // `char::is_numeric` look at, so both apps cut a word at the same place.
    private static func isNumber(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .decimalNumber, .letterNumber, .otherNumber: return true
        default: return false
        }
    }

    private static func isWordPart(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isAlphabetic || isNumber(scalar)
    }

    private static func string(_ scalars: ArraySlice<Unicode.Scalar>) -> String {
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars)
        return String(view)
    }

    /// The word up to and including its last letter or digit, and what follows: its closing punctuation.
    private static func split(_ text: String) -> (body: String, tail: String) {
        let scalars = Array(text.unicodeScalars)
        let end = (scalars.lastIndex(where: isWordPart) ?? -1) + 1
        return (string(scalars[..<end]), string(scalars[end...]))
    }

    /// The word as it is compared: no case, no punctuation around it.
    private static func key(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        guard let first = scalars.firstIndex(where: isWordPart), let last = scalars.lastIndex(where: isWordPart) else { return "" }
        return string(scalars[first...last]).lowercased()
    }

    /// The words that stay: where each stood in `words`, and its text. The last word that stays takes
    /// the closing punctuation of the run ("Нет, нет, нет, нет." gives "Нет."), so a sentence still
    /// ends where it ended. A word with a digit is never noise: "5 5 5 5" is a number being read out.
    public static func drop(_ words: [String]) -> [(index: Int, text: String)] {
        let keys = words.map(key)
        func canRepeat(_ key: String) -> Bool { !key.isEmpty && !key.unicodeScalars.contains(where: isNumber) }
        var out: [(index: Int, text: String)] = []
        out.reserveCapacity(words.count)
        var i = 0
        while i < words.count {
            // The shortest phrase first: "и и и и и и" is one word six times, not "и и" three times.
            var run: (phrase: Int, times: Int)?
            for p in 1...maxPhrase where i + p <= keys.count && keys[i..<i + p].allSatisfy(canRepeat) {
                var n = 1
                while i + (n + 1) * p <= keys.count, keys[(i + n * p)..<(i + (n + 1) * p)] == keys[i..<i + p] { n += 1 }
                if n >= minRepeats {
                    run = (p, n)
                    break
                }
            }
            guard let run else {
                out.append((i, words[i]))
                i += 1
                continue
            }
            for j in i..<i + run.phrase { out.append((j, words[j])) }
            let end = i + run.phrase * run.times
            out[out.count - 1].text = split(out[out.count - 1].text).body + split(words[end - 1]).tail
            i = end
        }
        return out
    }
}
