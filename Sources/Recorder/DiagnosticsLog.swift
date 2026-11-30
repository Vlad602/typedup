import Foundation
import OSLog
import RecorderLogic

/// Keeps the app's own log lines in a file, because the system log does not: it held the
/// recorder's `.notice` lines for about a day (2026-11-05: nothing older than yesterday evening),
/// so a problem on someone else's Mac could not be looked at a week later.
///
/// Every 10 minutes, after each recording and each transcript, and at quit, the entries this
/// process wrote under our subsystem since the last copy are appended to
/// `~/Library/Logs/Typed Up/typedup.log` (Console.app shows that folder under "Log Reports").
/// Reading the system log is slow — measured 2026-11-05: ~6 s for the first copy, ~2 s for each
/// later one (the store scans every framework's lines of the process) — hence a background queue,
/// no tighter timer, and up to 8 s of waiting at quit. Lines written in the last minutes before a
/// crash miss the file (the next process cannot read this one's entries); the system log keeps them
/// for about a day. They are read back from the system log
/// (`OSLogStore`, current process), so the privacy marks already applied stay applied: values logged
/// as private — recording names, paths — come out as `<private>`. The file rolls over at 5 MB into
/// `typedup.1.log`, so at most ~10 MB stays on disk.
enum DiagnosticsLog {
    static let directory = AppPaths.logs
    static let file = directory.appendingPathComponent(AppPaths.logFile)
    private static let rolled = directory.appendingPathComponent(AppPaths.rolledLogFile)
    /// Both files, the older one first — what "Save Diagnostics…" takes (`Diagnostics`).
    static var files: [URL] { [rolled, file] }
    private static let maxBytes = 5 * 1024 * 1024
    // Utility, not background: background work is throttled hard, and a semaphore wait does not
    // lift it — with `.background` the copy at quit did not finish in 8 s (2026-11-05).
    private static let queue = DispatchQueue(label: "app.typedup.diagnostics", qos: .utility)
    /// Last entry copied (queue only). The store only holds this process's entries, so the
    /// first copy takes everything since launch, the `launch:` line included.
    nonisolated(unsafe) private static var copiedUpTo = Date.distantPast
    nonisolated(unsafe) private static var timer: DispatchSourceTimer?

    /// Copies now and then every `interval` seconds. Call once at launch. A transcription process
    /// (`TranscriptionWorker`) copies every minute: what it has not copied when it exits is copied
    /// in the 8 s it waits then — and 2026-11-12 a worker of 137 s did not get its lines across in
    /// 8 s at the end, the whole run in one go.
    static func start(every interval: TimeInterval = 600, firstAfter first: TimeInterval = 60) {
        let t = DispatchSource.makeTimerSource(queue: queue)
        // First copy a minute after launch: it is the slow one (~6 s, everything since launch),
        // and done early it leaves the copy at quit only the last minutes (~2 s).
        t.schedule(deadline: .now() + first, repeating: interval, leeway: .seconds(Int(min(30, interval / 4))))
        t.setEventHandler { copyNewEntries() }
        t.resume()
        timer = t
    }

    /// Copies what is new, in the background.
    static func flush() { queue.async { copyNewEntries() } }

    /// Copies what is new and waits (bounded) — for quit, when the process is about to go.
    static func flushAndWait(timeout: TimeInterval = 8) {
        let done = DispatchSemaphore(value: 0)
        queue.async(qos: .userInitiated, flags: .enforceQoS) { copyNewEntries(); done.signal() }
        _ = done.wait(timeout: .now() + timeout)
    }

    private static func copyNewEntries() {
        do {
            let store = try OSLogStore(scope: .currentProcessIdentifier)
            let since = copiedUpTo
            let entries = try store.getEntries(
                at: store.position(date: since),
                matching: NSPredicate(format: "subsystem == %@", Log.subsystem))
            let stamp = ISO8601DateFormatter()
            stamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            stamp.timeZone = .current   // local time with its offset: easier to match to "the call at 14:00"
            var text = ""
            var last = since
            // The store can hand out a fresh entry twice. 2026-11-11: the five lines a recording
            // ends with, copied within a second of being written, came out in pairs — the system
            // log had each once. A line carries its time to the millisecond, so nothing but such a
            // repeat is the same line twice.
            var written = Set<String>()
            for case let entry as OSLogEntryLog in entries where entry.date > since {
                last = max(last, entry.date)
                let line = "\(stamp.string(from: entry.date)) \(level(entry.level)) [\(entry.category)] \(entry.composedMessage)\n"
                if written.insert(line).inserted { text += line }
            }
            guard !text.isEmpty else { return }
            try append(text)
            copiedUpTo = last
        } catch {
            // Only the system log is left to say so; it is copied from there, so this line itself
            // reaches the file on the next successful copy.
            Log.app.error("diagnostics log copy failed: \(String(describing: error), privacy: .public)")
        }
    }

    private static func level(_ level: OSLogEntryLog.Level) -> String {
        switch level {
        case .error: return "error "
        case .fault: return "fault "
        case .notice: return "notice"
        case .info: return "info  "
        case .debug: return "debug "
        default: return "-     "
        }
    }

    private static func append(_ text: String) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        if let size = (try? fm.attributesOfItem(atPath: file.path)[.size]) as? Int, size > maxBytes {
            try? fm.removeItem(at: rolled)
            try fm.moveItem(at: file, to: rolled)
        }
        // Two processes write here — the app and, after each transcript, its transcription process
        // (`TranscriptionWorker`). With O_APPEND every write goes to the end as it is then: a
        // "seek to the end, then write" in each could put both at the same place, one over the other.
        let descriptor = open(file.path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        guard descriptor >= 0 else { throw POSIXError(POSIXError.Code(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: Data(text.utf8))
    }
}
