// Dev-only: speaker names (SpeakerNames) on finished transcripts, without touching the app.
//
//   swift build -c release --product names-test
//   .build/release/names-test --check                        # the rules on a fake model, no model file
//   .build/release/names-test --model Qwen3-4B-Q4_K_M.gguf [--sides sides.json] [--owner Влад]
//       [-v] [--json out.json] transcript.txt...
//
// A transcript is read with plain numbers ("Speaker N [mm:ss]: text": written before names, or by
// transcript-test --no-names). Numbers do not say who sat in the room, so the owner (the room's
// main voice) needs --sides: JSON {"<file name without .txt>": {"Speaker 1": {"id": "room:S1",
// "words": 812}, …}} — which side each number was on. The owner is then shown as the app shows
// them: by --owner NAME, or as "Я" without it.
// --print-prompts prints what the model is asked (to compare after an edit).
import Foundation
import RecorderTranscription

var args = Array(CommandLine.arguments.dropFirst())
func flag(_ name: String) -> Bool {
    guard let i = args.firstIndex(of: name) else { return false }
    args.remove(at: i); return true
}
func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    let v = args[i + 1]; args.removeSubrange(i...(i + 1)); return v
}
func fail(_ message: String) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    exit(1)
}

// MARK: - --check: the rules on a fake model

struct FakeOracle: SpeakerNames.NameOracle {
    var names: [String: String]                  // word → nominative; anything else is not a name
    var kinds: [String: SpeakerNames.Kind] = [:] // default: address
    var notSpokenTo: Set<String> = []
    func firstName(_ word: String, inLine line: String) -> (isName: Bool, nominative: String) {
        names[word].map { (true, $0) } ?? (false, word)
    }
    func kind(of name: String, window: String) -> SpeakerNames.Kind { kinds[name] ?? .address }
    func spokenTo(_ name: String, window: String) -> Bool { !notSpokenTo.contains(name) }
}

func runChecks() -> Never {
    typealias L = SpeakerNames.Line
    var failures = 0
    func check(_ title: String, _ lines: [L], owner: (String, String?)?, _ oracle: FakeOracle,
               expect: [String: String]) {
        let r = SpeakerNames.resolve(lines: lines, owner: owner.map { (speaker: $0.0, name: $0.1) },
                                     language: { _ in "ru" }, oracle: oracle)
        let ok = r.names == expect
        if !ok { failures += 1 }
        print("\(ok ? "ok  " : "FAIL") \(title)\(ok ? "" : " — got \(r.names), expected \(expect)")")
    }
    let fake = FakeOracle(names: ["Сань": "Сань", "Андрея": "Андрей", "Сирус": "Сирус", "Леш": "Леша",
                                  "Влад": "Влад", "Рома": "Рома", "Женя": "Женя", "Игорь": "Игорь"])
    let thanks: [L] = [
        L(speaker: "call:S1", start: 100, text: "все окей"),
        L(speaker: "room:S1", start: 105, text: "Все. Спасибо, Сань. Давай."),
        L(speaker: "call:S1", start: 108, text: "ну скоро будет там"),
    ]
    check("an address answered next names the one who answers (cut-short form made whole)",
          thanks, owner: ("room:S1", "Влад"), fake, expect: ["call:S1": "Саня", "room:S1": "Влад"])
    check("without the owner's voice one address is not enough",
          thanks, owner: nil, fake, expect: [:])
    check("without the owner's name one address is enough; the owner gets no name here",
          thanks, owner: ("room:S1", nil), fake, expect: ["call:S1": "Саня"])
    check("without the owner's name a name the owner answered to does not go to someone else on one vote",
          [L(speaker: "call:S1", start: 10, text: "Слушай, Влад, глянь вот это."),
           L(speaker: "room:S1", start: 14, text: "да, смотрю"),
           L(speaker: "call:S1", start: 20, text: "Ладно. Влад, есть что-то еще?"),
           L(speaker: "call:S2", start: 24, text: "нет"),
           L(speaker: "room:S1", start: 30, text: "да всё")],
          owner: ("room:S1", nil), fake, expect: [:])
    check("without the owner's name a clear majority keeps a name the owner once answered to",
          [L(speaker: "room:S1", start: 10, text: "Женя, глянь."), L(speaker: "call:S1", start: 12, text: "да"),
           L(speaker: "room:S1", start: 20, text: "Спасибо, Женя, понял."), L(speaker: "call:S1", start: 22, text: "ок"),
           L(speaker: "call:S2", start: 30, text: "Женя, а ты?"), L(speaker: "room:S1", start: 32, text: "ну скажу")],
          owner: ("room:S1", nil), fake, expect: ["call:S1": "Женя"])
    check("without the owner's name the owner never gets a name from the model",
          [L(speaker: "call:S1", start: 10, text: "Слушай, Влад, глянь."), L(speaker: "room:S1", start: 12, text: "да"),
           L(speaker: "call:S1", start: 20, text: "Спасибо, Влад, понял."), L(speaker: "room:S1", start: 22, text: "ок")],
          owner: ("room:S1", nil), fake, expect: [:])
    check("a whole name is shown as is, not made into another (Влад is not Влада, Стас not Стася)",
          [L(speaker: "room:S1", start: 10, text: "Стас, глянь."), L(speaker: "call:S1", start: 12, text: "да"),
           L(speaker: "call:S1", start: 20, text: "Влад, а ты?"), L(speaker: "call:S2", start: 22, text: "ок")],
          owner: ("room:S1", nil), FakeOracle(names: ["Стас": "Стас", "Влад": "Влад"]),
          expect: ["call:S1": "Стас", "call:S2": "Влад"])
    check("the second question says no → no name",
          thanks, owner: ("room:S1", "Влад"), FakeOracle(names: fake.names, notSpokenTo: ["Сань"]),
          expect: ["room:S1": "Влад"])
    check("the model calls it 'about' → no name",
          thanks, owner: ("room:S1", "Влад"), FakeOracle(names: fake.names, kinds: ["Сань": .about]),
          expect: ["room:S1": "Влад"])
    check("an oblique case is never an address in Russian",
          [L(speaker: "room:S1", start: 10, text: "надо позвать и его, Андрея, тоже"),
           L(speaker: "call:S1", start: 14, text: "ну да")],
          owner: ("room:S1", "Влад"), fake, expect: ["room:S1": "Влад"])
    check("a word between full stops is not an address",
          [L(speaker: "room:S1", start: 10, text: "Синусоид. Слава. Сирус. Зимбабве."),
           L(speaker: "call:S1", start: 14, text: "что")],
          owner: ("room:S1", "Влад"), fake, expect: ["room:S1": "Влад"])
    check("a name that is not the owner's never lands on the owner (someone in the other room)",
          [L(speaker: "call:S1", start: 10, text: "Леш, Леш, а ты не проверял для Edge?"),
           L(speaker: "room:S1", start: 14, text: "Братец. А куда ты?")],
          owner: ("room:S1", "Влад"), fake, expect: ["room:S1": "Влад"])
    check("the owner's name is not given to anyone else",
          [L(speaker: "call:S1", start: 10, text: "Ладно. Влад, есть что-то еще?"),
           L(speaker: "call:S2", start: 14, text: "нет"),
           L(speaker: "room:S1", start: 20, text: "да всё")],
          owner: ("room:S1", "Влад"), fake, expect: ["room:S1": "Влад"])
    check("a word alone on its line is not asked about",
          [L(speaker: "room:S1", start: 10, text: "Женя?"), L(speaker: "call:S1", start: 12, text: "да")],
          owner: ("room:S1", "Влад"), fake, expect: ["room:S1": "Влад"])
    check("a word also seen in lowercase is not a name",
          [L(speaker: "room:S1", start: 10, text: "Женя, глянь, женя тут"), L(speaker: "call:S1", start: 12, text: "да")],
          owner: ("room:S1", "Влад"), fake, expect: ["room:S1": "Влад"])
    check("a self-introduction counts early, needs two votes",
          [L(speaker: "call:S1", start: 2, text: "Привет, это Рома, слышно?"),
           L(speaker: "room:S1", start: 5, text: "да"),
           L(speaker: "call:S1", start: 8, text: "Ещё раз, это Рома, из маркетинга."),
           L(speaker: "room:S1", start: 12, text: "ок")],
          owner: ("room:S1", "Влад"), FakeOracle(names: fake.names, kinds: ["Рома": .selfIntro]),
          expect: ["call:S1": "Рома", "room:S1": "Влад"])
    check("a self-introduction late in the call does not count",
          [L(speaker: "call:S1", start: 600, text: "Ну, Рома, я стал Рома."),
           L(speaker: "room:S1", start: 605, text: "ага")],
          owner: ("room:S1", "Влад"), FakeOracle(names: fake.names, kinds: ["Рома": .selfIntro]),
          expect: ["room:S1": "Влад"])
    check("two rival names on one speaker → none",
          [L(speaker: "room:S1", start: 10, text: "Женя, глянь."), L(speaker: "call:S1", start: 12, text: "да"),
           L(speaker: "room:S1", start: 20, text: "Спасибо, Игорь, понял."), L(speaker: "call:S1", start: 22, text: "ок")],
          owner: ("room:S1", "Влад"), fake, expect: ["room:S1": "Влад"])
    check("one name, two speakers, one vote each → nobody gets it",
          [L(speaker: "room:S1", start: 10, text: "Женя, глянь."), L(speaker: "call:S1", start: 12, text: "да"),
           L(speaker: "room:S1", start: 20, text: "Женя, а ты?"), L(speaker: "call:S2", start: 22, text: "ок")],
          owner: ("room:S1", "Влад"), fake, expect: ["room:S1": "Влад"])
    let wordsOK = SpeakerNames.roomMainVoice([L(speaker: "room:S1", start: 0, text: "раз два"),
                                              L(speaker: "room:S2", start: 1, text: "раз два три"),
                                              L(speaker: "call:S1", start: 2, text: "раз два три четыре")]) == "room:S2"
    if !wordsOK { failures += 1 }
    print("\(wordsOK ? "ok  " : "FAIL") the room's main voice is the room speaker with the most words")
    let labels = [SpeakerNames.ownerLabel(language: "ru"), SpeakerNames.ownerLabel(language: "uk"),
                  SpeakerNames.ownerLabel(language: "en"), SpeakerNames.ownerLabel(language: "DE"),
                  SpeakerNames.ownerLabel(language: nil), SpeakerNames.ownerLabel(language: "xx")]
    let labelsOK = labels == ["Я", "Я", "Me", "Ich", "Me", "Me"]
    if !labelsOK { failures += 1 }
    print("\(labelsOK ? "ok  " : "FAIL") the owner without a name is \"Me\" in their language\(labelsOK ? "" : " — got \(labels)")")
    print(failures == 0 ? "all checks passed" : "\(failures) check(s) failed")
    exit(failures == 0 ? 0 : 1)
}

if flag("--check") { runChecks() }

if flag("--print-prompts") {
    print("=== LEX\n\(NameModel.lexical)\n\n=== KIND\n\(NameModel.kindPrompt)\n\n=== CHECK\n\(NameModel.check)\n")
    print("=== grammars\n\(NameModel.lexicalGrammar)\n\(NameModel.kindGrammar)\n\(NameModel.checkGrammar)")
    exit(0)
}

// MARK: - real transcripts

let verbose = flag("-v")
let jsonOut = option("--json")
let ownerName = option("--owner")
let sides: [String: [String: [String: Any]]] = {
    guard let p = option("--sides") else { return [:] }
    guard let d = FileManager.default.contents(atPath: p),
          let j = try? JSONSerialization.jsonObject(with: d) as? [String: [String: [String: Any]]] else { fail("cannot read \(p)") }
    return j
}()
guard let modelPath = option("--model") ?? NameModelSetup.installedURL?.path else { fail("usage: names-test --check | --model FILE.gguf [--sides FILE] [--owner NAME] [-v] [--json FILE] transcripts...") }
guard !args.isEmpty else { fail("no transcripts given") }

let loadStart = Date()
guard let model = NameModel(modelURL: URL(fileURLWithPath: modelPath)) else { fail("cannot load \(modelPath)") }
print(String(format: "model loaded in %.1f s", Date().timeIntervalSince(loadStart)))

let lineRE = try! NSRegularExpression(pattern: #"^(Speaker \d+) \[(?:(\d+):)?(\d+):(\d+)\]: (.*)$"#, options: .anchorsMatchLines)
var all: [String: [String: String]] = [:]
for path in args {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { fail("cannot read \(path)") }
    let file = (path as NSString).lastPathComponent
    let base = (file as NSString).deletingPathExtension
    let map = sides[base] ?? [:]
    var lines: [SpeakerNames.Line] = []
    for m in lineRE.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
        func g(_ i: Int) -> String? { Range(m.range(at: i), in: text).map { String(text[$0]) } }
        let label = g(1)!
        let seconds = (Double(g(2) ?? "0")! * 3600) + Double(g(3)!)! * 60 + Double(g(4)!)!
        let id = (map[label]?["id"] as? String) ?? label
        lines.append(SpeakerNames.Line(speaker: id, start: seconds, text: g(5)!))
    }
    // Same as the prototype: Ukrainian if its letters occur, otherwise Russian.
    let language = text.range(of: "[іїєґІЇЄҐ]", options: .regularExpression) != nil ? "uk" : "ru"
    let owner = SpeakerNames.roomMainVoice(lines).map { (speaker: $0, name: ownerName) }
    let started = Date()
    var r = SpeakerNames.resolve(lines: lines, owner: owner, language: { _ in language }, oracle: model)
    if let owner { r.names[owner.speaker] = ownerName ?? SpeakerNames.ownerLabel(language: language) }
    // Back to the transcript's own numbers for the report.
    var label: [String: String] = [:]
    for l in lines where label[l.speaker] == nil { label[l.speaker] = "Speaker \(label.count + 1)" }
    let named = Dictionary(uniqueKeysWithValues: r.names.map { (label[$0.key] ?? $0.key, $0.value) })
    all[file] = named
    if verbose { for n in r.notes { print("  " + n) } }
    print(String(format: "%@: %d lines, %d questions, %.1f s → %@", file, lines.count, r.questions,
                 Date().timeIntervalSince(started), named.isEmpty ? "none" : named.sorted { $0.key < $1.key }.map { "\($0.key) = \($0.value)" }.joined(separator: ", ")))
}
if let jsonOut {
    let d = try! JSONSerialization.data(withJSONObject: all, options: [.prettyPrinted, .sortedKeys])
    try! d.write(to: URL(fileURLWithPath: jsonOut))
}
