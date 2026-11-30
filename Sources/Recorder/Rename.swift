import AppKit
import RecorderLogic

/// "Recorder" → Typed Up (2026-11-11), for the real app, once: before anything reads the settings
/// or the data folder (`RecorderApp.init`), bring over what the app kept under its old names —
/// `RenameMigration` does the moving. A Mac that never ran the old app has nothing to bring and is
/// not asked twice.
///
/// What macOS ties to the app's system name cannot be brought over and starts afresh: the
/// microphone and screen-recording permissions, access to protected folders, "Open at login".
enum Rename {
    private static let doneKey = "movedFromRecorder"
    /// Settings of the old identity that must start over: macOS asks the new one for screen
    /// recording as if for the first time, and the speech model is loaded once more under the new
    /// name and place.
    private static let startOver: Set<String> = ["screenRecordingAsked", "speechModelPrepared"]

    static func bringOverOnce() {
        let defaults = UserDefaults.standard
        guard Bundle.main.bundleIdentifier == AppPaths.bundleID, !defaults.bool(forKey: doneKey) else { return }

        // The old app's settings are the proof that it ran here. Without them a folder called
        // "Recorder" is somebody else's — the name is common — and stays where it is.
        let old = defaults.persistentDomain(forName: AppPaths.formerBundleID) ?? [:]
        guard !old.isEmpty else {
            defaults.set(true, forKey: doneKey)
            return
        }
        guard quitOldApp() else {
            Log.app.error("the old Recorder is still running and did not quit: nothing brought over, trying again at the next launch")
            return
        }

        let settings = RenameMigration.settingsToCopy(
            from: old, into: defaults.persistentDomain(forName: AppPaths.bundleID) ?? [:], skipping: startOver)
        for (key, value) in settings { defaults.set(value, forKey: key) }

        let data = RenameMigration.moveFolder(from: AppPaths.formerSupport, to: AppPaths.newSupport,
                                              marker: AppPaths.manifestName)
        let logs = RenameMigration.moveFolder(from: AppPaths.formerLogs, to: AppPaths.logs, marker: nil)
        if logs == .moved { RenameMigration.renameFiles(in: AppPaths.logs, AppPaths.formerLogFiles) }

        // Not final (both folders hold recordings, or the move failed): tried again at the next launch.
        if data.isFinal {
            defaults.set(true, forKey: doneKey)
            Log.app.notice("brought over from Recorder: \(settings.count) settings, data folder \(String(describing: data), privacy: .public), log folder \(String(describing: logs), privacy: .public)")
        } else {
            Log.app.error("the Recorder folder was NOT brought over (\(String(describing: data), privacy: .public)): its recordings are not in the list. Settings copied: \(settings.count)")
        }
    }

    /// The old app still running would go on writing into the folder that is about to move, and
    /// two apps would record the same call. Ask it to quit — it saves a recording in progress
    /// first — and wait; after 20 s, make it. True once none is left.
    private static func quitOldApp() -> Bool {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: AppPaths.formerBundleID)
        guard !running.isEmpty else { return true }
        Log.app.notice("the old Recorder is running: asking it to quit")
        running.forEach { $0.terminate() }
        // Asked of the kernel, not of `isTerminated`: that one changes only as the run loop turns,
        // and there is none yet this early.
        func alive() -> Bool { running.contains { kill($0.processIdentifier, 0) == 0 } }
        func wait(_ seconds: Double) {
            let deadline = Date().addingTimeInterval(seconds)
            while alive(), Date() < deadline { usleep(200_000) }
        }
        wait(20)
        if alive() {
            running.forEach { $0.forceTerminate() }
            wait(5)
        }
        return !alive()
    }
}
