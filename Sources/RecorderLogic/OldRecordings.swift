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

    /// A file the cleanup moved to the Trash: put back from there, it keeps its old start and would
    /// go again within the hour. Known by path and size; forgotten after `rememberDays`.
    public struct Trashed: Codable, Equatable, Sendable {
        public let path: String
        public let size: Int64
        public let at: Date
        public init(path: String, size: Int64, at: Date) { self.path = path; self.size = size; self.at = at }
    }

    public static let rememberDays = 120

    /// The list without what is older than `rememberDays`.
    public static func pruned(_ trashed: [Trashed], now: Date) -> [Trashed] {
        let cutoff = now.addingTimeInterval(-Double(rememberDays) * 86_400)
        return trashed.filter { $0.at >= cutoff }
    }

    /// This file went to the Trash by the cleanup before (and was put back since).
    public static func wasTrashed(path: String, size: Int64, in trashed: [Trashed]) -> Bool {
        trashed.contains { $0.path == path && $0.size == size }
    }
}
