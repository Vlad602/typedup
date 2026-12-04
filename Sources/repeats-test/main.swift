import Darwin
import Foundation
import RecorderLogic

// Regression checks for RepeatedWords (a word Whisper repeats over noise: of 4 or more in a row the
// first stays). The cases and what each must give are files in Fixtures/repeated-words, read by
// Windows' checks too (windows/core/src/repeats.rs), so both apps drop the same words. A case's
// file: a word a line, `start<tab>word`. No test framework (runs with Command Line Tools):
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
             "numbers-and-laughter", "word-after-the-run"] {
    let words = read("\(name).txt").split(separator: "\n").map { $0.split(separator: "\t", maxSplits: 1).map(String.init) }
    guard words.allSatisfy({ $0.count == 2 }) else {
        check(false, "\(name).txt: a line without a tab")
        continue
    }
    // Words come from Whisper with a space in front; the time is the word's own, by where it stood.
    let got = RepeatedWords.drop(words.map { " " + $0[1] })
        .map { "\(words[$0.index][0])\t\($0.text.trimmingCharacters(in: .whitespaces))\n" }.joined()
    check(got == read("\(name).kept.txt"), "\(name): got\n\(got)")
}

check(RepeatedWords.drop([]).isEmpty, "nothing in, nothing out")
check(RepeatedWords.drop(Array(repeating: " и", count: 5)).count == 1, "a side is never emptied")

print(failures == 0 ? "OK: \(checks) checks" : "\(failures) of \(checks) checks failed")
exit(failures == 0 ? 0 : 1)
