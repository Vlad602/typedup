import Foundation
import WhisperKit
import FluidAudio
import RecorderLogic

// A/B test harness for the transcription-language change (decision #39).
// For each audio file passed as an argument it:
//   1. decodes to 16 kHz mono (exactly like `Transcriber`),
//   2. detects the language once (`whisper.detectLangauge`, first ~30 s),
//   3. runs ASR with the OLD behavior (forced "ru") and the NEW behavior
//      (`resolveLanguage`: lock the detected language when confident, else
//      fall back to per-window auto-detect),
//   4. writes both raw ASR transcripts to an output dir and prints a summary.
//
// Diarization/combine are intentionally omitted: they are language-independent
// (speaker turns come from the voice, not the words), so the only thing that can
// change between old and new is the ASR word text — which is what we compare.
//
// To avoid transcribing a 1-hour file twice for nothing: when the NEW resolved
// language is exactly "ru", the two passes are identical by construction, so we
// run once and report them equal.
//
// Usage: transcribe-lang-test [--out DIR] <audio1.m4a> [audio2.m4a ...]

let model = "large-v3-v20240930_626MB"
let confidenceFloor: Float = 0.5   // mirrors TranscriptionConfig.detectionConfidenceFloor

var args = Array(CommandLine.arguments.dropFirst())
var outDir = ProcessInfo.processInfo.environment["OUT_DIR"]
    ?? FileManager.default.temporaryDirectory.appendingPathComponent("lang-test").path
if let i = args.firstIndex(of: "--out"), i + 1 < args.count {
    outDir = args[i + 1]
    args.removeSubrange(i...(i + 1))
}
// Flags must be removed from `args` too — whatever is left is treated as a file path,
// so an unparsed flag turns into a bogus "audio file" and fails to decode.
var forcedLanguage: String? = nil
if let i = args.firstIndex(of: "--force"), i + 1 < args.count {
    forcedLanguage = args[i + 1]
    args.removeSubrange(i...(i + 1))
}
var detectScan = false
// `--diarize <threshold>` runs ONLY FluidAudio diarization with that clustering
// threshold (lower = more speakers; the app uses FluidAudio's default 0.7) and prints
// who-spoke-how-long. `--clusters N` pins the speaker count instead. Diagnostic for
// "the transcript has one speaker but the call had two".
var diarizeThresholds: [Float] = []
var diarizeClusters: Int? = nil
while let i = args.firstIndex(of: "--diarize"), i + 1 < args.count {
    if let t = Float(args[i + 1]) { diarizeThresholds.append(t) }
    args.removeSubrange(i...(i + 1))
}
if let i = args.firstIndex(of: "--clusters"), i + 1 < args.count {
    diarizeClusters = Int(args[i + 1])
    args.removeSubrange(i...(i + 1))
}
// `--diarize-offline` runs FluidAudio's offline pipeline instead (pyannote community-1: PLDA + VBx
// clustering over the whole file) — a check for whether it counts speakers better than the
// streaming DiarizerManager the app uses.
var diarizeOffline = false
var offlineThresholds: [Double] = []
if let i = args.firstIndex(of: "--diarize-offline") {
    diarizeOffline = true
    args.remove(at: i)
}
// `--offline-threshold X` (repeatable): the offline pipeline's clustering threshold (default 0.6;
// lower = more speakers).
while let i = args.firstIndex(of: "--offline-threshold"), i + 1 < args.count {
    if let t = Double(args[i + 1]) { offlineThresholds.append(t) }
    args.removeSubrange(i...(i + 1))
    diarizeOffline = true
}
if let i = args.firstIndex(of: "--detect-scan") {
    detectScan = true
    args.remove(at: i)
}
guard !args.isEmpty else {
    FileHandle.standardError.write(Data(
        "usage: transcribe-lang-test [--out DIR] [--detect-scan] [--force LANG] <audio.m4a> ...\n".utf8))
    exit(2)
}
try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

func fmt(_ f: Float) -> String { String(format: "%.3f", f) }

func asrText(_ whisper: WhisperKit, _ samples: [Float], language: String?) async -> String {
    do {
        var opts = DecodingOptions(task: .transcribe, language: language, wordTimestamps: true)
        if language == nil { opts.detectLanguage = true }
        let results = try await whisper.transcribe(audioArray: samples, decodeOptions: opts)
        return results
            .flatMap { $0.segments.map { $0.text } }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    } catch {
        return "<transcribe error: \(error)>"
    }
}

func write(_ text: String, to path: String) {
    try? text.write(toFile: path, atomically: true, encoding: .utf8)
}

print("loading WhisperKit \(model)…")
let whisper: WhisperKit
do {
    // The app's own model folder (the same `AppPaths.support` as `ModelStore.base`) — not
    // WhisperKit's default in ~/Documents: the app moved its model out of there.
    whisper = try await WhisperKit(WhisperKitConfig(model: model, downloadBase: AppPaths.support))
} catch {
    FileHandle.standardError.write(Data("failed to load WhisperKit: \(error)\n".utf8))
    exit(1)
}
print("output dir: \(outDir)\n")

for path in args {
    let url = URL(fileURLWithPath: path)
    let base = url.deletingPathExtension().lastPathComponent
    print("===== \(url.lastPathComponent) =====")

    let samples: [Float]
    do {
        samples = try AudioConverter(sampleRate: 16_000).resampleAudioFile(url)
    } catch {
        print("  decode failed: \(error)\n")
        continue
    }
    guard !samples.isEmpty else { print("  empty audio\n"); continue }
    print(String(format: "  duration: %.1f s (%d samples @16k)", Double(samples.count) / 16_000, samples.count))

    // ---- detect across the file (diagnostic) ----
    // Whisper only ever looks at ONE 30 s window, so detecting on the whole sample
    // array = detecting on the OPENING. When a meeting starts with silence (a browser
    // call recorded from the waiting room), that opening decides the language for the
    // entire file. This scan shows what each part of the recording would have said.
    for threshold in (diarizeOffline ? (offlineThresholds.isEmpty ? [0.6] : offlineThresholds) : []) {
        let started = Date()
        var config = OfflineDiarizerConfig.default
        config.clusteringThreshold = threshold
        let manager = OfflineDiarizerManager(config: config)
        try await manager.prepareModels()
        let result = try await manager.process(audio: samples)
        var talk: [String: Double] = [:]
        var turns: [String: Int] = [:]
        for seg in result.segments {
            talk[seg.speakerId, default: 0] += Double(seg.endTimeSeconds - seg.startTimeSeconds)
            turns[seg.speakerId, default: 0] += 1
        }
        print("  diarize offline threshold=\(threshold): \(talk.count) speaker(s), \(result.segments.count) segment(s), \(Int(Date().timeIntervalSince(started)))s")
        for (id, sec) in talk.sorted(by: { $0.value > $1.value }) {
            print(String(format: "      %@: %6.1f s in %d segment(s)", id, sec, turns[id] ?? 0))
        }
    }
    if diarizeOffline { print(""); continue }
    if !diarizeThresholds.isEmpty || diarizeClusters != nil {
        let models = try await DiarizerModels.downloadIfNeeded()
        let runs: [(Float, Int)] = diarizeClusters.map { [(Float(0.7), $0)] }
            ?? diarizeThresholds.map { ($0, -1) }
        for (threshold, clusters) in runs {
            var config = DiarizerConfig()
            config.clusteringThreshold = threshold
            config.numClusters = clusters
            let manager = DiarizerManager(config: config)
            manager.initialize(models: models)
            let result = try manager.performCompleteDiarization(samples)
            var talk: [String: Double] = [:]
            var turns: [String: Int] = [:]
            for seg in result.segments {
                talk[seg.speakerId, default: 0] += Double(seg.endTimeSeconds - seg.startTimeSeconds)
                turns[seg.speakerId, default: 0] += 1
            }
            let label = clusters > 0 ? "clusters=\(clusters)" : "threshold=\(threshold)"
            print("  diarize \(label): \(talk.count) speaker(s), \(result.segments.count) segment(s)")
            for (id, sec) in talk.sorted(by: { $0.value > $1.value }) {
                print(String(format: "      %@: %6.1f s in %d segment(s)", id, sec, turns[id] ?? 0))
            }
        }
        print("")
        continue
    }

    if detectScan {
        let win = 30 * 16_000
        print("  scan (30 s windows):")
        for frac in [0.0, 0.05, 0.1, 0.2, 0.3, 0.5, 0.7, 0.9] {
            let start = min(Int(Double(samples.count) * frac), max(0, samples.count - win))
            let slice = Array(samples[start ..< min(start + win, samples.count)])
            guard !slice.isEmpty else { continue }
            let rms = (slice.reduce(0) { $0 + Double($1 * $1) } / Double(slice.count)).squareRoot()
            var verdict = "—"
            if let (lang, logProbs) = try? await whisper.detectLangauge(audioArray: slice) {
                let p = Float(exp(Double(logProbs[lang] ?? -.infinity)))
                let top = logProbs.sorted { $0.value > $1.value }.prefix(3)
                    .map { "\($0.key)=\(fmt(Float(exp(Double($0.value)))))" }.joined(separator: " ")
                verdict = "\(lang) p=\(fmt(p))   top: \(top)"
            }
            print(String(format: "    t=%5.0f s  rms=%.4f  %@", Double(start) / 16_000.0, rms, verdict))
        }
        print("")
        continue    // diagnostic-only mode: no transcription passes
    }

    // ---- forced-language pass (diagnostic) ----
    // `--force <code>` runs a single pass with that language pinned and writes it out.
    // Used to rescue a recording whose language was locked wrong, and to check what a
    // given language actually yields before changing the detection rule.
    if let code = forcedLanguage {
        print("  forced pass: \(code)")
        let text = await asrText(whisper, samples, language: code)
        let base = url.deletingPathExtension().lastPathComponent
        let out = "\(outDir)/\(base).FORCED-\(code).txt"
        write(text, to: out)
        print("  \(text.count) chars → \(base).FORCED-\(code).txt\n")
        continue
    }

    // ---- detect ----
    // WhisperKit returns per-language LOG-probabilities (≤ 0); convert with exp for
    // an intuitive 0…1 confidence — this mirrors Transcriber.resolveLanguage.
    var detected = "?"
    var linearConf: Float = 0
    do {
        let (lang, logProbs) = try await whisper.detectLangauge(audioArray: samples)
        detected = lang
        linearConf = Float(exp(Double(logProbs[lang] ?? -.infinity)))
        let top = logProbs.sorted { $0.value > $1.value }.prefix(3)
            .map { "\($0.key)=\(fmt(Float(exp(Double($0.value)))))" }.joined(separator: " ")
        print("  detected: \(lang) (p=\(fmt(linearConf)))   top(linear): \(top)")
    } catch {
        print("  detect failed: \(error)")
    }

    // NEW behavior = resolveLanguage: lock detected when confident, else per-window auto (nil).
    let newLang: String? = linearConf >= confidenceFloor ? detected : nil
    let newLabel = newLang ?? "auto"

    // ---- ASR: new, and old(=ru) only when it would differ ----
    let newText = await asrText(whisper, samples, language: newLang)
    write(newText, to: "\(outDir)/\(base).NEW-\(newLabel).txt")

    let oldText: String
    if newLang == "ru" {
        oldText = newText   // identical code path by construction
        print("  NEW resolves to \"ru\" → identical to OLD by construction (skipped 2nd pass)")
    } else {
        oldText = await asrText(whisper, samples, language: "ru")
    }
    write(oldText, to: "\(outDir)/\(base).OLD-ru.txt")

    let same = oldText == newText
    print("  OLD(ru): \(oldText.count) chars   NEW(\(newLabel)): \(newText.count) chars   identical: \(same)")
    if !same {
        let head = { (s: String) in String(s.prefix(280)).replacingOccurrences(of: "\n", with: " ") }
        print("  --- OLD head: \(head(oldText))")
        print("  --- NEW head: \(head(newText))")
    }
    print("")
}

print("done. transcripts written to: \(outDir)")
