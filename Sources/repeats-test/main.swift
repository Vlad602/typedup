import Darwin
import Foundation
import RecorderLogic

// Regression checks for RepeatedWords (a word Whisper repeats over noise: of 4 or more in a row the
// first stays). The cases and what each must give are files in Fixtures/repeated-words, read by
// Windows' checks too (windows/core/src/repeats.rs), so both apps drop the same words. A case's
// file: a word a line, `start<tab>word`; a word lasts 0.2 s. No test framework (runs with Command Line Tools):
//   swift run repeats-test
var failures = 0
var checks = 0

func check(_ condition: Bool, _ message: String) {
    checks += 1
    if !condition {
        failures += 1
        print("FAIL: \(message)")
    }
}

let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent("Fixtures/repeated-words")

func read(_ file: String) -> String {
    guard let text = try? String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8) else {
        check(false, "\(file): not read")
        return ""
    }
    return text
}

for name in ["noise-at-the-end", "noise-at-the-start", "three-stay", "two-word-phrase", "three-word-phrase",
             "broken-run", "case-and-punctuation", "across-two-lines", "whole-side", "closing-punctuation",
             "numbers-and-laughter", "word-after-the-run", "close-in-time", "digits-in-words", "word-punctuation",
             "to-the-end", "greek-sigma", "decomposed-accent"] {
    let words = read("\(name).txt").split(separator: "\n").map { $0.split(separator: "\t", maxSplits: 1).map(String.init) }
    guard words.allSatisfy({ $0.count == 2 && Double($0[0]) != nil }) else {
        check(false, "\(name).txt: a line without a tab or a time")
        continue
    }
    // Words come from Whisper with a space in front; the time is the word's own, by where it stood.
    let got = RepeatedWords.drop(words.map { (" " + $0[1], Double($0[0])!, Double($0[0])! + 0.2) })
        .map { "\(words[$0.index][0])\t\($0.text.trimmingCharacters(in: .whitespaces))\n" }.joined()
    check(got == read("\(name).kept.txt"), "\(name): got\n\(got)")
}

func said(_ word: String, _ count: Int) -> [(text: String, start: Double, end: Double)] {
    (0..<count).map { (" " + word, Double($0) * 0.4, Double($0) * 0.4 + 0.2) }
}

check(RepeatedWords.drop([]).isEmpty, "nothing in, nothing out")
check(RepeatedWords.drop(said("и", 5)).count == 1, "a side is never emptied")
// Voices (the Mac only): one word said by several people in turn is speech.
check(RepeatedWords.drop(said("да", 4), voices: ["a", "b", "a", "b"]).count == 4, "one word by two voices in turn stays")
check(RepeatedWords.drop(said("да", 6), voices: ["a", "a", "a", "b", "b", "b"]).count == 6, "three by each of two voices stay")
check(RepeatedWords.drop(said("и", 5), voices: ["a", "a", "a", "a", "b"]).map(\.index) == [0, 4], "a run ends where the voice changes")
check(RepeatedWords.drop(said("и", 5), voices: Array(repeating: "a", count: 5)).count == 1, "one voice: the first stays")

print(failures == 0 ? "OK: \(checks) checks" : "\(failures) of \(checks) checks failed")
exit(failures == 0 ? 0 : 1)
