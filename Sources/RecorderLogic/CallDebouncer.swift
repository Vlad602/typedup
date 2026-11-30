import Foundation

/// When a call starts, goes quiet, comes back and ends — the debounce of meeting detection as a
/// pure state machine. `MeetingMonitor` feeds it one poll at a time (which sources are in a call
/// right now, and when); no timers inside, so `call-debounce-test` can drive it with a fake clock.
///
/// Why "quiet" exists: a call app lets go of the mic or the speakers for a few seconds now and
/// then (reconnect, switching huddles, a ringtone ending). With a 1.5 s grace each such blip ended
/// the recording, and the next second of talk started a new file: 9 splits in 37 calls
/// (2026-10-23…11-04), gaps of 3–19 s, one evening cut into 4 files. Now a quiet call is not over
/// until it stays quiet for `stopGrace`; meanwhile the recorder keeps the audio in memory and either
/// writes it on (`resumed`) or drops it (`ended`), so the file has neither a gap nor a dead tail.
public struct CallDebouncer {
    public enum Event: Equatable, Sendable {
        case started(sourceID: String)
        /// The call's own source stopped; it may come back within `stopGrace`.
        case quiet
        /// It came back in time: the same call goes on.
        case resumed
        /// Quiet for `stopGrace`, or another source took over while it was quiet.
        case ended
    }

    public struct Source: Sendable {
        public let id: String
        public let isBrowser: Bool
        public init(id: String, isBrowser: Bool) { self.id = id; self.isBrowser = isBrowser }
    }

    /// Consecutive active polls before a call counts as started. Native apps are a strong signal;
    /// browsers can briefly show input + output from dictation over music, so they wait longer.
    public var appStartStreak = 2
    public var browserStartStreak = 4
    /// How long a call may stay quiet and still be the same call. Longest gap between two files of
    /// one call seen in the 37 calls: 19 s, i.e. ~23 s of quiet (the old 1.5 s grace + a 2-poll
    /// restart); 30 s covers it with margin.
    public var stopGrace: TimeInterval = 30

    public private(set) var inCall = false
    public private(set) var sourceID: String?
    public private(set) var quietSince: TimeInterval?
    private var streak = 0

    public init() {}

    /// One poll: `active` = sources in a call right now, in priority order. Returns what changed.
    public mutating func poll(now: TimeInterval, active: [Source]) -> [Event] {
        var events: [Event] = []
        if inCall {
            if let sourceID, active.contains(where: { $0.id == sourceID }) {
                if quietSince != nil {
                    quietSince = nil
                    events.append(.resumed)
                }
                return events
            }
            // The call's own source is not active.
            if quietSince == nil {
                quietSince = now
                streak = 0
                events.append(.quiet)
            }
            if !active.isEmpty {
                // Another source is in a call while ours is quiet: once it has its start streak,
                // that is a new call, not this one coming back.
                streak += 1
                if streak >= requiredStreak(active) {
                    end(&events)
                    start(active[0], &events)
                }
                return events
            }
            streak = 0
            if let since = quietSince, now - since >= stopGrace {
                end(&events)
            }
            return events
        }
        guard let primary = active.first else {
            streak = 0
            return events
        }
        streak += 1
        if streak >= requiredStreak(active) { start(primary, &events) }
        return events
    }

    /// Smallest streak among the active sources: an active native app should not wait on a
    /// browser's longer one.
    private func requiredStreak(_ active: [Source]) -> Int {
        active.map { $0.isBrowser ? browserStartStreak : appStartStreak }.min() ?? appStartStreak
    }

    private mutating func start(_ source: Source, _ events: inout [Event]) {
        inCall = true
        sourceID = source.id
        quietSince = nil
        streak = 0
        events.append(.started(sourceID: source.id))
    }

    private mutating func end(_ events: inout [Event]) {
        inCall = false
        sourceID = nil
        quietSince = nil
        streak = 0
        events.append(.ended)
    }
}
