import SwiftUI
import AppKit
import RecorderLogic

@main
enum Launch {
    static func main() {
        // `--mcp` and `--meetings`: the recordings for Claude, Cursor and a terminal (`Meetings`).
        // Known by the first argument only, so before every mode that looks at all of them: words to
        // search for (`--meetings search --transcribe-worker`) start nothing else.
        Meetings.runIfAsked()
        // A copy of the app started only to ask macOS one question and leave with the answer
        // (`Permissions.screenRecordingSwitchedOn`) — before anything of AppKit or the app is up.
        if CommandLine.arguments.contains(Permissions.checkArgument) {
            exit(Permissions.screenRecordingAuthorized ? 0 : 1)
        }
        // The old version's program, started by its updater to see the new version in (or back out).
        // Before anything else that reads the arguments: its own are the helper's business.
        UpdateHelper.runIfAsked()
        // A transcription process, started by the app for one recording (`TranscriptionWorker`).
        TranscriptionWorker.runIfAsked()
        // Dev: what the program does with each answer to macOS's question about system audio.
        SystemAudioTrial.runIfAsked()
        // `--version`: say which build this is, and leave. The release command asks every bundle it
        // makes — one that cannot even start must not go out (Scripts/release.sh) — and the updater
        // asks the one it has fetched before putting it in place (`UpdateBundle.probe`).
        if CommandLine.arguments.contains("--version") {
            print("\(AppInfo.name) \(AppInfo.version) (\(AppInfo.build))")
            exit(0)
        }
        // `--store`: is this copy sold, and as which product — the release command says it aloud,
        // so that a release without a store is not taken for one with a trial.
        if CommandLine.arguments.contains("--store") {
            print(MainActor.assumeIsolated { Licensing.storeLine })
            exit(0)
        }
        // A test release made to fail at launch (Scripts/release.sh --test --fail-at-launch exit|hang),
        // to try the way back. The mark sits in Info.plist, which the signature seals: a real
        // release has none.
        if let how = Bundle.main.object(forInfoDictionaryKey: "DevFailAtLaunch") as? String {
            if how == "hang" { while true { sleep(1000) } }
            exit(70)
        }
        RecorderApp.main()
    }
}

struct RecorderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var appState: AppState

    init() {
        // First of all, before anything reads the settings or the data folder: on a Mac that ran
        // the app under its old name, bring its recordings, settings and models over.
        Rename.bringOverOnce()
        _appState = State(initialValue: AppState.shared)
    }

    var body: some Scene {
        Window(AppInfo.name, id: "main") {
            ContentView()
                .environment(appState)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultSize(width: 396, height: 620)
        .commands {
            // Help is where people look when something is wrong; the stock "<app> Help" item
            // had nothing behind it.
            CommandGroup(replacing: .help) {
                Button(tr("Save Diagnostics…")) { appState.saveDiagnostics() }
            }
        }

        Settings {
            SettingsView()
                .environment(appState)
        }

        MenuBarExtra {
            MenuBarContent()
                .environment(appState)
        } label: {
            if appState.isRecording {
                Image(nsImage: appState.isPaused ? MenuBarIcons.paused : MenuBarIcons.recording)
            } else {
                // Crossed out once the free trial is over: calls are not being recorded.
                Image(systemName: appState.license.standing.allowsRecording ? "waveform" : "waveform.slash")
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var terminationSignalSource: DispatchSourceSignal?

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        // Тултипы всплывают через 0.1 c (по умолчанию macOS ждёт заметно дольше).
        // Значение в миллисекундах; registration-домен не пишется в постоянные prefs.
        UserDefaults.standard.register(defaults: ["NSInitialToolTipDelay": 100])
        noteLoginLaunch()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        noteLoginLaunch()
        // Started by macOS at login: stay in the menu bar, don't come to the front.
        let (atLogin, inBackground) = MainActor.assumeIsolated { (LoginItem.launchedAtLogin, LoginItem.launchedInBackground) }
        if atLogin {
            Log.app.notice("started by macOS at login")
        } else if inBackground {
            Log.app.notice("started in the background, without a window (after an update)")
        } else if !SelfTest.isRunning || SelfTest.recordingSeconds != nil || SelfTest.relaunch {
            // (A dev run that writes its files or its log lines and quits has no reason to take the front.)
            NSApp.activate(ignoringOtherApps: true)
        }
        installTerminationSignalHandler()
        DiagnosticsLog.start()
        if let seconds = SelfTest.recordingSeconds { SelfTest.runRecording(seconds: seconds) }
        if SelfTest.loginItem { SelfTest.runLoginItem() }
        MainActor.assumeIsolated {
            if let test = SelfTest.diagnostics {
                SelfTest.runDiagnostics(to: test.destination, crashReports: test.crashReports)
            }
            if let folder = SelfTest.snapshots { SelfTest.runSnapshots(to: folder) }
            if SelfTest.relaunch { SelfTest.runRelaunch() }
            if let key = SelfTest.activate { SelfTest.runActivate(key) }
            if SelfTest.licenseGate { SelfTest.runLicenseGate() }
            if let test = SelfTest.transcribe { SelfTest.runTranscribe(out: test.out, files: test.files) }
            if let folder = SelfTest.siteShots { SelfTest.runSiteShots(to: folder) }
            // A dev run does its one thing and quits: it neither looks for updates nor installs any.
            if !SelfTest.isRunning { AppState.shared.updater.start() }
        }
    }

    /// The launch event that says "as a login item" is current while the launch is handled — asked
    /// in both launch callbacks, whichever sees it. With the welcome sheet waiting, the window stays.
    private func noteLoginLaunch() {
        MainActor.assumeIsolated {
            LoginItem.noteLaunch(needsWindow: AppState.shared.setupVisible)
            LoginItem.noteBackgroundLaunch(needsWindow: AppState.shared.setupVisible)
        }
    }

    // Closing the window does NOT quit the app — it keeps running in the menu bar.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    // Asked to quit (Cmd-Q, menu, AppleScript, logout/shutdown) — finalize an
    // in-progress recording first, then allow termination.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated { AppState.shared.saveBeforeTerminating() }
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            AppState.shared.saveBeforeTerminating()
            AppState.shared.updater.confirmBeforeQuitting()
        }
        DiagnosticsLog.flushAndWait()
    }

    /// Catch SIGTERM (`kill`, some shutdown paths) on the main queue — finalize
    /// the recording, then exit. SIGKILL (`kill -9`, Force Quit) cannot be caught.
    private func installTerminationSignalHandler() {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler {
            MainActor.assumeIsolated {
                AppState.shared.saveBeforeTerminating()
                // (An app that handles the signal has started: a hung one never gets here.)
                AppState.shared.updater.confirmBeforeQuitting()
            }
            DiagnosticsLog.flushAndWait()
            exit(0)
        }
        source.resume()
        terminationSignalSource = source
    }
}
