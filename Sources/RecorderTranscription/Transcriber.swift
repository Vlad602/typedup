import Foundation
import os
import WhisperKit
import FluidAudio
import RecordingDiarization
import RecorderAudio
import RecorderLogic

/// The app's `transcribe` log channel (same subsystem and category as `Log.transcribe` there).
enum Log {
    static let transcribe = Logger(subsystem: Bundle.main.bundleIdentifier ?? AppPaths.bundleID,
                                   category: "transcribe")
}

/// Tunables for the local transcription pipeline. All on-device — nothing leaves
/// the machine except the one-time model download from HuggingFace on first run.
enum TranscriptionConfig {
    /// Whisper model variant pulled from `argmaxinc/whisperkit-coreml`.
    /// `large-v3-v20240930_626MB` (~626 MB) = best multilingual/Russian quality.
    /// Swap to `"base"` / `"small"` for much faster, lower-quality dev runs.
    static let whisperModel = "large-v3-v20240930_626MB"
    /// Its size on disk (the 17 files, measured 2026-11-10) — the 100% of the download progress
    /// (`ModelSetup`). Changing `whisperModel` means measuring this again; if it's off, the bar just
    /// ends a little early or late.
    static let whisperModelBytes: Int64 = 626_718_238

    /// Hard override for the ASR language (Whisper code, e.g. `"ru"` / `"en"`).
    /// `nil` (the default) does NOT mean per-window auto-detect: instead the
    /// pipeline detects the language **once** from the start of each recording and
    /// then forces that single language for the whole decode (see
    /// `Transcriber.resolveLanguage`). Forcing a language is markedly more stable
    /// and less hallucination-prone than WhisperKit's per-window auto-detect, which
    /// can flip languages mid-meeting — so this gives good quality for both Russian
    /// and English meetings without making the user pick a language in the UI.
    /// Set a concrete code only to pin one language regardless of the audio.
    static let language: String? = nil

    /// When detecting, lock the detected language only if its probability clears
    /// this floor; below it the opening is too ambiguous (silence / music / mixed
    /// speech) to trust, so we fall back to WhisperKit's per-window auto-detect.
    /// Compared as a **linear** probability — `resolveLanguage` converts WhisperKit's
    /// log-prob with `exp` first. Whisper is typically ~0.99 on clear single-language
    /// speech, so 0.5 ("more likely than not") locks the common case with huge margin
    /// and bails only when genuinely unsure.
    static let detectionConfidenceFloor: Float = 0.5

    // ---- Where the language is sampled from (see `Transcriber.resolveLanguage`) ----

    /// Whisper never looks at more than one 30 s window, so that is the probe size.
    static let languageProbeWindowSeconds = 30
    /// Points in the recording to probe, as fractions of its length. Deliberately not
    /// 0.0: the opening of a call is the least representative part of it — the mic is
    /// live before anyone speaks.
    static let languageProbeOffsets: [Double] = [0.05, 0.2, 0.35, 0.5, 0.65, 0.8]
    /// A probe window counts as speech when its RMS clears this share of the whole
    /// file's RMS. Relative, so it holds at any recording level.
    static let languageProbeSpeechShare: Double = 0.4
    /// Lock a language only when at least this share of the deciding windows agree;
    /// below it, per-window auto-detect handles the recording instead.
    static let languageAgreementShare: Double = 0.6

    /// Clustering threshold of the offline diarizer that tells voices apart within one side of a
    /// call (higher = more voices; FluidAudio's default is 0.6). Measured 2026-11-05 on side tracks
    /// with a known head count: 0.6 merged a four-person group call into one voice; 0.7 kept a 1:1
    /// call at one voice on each side, two remote people at two and the group call at four; 0.75–0.8
    /// started splitting single people. The curve is not smooth — re-measure on real calls before
    /// changing it (`transcribe-lang-test --offline-threshold X` on a side track).
    static let sideClusteringThreshold: Double = 0.7
}

/// Owns the heavyweight CoreML models (Whisper for ASR, FluidAudio's pyannote +
/// WeSpeaker for diarization) and runs the full pipeline for one recording. An
/// `actor` so the models are created once and pipeline runs are serialized — and
/// so all of this stays off the main actor and off the realtime audio threads.
public actor Transcriber {
    private var whisper: WhisperKit?
    /// Streaming diarizer — the mix of one-track recordings (and the fallback).
    private var diarizer: DiarizerManager?
    /// Offline diarizer (pyannote community-1: PLDA + VBx over the whole file) — each side of a
    /// 3-track call. On a clean side track the streaming one split one person into 2–3 voices at
    /// every threshold that still kept two real people apart (2026-11-05, see `diarizeSide`).
    private var sideDiarizer: OfflineDiarizerManager?
    /// Transcripts being made on this actor right now: the models are never let go under one.
    private var inFlight = 0

    enum TranscriberError: Error { case notLoaded }

    /// The speech model's folder, when the caller knows it: a transcription process (the app's
    /// `TranscriptionWorker`) runs no `ModelSetup` of its own and is handed the app's.
    private let givenWhisperFolder: URL?
    /// "Vocabulary" from Settings as Whisper's prompt (`prompt(_:)`), or empty: names and terms it is
    /// then more likely to spell this way. WhisperKit gives it to every 30-second window.
    private let vocabulary: String

    public init(whisperFolder: URL? = nil, vocabulary: String = "") {
        givenWhisperFolder = whisperFolder
        self.vocabulary = Self.prompt(vocabulary)
    }

    /// One list, a comma between the words however they were typed (lines or commas); the same as
    /// the Windows app's `sides::prompt`.
    public static func prompt(_ vocabulary: String) -> String {
        vocabulary.split(whereSeparator: { $0 == "," || $0.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) } })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
    }

    /// Lazily download (first run) / load the models. Subsequent calls are no-ops. Getting them
    /// onto the Mac beforehand, with progress, is `ModelSetup` — the app runs it at launch and the
    /// queue waits for it, so this normally only loads what is already there.
    /// Exposed so callers can pre-warm the (slow, hundreds-of-MB) first load before
    /// committing to an audio path — see `TranscriptionQueue.drain`.
    public func ensureLoaded() async throws {
        if whisper == nil {
            let variant = TranscriptionConfig.whisperModel
            // `load: true` — or WhisperKit only looks the model up here and loads it inside the first
            // transcription (that is what it did until 2026-11-10, whatever this method's name said).
            let known: URL? = if let givenWhisperFolder { givenWhisperFolder } else { await ModelSetup.shared.whisperFolder }
            if let folder = known {
                // On disk already (`ModelSetup`): straight from there, without asking the network.
                whisper = try await WhisperKit(WhisperKitConfig(
                    model: variant, downloadBase: ModelStore.base, modelFolder: folder.path,
                    load: true, download: false))
            } else {
                // No setup has run in this process (the dev CLIs), or it failed: look it up, download if needed.
                whisper = try await WhisperKit(WhisperKitConfig(
                    model: variant, downloadBase: ModelStore.base, load: true))
            }
        }
        if diarizer == nil {
            let models = try await DiarizerModels.downloadIfNeeded()
            let manager = DiarizerManager()        // default config; threshold-based clustering
            manager.initialize(models: models)
            diarizer = manager
        }
        if sideDiarizer == nil {
            var config = OfflineDiarizerConfig.default
            config.clusteringThreshold = TranscriptionConfig.sideClusteringThreshold
            let manager = OfflineDiarizerManager(config: config)
            try await manager.prepareModels()
            sideDiarizer = manager
        }
    }

    /// Lets the speech and speaker models go; the next `ensureLoaded` brings them back in a few
    /// seconds. For the queue, once it has nothing more to transcribe: kept, the models held
    /// hundreds of MB in an app that was doing nothing until the next call (measured 2026-11-11).
    /// Does nothing while a transcript is being made.
    public func unload() async {
        guard inFlight == 0 else { return }
        await letModelsGo()
    }

    private func letModelsGo() async {
        guard whisper != nil || diarizer != nil || sideDiarizer != nil else { return }
        // Out of this actor's state first, in one step: whoever comes in while the old models are
        // being taken apart (the `await` below lets others in) loads fresh ones, not these.
        let old = whisper
        whisper = nil
        diarizer?.cleanup()
        diarizer = nil
        sideDiarizer = nil
        await old?.unloadModels()
        Log.transcribe.notice("speech models let go")
    }

    /// Decode → ASR → who spoke → combine. Returns the by-speaker `.txt` body (empty string when
    /// there's no speech).
    ///
    /// A 3-track recording (since 2026-10-22) is transcribed **side by side**: the system track (far
    /// end) and the mic after echo cancellation (the room) each go through Whisper on their own,
    /// voices within a side are diarized on that side's track, and the lines are put back in time
    /// order (`CallSides`). Older one-track files, and files where neither track holds speech, go
    /// the old way: Whisper and diarization by voice on the mix. `speakersByTrack: false` forces
    /// the old way (A/B in `transcript-test`). `wordLog` (dev only, `transcript-test --words`):
    /// a tab-separated line per word — start, end, speaker id, word.
    ///
    /// `names`: names instead of "Speaker N" (`SpeakerNames`) — the owner on the room's main voice
    /// (their name, or "Me" in their language without one), and others where the conversation shows
    /// them, if the model file is there. Side by side only: the old way has no "room", so no owner
    /// and no names.
    public func transcribe(audioURL: URL, speakersByTrack: Bool = true, wordLog: URL? = nil,
                           names: NameOptions? = nil) async throws -> String {
        inFlight += 1
        defer { inFlight -= 1 }
        try await ensureLoaded()
        // What the work costs in memory goes into the log: on a Mac we cannot look at, that line
        // is the only way to know whether it has room for it.
        let speechMemory = MemoryUse.Watch()

        if speakersByTrack, await TrackReader.trackCount(audioURL) >= 3 {
            do {
                if let spoken = try await transcribeBySide(audioURL, wordLog: wordLog) {
                    var memory = "speech \(speechMemory.stop()) MB"
                    var named: [String: String] = [:]
                    if let names {
                        // The speech models first, then the names model — never both at once: the
                        // names model alone takes over 3 GB for the seconds it works. (Not under
                        // another transcript, should two ever be made at once.)
                        if names.modelURL != nil, inFlight == 1 { await letModelsGo() }
                        let namesMemory = MemoryUse.Watch()
                        named = Self.speakerNames(spoken.lines, names, spoken.languages)
                        let most = namesMemory.stop()
                        if names.modelURL != nil {
                            memory += ", names \(most) MB plus the model's own file (\(NameModelSetup.downloadSize), mapped)"
                        }
                    }
                    Log.transcribe.notice("memory at most: \(memory, privacy: .public); this Mac has \(MemoryUse.macDescription, privacy: .public)")
                    return TranscriptCombiner.render(spoken.lines, names: named)
                }
            } catch {
                Log.transcribe.error("by side failed (\(String(describing: error), privacy: .public)) → by voice on the mix")
            }
        }
        defer { Log.transcribe.notice("memory at most: speech \(speechMemory.stop()) MB; this Mac has \(MemoryUse.macDescription, privacy: .public)") }
        guard let whisper, let diarizer else { throw TranscriberError.notLoaded }

        // Decode ONCE to 16 kHz mono Float — the exact format BOTH engines need.
        // (The app records at 48 kHz; Whisper/diarization want 16 kHz — invariant #3
        // is about the *recording* path, not the ASR input.)
        let samples = try AudioConverter(sampleRate: 16_000).resampleAudioFile(audioURL)
        guard !samples.isEmpty else { return "" }
        let (words, _) = try await asrWords(whisper: whisper, samples: samples)
        guard !words.isEmpty else {
            Log.transcribe.notice("asr: no words")
            return ""
        }
        Log.transcribe.notice("asr: \(words.count) words")

        // ---- Diarization by voice on the mix (synchronous, CPU/ANE-heavy; safe here, off main) ----
        let turns = Self.diarize(diarizer, samples)
        // One speaker on a call with two people is the failure mode this line exists for.
        let speakers = Set(turns.map(\.speaker)).count
        Log.transcribe.notice("diarization: \(speakers) speaker(s), \(turns.count) segment(s)")

        // ---- Combine into a by-speaker transcript ----
        let lines = TranscriptCombiner.combine(words: words, turns: turns)
        return TranscriptCombiner.render(lines)
    }

    /// The side-by-side path, up to the lines in time order and the language of each side — names
    /// come after (`transcribe`). nil when neither track holds speech (then the mix is used).
    private func transcribeBySide(_ url: URL, wordLog: URL?) async throws -> (lines: [SpeakerLine], languages: [String: String])? {
        guard let whisper else { throw TranscriberError.notLoaded }
        let started = Date()
        // Both sides at 16 kHz, ~230 MB each per hour; each is dropped once its side is done.
        var (sides, mic16k, system16k) = try await CallSides.analyze(url)
        let talk = sides.talkSeconds
        Log.transcribe.notice("""
            by side: talk room \(Int(talk.room))s, call \(Int(talk.call))s, both at once \(Int(talk.both))s; \
            tracks read in \(Int(Date().timeIntervalSince(started)))s
            """)
        guard sides.micThreshold != nil || sides.systemThreshold != nil else {
            Log.transcribe.notice("by side: no speech on either track → by voice on the mix")
            return nil
        }

        var lines: [SpeakerLine] = []
        var dump: [String] = []
        var lockedLanguage: String? = nil
        var sideLanguage: [String: String] = [:]
        for side in [CallSides.Side.room, .call] {
            let samples = side == .room ? mic16k : system16k
            if side == .room { mic16k = [] } else { system16k = [] }
            guard sides.threshold(side) != nil else {
                Log.transcribe.notice("\(side.rawValue, privacy: .public): no speech on its track")
                continue
            }
            // Language from this side's speech only; undecided → the other side's, if it locked one.
            var language = await Self.resolveLanguage(whisper: whisper,
                                                      samples: sides.speechOnly(side, samples16k: samples),
                                                      tag: side.rawValue)
            if language == nil, let other = lockedLanguage {
                language = other
                Log.transcribe.notice("language (\(side.rawValue, privacy: .public)): taking \(other, privacy: .public) from the other side")
            }
            lockedLanguage = lockedLanguage ?? language
            sideLanguage[side.rawValue] = language
            // A segment over this side's silence is a hallucination: Whisper fills quiet stretches.
            let (words, dropped) = try await asrWords(whisper: whisper, samples: samples, language: .some(language)) {
                sides.hasSpeech(side, start: $0, end: $1)
            }
            guard !words.isEmpty else {
                Log.transcribe.notice("\(side.rawValue, privacy: .public): no words (\(dropped) segment(s) over silence dropped)")
                continue
            }
            let turns = await diarizeSide(samples)
            let ids = Self.mergeSmallVoices(words.map {
                "\(side.rawValue):" + (turns.isEmpty ? "1" : TranscriptCombiner.assignSpeaker(start: $0.start, end: $0.end, turns: turns))
            })
            lines += TranscriptCombiner.lines(words: words, speakers: ids, gap: Self.lineGap)
            if wordLog != nil {
                dump += zip(words, ids).map { String(format: "%.2f\t%.2f\t", $0.start, $0.end) + "\($1)\t\($0.text)" }
            }
            Log.transcribe.notice("""
                \(side.rawValue, privacy: .public): \(words.count) words, \(Set(ids).count) voice(s) \
                (diarization \(Set(turns.map(\.speaker)).count)), \(dropped) segment(s) over silence dropped
                """)
        }
        if let wordLog {
            let ordered = dump.sorted { (Double($0.prefix { $0 != "\t" }) ?? 0) < (Double($1.prefix { $0 != "\t" }) ?? 0) }
            try? ordered.joined(separator: "\n").write(to: wordLog, atomically: true, encoding: .utf8)
        }
        Log.transcribe.notice("by side: done in \(Int(Date().timeIntervalSince(started)))s")
        return (TranscriptCombiner.interleave(lines), sideLanguage)
    }

    /// Names for the speakers of a side-by-side transcript: the owner (the room's main voice) by
    /// the name from Settings, or as "Me" in their side's language without one; others where the
    /// conversation shows them (`SpeakerNames`). Loads the model only for this and frees it right
    /// after: ~2.5 GB that should not stay next to Whisper.
    static func speakerNames(_ lines: [SpeakerLine], _ options: NameOptions,
                             _ sideLanguage: [String: String]) -> [String: String] {
        let named = lines.map { SpeakerNames.Line(speaker: $0.speaker, start: $0.start, text: $0.text) }
        guard let room = SpeakerNames.roomMainVoice(named) else { return [:] }
        let given = options.ownerName.trimmingCharacters(in: .whitespacesAndNewlines)
        let ownerName = given.isEmpty ? nil : given
        let ownerShown = ownerName ?? SpeakerNames.ownerLabel(language: sideLanguage[CallSides.Side.room.rawValue])
        let ownerBy = ownerName == nil ? "label" : "name"
        guard let modelURL = options.modelURL else {
            Log.transcribe.notice("names: owner by \(ownerBy, privacy: .public) only (names of other people are off, or the model is not downloaded yet)")
            return [room: ownerShown]
        }
        let started = Date()
        guard let model = NameModel(modelURL: modelURL) else {
            Log.transcribe.error("names: model failed to load → owner by \(ownerBy, privacy: .public) only")
            return [room: ownerShown]
        }
        let loaded = Date().timeIntervalSince(started)
        var result = SpeakerNames.resolve(
            lines: named, owner: (speaker: room, name: ownerName),
            language: { id in sideLanguage[String(id.prefix { $0 != ":" })] }, oracle: model)
        result.names[room] = ownerShown
        Log.transcribe.notice("""
            names: owner by \(ownerBy, privacy: .public), \(result.names.count - 1) other(s) named, \
            \(result.questions) question(s), model loaded in \(String(format: "%.1f", loaded), privacy: .public)s, \
            \(Int(Date().timeIntervalSince(started)))s in all
            """)
        return result.names
    }

    /// A pause longer than this ends a line of one side, so the other side's reply can slot in.
    private static let lineGap = 1.5

    /// Voice turns on one side's track (16 kHz). Empty on failure or no speech: the side's words
    /// then go to one voice. Tiny voices are merged away (`mergeFragments`).
    ///
    /// Why the offline pipeline: on clean side tracks the streaming diarizer, at its 0.7 threshold,
    /// made three voices of the one developer on a 1:1 call (2026-10-23 08.47) and kept doing so up
    /// to 0.78, while two real people on another call (2026-10-28 12.46) merged already at 0.78 —
    /// no threshold serves both. The offline one gets both right; ~16 s for an hour of audio. Its
    /// own default (0.6) put the four people of a group call (2026-10-23 12.16) into one voice;
    /// see `TranscriptionConfig.sideClusteringThreshold`.
    private func diarizeSide(_ samples: [Float]) async -> [DiarTurn] {
        guard let sideDiarizer, !samples.isEmpty else { return [] }
        do {
            let result = try await sideDiarizer.process(audio: samples)
            return Self.mergeFragments(result.segments.map {
                DiarTurn(start: Double($0.startTimeSeconds), end: Double($0.endTimeSeconds), speaker: $0.speakerId)
            })
        } catch OfflineDiarizationError.noSpeechDetected {
            return []
        } catch {
            Log.transcribe.error("side diarization failed: \(String(describing: error), privacy: .public)")
            return []
        }
    }

    /// A voice with under 15 s of speech, or under 5% of its side's, is the diarizer splitting
    /// someone in two (seen: 6.6 s against 788 s, 10.3 s against 262 s, 7.2 s next to two real
    /// people) — its turns go to the voice of the nearest other turn. Costs a group-call guest who said only a word or two their own label;
    /// their words stay on the right side either way.
    static func mergeFragments(_ turns: [DiarTurn]) -> [DiarTurn] {
        var talk: [String: Double] = [:]
        for t in turns { talk[t.speaker, default: 0] += t.end - t.start }
        let total = talk.values.reduce(0, +)
        // The side's main voice is never "small": in a short call every voice is under 15 s.
        let main = talk.max { $0.value < $1.value }?.key
        let small = Set(talk.filter { $0.key != main && ($0.value < 15 || $0.value < 0.05 * total) }.keys)
        guard !small.isEmpty else { return turns }
        let kept = turns.filter { !small.contains($0.speaker) }
        func gap(_ a: DiarTurn, _ b: DiarTurn) -> Double { max(0, max(a.start, b.start) - min(a.end, b.end)) }
        return turns.map { t in
            guard small.contains(t.speaker), let nearest = kept.min(by: { gap(t, $0) < gap(t, $1) }) else { return t }
            return DiarTurn(start: t.start, end: t.end, speaker: nearest.speaker)
        }
    }

    /// The same rule on what reaches the transcript: a voice of one side that got under 25 words,
    /// or under 5% of the side's words, gives them to the nearest word's voice among the others
    /// (2026-10-26 15.10: 53 s of diarized speech, but only 19 words — the owner's own short replies).
    static func mergeSmallVoices(_ ids: [String]) -> [String] {
        var count: [String: Int] = [:]
        for id in ids { count[id, default: 0] += 1 }
        // The side's main voice is never "small" (a short call: 4 words next to 23, 2026-11-05 test).
        let main = count.max { $0.value < $1.value }?.key
        let small = Set(count.filter { $0.key != main && ($0.value < 25 || Double($0.value) < 0.05 * Double(ids.count)) }.keys)
        guard !small.isEmpty else { return ids }
        var out = ids
        for i in ids.indices where small.contains(ids[i]) {
            var d = 1
            while true {
                if i - d >= 0, !small.contains(ids[i - d]) { out[i] = ids[i - d]; break }
                if i + d < ids.count, !small.contains(ids[i + d]) { out[i] = ids[i + d]; break }
                d += 1
            }
        }
        return out
    }

    /// Voice turns in `samples` (16 kHz). Empty on failure: the words then go to one voice.
    private static func diarize(_ diarizer: DiarizerManager, _ samples: [Float]) -> [DiarTurn] {
        guard !samples.isEmpty else { return [] }
        do {
            let result = try RecordingSpeakerSession.run(using: diarizer) {
                try diarizer.performCompleteDiarization(samples)
            }
            return result.segments.map {
                DiarTurn(start: Double($0.startTimeSeconds), end: Double($0.endTimeSeconds), speaker: $0.speakerId)
            }
        } catch {
            Log.transcribe.error("diarization failed: \(String(describing: error), privacy: .public)")
            return []
        }
    }

    /// ASR with word-level timestamps, language resolved once up front. `keep` (by side): a
    /// segment whose span it rejects is dropped; how many were is returned.
    /// `language`: `.some(code or nil)` when already resolved (nil = per-window auto-detect);
    /// absent → resolved here from `samples`.
    private func asrWords(whisper: WhisperKit, samples: [Float], language resolved: String?? = nil,
                          keep: ((Double, Double) -> Bool)? = nil) async throws -> (words: [WordToken], dropped: Int) {
        // ---- Resolve the ASR language ONCE, up front ----
        // Detect from windows that actually contain speech and lock the result for the
        // whole decode — see `resolveLanguage`. `nil` back means "stay on per-window
        // auto-detect" (override unset, or the windows disagreed).
        let language: String?
        if let resolved { language = resolved } else { language = await Self.resolveLanguage(whisper: whisper, samples: samples) }

        // ---- ASR with word-level timestamps ----
        // NB: we deliberately do NOT use `chunkingStrategy: .vad`. WhisperKit's energy
        // VAD can clip quiet real speech, and for a meeting recorder losing genuine
        // content is worse than the occasional hallucinated line. Silence hallucinations
        // are instead removed post-hoc by `Self.isHallucination`, which only drops known
        // non-speech artifacts and never risks real speech. (WhisperKit's VAD chunking
        // does offset timestamps back to absolute time, so this is purely about speech
        // retention — not diarization alignment.)
        var options = DecodingOptions(task: .transcribe,
                                      language: language,
                                      wordTimestamps: true)
        if language == nil { options.detectLanguage = true }
        if !vocabulary.isEmpty, let tokenizer = whisper.tokenizer {
            options.promptTokens = tokenizer.encode(text: " " + vocabulary)
                .filter { $0 < tokenizer.specialTokens.specialTokenBegin }
        }

        let results = try await whisper.transcribe(audioArray: samples, decodeOptions: options)
        var words: [WordToken] = []
        var dropped = 0
        for result in results {
            for segment in result.segments {
                if Self.isHallucination(segment) { continue }   // drop non-speech artifacts
                if let keep, !keep(Double(segment.start), Double(segment.end)) { dropped += 1; continue }
                if let segWords = segment.words, !segWords.isEmpty {
                    for w in segWords {
                        let text = Self.stripControlTokens(w.word)
                        guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
                        words.append(WordToken(text: text, start: Double(w.start), end: Double(w.end)))
                    }
                } else {
                    // No per-word timing for this segment — fall back to the whole
                    // segment as one token (coarser boundary, still attributed).
                    let text = Self.stripControlTokens(segment.text)
                    guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
                    words.append(WordToken(text: text,
                                           start: Double(segment.start),
                                           end: Double(segment.end)))
                }
            }
        }
        return (words, dropped)
    }

    // MARK: - Language resolution

    /// Pick the language to FORCE for the whole decode, or return `nil` to leave
    /// WhisperKit on per-window auto-detect. Honors the `TranscriptionConfig.language`
    /// override; otherwise probes several windows ACROSS the recording, ignores the
    /// quiet ones, and locks a language only when those windows agree.
    ///
    /// Why not the opening: Whisper never looks at more than one 30 s window, so
    /// detecting on the whole sample array means detecting on the first 30 seconds.
    /// A call recorded from a browser waiting room starts with minutes of silence, and
    /// silence is not language-neutral — it answers confidently. On a real 24-minute
    /// recording the opening windows said `en` (p=0.78, 0.49, 0.44) while every window
    /// with actual talking said `uk` (p=0.91…0.99); `en` cleared the floor and was
    /// locked for the whole file, so Ukrainian speech was decoded as English and the
    /// transcript lost two thirds of its content.
    ///
    /// Disagreement returns `nil` on purpose: a meeting that really does switch
    /// languages is served better by per-window auto-detect than by pinning whichever
    /// language happened to win the vote.
    /// Non-throwing: any failure falls back to auto-detect, never worse than before.
    /// NB: WhisperKit's public API misspells this method as `detectLangauge`.
    private static func resolveLanguage(whisper: WhisperKit, samples: [Float], tag: String = "") async -> String? {
        if let forced = TranscriptionConfig.language { return forced }
        let language = tag.isEmpty ? "language" : "language (\(tag))"

        let windows = Self.speechWindows(in: samples)
        guard !windows.isEmpty else {
            Log.transcribe.notice("\(language, privacy: .public): no window to probe → per-window auto-detect")
            return nil
        }

        var votes: [String: Int] = [:]
        var bestConfidence: [String: Float] = [:]
        for window in windows {
            guard let (detected, logProbs) = try? await whisper.detectLangauge(audioArray: window)
            else { continue }
            // WhisperKit reports per-language *log*-probabilities (≤ 0), not linear
            // ones — so convert with `exp` before comparing, otherwise the floor is
            // never cleared and every recording silently falls back to auto.
            let confidence = Float(exp(Double(logProbs[detected] ?? -.infinity)))
            guard confidence >= TranscriptionConfig.detectionConfidenceFloor else { continue }
            votes[detected, default: 0] += 1
            bestConfidence[detected] = max(bestConfidence[detected] ?? 0, confidence)
        }

        let total = votes.values.reduce(0, +)
        guard total > 0, let winner = votes.max(by: { $0.value < $1.value }) else {
            Log.transcribe.notice("\(language, privacy: .public): undecided across \(windows.count) window(s) → per-window auto-detect")
            return nil
        }
        guard Double(winner.value) / Double(total) >= TranscriptionConfig.languageAgreementShare else {
            Log.transcribe.notice("\(language, privacy: .public): windows disagree (\(votes.description, privacy: .public)) → per-window auto-detect")
            return nil
        }
        Log.transcribe.notice("\(language, privacy: .public): locked \(winner.key, privacy: .public) (\(winner.value)/\(total) windows, p=\(bestConfidence[winner.key] ?? 0))")
        return winner.key
    }

    /// 30 s windows spread across the recording that are loud enough to hold speech.
    ///
    /// The bar is relative to the whole file's level, not an absolute one, so it works
    /// at any recording volume: in the case above the silent opening sat ~20× below
    /// the talking parts, which separates cleanly. If nothing clears the bar (a
    /// uniformly quiet recording) the loudest probed window is used rather than giving
    /// up on detection altogether.
    private static func speechWindows(in samples: [Float]) -> [[Float]] {
        let windowLength = TranscriptionConfig.languageProbeWindowSeconds * 16_000
        guard samples.count > 0, windowLength > 0 else { return [] }
        let overall = Self.rms(samples)
        guard overall > 0 else { return [] }

        var loud: [[Float]] = []
        var quietest: (level: Float, window: [Float])? = nil
        for fraction in TranscriptionConfig.languageProbeOffsets {
            let start = min(Int(Double(samples.count) * fraction), max(0, samples.count - windowLength))
            let end = min(start + windowLength, samples.count)
            guard end > start else { continue }
            let window = Array(samples[start..<end])
            let level = Self.rms(window)
            if level >= overall * Float(TranscriptionConfig.languageProbeSpeechShare) {
                loud.append(window)
            } else if quietest == nil || level > quietest!.level {
                quietest = (level, window)
            }
        }
        if loud.isEmpty, let fallback = quietest { return [fallback.window] }
        return loud
    }

    private static func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        let sum = samples.reduce(0.0) { $0 + Double($1) * Double($1) }
        return Float((sum / Double(samples.count)).squareRoot())
    }

    /// Strip Whisper's raw control tokens (`<|startoftranscript|>`, `<|ru|>`, `<|0.00|>`,
    /// `<|endoftext|>`) out of decoded text. They are decoder scaffolding, never speech,
    /// but they do leak into segment text — a finished transcript of a real recording had
    /// them sitting mid-sentence. Spacing is left alone: `w.word` carries its leading
    /// space and the combiner relies on it.
    private static func stripControlTokens(_ text: String) -> String {
        text.replacingOccurrences(of: "<\\|[^|]*\\|>", with: "", options: .regularExpression)
    }

    // MARK: - Silence-hallucination filtering

    /// Distinctive "subtitle-credit" phrases Whisper hallucinates on silence/noise
    /// (learned from YouTube subtitle credits). Matched case-insensitively as a
    /// substring; kept specific so real speech mentioning subtitles isn't dropped.
    private static let hallucinationMarkers: [String] = [
        "субтитры делал", "субтитры сделал", "субтитры создавал", "редактор субтитров",
        "dimatorzok", "продолжение следует", "спасибо за просмотр", "подписывайтесь на канал",
        "thank you for watching", "thanks for watching", "please subscribe", "amara.org",
        // Ukrainian. "дякую за перегляд" was seen for real on the silent opening of a
        // Ukrainian-language recording; the rest are the Ukrainian pairs of the phrases above.
        "дякую за перегляд", "дякую за увагу", "субтитри створив", "редактор субтитрів",
        "продовження далі", "підписуйтесь на канал",
    ]

    /// True for segments that are almost certainly non-speech artifacts. Two signals:
    /// (1) the model itself reports a very high no-speech probability yet still emitted
    /// text; (2) a short segment whose text is a known credit-style hallucination.
    private static func isHallucination(_ segment: TranscriptionSegment) -> Bool {
        if segment.noSpeechProb > 0.85 { return true }
        let text = segment.text.lowercased()
        let wordCount = segment.words?.count ?? text.split(whereSeparator: { $0 == " " }).count
        guard wordCount <= 12 else { return false }   // credit hallucinations are short
        return hallucinationMarkers.contains { text.contains($0) }
    }
}
