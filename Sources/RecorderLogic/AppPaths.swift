import Foundation

/// The names the app goes by in the system and on disk, in one place — and the ones it went by
/// until 2026-11-11, when "Recorder" (bundle id `agency.abz.recorder`: the employer's name) became
/// Typed Up. The code keeps its old names (the `Recorder` target, `RecorderTranscription`, …):
/// nobody outside sees them, and renaming them would only make noise.
public enum AppPaths {
    /// The app's system name: `CFBundleIdentifier` in Scripts/Info.plist, the log subsystem, the
    /// settings' domain. macOS ties the microphone and screen-recording permissions to it.
    public static let bundleID = "app.typedup.mac"
    public static let formerBundleID = "agency.abz.recorder"

    /// `~/Library/Application Support/Typed Up`: recordings, their manifest, transcripts, video,
    /// the downloaded models.
    ///
    /// One exception. A dev tool (anything but the app itself) on a Mac where the app has not yet
    /// moved the old "Recorder" folder keeps using that one: creating the new folder here would
    /// leave the app's recordings behind at its next launch and download 3 GB of models again.
    public static let support: URL = {
        let fm = FileManager.default
        if Bundle.main.bundleIdentifier != bundleID,
           !fm.fileExists(atPath: newSupport.path), fm.fileExists(atPath: formerSupport.path) {
            return formerSupport
        }
        return newSupport
    }()

    public static let newSupport = library("Application Support/Typed Up")
    public static let formerSupport = library("Application Support/Recorder")
    /// What tells a data folder from a stray one: the list of recordings.
    public static let manifestName = "recordings.json"

    /// `~/Library/Logs/Typed Up`: the app's own copy of its log lines (Console.app shows the
    /// folder under "Log Reports").
    public static let logs = library("Logs/Typed Up")
    public static let formerLogs = library("Logs/Recorder")
    public static let logFile = "typedup.log"
    public static let rolledLogFile = "typedup.1.log"
    public static let formerLogFiles = ["recorder.log": logFile, "recorder.1.log": rolledLogFile]

    /// What the updater has fetched and its notes on what it did (`UpdateBook`): inside the data
    /// folder, not in Caches — the version to go back to waits here while a new one proves it starts.
    public static let updates = support.appendingPathComponent("Updates", isDirectory: true)
    /// The list of releases on the site (`ReleaseFeed`). Every copy given out asks this address
    /// for as long as it lives — never change it after the first copy is out. The hosting's own
    /// name (Cloudflare Pages), because no domain of ours exists yet (`typedup.app` is someone
    /// else's; decided 2026-11-26): the project `typedup` must be kept for as long as copies live.
    public static let releaseList = URL(string: "https://typedup.pages.dev/releases.txt")!

    private static func library(_ path: String) -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent(path, isDirectory: true)
    }
}
