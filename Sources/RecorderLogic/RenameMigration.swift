import Foundation

/// Once, at the first launch of Typed Up on a Mac that ran "Recorder": what the app kept under its
/// old names comes over, so the recordings, the settings and the models are simply there.
///
/// - The data folder and the log folder are renamed, not copied: one step each, done or not done
///   at all, and 3 GB of models stay where they are on the disk.
/// - The settings are copied into the new domain; the old one is left as it was.
///
/// The old folder is never merged into a new one that already lists recordings (someone ran both):
/// both are left alone and the app says so in its log — nothing here can lose a file.
public enum RenameMigration {
    public enum Step: Equatable, Sendable {
        /// The old folder did not exist: a new install.
        case nothingToMove
        case moved
        /// The new folder was already there without a list of recordings (a tool made it, or a
        /// start that got no further): put aside under this name, then the old one moved in.
        case movedAfterSettingAside(String)
        /// Both folders hold recordings. Left as they are.
        case bothInUse
        case failed(String)

        /// Nothing more to do on a later launch.
        public var isFinal: Bool {
            switch self {
            case .nothingToMove, .moved, .movedAfterSettingAside: return true
            case .bothInUse, .failed: return false
            }
        }
    }

    /// Renames `old` to `new`. `marker`: a file whose presence means the folder is really in use.
    public static func moveFolder(from old: URL, to new: URL, marker: String?, now: Date = Date()) -> Step {
        let fm = FileManager.default
        guard fm.fileExists(atPath: old.path) else { return .nothingToMove }
        do {
            var setAside: String?
            if fm.fileExists(atPath: new.path) {
                guard let marker,
                      fm.fileExists(atPath: old.appendingPathComponent(marker).path),
                      !fm.fileExists(atPath: new.appendingPathComponent(marker).path) else { return .bothInUse }
                let stamp = DateFormatter()
                stamp.locale = Locale(identifier: "en_US_POSIX")
                stamp.dateFormat = "yyyy-MM-dd HH.mm.ss"
                let name = "\(new.lastPathComponent) (set aside \(stamp.string(from: now)))"
                try fm.moveItem(at: new, to: new.deletingLastPathComponent().appendingPathComponent(name, isDirectory: true))
                setAside = name
            }
            try fm.createDirectory(at: new.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: old, to: new)
            return setAside.map(Step.movedAfterSettingAside) ?? .moved
        } catch {
            let error = error as NSError
            return .failed("\(error.domain)#\(error.code)")
        }
    }

    /// Gives the files in a moved folder their new names (`recorder.log` → `typedup.log`); a name
    /// already taken is left alone. Returns how many were renamed.
    @discardableResult
    public static func renameFiles(in folder: URL, _ names: [String: String]) -> Int {
        let fm = FileManager.default
        var renamed = 0
        for (old, new) in names {
            let from = folder.appendingPathComponent(old), to = folder.appendingPathComponent(new)
            guard fm.fileExists(atPath: from.path), !fm.fileExists(atPath: to.path) else { continue }
            if (try? fm.moveItem(at: from, to: to)) != nil { renamed += 1 }
        }
        return renamed
    }

    /// The settings to bring over: everything the old domain had that the new one has not set
    /// itself, except `skipping` — what belongs to the old identity and must start over.
    public static func settingsToCopy(from old: [String: Any], into current: [String: Any],
                                      skipping: Set<String>) -> [String: Any] {
        old.filter { !skipping.contains($0.key) && current[$0.key] == nil }
    }
}
