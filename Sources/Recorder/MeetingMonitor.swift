import Foundation
import RecorderLogic

/// Polls whether any enabled meeting source is in a call and reports transitions. The debounce
/// itself — start streaks, the quiet grace, a different app taking over — is `CallDebouncer`
/// (pure, tested by `call-debounce-test`); this class only feeds it a poll every 1.5 s.
@MainActor
final class MeetingMonitor {
    /// `inCall` and, when starting, the source that triggered it — its `name` for
    /// the status line, its `id` for the per-source folder rule (`SourceFolders`).
    var onChange: ((_ inCall: Bool, _ source: MeetingSource?) -> Void)?
    /// The call's own source let go (`true`) or came back in time (`false`). The recording keeps
    /// the audio in memory meanwhile: kept if the call comes back, dropped if it ends.
    var onQuiet: ((_ quiet: Bool) -> Void)?
    private(set) var isInCall = false
    private(set) var activeSource: MeetingSource?

    /// Sources to watch — driven by the two Settings toggles. Reassigning mid-call
    /// takes effect on the next poll (disabling the active group makes the call go quiet,
    /// and it ends after the grace).
    var enabledSources: [MeetingSource] = []

    /// How long a quiet call may stay quiet and still be the same call.
    var stopGrace: TimeInterval { debouncer.stopGrace }

    private var timer: Timer?
    private var debouncer = CallDebouncer()
    private let pollInterval: TimeInterval = 1.5

    func start() {
        poll()
        let timer = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        timer.tolerance = 0.5
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func poll() {
        let active = AudioProcessTap.activeSources(enabledSources)
        let events = debouncer.poll(
            now: ProcessInfo.processInfo.systemUptime,
            active: active.map { CallDebouncer.Source(id: $0.id, isBrowser: $0.kind == .browser) })
        for event in events {
            switch event {
            case .started(let id):
                isInCall = true
                activeSource = active.first { $0.id == id }
                onChange?(true, activeSource)
            case .quiet:
                onQuiet?(true)
            case .resumed:
                onQuiet?(false)
            case .ended:
                isInCall = false
                activeSource = nil
                onChange?(false, nil)
            }
        }
    }
}
