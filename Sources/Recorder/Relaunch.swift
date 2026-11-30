import AppKit

/// Quits the app and opens it again. Needed for one thing: macOS gives a running app its
/// screen-recording right only at its next launch, and its own "Quit & Reopen" prompt cannot be
/// counted on (2026-11-11: the permission was switched on in System Settings and the app was left
/// running, sure it had none).
enum Relaunch {
    @MainActor static func now(reason: String) {
        // A shell that outlives this process: waits until it is gone, then opens the bundle. The
        // path goes in as an argument ($0), so its spaces and quotes need no escaping.
        // `open` is tried until it works (ten times, half a second apart): Launch Services goes on
        // listing the app for a moment after its process is gone, and an `open` that comes in
        // that moment fails — the app would quit and not come back (see `UpdateHelper.open`).
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c",
                          "while /bin/kill -0 \(getpid()) 2>/dev/null; do /bin/sleep 0.2; done; "
                              + "for i in 1 2 3 4 5 6 7 8 9 10; do /usr/bin/open \"$0\" && break; /bin/sleep 0.5; done",
                          Bundle.main.bundleURL.path]
        do {
            try task.run()
        } catch {
            Log.app.error("restart not started: \(error.logCode, privacy: .public) \(String(describing: error), privacy: .public)")
            return
        }
        Log.app.notice("restarting: \(reason, privacy: .public)")
        NSApp.terminate(nil)
    }
}
