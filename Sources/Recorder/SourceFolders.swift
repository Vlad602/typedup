import Foundation

/// Per-source destination folders: a recording started by a given meeting source
/// lands in the folder the user picked for that source. No rule for the source
/// (or a manually started recording, which has no source) → the default
/// `Recordings` folder, i.e. exactly the behaviour that existed before.
///
/// Stored as `[MeetingSource.id: absolute path]` in `UserDefaults` — plain paths,
/// not security-scoped bookmarks, because the app is not sandboxed. A rule whose
/// folder has since gone away (unmounted disk, deleted folder) is not an error
/// here: `AppState` falls back to the default folder at recording start, so a
/// stale rule can never cost a recording.
///
/// The rule is applied ONCE, at start — `Recording.folderPath` then pins the file
/// for good. Changing or removing a rule later never moves files already on disk.
enum SourceFolders {
    private static let key = "sourceFolderRules"
    private static let inFlightKey = "inFlightRecordingPath"

    /// All rules, keyed by `MeetingSource.id`.
    static func all() -> [String: URL] {
        let raw = UserDefaults.standard.dictionary(forKey: key)?
            .compactMapValues { $0 as? String } ?? [:]
        return raw.mapValues { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    /// The folder for a source, or nil when it has no rule (→ default folder).
    static func folder(for sourceID: String?) -> URL? {
        guard let sourceID else { return nil }
        return all()[sourceID]
    }

    /// Full path of the recording currently being written, or nil between recordings.
    ///
    /// This is the crash-recovery marker for recordings that live OUTSIDE the app's
    /// own folder. A user folder must never be scanned for stray `.m4a` files — it
    /// can be any existing folder full of the user's own audio, and importing that
    /// would pollute the list and transcribe unrelated files. So the app remembers
    /// the one path it is actually writing, and recovers only that. It also survives
    /// the rule being changed or removed mid-recording, which a rule lookup wouldn't.
    static var inFlightPath: String? {
        get { UserDefaults.standard.string(forKey: inFlightKey) }
        set {
            if let newValue {
                UserDefaults.standard.set(newValue, forKey: inFlightKey)
            } else {
                UserDefaults.standard.removeObject(forKey: inFlightKey)
            }
        }
    }

    /// Set (or, with nil, clear) the rule for one source.
    static func set(_ folder: URL?, for sourceID: String) {
        var raw = UserDefaults.standard.dictionary(forKey: key)?
            .compactMapValues { $0 as? String } ?? [:]
        if let folder {
            raw[sourceID] = folder.path
        } else {
            raw.removeValue(forKey: sourceID)
        }
        UserDefaults.standard.set(raw, forKey: key)
    }
}
