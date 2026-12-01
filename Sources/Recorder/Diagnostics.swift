import AppKit
import UniformTypeIdentifiers
import RecorderLogic
import RecorderTranscription

/// "Save Diagnostics…" (Settings → Help, and the Help menu): one zip to send when something goes
/// wrong on someone's Mac — the only way to look at a problem we cannot see. Inside:
///
/// - `summary.txt` — what is set up: versions, the Mac, permissions, models, settings, counts;
/// - the app's own log files (`DiagnosticsLog`) — what the user owns is `<private>` there already;
/// - the app's crash reports of the last 30 days, as macOS wrote them.
///
/// Nothing the user owns goes in: no audio, no transcript text, no recording names, no folder
/// paths, not the name from Settings — the summary gives counts and "set / not set". (A crash
/// report says where the app sits, as every crash report does.)
enum Diagnostics {
    // MARK: - The summary

    @MainActor
    static func summary(_ app: AppState, now: Date = Date()) -> String {
        var out = Lines()
        out.add("\(AppInfo.name) diagnostics, saved \(stamp(now))")
        out.add("No audio, no transcripts, no names of recordings, folders or people: states and counts only.")

        out.section("App")
        out.row("Version", AppInfo.display)
        out.row("Bundle id", Bundle.main.bundleIdentifier ?? "none")
        out.row("Installed", installed)
        out.row("Running for", duration(now.timeIntervalSince(app.launchedAt))
                + (LoginItem.launchedAtLogin ? ", started by macOS at login" : ""))
        out.row("Recording right now", app.isRecording ? (app.isPaused ? "yes, paused" : "yes") : "no")

        let process = ProcessInfo.processInfo
        out.section("Mac")
        out.row("macOS", process.operatingSystemVersionString)
        out.row("Model", systemValue("hw.model") ?? "?")
        out.row("Chip", systemValue("machdep.cpu.brand_string") ?? "?")
        out.row("Cores", "\(process.activeProcessorCount)")
        out.row("Memory", String(format: "%.0f GB", Double(process.physicalMemory) / 1_073_741_824))
        out.row("Free disk space", freeDiskSpace)
        out.row("Low Power Mode", process.isLowPowerModeEnabled ? "on" : "off")
        out.row("Languages", Locale.preferredLanguages.prefix(3).joined(separator: ", "))

        out.section("Permissions")
        out.row("Microphone", app.microphoneAccess.rawValue)
        out.row("System audio", "\(app.systemAudio.rawValue) (as last checked)")
        out.row("Screen recording (videos only)",
                app.screenRecordingAllowed ? "allowed" : "not allowed, \(app.screenRecordingAsked ? "asked before" : "not asked yet")")
        out.row("Recording engine", CallRecorder.Engine.chosen.rawValue)
        out.row("Open at login", String(describing: app.loginItem))

        out.section("License")
        out.row("State", name(app.license.standing))

        out.section("Updates")
        out.row("Automatic", app.updater.automatic ? "on" : "off")
        out.row("State", name(app.updater.status))
        out.row("Last checked", app.updater.lastChecked.map(stamp) ?? "never")

        out.section("Models")
        out.row("Speech recognition", name(app.speechModel))
        out.row("Names in transcripts", app.findsNames ? name(app.nameModel)
                : "off" + (AppState.findsNamesChosen ? " (switched off)" : " (this Mac's default)"))

        out.section("Settings")
        out.row("Auto-capture", app.autoCapture ? "on" : "off")
        out.row("Meeting apps", app.detectMeetingApps ? "on" : "off")
        out.row("Browsers", app.detectBrowserMeetings ? "on" : "off")
        out.row("Microphone", app.selectedMicrophoneUID == nil ? "system default" : "a chosen device")
        out.row("Your name", app.ownerName.isEmpty ? "not set" : "set")
        let words = Transcriber.prompt(app.vocabulary)
        out.row("Vocabulary", words.isEmpty ? "not set" : "\(words.components(separatedBy: ", ").count) words")
        out.row("Folder rules", "\(app.folderRules.count)")

        let recordings = app.recordings
        out.section("Recordings")
        let hours = recordings.reduce(0) { $0 + $1.duration } / 3600
        out.row("Count", "\(recordings.count), \(String(format: "%.1f", hours)) h in total")
        out.row("With video", "\(recordings.filter { $0.videoFileName != nil }.count)")
        out.row("In a folder set by a rule", "\(recordings.filter { $0.folderPath != nil }.count)")
        if let newest = recordings.map(\.startedAt).max(), let oldest = recordings.map(\.startedAt).min() {
            out.row("Newest", stamp(newest))
            out.row("Oldest", stamp(oldest))
        }
        var states: [String: Int] = [:]
        for recording in recordings {
            states[name(app.transcriptStatus[recording.id] ?? .none), default: 0] += 1
        }
        out.row("Transcripts", ["done", "waiting", "in progress", "failed", "none"]
            .map { "\($0) \(states[$0] ?? 0)" }.joined(separator: ", "))
        return out.text
    }

    private struct Lines {
        private(set) var text = ""
        mutating func add(_ line: String) { text += line + "\n" }
        mutating func section(_ title: String) { text += "\n\(title)\n" }
        mutating func row(_ key: String, _ value: String) { text += "  \(key): \(value)\n" }
    }

    /// Where the app sits, as a kind of place — the path itself has the user's name in it.
    @MainActor private static var installed: String {
        if LoginItem.state == .unavailable { return "opened straight from the download (macOS runs a temporary copy)" }
        return LoginItem.isInApplicationsFolder ? "in an Applications folder" : "outside the Applications folders"
    }

    private static var freeDiskSpace: String {
        let home = FileManager.default.homeDirectoryForCurrentUser
        guard let values = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey,
                                                              .volumeTotalCapacityKey]),
              let free = values.volumeAvailableCapacityForImportantUsage,
              let total = values.volumeTotalCapacity else { return "?" }
        // Written out by hand: a formatter would put the Mac's own decimal comma into a text that
        // someone elsewhere reads.
        return String(format: "%.1f GB of %.1f GB", Double(free) / 1e9, Double(total) / 1e9)
    }

    private static func systemValue(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        return String(cString: buffer)
    }

    // Never the key: where the app stands only.
    private static func name(_ standing: Standing) -> String {
        switch standing {
        case .notSold: return "not sold in this copy: no trial, no limits"
        case .trial(let days): return "free trial, \(days) day(s) left"
        case .trialEnded: return "the free trial has ended: new calls are not recorded"
        case .licensed: return "licensed"
        }
    }

    private static func name(_ status: Updater.Status) -> String {
        switch status {
        case .off(.notARelease): return "off: a build made from source"
        case .off(.translocated): return "off: opened straight from the download (macOS runs a temporary copy)"
        case .off(.folderLocked): return "off: the app's folder cannot be changed"
        case .idle: return "nothing newer known"
        case .checking: return "checking"
        case .downloading(let version): return "downloading \(version)"
        case .ready(let version, _): return "\(version) is ready to be installed"
        case .installing(let version): return "installing \(version)"
        case .failed(.noConnection): return "the last check did not reach the site"
        case .failed(.notOurs): return "the last update did not pass its checks (see the log)"
        case .failed(.notInstalled): return "the last update could not be put in place (see the log)"
        case .failed(.rolledBack(let version)): return "\(version) did not start and was undone (see the log)"
        }
    }

    // Why a model failed is in the log (with the system's own error text); here only that it did.
    private static func name(_ phase: ModelSetup.Phase) -> String {
        switch phase {
        case .checking: return "checking"
        case .downloading(let share): return share.map { "downloading, \(Int($0 * 100))%" } ?? "downloading"
        case .preparing: return "first load on this Mac"
        case .ready: return "ready"
        case .failed: return "not ready (see the log)"
        }
    }

    private static func name(_ phase: NameModelSetup.Phase) -> String {
        switch phase {
        case .waiting: return "waiting for speech recognition"
        case .downloading(let share): return share.map { "downloading, \(Int($0 * 100))%" } ?? "downloading"
        case .verifying: return "checking the download"
        case .ready: return "ready"
        case .failed(.noSpace(let needed)): return "not enough disk space (needs \(NameModelSetup.gigabytes(needed)))"
        case .failed(.other): return "not downloaded (see the log)"
        }
    }

    // A failed transcript's error text can carry the file's path: the count only.
    private static func name(_ status: TranscriptStatus) -> String {
        switch status {
        case .none: return "none"
        case .queued: return "waiting"
        case .running: return "in progress"
        case .done: return "done"
        case .failed: return "failed"
        }
    }

    /// "2026-11-10 14:05 +0200" — local time with its offset, as in the log.
    static func stamp(_ date: Date) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH:mm Z"
        return format.string(from: date)
    }

    private static func duration(_ seconds: TimeInterval) -> String {
        let minutes = Int(seconds) / 60
        if minutes < 1 { return "\(Int(seconds)) s" }
        if minutes < 60 { return "\(minutes) min" }
        if minutes < 24 * 60 { return "\(minutes / 60) h \(minutes % 60) min" }
        return "\(minutes / (24 * 60)) d \(minutes / 60 % 24) h"
    }

    // MARK: - The file

    static let crashReportsFolder = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)

    /// Builds the folder — summary, log files, crash reports — zips it and puts the zip at
    /// `destination`, replacing a file already there (the save panel has asked). Blocking, a few
    /// seconds, most of it bringing the log file up to date: call off the main thread.
    static func write(to destination: URL, summary: String,
                      crashReportsIn reports: URL = crashReportsFolder) throws {
        let fm = FileManager.default
        DiagnosticsLog.flushAndWait()

        let work = fm.temporaryDirectory.appendingPathComponent("diagnostics-\(UUID().uuidString)", isDirectory: true)
        // The zip unpacks to a folder of its own name.
        let folder = work.appendingPathComponent(destination.deletingPathExtension().lastPathComponent, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        var listing = "\nIn this file\n  summary.txt: this text\n"
        var logs = 0
        for log in DiagnosticsLog.files where fm.fileExists(atPath: log.path) {
            try fm.copyItem(at: log, to: folder.appendingPathComponent(log.lastPathComponent))
            logs += 1
            listing += "  \(log.lastPathComponent): the app's log\n"
        }
        if logs == 0 { listing += "  no log file yet (the first one is written a minute after launch)\n" }

        let crashes = crashReports(in: reports)
        if crashes.isEmpty {
            listing += "  no crash reports in the last \(crashDays) days\n"
        } else {
            let crashFolder = folder.appendingPathComponent("Crash reports", isDirectory: true)
            try fm.createDirectory(at: crashFolder, withIntermediateDirectories: true)
            for report in crashes {
                try fm.copyItem(at: report, to: crashFolder.appendingPathComponent(report.lastPathComponent))
            }
            listing += "  Crash reports: \(crashes.count), as macOS wrote them\n"
        }
        try Data((summary + listing).utf8).write(to: folder.appendingPathComponent("summary.txt"))

        // Reading a folder "for uploading" hands back a zip of it.
        var coordinationError: NSError?
        var outcome: Result<Void, Error>?
        NSFileCoordinator().coordinate(readingItemAt: folder, options: .forUploading, error: &coordinationError) { zipped in
            outcome = Result {
                if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
                try fm.copyItem(at: zipped, to: destination)
            }
        }
        if let coordinationError { throw coordinationError }
        guard let outcome else { throw CocoaError(.fileWriteUnknown) }
        try outcome.get()
        Log.app.notice("diagnostics saved: \(logs) log file(s), \(crashes.count) crash report(s)")
    }

    private static let crashDays = 30

    /// The app's own reports in a DiagnosticReports folder: named after the executable
    /// ("TypedUp-2026-11-10-140512.ips") and naming our bundle id up top — another app can share
    /// the executable's name. From the last 30 days, the newest ten, none over 5 MB.
    static func crashReports(in folder: URL, now: Date = Date()) -> [URL] {
        guard let bundleID = Bundle.main.bundleIdentifier else { return [] }
        let executable = Bundle.main.executableURL?.lastPathComponent ?? ProcessInfo.processInfo.processName
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])) ?? []
        let cutoff = now.addingTimeInterval(-Double(crashDays) * 24 * 3600)
        return files
            .compactMap { url -> (url: URL, modified: Date)? in
                let name = url.lastPathComponent
                guard name.hasPrefix(executable + "-") || name.hasPrefix(executable + "_"),
                      let values = try? url.resourceValues(forKeys: keys),
                      values.isRegularFile == true,
                      let modified = values.contentModificationDate, modified >= cutoff,
                      let size = values.fileSize, size <= 5 * 1024 * 1024,
                      head(of: url).contains(bundleID) else { return nil }
                return (url, modified)
            }
            .sorted { $0.modified > $1.modified }
            .prefix(10)
            .map(\.url)
    }

    /// The first 4 KB as text: a report names its app there.
    private static func head(of url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: 4096)) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}

extension AppState {
    /// "Save Diagnostics…": asks where (the Desktop, unless the user picks another place), writes
    /// the zip, shows it in Finder.
    func saveDiagnostics() {
        guard !isSavingDiagnostics else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(AppInfo.name) Diagnostics \(Diagnostics.stamp(Date()).prefix(16).replacingOccurrences(of: ":", with: ".")).zip"
        panel.allowedContentTypes = [.zip]
        panel.canCreateDirectories = true
        panel.directoryURL = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
        panel.message = "A file to send when something goes wrong. No audio and no transcripts are in it."
        guard panel.runModal() == .OK, let destination = panel.url else { return }

        let summary = Diagnostics.summary(self)
        isSavingDiagnostics = true
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try Diagnostics.write(to: destination, summary: summary) }
            }.value
            isSavingDiagnostics = false
            switch result {
            case .success:
                NSWorkspace.shared.activateFileViewerSelecting([destination])
            case .failure(let error):
                Log.app.error("diagnostics not saved: \(error.logCode, privacy: .public) \(String(describing: error), privacy: .private)")
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "Couldn’t save the diagnostics file"
                alert.informativeText = error.localizedDescription
                alert.runModal()
            }
        }
    }
}
