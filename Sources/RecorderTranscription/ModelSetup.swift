import Foundation
import WhisperKit
import FluidAudio

/// Gets the transcription models onto this Mac before the first transcript needs them, and tells
/// the app where that stands: the Whisper download (626 MB, first run only) with how much of it is
/// on disk, then one first load (CoreML prepares the model for this Mac's chip; the tokenizer
/// comes down with it). Without this the first transcript after an install waited for both,
/// silently, behind a spinner.
///
/// One run at a time: whoever asks while a run is going waits for that run — the app at launch,
/// its Retry, and the transcription queue before each recording. Two downloads of the same files
/// at once would write into the same partial files. Once a run is `ready`, asking again is free.
public actor ModelSetup {
    public enum Phase: Equatable, Sendable {
        /// Are the models on disk and current — every launch, a few seconds; the app shows nothing.
        case checking
        /// The Whisper model is coming down: the share of its bytes on disk, nil if it can't be read.
        case downloading(Double?)
        /// The first load on this Mac (or of a new model).
        case preparing
        case ready
        /// What went wrong, for the log; the app shows its own text.
        case failed(String)

        public var isReady: Bool { self == .ready }
    }

    public static let shared = ModelSetup()

    /// The download's size for the app's text ("626 MB").
    public static var downloadMegabytes: Int { Int(TranscriptionConfig.whisperModelBytes / 1_000_000) }

    private var observer: (@Sendable (Phase) async -> Void)?
    private var running: Task<Phase, Never>?
    /// How the last finished run ended (`ready` = nothing more to do).
    private var last: Phase = .checking
    /// The phase right now, for an observer that comes late.
    private var current: Phase = .checking
    private var speakerModelsReady = false
    /// Where the models go: the app's own folder (`ModelStore.base`). Only the dev CLI
    /// (`model-setup-test`) passes another one, to try a first run without touching the app's copy.
    private let downloadBase: URL
    private let forcePrepare: Bool
    /// The Whisper model's folder once a run has found or downloaded it — what `Transcriber` loads,
    /// with no look at the network.
    public private(set) var whisperFolder: URL?

    public init(downloadBase: URL? = nil, forcePrepare: Bool = false) {
        self.downloadBase = downloadBase ?? ModelStore.base
        self.forcePrepare = forcePrepare
    }

    /// Who hears every phase of every run (the app's state). Gets the current phase at once: the
    /// transcription queue may have started a run before the app got here.
    public func observe(_ handler: @escaping @Sendable (Phase) async -> Void) async {
        observer = handler
        await handler(current)
    }

    /// Make sure the models are ready: join the run in progress, or start one unless the last one
    /// ended `ready`. Returns how it ended.
    @discardableResult
    public func run() async -> Phase {
        if last.isReady { return .ready }
        if let running { return await running.value }
        let task = Task { await attempt() }
        running = task
        let result = await task.value
        running = nil
        last = result
        return result
    }

    // MARK: - One attempt

    private func attempt() async -> Phase {
        let started = Date()
        // A retry after a failure keeps showing the failure until there's news (a download, the
        // first load, ready) — offline, it would otherwise blink off and on every minute.
        if case .failed = current {} else { await report(.checking) }
        var problems: [String] = []

        // Speaker models first: a few tens of MB, so on a first run they come down under
        // "checking" instead of flipping the progress back and forth. Once per process — a retry
        // after a failed Whisper download doesn't fetch them again.
        if !speakerModelsReady {
            do {
                try await speakerModels()
                speakerModelsReady = true
            } catch {
                problems.append("speaker models: \(error)")
            }
        }

        // Whisper. Already whole on disk = WhisperKit only checks it (nothing to show); otherwise
        // its bytes on disk are read twice a second while it downloads.
        let variant = TranscriptionConfig.whisperModel
        // An install from before 2026-11-10 has it in the Documents folder: bring it over first.
        if downloadBase == ModelStore.base { ModelStore.moveOutOfDocumentsOnce(variant: variant) }
        let progress = DownloadProgress(base: downloadBase, repo: ModelStore.whisperRepository,
                                        match: variant, expectedBytes: TranscriptionConfig.whisperModelBytes)
        let onDisk = progress.fraction()
        let alreadyThere = (onDisk ?? 0) >= 1
        var watcher: Task<Void, Never>?
        if !alreadyThere {
            await report(.downloading(onDisk.map(Self.wholePercent)))
            watcher = Task {
                var shown = onDisk.map(Self.wholePercent)
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(500))
                    // Whole percents only — no need to redraw the bar for every 100 KB.
                    guard let share = progress.fraction().map(Self.wholePercent), share < 1,
                          share != shown else { continue }
                    shown = share
                    await self.report(.downloading(share))
                }
            }
        }
        var downloaded: URL?
        do {
            downloaded = try await WhisperKit.download(variant: variant, downloadBase: downloadBase)
        } catch {
            problems.append("whisper: \(error)")
        }
        // Stopped and finished before the next phase, so a late "99%" can't land after it.
        watcher?.cancel()
        await watcher?.value
        guard let folder = downloaded else { return await finish(problems, started: started) }
        whisperFolder = folder
        if !alreadyThere {
            Log.transcribe.notice("speech model downloaded in \(Int(Date().timeIntervalSince(started)))s")
        }

        // The first load: slow once per model on a Mac, then seconds. Loaded and let go at once,
        // so the app doesn't hold ~1 GB until there is something to transcribe. "Once" goes by the
        // model AND where it lies: CoreML prepared it again for a copy in another folder.
        let defaults = UserDefaults.standard
        let prepared = variant + "@" + folder.path
        if forcePrepare || defaults.string(forKey: Self.preparedKey) != prepared {
            await report(.preparing)
            let loadStarted = Date()
            do {
                let kit = try await WhisperKit(WhisperKitConfig(
                    model: variant, downloadBase: downloadBase, modelFolder: folder.path,
                    verbose: false, prewarm: true, load: true, download: false))
                await kit.unloadModels()
                defaults.set(prepared, forKey: Self.preparedKey)
                Log.transcribe.notice("speech model first load: \(Int(Date().timeIntervalSince(loadStarted)))s")
            } catch {
                problems.append("whisper first load: \(error)")
            }
        }
        return await finish(problems, started: started)
    }

    // MARK: - Speaker models

    /// Gets the speaker models onto this Mac — without loading them wherever that can be known
    /// to be enough. Until 2026-11-11 every launch loaded them "to be sure" and dropped the
    /// result, and the graphics memory that load took (~420 MB) stayed with the app for as long
    /// as it ran, with nothing to transcribe. Now:
    /// - on disk and seen whole before (the mark) → nothing; the first transcript loads them;
    /// - not on disk → downloaded with the library's download-only call, then the mark;
    /// - on disk without the mark (a copy from before the mark, or a download cut short — the
    ///   two look the same) → loaded once, the library's own way, which downloads again what
    ///   does not load; then the mark. That one launch holds the memory, as every launch did.
    private func speakerModels() async throws {
        let defaults = UserDefaults.standard
        let mark = Self.speakerModelsMark
        if Self.speakerModelsOnDisk {
            if defaults.string(forKey: Self.speakerModelsKey) == mark { return }
            try await loadSpeakerModelsOnce()
            Log.transcribe.notice("speaker models: on disk, loaded once to see that they are whole")
        } else {
            let base = MLModelConfigurationUtils.defaultModelsDirectory()
            try await DownloadUtils.downloadRepo(.diarizer, to: base)
            try await DownloadUtils.downloadRepo(.diarizer, to: base, variant: "offline")
            guard Self.speakerModelsOnDisk else {
                // The library keeps them somewhere this code does not look (a newer version of
                // it?). Its own way still works, and loads them — at every launch, as before.
                Log.transcribe.error("speaker models: downloaded, but not found in \(Self.speakerModelsFolder.path, privacy: .public) — loaded at every launch until this is put right")
                try await loadSpeakerModelsOnce()
                return
            }
            Log.transcribe.notice("speaker models downloaded")
        }
        defaults.set(mark, forKey: Self.speakerModelsKey)
    }

    /// The library's own way: downloads what is missing, loads both sets, the result is dropped.
    private func loadSpeakerModelsOnce() async throws {
        _ = try await DiarizerModels.downloadIfNeeded()
        _ = try await OfflineDiarizerModels.load()
    }

    /// Where FluidAudio keeps both sets (`~/Library/Application Support/FluidAudio/Models/speaker-diarization`)
    /// and what it needs there. Update FluidAudio → run `model-setup-test` and read which way it went.
    static var speakerModelsFolder: URL { MLModelConfigurationUtils.defaultModelsDirectory(for: .diarizer) }
    static var speakerModelFiles: [String] {
        ModelNames.Diarizer.requiredModels.union(ModelNames.OfflineDiarizer.requiredModels).sorted()
    }
    static var speakerModelsOnDisk: Bool {
        speakerModelFiles.allSatisfy { FileManager.default.fileExists(atPath: speakerModelsFolder.appendingPathComponent($0).path) }
    }
    /// The mark that these files, in this folder, were seen whole on this Mac ("folder|files").
    static let speakerModelsKey = "speakerModelsChecked"
    static var speakerModelsMark: String { speakerModelsFolder.path + "|" + speakerModelFiles.joined(separator: ",") }

    private func finish(_ problems: [String], started: Date) async -> Phase {
        let seconds = Int(Date().timeIntervalSince(started))
        let result: Phase
        if problems.isEmpty {
            Log.transcribe.notice("speech models ready (\(seconds)s)")
            result = .ready
        } else {
            let text = problems.joined(separator: "; ")
            Log.transcribe.error("speech models not ready after \(seconds)s: \(text, privacy: .public)")
            result = .failed(text)
        }
        await report(result)
        return result
    }

    private func report(_ phase: Phase) async {
        current = phase
        await observer?(phase)
    }

    private static func wholePercent(_ share: Double) -> Double {
        (share * 100).rounded(.down) / 100
    }

    /// The model last loaded once on this Mac ("variant@folder"); another model, or the same one in
    /// another place, gets its own first load.
    static let preparedKey = "speechModelPrepared"
}

/// How much of a model is on disk while the hub library downloads it: finished files in the
/// repository's folder plus the partial `*.incomplete` ones in the hub cache next to it. Counted in
/// bytes because the library's own progress counts files: of Whisper's 17, two hold 625 of the
/// 626 MB, so it sat at 24% for most of the download. Reads the hub library's folder layout; if that
/// changes, nothing is found and the app shows the download without a percentage.
struct DownloadProgress: Sendable {
    let repoFolder: URL
    /// What a path must contain to count: the Whisper variant, or the name model's file name.
    let match: String
    let expectedBytes: Int64

    init(base: URL?, repo: String, match: String, expectedBytes: Int64) {
        repoFolder = HubApiWrapper(downloadBase: base).localRepoLocation(HubApiWrapper.Repo(id: repo))
        self.match = match
        self.expectedBytes = expectedBytes
    }

    /// Bytes on disk over the expected size, at most 1; nil = nothing of this model found.
    func fraction() -> Double? {
        let bytes = bytesOnDisk()
        guard bytes > 0, expectedBytes > 0 else { return nil }
        return min(1, Double(bytes) / Double(expectedBytes))
    }

    func bytesOnDisk() -> Int64 {
        let fm = FileManager.default
        guard let items = fm.enumerator(at: repoFolder, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])
        else { return 0 }
        let cache = repoFolder.appending(path: ".cache").path + "/"
        var total: Int64 = 0
        for case let url as URL in items {
            let path = url.path
            guard path.contains(match),
                  let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true else { continue }
            // In the cache only the partial downloads count (the rest there is bookkeeping).
            if path.hasPrefix(cache), !path.hasSuffix(".incomplete") { continue }
            total += Int64(values.fileSize ?? 0)
        }
        return total
    }
}
