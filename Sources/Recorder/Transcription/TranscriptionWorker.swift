import AVFoundation
import Foundation
import RecorderLogic
import RecorderTranscription

/// Transcription in a process of its own. For each recording the queue starts this app's own
/// program with `--transcribe-worker`; it loads the models, transcribes the one recording, writes
/// the text to a file and exits. The app itself never holds a model.
///
/// Why (2026-11-12):
/// - **A crash in a model takes down the transcription, not the app.** WhisperKit, CoreML, the
///   speaker models and llama.cpp run in the worker; if one of them crashes, the app — which may be
///   recording a call at that moment — goes on, and the recording is marked as failed, to be retried.
/// - **All the memory goes back to the system when the worker exits.** In the app, a long call left
///   450–740 MB of freed-but-held memory behind (`PRD/01-decisions.md`, "Память").
///
/// What stays the app's: deciding what to transcribe, the statuses, and writing the `.txt` where the
/// recording is *now* (a rename during the transcription is safe, as before). The worker gets a
/// clone of the audio file (APFS: instant, no space), so the recording may be renamed or deleted
/// while it works. It leaves when the app does, and writes its own log lines into the diagnostics
/// file before it exits (`DiagnosticsLog`: each process can read only its own).
enum TranscriptionWorker {
    static let argument = "--transcribe-worker"

    enum Failure: Error, CustomStringConvertible {
        case notStarted(String)
        case crashed(Int32)
        case timedOut(Int)
        case failed(String)
        case noOutput

        var description: String {
            switch self {
            case .notStarted(let why): return "the transcription process did not start: \(why)"
            case .crashed(let signal): return "the transcription process crashed (signal \(signal))"
            case .timedOut(let seconds):
                return "the transcription process took longer than \(seconds >= 120 ? "\(seconds / 60) min" : "\(seconds) s") and was stopped"
            case .failed(let why): return why
            case .noOutput: return "the transcription process finished without a transcript"
            }
        }
    }

    // MARK: - The app's side

    /// Transcribes one recording in a worker and returns the text (empty: no speech). Cancelling the
    /// task stops the worker; it then throws `CancellationError`, once the worker is gone.
    static func transcribe(audio: URL, names: NameOptions, whisperFolder: URL?) async throws -> String {
        let fm = FileManager.default
        // A folder on the recording's own volume, so that the clone below is a clone, not a copy.
        let work = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: audio, create: true)
        defer { try? fm.removeItem(at: work) }
        let clone = work.appendingPathComponent("recording." + (audio.pathExtension.isEmpty ? "m4a" : audio.pathExtension))
        let input = clonefile(audio.path, clone.path, 0) == 0 ? clone : audio
        let out = work.appendingPathComponent("transcript.txt")
        let problem = work.appendingPathComponent("problem.txt")

        var arguments = [argument, "--audio", input.path, "--out", out.path, "--problem", problem.path]
        if !names.ownerName.isEmpty { arguments += ["--owner", names.ownerName] }
        if let model = names.modelURL { arguments += ["--names-model", model.path] }
        if let whisperFolder { arguments += ["--whisper-folder", whisperFolder.path] }

        let process = Process()
        process.executableURL = Bundle.main.executableURL
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        let limit = await timeLimit(for: audio)
        let started = Date()
        let stopped = Flag()
        try Task.checkCancellation()
        try await withTaskCancellationHandler { try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            process.terminationHandler = { _ in continuation.resume() }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                continuation.resume(throwing: Failure.notStarted((error as NSError).localizedDescription))
                return
            }
            if Task.isCancelled { stop(process) }   // cancelled before there was a process to stop
            let shown = limit >= 120 ? "\(Int(limit / 60)) min" : "\(Int(limit)) s"
            Log.transcribe.notice("transcription process \(process.processIdentifier) started; time limit \(shown, privacy: .public)")
            // A worker that hangs must not hold the queue for ever.
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + limit) {
                guard process.isRunning else { return }
                stopped.set()
                stop(process)
            }
        } } onCancel: { stop(process) }

        let seconds = Int(Date().timeIntervalSince(started))
        let reason = process.terminationReason == .uncaughtSignal ? "signal" : "exit"
        Log.transcribe.notice("transcription process \(process.processIdentifier): \(reason, privacy: .public) \(process.terminationStatus) after \(seconds)s")
        try Task.checkCancellation()
        if stopped.isSet { throw Failure.timedOut(Int(limit)) }
        if process.terminationReason == .uncaughtSignal { throw Failure.crashed(process.terminationStatus) }
        guard process.terminationStatus == 0 else {
            throw Failure.failed((try? String(contentsOf: problem, encoding: .utf8)) ?? "the transcription process ended with code \(process.terminationStatus)")
        }
        guard let text = try? String(contentsOf: out, encoding: .utf8) else { throw Failure.noOutput }
        return text
    }

    private static func stop(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    /// Generous: a safety net against a worker that hangs, not a deadline. An M1 Pro types a call up
    /// in about a sixth of its length; a slower Mac, busy with something else, may take its full
    /// length and more. Dev runs may set `transcribeWorkerLimitSeconds`.
    private static func timeLimit(for audio: URL) async -> TimeInterval {
        if !AppInfo.isRelease || AppInfo.isTestRelease,
           let seconds = UserDefaults.standard.object(forKey: "transcribeWorkerLimitSeconds") as? Double, seconds > 0 {
            return seconds
        }
        let length = (try? await AVURLAsset(url: audio).load(.duration).seconds) ?? 3600
        return 30 * 60 + 2 * (length.isFinite ? length : 3600)
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.lock(); value = true; lock.unlock() }
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    }

    // MARK: - The worker's side

    /// Keeps the watch on the app alive.
    nonisolated(unsafe) private static var appWatch: DispatchSourceProcess?

    /// Does the worker's job and exits, if this process was started as a worker. First thing in
    /// `Launch.main`: nothing of AppKit or the app is brought up.
    static func runIfAsked() {
        let args = CommandLine.arguments
        guard args.contains(argument) else { return }
        func value(_ name: String) -> String? {
            guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        guard let audio = value("--audio"), let out = value("--out"), let problem = value("--problem") else {
            Log.transcribe.error("transcription process: started without what it needs")
            exit(64)
        }
        // Leave with the app: a transcript nobody waits for is work for nothing — and an app that
        // quit for an update must not find its old worker still busy.
        let app = getppid()
        let watch = DispatchSource.makeProcessSource(identifier: app, eventMask: .exit, queue: .global(qos: .utility))
        watch.setEventHandler {
            Log.transcribe.notice("transcription process: the app has gone — stopping")
            DiagnosticsLog.flushAndWait(timeout: 4)
            exit(0)
        }
        watch.resume()
        appWatch = watch
        if getppid() != app { exit(0) }

        // Its log lines go into the diagnostics file as it works, not all at the end.
        DiagnosticsLog.start(every: 60, firstAfter: 20)
        let names = NameOptions(ownerName: value("--owner") ?? "",
                                modelURL: value("--names-model").map { URL(fileURLWithPath: $0) })
        let whisperFolder = value("--whisper-folder").map { URL(fileURLWithPath: $0, isDirectory: true) }
        Task {
            var code: Int32 = 0
            do {
                let body = try await Transcriber(whisperFolder: whisperFolder)
                    .transcribe(audioURL: URL(fileURLWithPath: audio), names: names)
                try Data(body.utf8).write(to: URL(fileURLWithPath: out), options: .atomic)
            } catch {
                try? Data(String(describing: error).utf8).write(to: URL(fileURLWithPath: problem))
                Log.transcribe.error("transcription process: failed — \(error.logCode, privacy: .public) \(String(describing: error), privacy: .private)")
                code = 1
            }
            // Its lines, into the same file as the app's: only this process can read them.
            DiagnosticsLog.flushAndWait()
            exit(code)
        }
        dispatchMain()
    }
}
