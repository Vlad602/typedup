import Darwin
import Foundation

/// How much memory this process holds, as macOS counts it for memory pressure, and how much the
/// Mac has — for one log line per transcript, and for one decision: whether names of other people
/// are on without being asked (`roomForNames`).
///
/// What was measured, and on which Mac, is in `PRD/01-decisions.md` (2026-11-11, memory).
public enum MemoryUse {
    public static func megabytes(_ bytes: UInt64) -> Int { Int(bytes / 1_048_576) }

    /// What Activity Monitor shows as "Memory" for this process, in bytes: graphics and
    /// neural-engine memory included, files that are only mapped (a model's weights) not.
    public static func footprint() -> UInt64? {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        return result == 0 ? info.ri_phys_footprint : nil
    }

    /// Looks at the footprint five times a second and remembers the most it has been — for one
    /// line in the log after a transcript, so that a Mac we cannot look at tells what the work
    /// cost it. A peak shorter than a fifth of a second can slip between two looks.
    public final class Watch: @unchecked Sendable {
        private let timer: DispatchSourceTimer
        private let lock = NSLock()
        private var highest: UInt64 = 0

        public init() {
            timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "app.typedup.memory", qos: .utility))
            timer.schedule(deadline: .now(), repeating: .milliseconds(200), leeway: .milliseconds(50))
            timer.setEventHandler { [weak self] in self?.look() }
            timer.resume()
        }

        private func look() {
            guard let now = MemoryUse.footprint() else { return }
            lock.lock()
            highest = max(highest, now)
            lock.unlock()
        }

        /// Stops looking. The most the footprint has been since `init`, in MB.
        public func stop() -> Int {
            look()
            timer.cancel()
            lock.lock()
            defer { lock.unlock() }
            return MemoryUse.megabytes(highest)
        }
    }

    // MARK: - The Mac

    /// `defaults write app.typedup.mac pretendMemoryGB 8` makes the app see itself on a Mac with
    /// that much memory — to look at what a small Mac gets without having one. It changes what is
    /// on by default and what the windows say, nothing else.
    static let pretendKey = "pretendMemoryGB"

    private static var pretended: UInt64? {
        guard let gigabytes = UserDefaults.standard.object(forKey: pretendKey) as? Double, gigabytes > 0 else { return nil }
        return UInt64(gigabytes * 1_073_741_824)
    }

    /// The Mac's memory in bytes (or the pretended one).
    public static var ofThisMac: UInt64 { pretended ?? ProcessInfo.processInfo.physicalMemory }

    /// The same in whole GB, for a window's text.
    public static var gigabytesOfThisMac: Int { Int((Double(ofThisMac) / 1_073_741_824).rounded()) }

    /// For the log: "32 GB", or "8 GB (pretended, really 32 GB)".
    public static var macDescription: String {
        let real = Int((Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824).rounded())
        return pretended == nil ? "\(real) GB" : "\(gigabytesOfThisMac) GB (pretended, really \(real) GB)"
    }

    /// Whether a Mac with this much memory gets names of other people in transcripts without
    /// being asked. The names model takes over 3 GB while it works (its 2.5 GB file included):
    /// of 8 GB that is more than a third, on top of whatever else is open; of 16 GB, a fifth.
    /// The line is drawn between the two, at 12 GB — nothing was measured in between.
    public static func roomForNames(memory: UInt64 = ofThisMac) -> Bool {
        memory >= 12 * 1_073_741_824
    }
}
