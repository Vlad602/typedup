import Foundation
import RecorderLogic

/// One ASR word (or, as a fallback, a whole Whisper segment) with its time span.
/// `text` keeps Whisper's own spacing/punctuation (words usually carry a leading
/// space) so concatenation reproduces natural text.
struct WordToken {
    var text: String
    var start: Double
    var end: Double
}

/// One diarization turn: a speaker label active over a time span (seconds).
struct DiarTurn {
    var start: Double
    var end: Double
    var speaker: String
}

/// One emitted turn in the final transcript (contiguous words by one speaker).
struct SpeakerLine {
    var speaker: String   // raw diarizer id; mapped to "Speaker N" at render time
    var start: Double
    var text: String
}

/// Pure "who said what" merge of an ASR word stream and a diarization turn stream,
/// following the whisperX / whisper-diarization algorithm:
///   1. assign each word to the speaker whose turn(s) overlap it most (time overlap);
///   2. realign — only let speaker switches land at sentence boundaries, snapping
///      stray single-word flips to the dominant speaker of the sentence;
///   3. merge consecutive same-speaker words into turns;
///   4. render grouped by speaker turn, with a per-turn [mm:ss] timestamp.
/// No I/O, no concurrency — deterministic and unit-testable.
enum TranscriptCombiner {

    private struct AssignedWord {
        var text: String
        var start: Double
        var end: Double
        var speaker: String
    }

    private static let sentenceEnd: Set<Character> = [".", "?", "!", "…"]
    private static let maxWordsInSentence = 50

    // MARK: - Public

    static func combine(words rawWords: [WordToken], turns rawTurns: [DiarTurn]) -> [SpeakerLine] {
        guard !rawWords.isEmpty else { return [] }
        let turns = rawTurns.sorted { $0.start < $1.start }

        var assigned = rawWords.map {
            AssignedWord(text: $0.text, start: $0.start, end: $0.end,
                         speaker: assignSpeaker(start: $0.start, end: $0.end, turns: turns))
        }
        realign(&assigned)
        dropRepeats(&assigned)
        return mergeIntoTurns(assigned)
    }

    /// Lines of ONE side of a call (its own track, transcribed on its own), words already
    /// carrying their speaker: realign within the side, then break a line wherever the speaker
    /// pauses longer than `gap` seconds, so the other side's lines can slot in between.
    static func lines(words rawWords: [WordToken], speakers: [String], gap: Double) -> [SpeakerLine] {
        guard !rawWords.isEmpty, rawWords.count == speakers.count else { return [] }
        var assigned = zip(rawWords, speakers).map {
            AssignedWord(text: $0.text, start: $0.start, end: $0.end, speaker: $1)
        }
        realign(&assigned)
        dropRepeats(&assigned)
        var lines: [SpeakerLine] = []
        var lastEnd = -Double.greatestFiniteMagnitude
        for w in assigned {
            if var cur = lines.last, cur.speaker == w.speaker, w.start - lastEnd <= gap {
                cur.text += w.text
                lines[lines.count - 1] = cur
            } else {
                lines.append(SpeakerLine(speaker: w.speaker, start: w.start, text: w.text))
            }
            lastEnd = max(lastEnd, w.end)
        }
        return lines
    }

    /// Lines of all sides in time order; neighbours by the same speaker are joined. Where both
    /// sides talk at once, each keeps its own line, ordered by when it began.
    static func interleave(_ lines: [SpeakerLine]) -> [SpeakerLine] {
        let ordered = lines.enumerated().sorted {
            $0.element.start != $1.element.start ? $0.element.start < $1.element.start : $0.offset < $1.offset
        }.map(\.element)
        var out: [SpeakerLine] = []
        for line in ordered {
            if var cur = out.last, cur.speaker == line.speaker {
                cur.text += line.text
                out[out.count - 1] = cur
            } else {
                out.append(line)
            }
        }
        return out
    }

    /// `names`: speaker id → name, shown instead of "Speaker N". Numbers are still counted over
    /// every speaker in order of appearance, so an unnamed one keeps the number it would have had.
    static func render(_ lines: [SpeakerLine], names: [String: String] = [:]) -> String {
        var labelMap: [String: Int] = [:]
        var nextLabel = 1
        func label(_ id: String) -> String {
            let n: Int
            if let known = labelMap[id] { n = known } else {
                n = nextLabel
                labelMap[id] = n
                nextLabel += 1
            }
            return names[id] ?? "Speaker \(n)"
        }

        var blocks: [String] = []
        for line in lines {
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            blocks.append("\(label(line.speaker)) [\(mmss(line.start))]: \(text)")
        }
        return blocks.isEmpty ? "" : blocks.joined(separator: "\n\n") + "\n"
    }

    // MARK: - Step 1: max-overlap assignment

    /// A word Whisper repeats over noise ("и и и и и и"): the first stays (`RepeatedWords`). Here,
    /// once every word has its voice: the same word said by several people in turn is speech.
    private static func dropRepeats(_ words: inout [AssignedWord]) {
        let kept = RepeatedWords.drop(words.map { ($0.text, $0.start, $0.end) }, voices: words.map(\.speaker))
        guard kept.count < words.count else { return }
        let dropped = words.count - kept.count
        Log.transcribe.notice("\(dropped) repeated word(s) dropped")
        words = kept.map {
            var word = words[$0.index]
            word.text = $0.text
            return word
        }
    }

    private static func overlap(_ aStart: Double, _ aEnd: Double, _ bStart: Double, _ bEnd: Double) -> Double {
        max(0, min(aEnd, bEnd) - max(aStart, bStart))
    }

    static func assignSpeaker(start: Double, end: Double, turns: [DiarTurn]) -> String {
        guard !turns.isEmpty else { return "?" }
        var score: [String: Double] = [:]
        for turn in turns {
            let ov = overlap(start, end, turn.start, turn.end)
            if ov > 0 { score[turn.speaker, default: 0] += ov }
        }
        if let best = score.max(by: { $0.value < $1.value }) { return best.key }
        // No overlap (silence/boundary mismatch): attach to nearest turn by midpoint
        // distance so edge words are never dropped (whisperX `fill_nearest`).
        let mid = (start + end) / 2
        var nearest = turns[0].speaker
        var bestDist = Double.greatestFiniteMagnitude
        for turn in turns {
            let dist = abs((turn.start + turn.end) / 2 - mid)
            if dist < bestDist { bestDist = dist; nearest = turn.speaker }
        }
        return nearest
    }

    // MARK: - Step 2: punctuation-aware realign

    private static func realign(_ words: inout [AssignedWord]) {
        var i = 1
        while i < words.count {
            let prevEndsSentence = lastChar(words[i - 1].text).map(sentenceEnd.contains) ?? false
            if words[i].speaker != words[i - 1].speaker, !prevEndsSentence {
                // Window = the current sentence: from the previous word up to the
                // next sentence-ending word (capped so a run-on can't grow forever).
                var j = i
                while j < words.count,
                      (j - i) < maxWordsInSentence,
                      !(lastChar(words[j].text).map(sentenceEnd.contains) ?? false) {
                    j += 1
                }
                let upper = min(j, words.count - 1)
                let range = (i - 1)...upper

                var counts: [String: Int] = [:]
                for k in range { counts[words[k].speaker, default: 0] += 1 }
                if let dominant = counts.max(by: { $0.value < $1.value }),
                   dominant.value > range.count / 2 {     // strict majority
                    for k in range { words[k].speaker = dominant.key }
                }
            }
            i += 1
        }
    }

    private static func lastChar(_ s: String) -> Character? {
        s.trimmingCharacters(in: .whitespacesAndNewlines).last
    }

    // MARK: - Step 3: merge consecutive same-speaker words

    private static func mergeIntoTurns(_ words: [AssignedWord]) -> [SpeakerLine] {
        var lines: [SpeakerLine] = []
        var current: SpeakerLine?
        for w in words {
            if var cur = current, cur.speaker == w.speaker {
                cur.text += w.text
                current = cur
            } else {
                if let cur = current { lines.append(cur) }
                current = SpeakerLine(speaker: w.speaker, start: w.start, text: w.text)
            }
        }
        if let cur = current { lines.append(cur) }
        return lines
    }

    // MARK: - Formatting

    static func mmss(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, s)
            : String(format: "%02d:%02d", m, s)
    }
}
