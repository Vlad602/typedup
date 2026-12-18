import Foundation
import RecorderTranscription

/// Serial, off-main background queue that transcribes recordings one at a time.
/// Serial by construction (a single `drain` loop guarded by `draining`) so we never
/// run two CoreML pipelines at once — predictable memory and ANE use. Idempotent:
/// skips a job whose transcript already exists and dedupes ids already pending.
/// Status flows back to the UI via the `onStatus` callback (hops to `AppState`).
///
/// The transcribing itself happens in a process of its own, one per recording
/// (`TranscriptionWorker`): the models never live in the app.
actor TranscriptionQueue {
    /// A unit of work — just the recording id. On-disk paths are deliberately NOT
    /// captured here: they're resolved live (`resolvePaths`) at the moment of use,
    /// so a rename that lands mid-flight sends output to the recording's *current*
    /// name instead of stranding the `.txt` under the old one.
    struct Job: Sendable {
        let id: UUID
    }

    /// Live path lookup by id → current (audio, transcript) URLs, or nil if the
    /// recording no longer exists (deleted). Hops to `AppState` on the main actor.
    typealias PathResolver = @Sendable (UUID) async -> (audio: URL, transcript: URL)?

    private var pending: [Job] = []
    private var draining = false
    /// The job being done; nil once it is stopped.
    private var current: UUID?
    /// `current` has been told as running: what comes after is told by `drain` alone, in order.
    private var started = false
    private var work: Task<String, Error>?
    private let resolvePaths: PathResolver
    private let onStatus: @Sendable (UUID, TranscriptStatus) async -> Void

    init(resolvePaths: @escaping PathResolver,
         onStatus: @escaping @Sendable (UUID, TranscriptStatus) async -> Void) {
        self.resolvePaths = resolvePaths
        self.onStatus = onStatus
    }

    func enqueue(_ job: Job) {
        guard !pending.contains(where: { $0.id == job.id }) else { return }
        pending.append(job)
        Task { await drain() }
    }

    /// "Stop transcribing": out of the queue, or its process stopped. The next job starts once that
    /// process is gone. Nothing to do when its outcome is there already.
    func stop(_ id: UUID) async {
        let waiting = pending.contains { $0.id == id }
        pending.removeAll { $0.id == id }
        if current == id {
            current = nil
            work?.cancel()
            if started { return }   // `drain` tells it: from here, a late "running" could land on top
        } else if !waiting {
            return
        }
        await onStatus(id, .none)
    }

    private func drain() async {
        guard !draining else { return }
        draining = true
        defer { draining = false }

        while !pending.isEmpty {
            let job = pending.removeFirst()
            (current, started) = (job.id, false)
            defer { current = nil }

            // Every path is resolved live by id, never captured. A nil resolve means the
            // recording was deleted — drop the job silently (its status was already
            // cleared and its transcript trashed on delete), never resurrecting a `.txt`.
            guard let transcript = await resolvePaths(job.id)?.transcript, current == job.id else { continue }

            if FileManager.default.fileExists(atPath: transcript.path) {
                current = nil   // too late to stop it
                await onStatus(job.id, .done)
                continue
            }

            // The first run's download / first load, with its progress in the window: join it (or
            // retry it after a failure) instead of the worker downloading the same files a second
            // time. Instant once the models are ready; until then the job stays "queued".
            await ModelSetup.shared.run()

            guard current == job.id else { continue }   // stopped meanwhile
            started = true
            await onStatus(job.id, .running)
            await onStatus(job.id, await transcribe(job))
        }
    }

    /// Done, failed, or `.none`: stopped, or the recording deleted meanwhile.
    private func transcribe(_ job: Job) async -> TranscriptStatus {
        do {
            guard let audio = await resolvePaths(job.id)?.audio, current == job.id else { return .none }
            Log.transcribe.notice("started \(job.id.uuidString, privacy: .public)")
            let startedAt = Date()
            let owner = UserDefaults.standard.string(forKey: AppState.ownerNameKey) ?? ""
            // The name model if names are on and it is downloaded and checked by now;
            // without it, the owner only.
            let names = NameOptions(ownerName: owner,
                                    modelURL: AppState.findsNamesNow ? NameModelSetup.installedURL : nil)
            let work = Task {
                try await TranscriptionWorker.transcribe(
                    audio: audio, names: names, whisperFolder: await ModelSetup.shared.whisperFolder)
            }
            self.work = work
            defer { self.work = nil }
            let body = try await work.value
            let data = Data((body.isEmpty ? "(no speech detected)\n" : body).utf8)
            // Re-resolve the destination right before writing so a rename during the
            // (long) transcription can't strand the .txt under the old name; drop it
            // if the recording was deleted meanwhile.
            guard let dst = await resolvePaths(job.id)?.transcript, current == job.id else { return .none }
            try data.write(to: dst, options: .atomic)
            Log.transcribe.notice("done \(job.id.uuidString, privacy: .public): \(body.count) chars in \(Int(Date().timeIntervalSince(startedAt)))s")
            DiagnosticsLog.flush()
            return .done
        } catch {
            guard current == job.id else {
                Log.transcribe.notice("stopped \(job.id.uuidString, privacy: .public)")
                return .none
            }
            Log.transcribe.error("failed for \(job.id.uuidString, privacy: .public): \(error.logCode, privacy: .public) \(String(describing: error), privacy: .private)")
            DiagnosticsLog.flush()
            return .failed("\(error)")
        }
    }
}
