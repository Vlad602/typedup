import AppKit
import RecorderLogic

/// The second half of an install (`Updater.install`), run by the OLD version's own program —
/// started with `--finish-update` from the place the old version was moved to, before anything of
/// AppKit or the app is up (`Launch.main`).
///
/// It waits for the old app to quit, opens the new one, and waits for it to say "I started"
/// (`Updater.confirm` leaves a mark). If the mark does not come — the new version quit, crashed
/// or hung at launch — it puts the old version back in one step, writes down that this build
/// failed here, and opens the old version again. The old program is used for this precisely
/// because it is the one known to work on this Mac.
enum UpdateHelper {
    static let argument = "--finish-update"

    /// The mark the new version leaves once it has started.
    static func confirmation(of build: Int) -> URL {
        AppPaths.updates.appendingPathComponent("confirmed-\(build)")
    }

    /// Does the helper's work and exits, if this process was started as the helper.
    static func runIfAsked() {
        let args = CommandLine.arguments
        guard args.contains(argument) else { return }
        func value(_ name: String) -> String? {
            guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        guard let pid = value("--pid").flatMap({ Int32($0) }), let app = value("--app"), let backup = value("--backup"),
              let build = value("--to-build").flatMap({ Int($0) }), let version = value("--to-version") else {
            // (Not "--version": that one makes the program name its own version and leave —
            // 2026-11-11, the first live install stopped right there, with nobody to open the new version.)
            Log.update.error("the update helper was started without what it needs")
            DiagnosticsLog.flushAndWait()
            exit(64)
        }
        let inBackground = args.contains(LoginItem.backgroundArgument)
        let timeout = value("--timeout").flatMap { Double($0) } ?? 90
        finish(oldApp: pid, app: URL(fileURLWithPath: app, isDirectory: true),
               backup: URL(fileURLWithPath: backup, isDirectory: true),
               version: version, build: build, inBackground: inBackground, timeout: timeout)
    }

    private static func finish(oldApp: Int32, app: URL, backup: URL, version: String, build: Int,
                               inBackground: Bool, timeout: TimeInterval) -> Never {
        let mark = confirmation(of: build)
        try? FileManager.default.removeItem(at: mark)

        // The old app is quitting (it saves what it has to and copies its log). Half a minute is
        // far more than that takes; an app still there after it is stuck, and is made to go.
        if !wait(30, until: { !alive(oldApp) }) {
            Log.update.error("the app did not quit in 30 s — made to")
            kill(oldApp, SIGKILL)
            _ = wait(5, until: { !alive(oldApp) })
        }

        let opened = open(app, inBackground: inBackground)
        // "It started" is the mark. Without it: no copy of the app running for ten seconds in a
        // row means it came up and went down (or never came up); otherwise the time simply runs out.
        var lastSeenRunning = Date()
        var outcome: String? = opened ? nil : "macOS would not open it"
        let deadline = Date().addingTimeInterval(timeout)
        while outcome == nil {
            if FileManager.default.fileExists(atPath: mark.path) { break }
            if !runningCopies().isEmpty { lastSeenRunning = Date() }
            if Date().timeIntervalSince(lastSeenRunning) >= 10 {
                outcome = "it quit or crashed while starting"
            } else if Date() >= deadline {
                outcome = "it did not finish starting in \(Int(timeout)) s"
            } else {
                usleep(250_000)
            }
        }
        guard let why = outcome else {
            Log.update.notice("\(version, privacy: .public) (\(build)) started: the update is done")
            DiagnosticsLog.flushAndWait()
            exit(0)
        }

        // Back to the version that worked.
        Log.update.error("\(version, privacy: .public) (\(build)) did not start (\(why, privacy: .public)): putting the previous version back")
        // Asked to quit first — a copy that is only slow gets to save what it holds — then made to.
        for copy in runningCopies() { kill(copy, SIGTERM) }
        if !wait(5, until: { runningCopies().isEmpty }) {
            for copy in runningCopies() { kill(copy, SIGKILL) }
            _ = wait(10, until: { runningCopies().isEmpty })
        }
        var book = UpdateBook.load(from: AppPaths.updates)
        var restored = false
        do {
            try BundleSwap.exchange(backup, app)
            // `backup` now holds the version that failed.
            try? FileManager.default.removeItem(at: backup)
            book.rolledBack = UpdateBook.RolledBack(version: version, build: build, when: Date(), why: why)
            restored = true
            Log.update.notice("the previous version is back in place")
        } catch {
            // The new version stays where the app lives; the old one stays where it is. Nothing
            // more can be done from here — the log says so.
            Log.update.error("the previous version could NOT be put back: \(String(describing: error), privacy: .public)")
        }
        book.pending = nil
        book.staged = nil
        // A version that came up and went down is not tried again on this Mac. One that macOS
        // never opened has not shown anything about itself: an ordinary failure, tried again later.
        book.noteFailure(of: build, final: opened)
        try? book.save(to: AppPaths.updates)
        DiagnosticsLog.flushAndWait()
        if restored { open(app, inBackground: inBackground) }
        exit(1)
    }

    /// Through Launch Services, as a person opens it — so that macOS sees the app, not a program
    /// started by another program. In the background: no window, nothing comes to the front.
    ///
    /// Launch Services goes on listing an app for a moment after its process is gone, and `open`,
    /// finding it "running", hands the request to that dead copy and fails. 2026-11-11: the old
    /// version had quit a tenth of a second before, `open` said 1, nothing was opened, and ten
    /// seconds later the helper put the old version back — a good update undone. So: wait until
    /// no dead copy is listed, and if `open` still fails, try again. Returns whether it opened.
    @discardableResult
    private static func open(_ app: URL, inBackground: Bool) -> Bool {
        for attempt in 1...openAttempts {
            let asked = Date()
            let forgotten = wait(5, until: { listedButGone().isEmpty })
            let waited = Date().timeIntervalSince(asked)
            if !forgotten {
                Log.update.error("Launch Services still lists a copy that is gone, after 5 s — opening anyway")
            } else if waited >= 0.1 {
                Log.update.notice("waited \(Int(waited * 1000)) ms for Launch Services to see that the previous copy is gone")
            }
            let open = Process()
            open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            open.arguments = inBackground ? ["-g", "-j", app.path, "--args", LoginItem.backgroundArgument] : [app.path]
            open.standardOutput = FileHandle.nullDevice
            open.standardError = FileHandle.nullDevice
            do {
                try open.run()
                open.waitUntilExit()
                if open.terminationStatus == 0 { return true }
                Log.update.error("open: exit \(open.terminationStatus) (try \(attempt) of \(openAttempts))")
            } catch {
                Log.update.error("open not started: \(error.logCode, privacy: .public) (try \(attempt) of \(openAttempts))")
            }
            usleep(500_000)
        }
        return false
    }

    private static let openAttempts = 6

    /// Copies of the app that Launch Services lists although their processes are gone.
    private static func listedButGone() -> [Int32] {
        NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? AppPaths.bundleID)
            .map(\.processIdentifier)
            .filter { !alive($0) }
    }

    /// The copies of the app that are running, by process id — asked of Launch Services each
    /// time, and of the kernel whether they are alive (there is no run loop here to keep a list fresh).
    private static func runningCopies() -> [Int32] {
        let me = getpid()
        return NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? AppPaths.bundleID)
            .map(\.processIdentifier)
            .filter { $0 != me && alive($0) }
    }

    private static func alive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 }

    private static func wait(_ seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !done() {
            if Date() >= deadline { return false }
            usleep(200_000)
        }
        return true
    }
}
