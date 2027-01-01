// Dev-only: checks of the app's languages (AppLanguage, Resources/strings.json).
//
//   swift run language-test      # from the repository
import Foundation
import RecorderLogic

var failed = 0
func check(_ ok: Bool, _ what: String) {
    if !ok { failed += 1; print("FAILED: \(what)") }
}

check(AppLanguage.pick(from: ["de-DE", "uk-UA", "ru"]) == "uk", "the first language the app speaks")
check(AppLanguage.pick(from: ["ru_UA"]) == "ru", "an underscore")
check(AppLanguage.pick(from: ["de", "fr"]) == "en", "English when there is none")
check(AppLanguage.pick(from: []) == "en", "English with no list")
check(AppLanguage.fill("{} min {} s", [12, "05"]) == "12 min 05 s", "filled in order")
check(AppLanguage.fill("no holes", []) == "no holes", "nothing to fill")

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let table = AppLanguage.read(root.appendingPathComponent("Resources/strings.json"))
let windows = AppLanguage.read(root.appendingPathComponent("windows/core/src/strings.json"))
check(!table.isEmpty && !windows.isEmpty, "the tables read")

func holes(_ text: String) -> Int { text.components(separatedBy: "{}").count }
for (english, words) in table {
    for code in AppLanguage.codes.dropFirst() {
        guard let text = words[code], !text.isEmpty else { check(false, "no \(code): \(english)"); continue }
        check(holes(text) == holes(english), "{} lost in \(code): \(english)")
    }
    // The same sentence in both apps is translated the same.
    if let same = windows[english] { check(same == words, "not as on Windows: \(english)") }
}

/// How many values follow the sentence in a call of `tr`.
func values(after start: String.Index, in code: String) -> Int {
    var (depth, count, quoted, before) = (0, 0, false, Character(" "))
    for c in code[start...] {
        defer { before = c }
        if c == "\"" && before != "\\" { quoted.toggle() }
        if quoted { continue }
        if "([{".contains(c) { depth += 1 }
        if ")]}".contains(c) { if depth == 0 { break }; depth -= 1 }
        if c == "," && depth == 0 { count += 1 }
    }
    return count
}

// Every tr("…") in the code is in the table, and the table has nothing else.
var said = Set<String>()
let sentence = try! NSRegularExpression(pattern: #"\btr\("((?:[^"\\]|\\.)*)""#)
let sources = root.appendingPathComponent("Sources/Recorder")
for case let file as URL in FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)! where file.pathExtension == "swift" {
    let code = try! String(contentsOf: file, encoding: .utf8)
    for match in sentence.matches(in: code, range: NSRange(code.startIndex..., in: code)) {
        let english = String(code[Range(match.range(at: 1), in: code)!])
        said.insert(english)
        check(values(after: Range(match.range, in: code)!.upperBound, in: code) == holes(english) - 1, "values for {}: \(english)")
    }
}
for english in said.subtracting(table.keys).sorted() { check(false, "not in the table: \(english)") }
for english in Set(table.keys).subtracting(said).sorted() { check(false, "nobody says: \(english)") }

print(failed == 0 ? "ok: \(table.count) sentences, \(AppLanguage.codes.count) languages" : "\(failed) failed")
exit(failed == 0 ? 0 : 1)
