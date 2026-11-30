import Foundation

/// "Delete old recordings" (Settings → Transcripts): which recordings are old enough to go to the
/// Trash. Pure, so `cleanup-test` checks it; `AppState.cleanUpOldRecordings` moves the files.
/// The Windows app has the same rule (`typedup_core::cleanup`).
public enum OldRecordings {
    /// The ages offered, in days. Anything else (0 = off) selects nothing.
    public static let ages = [7, 14, 30, 90]

    /// Ids of the recordings that started more than `days` days before `now`, leaving out `keep`
    /// (being transcribed or waiting for it, playing). Oldest first.
    public static func due<ID: Hashable>(_ recordings: [(id: ID, startedAt: Date)], days: Int, now: Date,
                                         keep: Set<ID> = []) -> [ID] {
        guard ages.contains(days) else { return [] }
        let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
        return recordings
            .filter { $0.startedAt < cutoff && !keep.contains($0.id) }
            .sorted { $0.startedAt < $1.startedAt }
            .map(\.id)
    }
}
