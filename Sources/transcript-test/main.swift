// Dev-only: transcribes recordings with the app's own `Transcriber` and writes the transcripts to a
// separate folder — the app's files are never touched. To compare the speaker split:
//
//   swift build -c release --product transcript-test
//   .build/release/transcript-test --out /tmp/tt "Meeting ….m4a" …          # as the app does now
//   .build/release/transcript-test --mono --out /tmp/tt-mono "Meeting ….m4a"  # old: by voice on the mix
//
// Names as the app gives them: the owner as "Me" in their language ("Я"), or --owner NAME as with
// "Your name" set; others' names only with the model — the one the app has downloaded
// (~/Library/Application Support/Typed Up/models/…), or --model FILE.gguf. --no-names: plain
// "Speaker N", to compare splits.
//
// The pipeline's own log lines (`asr:`, `speakers by track:`, `diarization:`) go to the system log:
//   log show --last 30m --info --predicate 'subsystem == "app.typedup.mac" AND category == "transcribe"'
import Foundation
import RecorderTranscription

// Line by line even into a file: a run that is being watched shows how far it got.
setvbuf(stdout, nil, _IOLBF, 0)
var args = Array(CommandLine.arguments.dropFirst())
var outDir = FileManager.default.temporaryDirectory.appendingPathComponent("transcript-test").path
if let i = args.firstIndex(of: "--out"), i + 1 < args.count {
    outDir = args[i + 1]
    args.removeSubrange(i...(i + 1))
}
var mono = false
if let i = args.firstIndex(of: "--mono") {
    mono = true
    args.remove(at: i)
}
var names: NameOptions? = NameOptions(ownerName: "", modelURL: NameModelSetup.installedURL)
if let i = args.firstIndex(of: "--owner"), i + 1 < args.count {
    names?.ownerName = args[i + 1]
    args.removeSubrange(i...(i + 1))
}
// --vocabulary "Acme, Kubernetes": Settings' "Vocabulary", Whisper's prompt.
var vocabulary = ""
if let i = args.firstIndex(of: "--vocabulary"), i + 1 < args.count {
    vocabulary = args[i + 1]
    args.removeSubrange(i...(i + 1))
}
if let i = args.firstIndex(of: "--model"), i + 1 < args.count {
    names?.modelURL = URL(fileURLWithPath: args[i + 1])
    args.removeSubrange(i...(i + 1))
}
if let i = args.firstIndex(of: "--no-names") {
    names = nil
    args.remove(at: i)
}
// --owner-only: the owner named, other people "Speaker N" — what the app does with "Names of other
// people" off (its default on a Mac with 8 GB): the names model is not loaded at all.
if let i = args.firstIndex(of: "--owner-only") {
    names?.modelURL = nil
    args.remove(at: i)
}
// --idle SECONDS: stay alive that long after the last recording, the way the app stays after its
// queue has emptied (the models let go: `Transcriber.unload`) — and print what memory it keeps
// then, by kind, in the words of the system's own tool (`footprint`): 3 s in and at the end.
var idle = 0.0
if let i = args.firstIndex(of: "--idle"), i + 1 < args.count {
    idle = Double(args[i + 1]) ?? 0
    args.removeSubrange(i...(i + 1))
}
// --words: also <name>.words.tsv — every word with its time and the speaker id the tracks gave it.
var dumpWords = false
if let i = args.firstIndex(of: "--words") {
    dumpWords = true
    args.remove(at: i)
}
guard !args.isEmpty else {
    FileHandle.standardError.write(Data("usage: transcript-test [--mono] [--words] [--owner NAME] [--model FILE.gguf] [--no-names] [--owner-only] [--idle SECONDS] [--out DIR] <recording.m4a> ...\n".utf8))
    exit(2)
}
try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

// As the app's queue does before each recording: make sure the models are on this Mac (a download
// shows nothing here — `model-setup-test` shows it), so the load below takes the app's own path:
// from the folder the setup found, without the network.
await ModelSetup.shared.run()

let transcriber = Transcriber(vocabulary: vocabulary)
for path in args {
    let url = URL(fileURLWithPath: path)
    let started = Date()
    do {
        let base = URL(fileURLWithPath: outDir).appendingPathComponent(url.deletingPathExtension().lastPathComponent)
        let body = try await transcriber.transcribe(audioURL: url, speakersByTrack: !mono,
                                                    wordLog: dumpWords ? base.appendingPathExtension("words.tsv") : nil,
                                                    names: names)
        let out = base.appendingPathExtension("txt")
        try Data((body.isEmpty ? "(no speech detected)\n" : body).utf8).write(to: out, options: .atomic)
        // Words per speaker label, for a quick look without opening the file.
        var words: [String: Int] = [:]
        for line in body.split(separator: "\n") where line.contains("]: ") {
            guard let colon = line.firstIndex(of: "]") else { continue }
            let label = String(line[..<line.firstIndex(of: "[")!]).trimmingCharacters(in: .whitespaces)
            words[label, default: 0] += line[colon...].split(separator: " ").count - 1
        }
        let summary = words.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: ", ")
        print("\(url.lastPathComponent): \(Int(Date().timeIntervalSince(started)))s — \(summary)")
    } catch {
        print("\(url.lastPathComponent): failed — \(error)")
    }
}
if idle > 0 {
    await transcriber.unload()
    print("the models let go; staying for \(Int(idle)) s")
    try? await Task.sleep(for: .seconds(min(3, idle)))
    footprintReport("3 s after the models were let go")
    try? await Task.sleep(for: .seconds(max(0, idle - 3)))
    footprintReport("\(Int(idle)) s after")
}

/// What this process holds, by kind of memory: the lines of `/usr/bin/footprint` that say something.
func footprintReport(_ title: String) {
    let tool = Process()
    tool.executableURL = URL(fileURLWithPath: "/usr/bin/footprint")
    tool.arguments = ["-p", "\(getpid())"]
    let pipe = Pipe()
    tool.standardOutput = pipe
    tool.standardError = FileHandle.nullDevice
    guard (try? tool.run()) != nil else { return print("--- \(title): footprint could not be run ---") }
    let text = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    tool.waitUntilExit()
    print("--- \(title) ---")
    for line in text.split(separator: "\n") where line.contains(" MB ") || line.contains(" GB ") || line.contains("phys_footprint") {
        print(line)
    }
}
