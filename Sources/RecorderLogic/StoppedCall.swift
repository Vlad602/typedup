import Foundation

/// The call whose recording the owner stopped by hand — remembered through a restart of the app.
///
/// "Stopped for this call" used to live only in memory. An app that was quit and opened again
/// while the call went on found the call anew and recorded it once more (2026-11-18: 98 seconds
/// of a call whose recording had been stopped half an hour before). So the stop is written to
/// the settings, with the time the app last saw that call going on; a launch that finds the same
/// program in a call right away, soon enough after that time, takes it for the same call and
/// leaves it alone.
///
/// Whether it IS the same call cannot be known: the program is the same, its audio process is the
/// same for every call it makes, and while the app was off nobody was watching. So it is a matter
/// of time (`reach`). Wrong one way, the app passes over a new call that began within those
/// minutes — the status line says "recording stopped", and Start is one click. Wrong the other
/// way, it records what its owner chose not to have recorded. The second is the worse, hence
/// minutes rather than seconds.
public struct StoppedCall: Equatable, Sendable {
    /// The program the call is in (`MeetingSource.id`).
    public let source: String
    /// When the app last saw this call going on with its recording stopped.
    public var seen: Date

    /// A call found at launch is taken for this one for that long after `seen`.
    public static let reach: TimeInterval = 15 * 60
    /// …and only when it is there right away: a call found later began while the app was watching.
    public static let atLaunch: TimeInterval = 20

    public init(source: String, seen: Date) {
        self.source = source
        self.seen = seen
    }

    /// Is the call just found in `source` the one whose recording was stopped?
    /// - Parameters:
    ///   - launched: when this run of the app started;
    ///   - now: when the call was found.
    public func isStill(source: String, launched: Date, now: Date) -> Bool {
        source == self.source
            && now.timeIntervalSince(launched) <= Self.atLaunch
            && launched.timeIntervalSince(seen) <= Self.reach
    }

    // MARK: - In the settings

    // Two plain values, so that `defaults read` shows what is remembered.
    static let sourceKey = "stoppedCallSource"
    static let seenKey = "stoppedCallSeen"

    /// What the settings remember, if anything.
    public init?(in defaults: UserDefaults) {
        guard let source = defaults.string(forKey: Self.sourceKey), !source.isEmpty,
              let seen = defaults.object(forKey: Self.seenKey) as? Date else { return nil }
        self.init(source: source, seen: seen)
    }

    public func remember(in defaults: UserDefaults) {
        defaults.set(source, forKey: Self.sourceKey)
        defaults.set(seen, forKey: Self.seenKey)
    }

    public static func forget(in defaults: UserDefaults) {
        defaults.removeObject(forKey: sourceKey)
        defaults.removeObject(forKey: seenKey)
    }
}
