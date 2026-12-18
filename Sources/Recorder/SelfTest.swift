import Foundation
import AppKit
import SwiftUI
import RecorderLogic
import RecorderTranscription

/// Dev hooks. `--self-test-login-item`, `--self-test-diagnostics`, `--self-test-snapshots`,
/// `--self-test-relaunch` — see `runLoginItem`, `runDiagnostics`, `runSnapshots`, `runRelaunch`. The
/// main one exercises the real
/// capture path without a call:
///
///     open -n "Typed Up.app" --args --self-test-recording 8
///
/// records that many seconds through `CallRecorder` → `RecordingWriter` into a temp file,
/// optionally with a quiet-call hold (`--self-test-hold A:B` — hold at A s, release at B s;
/// `--self-test-hold A:` — hold at A s until the stop, which drops it),
/// logs the result (`log show --predicate 'subsystem == "app.typedup.mac"'`) and quits.
/// No manifest entry, no transcription: it checks the audio pipeline itself, which
/// otherwise only a real meeting could. Quit the normal instance first — two instances
/// would both watch for meetings. A dev run sees a call but records none by itself
/// (`AppState.handleCallChange`); it still shares the real folders and the real list, so not
/// during a call: quitting the normal instance makes it forget that a recording was stopped by
/// hand, and it records the call again when it comes back.
enum SelfTest {
    /// This launch is one of the dev runs below: it does its one thing and quits.
    static var isRunning: Bool { CommandLine.arguments.contains { $0.hasPrefix("--self-test-") } }

    /// Seconds to record, when the launch argument is present.
    static var recordingSeconds: Double? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--self-test-recording"), i + 1 < args.count,
              let seconds = Double(args[i + 1]), seconds > 0 else { return nil }
        return min(seconds, 120)
    }

    /// `--self-test-hold A:B` / `A:` → (hold at, release at or nil = drop at stop).
    static var hold: (at: Double, release: Double?)? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--self-test-hold"), i + 1 < args.count else { return nil }
        let parts = args[i + 1].split(separator: ":", omittingEmptySubsequences: false)
        guard let at = parts.first.flatMap({ Double($0) }) else { return nil }
        return (at, parts.count > 1 ? Double(parts[1]) : nil)
    }

    /// `--self-test-login-item`: switch "Open at login" on and off again through the real system
    /// service, log each state, put back what was there, quit. (What a launch at login looks like
    /// — no window — only a real login shows.)
    static var loginItem: Bool { CommandLine.arguments.contains("--self-test-login-item") }

    static func runLoginItem() {
        let before = LoginItem.state
        Log.app.notice("self-test: open at login was \(String(describing: before), privacy: .public)")
        do {
            try LoginItem.set(true)
            Log.app.notice("self-test: switched on → \(String(describing: LoginItem.state), privacy: .public)")
            try LoginItem.set(false)
            Log.app.notice("self-test: switched off → \(String(describing: LoginItem.state), privacy: .public)")
            if before == .on { try LoginItem.set(true) }
            Log.app.notice("self-test: left \(String(describing: LoginItem.state), privacy: .public)")
        } catch {
            Log.app.error("self-test: open at login failed: \(error.logCode, privacy: .public) \(String(describing: error), privacy: .public)")
        }
        DiagnosticsLog.flushAndWait()
        exit(0)
    }

    /// `--self-test-diagnostics FILE.zip [FOLDER]`: write the diagnostics file there — what
    /// "Save Diagnostics…" writes, without the save panel — and quit. FOLDER stands in for
    /// `~/Library/Logs/DiagnosticReports`, to try the choice of crash reports on made-up ones.
    static var diagnostics: (destination: URL, crashReports: URL?)? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--self-test-diagnostics"), i + 1 < args.count else { return nil }
        let folder = i + 2 < args.count && !args[i + 2].hasPrefix("--") ? args[i + 2] : nil
        return (URL(fileURLWithPath: args[i + 1]), folder.map { URL(fileURLWithPath: $0, isDirectory: true) })
    }

    @MainActor static func runDiagnostics(to destination: URL, crashReports: URL?) {
        // A few seconds in, so the summary shows the models as they settle, not "checking".
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
            let summary = Diagnostics.summary(AppState.shared)
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try Diagnostics.write(to: destination, summary: summary,
                                          crashReportsIn: crashReports ?? Diagnostics.crashReportsFolder)
                } catch {
                    Log.app.error("self-test: diagnostics failed: \(error.logCode, privacy: .public) \(String(describing: error), privacy: .public)")
                }
                DiagnosticsLog.flushAndWait()
                exit(0)
            }
        }
    }

    /// `--self-test-snapshots FOLDER`: draw the windows nobody can look at from a terminal — Settings
    /// (top and bottom, and its line about updates in three more states), Acknowledgements, the
    /// welcome sheet, the screen picker asking for the screen-recording permission — into PNG files
    /// there, in the light and the dark look, and quit. Each view sits in a window of its own far off the screen, so
    /// nothing shows up on it. Materials (the blur behind the welcome sheet's rows) come out flat.
    static var snapshots: URL? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--self-test-snapshots"), i + 1 < args.count else { return nil }
        return URL(fileURLWithPath: args[i + 1], isDirectory: true)
    }

    @MainActor static func runSnapshots(to folder: URL) {
        let views: [(name: String, view: AnyView)] = [
            ("settings", AnyView(SettingsView())),
            // Settings → Transcripts below the fold, both switches as a tester would set them.
            ("transcript-options", AnyView(Form {
                Section("Transcripts") {
                    TranscriptOptionsRows(autoTranscribe: .constant(false), deleteAfterDays: .constant(7), dueNow: 3)
                }
            }.formStyle(.grouped).frame(width: 520))),
            ("acknowledgements", AnyView(LicensesView())),
            ("welcome", AnyView(SetupView())),
            // The status card of the main window, at the width it has there, and the key-entry sheet.
            ("status", AnyView(StatusCard().frame(width: 348).padding(12))),
            ("license", AnyView(LicenseView(close: {}))),
        ]
        let looks = [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)]
        /// A view in a window of its own, far off the screen.
        func show(_ view: AnyView, _ appearance: NSAppearance.Name) -> (host: NSView, window: NSWindow) {
            // A sheet has the window behind it; here the backdrop has to be given.
            let host = NSHostingView(rootView: view
                .background(Color(nsColor: .windowBackgroundColor))
                .environment(AppState.shared))
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: appearance)
            window.contentView = host
            window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
            window.orderFrontRegardless()
            return (host, window)
        }
        var shots: [(name: String, host: NSView, window: NSWindow)] = []
        for (name, view) in views {
            for (look, appearance) in looks {
                let (host, window) = show(view, appearance)
                shots.append(("\(name)-\(look)", host, window))
            }
        }
        func write(_ host: NSView, _ name: String) {
            host.layoutSubtreeIfNeeded()
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try? bitmap.representation(using: .png, properties: [:])?
                .write(to: folder.appendingPathComponent(name + ".png"))
        }
        // Lists and forms fill in over the next turns of the run loop; the models settle in seconds.
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for (name, host, _) in shots { write(host, name) }
            // Settings is taller than its window: once more, scrolled to the end.
            let settings = shots.filter { $0.name.hasPrefix("settings") }
            for (_, host, _) in settings { scrollToEnd(in: host) }
            // The welcome sheet in two states of system audio this Mac is not in: switched off in
            // System Settings; macOS's question on the screen.
            let welcome = shots.filter { $0.name.hasPrefix("welcome") }
            AppState.shared.holdPermissionsForSnapshot(systemAudio: .denied)
            // Settings' line about updates in the states a build made from source is never in:
            // hold the state, let the form lay itself out, scroll to the end again, draw.
            @MainActor func updateShot(_ status: Updater.Status, _ suffix: String, then next: @escaping @MainActor () -> Void) {
                AppState.shared.updater.holdForSnapshot(status, lastChecked: Date(timeIntervalSince1970: 1_794_400_000))
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    for (_, host, _) in settings { scrollToEnd(in: host) }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                        for (name, host, _) in settings { write(host, name + suffix) }
                        next()
                    }
                }
            }
            // The trial and the license, in the states a build made from source is never in: Settings
            // (its License section), the status card, the key-entry sheet, the welcome sheet's first lines.
            let licensed = shots.filter { ["status", "license", "welcome"].contains(String($0.name.split(separator: "-")[0])) }
            @MainActor func licenseShot(_ standing: Standing, _ suffix: String, problem: Licensing.Problem? = nil,
                                        then next: @escaping @MainActor () -> Void) {
                // (The permissions as granted again: the status card should show the trial's line alone.
                // The microphone too — a run started from a terminal reads it as never asked.)
                AppState.shared.holdPermissionsForSnapshot(microphone: .allowed, systemAudio: .allowed)
                AppState.shared.license.holdForSnapshot(
                    standing, key: standing == .licensed ? "38B1460A-1F5A4A23-A6B2E1C2-7F3D9E10" : nil, problem: problem)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    for (_, host, _) in settings { scrollToEnd(in: host) }
                    // These views change their height with the state: give them the room they ask for.
                    for (_, host, window) in licensed {
                        window.setContentSize(host.fittingSize)
                        host.frame = NSRect(origin: .zero, size: host.fittingSize)
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                        for (name, host, _) in settings { write(host, name + "-end" + suffix) }
                        for (name, host, _) in licensed { write(host, name + suffix) }
                        next()
                    }
                }
            }
            // The screen picker without the screen-recording permission — the one state of it that
            // shows nothing of the screen, and the only one drawn here (with the permission it lists
            // the windows that are open on this Mac): not asked yet; sent to System Settings;
            // switched on there. Made only now, with the permission held as missing, so that it
            // never asks macOS for the screens.
            @MainActor func screenPermissionShots(then done: @escaping @MainActor () -> Void) {
                AppState.shared.holdPermissionsForSnapshot(systemAudio: .allowed, screen: (asked: false, needsRestart: false))
                let pickers = looks.map { look, appearance in
                    (name: "screen-permission-\(look)",
                     shown: show(AnyView(ScreenPickerView(onSelect: { _ in }, onCancel: {})), appearance))
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    for picker in pickers { write(picker.shown.host, picker.name) }
                    AppState.shared.holdPermissionsForSnapshot(systemAudio: .allowed, screen: (asked: true, needsRestart: false))
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                        for picker in pickers { write(picker.shown.host, picker.name + "-asked") }
                        AppState.shared.holdPermissionsForSnapshot(systemAudio: .allowed, screen: (asked: true, needsRestart: true))
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                            for picker in pickers { write(picker.shown.host, picker.name + "-restart") }
                            for picker in pickers { picker.shown.window.close() }
                            done()
                        }
                    }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                for (name, host, _) in settings { write(host, name + "-end") }
                for (name, host, _) in welcome { write(host, name + "-audio-denied") }
                AppState.shared.holdPermissionsForSnapshot(systemAudio: .notAsked, checking: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    for (name, host, _) in welcome { write(host, name + "-audio-asking") }
                    updateShot(.ready(version: "1.0.1", notes: "Calls through speakers no longer echo."), "-end-update-ready") {
                        updateShot(.failed(.rolledBack(version: "1.0.1")), "-end-update-undone") {
                            updateShot(.idle, "-end-update-idle") {
                                licenseShot(.trial(daysLeft: 9), "-license-trial") {
                                    licenseShot(.trialEnded, "-license-ended", problem: .unknownKey) {
                                        licenseShot(.licensed, "-license-licensed") {
                                            // Settings once more, at the Transcripts section (neither at the top nor at the end).
                                            for (_, host, _) in settings { scroll(to: 0.42, in: host) }
                                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                                                for (name, host, _) in settings { write(host, name + "-middle") }
                                                // The speech model's row in each state it has in Settings.
                                                @MainActor func modelShot(_ phase: ModelSetup.Phase, _ suffix: String,
                                                                          then next: @escaping @MainActor () -> Void) {
                                                    AppState.shared.holdModelsForSnapshot(speech: phase, names: .waiting)
                                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                                                        for (name, host, _) in settings { write(host, name + "-middle-model-" + suffix) }
                                                        next()
                                                    }
                                                }
                                                modelShot(.downloading(0.37), "downloading") {
                                                    modelShot(.downloading(nil), "downloading-unknown") {
                                                        modelShot(.preparing, "preparing") {
                                                            modelShot(.failed("snapshot"), "failed") {
                                                                modelShot(.ready, "ready") {
                                                                    screenPermissionShots {
                                                                        for (_, _, window) in shots { window.close() }
                                                                        Log.app.notice("self-test: snapshots written")
                                                                        DiagnosticsLog.flushAndWait()
                                                                        exit(0)
                                                                    }
                                                                }
                                                            }
                                                        }
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    @MainActor private static func scrollToEnd(in view: NSView) { scroll(to: 1, in: view) }

    /// Scrolls every scroll view inside `view` to that share of the way down (0 — the top, 1 — the end).
    @MainActor private static func scroll(to share: CGFloat, in view: NSView) {
        for subview in view.subviews {
            if let scroll = subview as? NSScrollView, let document = scroll.documentView {
                let visible = scroll.contentView.bounds.height
                let hidden = document.frame.height - visible
                if hidden > 1 {
                    let down = hidden * share
                    scroll.contentView.scroll(to: NSPoint(x: 0, y: document.isFlipped ? down : hidden - down))
                    scroll.reflectScrolledClipView(scroll.contentView)
                }
            }
            Self.scroll(to: share, in: subview)
        }
    }

    /// `--self-test-activate KEY`: enter that license key the way the sheet's "Activate" does —
    /// it is checked with the store (or with the stand-in named by the `licenseVerifyOverride`
    /// knob) — log what came of it, and quit. In a copy that is not sold nothing is asked.
    static var activate: String? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--self-test-activate"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    @MainActor static func runActivate(_ key: String) {
        let license = AppState.shared.license
        Log.license.notice("self-test: before the key — \(String(describing: license.standing), privacy: .public)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            license.activate(key)
            func wait() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    guard !license.activating else { return wait() }
                    Log.license.notice("self-test: after the key — \(String(describing: license.standing), privacy: .public), problem: \(license.problem.map { String(describing: $0) } ?? "none", privacy: .public)")
                    DiagnosticsLog.flushAndWait()
                    exit(0)
                }
            }
            wait()
        }
    }

    /// `--self-test-license-gate`: once the free trial is over, a call picked up by itself must
    /// not be recorded. Tries to start a recording the way a detected call does and logs whether
    /// it was refused. With a standing that allows recording it starts nothing (a real recording
    /// would land in the list) and says so.
    static var licenseGate: Bool { CommandLine.arguments.contains("--self-test-license-gate") }

    @MainActor static func runLicenseGate() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            let app = AppState.shared
            if app.license.standing.allowsRecording {
                Log.license.notice("self-test: \(String(describing: app.license.standing), privacy: .public) allows recording — nothing tried")
            } else {
                app.startRecording(byUser: false)
                Log.license.notice("self-test: a recording was \(app.isRecording ? "STARTED — the trial's end did not stop it" : "refused: the free trial has ended", privacy: .public); status line: \(app.statusText, privacy: .public)")
                if app.isRecording { app.stopRecording(userInitiated: true) }
            }
            DiagnosticsLog.flushAndWait()
            exit(0)
        }
    }

    /// `--self-test-relaunch`: three seconds in, restart the way the welcome sheet's "Restart" does
    /// (`Relaunch`). The copy that comes up is an ordinary one, without this argument.
    /// `--self-test-transcribe FOLDER FILE.m4a [FILE.m4a …]`: puts the recordings through the
    /// app's real queue (`TranscriptionQueue`) — names on or off as the app has them — and quits.
    /// The transcripts go into FOLDER, never beside the recordings. Each next file is handed over
    /// just after the one before is done: that is when the queue lets the models go, and a
    /// recording that arrives then must still be transcribed. Logs every status and, at the end,
    /// what the app holds in memory once the queue has been empty for ten seconds.
    /// `--stop-after SECONDS`: the first recording is stopped then, as "Stop transcribing" does.
    static var transcribe: (out: URL, files: [URL])? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--self-test-transcribe"), i + 2 < args.count else { return nil }
        let files = args[(i + 2)...].prefix { !$0.hasPrefix("--") }.map { URL(fileURLWithPath: $0) }
        return files.isEmpty ? nil : (URL(fileURLWithPath: args[i + 1], isDirectory: true), files)
    }

    @MainActor static func runTranscribe(out: URL, files: [URL]) {
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        // "<n>-<name>.txt": the same recording given twice stays two transcripts.
        let jobs: [(id: UUID, audio: URL, transcript: URL)] = files.enumerated().map { n, file in
            (UUID(), file, out.appendingPathComponent("\(n + 1)-\(file.deletingPathExtension().lastPathComponent).txt"))
        }
        let table = Dictionary(uniqueKeysWithValues: jobs.map { ($0.id, (audio: $0.audio, transcript: $0.transcript)) })
        let order = Dictionary(uniqueKeysWithValues: jobs.enumerated().map { ($1.id, $0 + 1) })
        let args = CommandLine.arguments
        let (finished, finish) = AsyncStream<UUID>.makeStream()
        let queue = TranscriptionQueue(
            resolvePaths: { id in table[id] },
            onStatus: { id, status in
                Log.transcribe.notice("self-test: recording \(order[id] ?? 0) — \(String(describing: status), privacy: .public)")
                switch status {
                case .done, .failed, .none: finish.yield(id)   // none: stopped
                case .queued, .running: break
                }
            })
        Log.transcribe.notice("self-test: \(jobs.count) recording(s) through the queue, names of other people \(AppState.findsNamesNow ? "on" : "off", privacy: .public)")
        Task {
            var done = finished.makeAsyncIterator()
            for job in jobs {
                await queue.enqueue(TranscriptionQueue.Job(id: job.id))
                if job.id == jobs.first?.id, let i = args.firstIndex(of: "--stop-after"), i + 1 < args.count, let seconds = Double(args[i + 1]) {
                    Task { try? await Task.sleep(for: .seconds(seconds)); await queue.stop(job.id) }
                }
                _ = await done.next()
                try? await Task.sleep(for: .milliseconds(30))
            }
            try? await Task.sleep(for: .seconds(10))
            let holds = MemoryUse.footprint().map(MemoryUse.megabytes) ?? -1
            Log.transcribe.notice("self-test: the queue has been empty for 10 s, the app holds \(holds) MB")
            DiagnosticsLog.flushAndWait()
            // This run watches for calls like any copy of the app: one that began meanwhile is
            // being recorded here, and quitting would cut it.
            guard !AppState.shared.isRecording else {
                Log.transcribe.notice("self-test: a recording is going on — staying up instead of quitting")
                return
            }
            exit(0)
        }
    }

    // MARK: - Pictures for the site

    /// `--self-test-site-shots FOLDER`: the pictures for the site (`Site/assets/shots/`), and quit.
    /// The main window while a call is being recorded, over a few days of made-up recordings; the
    /// welcome sheet as a new user sees it in the first minute — nothing allowed yet, speech
    /// recognition coming down, a free trial of 14 days. Light and dark, at the screen's scale,
    /// with a window's rounded corners. And the picture a link to the site shows in messengers
    /// and social networks (`social.jpg`, 1200 × 630), made of the light window.
    /// Nothing real is shown, and nothing made up reaches the disk (`AppState.holdForSnapshot`).
    /// Close the main copy of the app first: this one watches for calls too until it holds.
    static var siteShots: URL? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--self-test-site-shots"), i + 1 < args.count else { return nil }
        return URL(fileURLWithPath: args[i + 1], isDirectory: true)
    }

    @MainActor static func runSiteShots(to folder: URL) {
        let app = AppState.shared
        // Once the launch has settled (the models checked), so that nothing overwrites what is held.
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let (recordings, statuses) = madeUpRecordings(now: Date())
            app.holdForSnapshot(recordings: recordings, statuses: statuses, recordingFor: 12 * 60 + 41)
            // The window as on a Mac where everything is allowed, whatever this run sees: started
            // from a terminal it reads the microphone as never asked, and the welcome sheet would
            // open over the window and dim the picture (2026-11-16).
            app.holdPermissionsForSnapshot(microphone: .allowed, systemAudio: .allowed)
            app.setupVisible = false
            // The window at the width it opens at, a little taller than its 620: the list ends on a
            // whole row. Its glass drawn as macOS's plain window colour (`VisualEffectView`).
            VisualEffectView.leftOutOfPictures = true
            let main = siteWindows(AnyView(ContentView().background(Color(nsColor: .windowBackgroundColor))),
                                   size: NSSize(width: 396, height: 700), titled: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                for (look, window) in main {
                    writeWhole(window, to: folder.appendingPathComponent("window-\(look).png"))
                    window.close()
                }
                if let light = NSImage(contentsOf: folder.appendingPathComponent("window-light.png")) {
                    writeCard(SocialCard(window: light), size: NSSize(width: 1200, height: 630),
                              to: folder.appendingPathComponent("social.jpg"))
                }
                app.holdPermissionsForSnapshot(microphone: .notAsked, systemAudio: .notAsked)
                app.holdModelsForSnapshot(speech: .downloading(0.37), names: .waiting)
                app.license.holdForSnapshot(.trial(daysLeft: Store.trialDays))
                // A sheet has the window behind it; here the backdrop has to be given.
                let welcome = siteWindows(AnyView(SetupView().background(Color(nsColor: .windowBackgroundColor))),
                                          size: nil, titled: false)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    for (look, window) in welcome {
                        writeWhole(window, to: folder.appendingPathComponent("welcome-\(look).png"))
                        window.close()
                    }
                    Log.app.notice("self-test: site pictures written")
                    DiagnosticsLog.flushAndWait()
                    exit(0)
                }
            }
        }
    }

    /// A few days of made-up calls: some renamed, some under the name the app gives them, the
    /// latest one still being typed up, one with a screen recording. Dated from `now`, so that the
    /// list reads "Today", "Yesterday" as it would.
    static func madeUpRecordings(now: Date) -> ([Recording], [UUID: TranscriptStatus]) {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        let appName = DateFormatter()   // the name the app gives (RecordingsStore)
        appName.locale = Locale(identifier: "en_US_POSIX")
        appName.dateFormat = "yyyy-MM-dd, HH.mm"
        let calls: [(name: String?, daysAgo: Int, at: (Int, Int), length: TimeInterval, status: TranscriptStatus, video: Bool)] = [
            ("Design review", 0, (11, 30), 46 * 60 + 12, .running, false),
            ("Weekly sync", 0, (10, 0), 32 * 60 + 5, .done, false),
            (nil, 1, (16, 20), 18 * 60 + 40, .done, false),
            ("Pricing call", 1, (13, 5), 27 * 60 + 31, .done, true),
            ("Onboarding plan", 3, (15, 0), 51 * 60 + 10, .done, false),
            (nil, 5, (11, 40), 12 * 60 + 2, .done, false),
        ]
        var recordings: [Recording] = []
        var statuses: [UUID: TranscriptStatus] = [:]
        for call in calls {
            let start = calendar.date(byAdding: DateComponents(day: -call.daysAgo, hour: call.at.0, minute: call.at.1),
                                      to: today) ?? now
            let name = call.name ?? "Meeting " + appName.string(from: start)
            let recording = Recording(name: name, fileName: name + ".m4a", startedAt: start, duration: call.length,
                                      transcribedAt: call.status == .done ? start.addingTimeInterval(call.length + 420) : nil,
                                      videoFileName: call.video ? name + ".mp4" : nil)
            recordings.append(recording)
            statuses[recording.id] = call.status
        }
        return (recordings, statuses)
    }

    /// The same view in a light and a dark window, off the screen. `titled`: a window as the main
    /// one is — transparent title bar with its three buttons over the content.
    @MainActor private static func siteWindows(_ view: AnyView, size: NSSize?, titled: Bool) -> [(look: String, window: NSWindow)] {
        var made: [(look: String, window: NSWindow)] = []
        for (look, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            let host = NSHostingView(rootView: view.environment(AppState.shared))
            let frame = NSRect(origin: .zero, size: size ?? host.fittingSize)
            host.frame = frame
            let style: NSWindow.StyleMask = titled ? [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
                                                   : [.borderless]
            let window = PictureWindow(contentRect: frame, styleMask: style, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: appearance)
            if titled {
                window.titlebarAppearsTransparent = true
                window.titleVisibility = .hidden
                window.isOpaque = false
                window.backgroundColor = .clear
            }
            window.contentView = host
            window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
            window.orderFrontRegardless()
            made.append((look, window))
        }
        return made
    }

    /// Drawn as the window in use is — its title bar buttons in colour — without the app being
    /// brought to the front: a dev run must not take the keyboard from whoever is working.
    private final class PictureWindow: NSWindow {
        override var isKeyWindow: Bool { true }
        override var isMainWindow: Bool { true }
    }

    /// The whole window as it draws itself — the title bar's buttons included, when it has them —
    /// with the rounded corners macOS gives a window (drawn off the screen it has square ones).
    /// (What is behind a window, which its material blurs, is not part of it: here, nothing.)
    @MainActor private static func writeWhole(_ window: NSWindow, to url: URL) {
        guard let content = window.contentView else { return }
        let view = content.superview ?? content
        view.layoutSubtreeIfNeeded()
        guard let drawn = view.bitmapImageRepForCachingDisplay(in: view.bounds),
              let rounded = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: drawn.pixelsWide, pixelsHigh: drawn.pixelsHigh,
                                             bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                             colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return }
        view.cacheDisplay(in: view.bounds, to: drawn)
        rounded.size = drawn.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rounded)
        NSBezierPath(roundedRect: NSRect(origin: .zero, size: drawn.size), xRadius: cornerRadius, yRadius: cornerRadius).addClip()
        drawn.draw(in: NSRect(origin: .zero, size: drawn.size))
        NSGraphicsContext.restoreGraphicsState()
        try? rounded.representation(using: .png, properties: [:])?.write(to: url)
    }

    /// A window's corner on macOS 26, near enough.
    private static let cornerRadius: CGFloat = 14

    /// A view drawn at exactly `size` pixels (one pixel a point), for pictures with a size of their
    /// own. JPEG when the file is named so: a gradient as PNG is five times the size.
    @MainActor private static func writeCard(_ view: some View, size: NSSize, to url: URL) {
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return }
        bitmap.size = size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let jpeg = url.pathExtension.lowercased() == "jpg"
        try? bitmap.representation(using: jpeg ? .jpeg : .png, properties: jpeg ? [.compressionFactor: 0.88] : [:])?.write(to: url)
        window.close()
    }

    /// What a link to the site shows: the icon, the line the site opens with, and the window.
    /// The colours are the site's (`Site/assets/style.css`: --accent, --accent-deep).
    private struct SocialCard: View {
        let window: NSImage

        var body: some View {
            ZStack(alignment: .topLeading) {
                LinearGradient(colors: [Color(red: 0x6a / 255, green: 0x32 / 255, blue: 0xa4 / 255),
                                        Color(red: 0x48 / 255, green: 0x1f / 255, blue: 0x70 / 255)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                VStack(alignment: .leading, spacing: 0) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .frame(width: 112, height: 112)
                    Text("Your calls,\ntyped up.")
                        .font(.system(size: 76, weight: .bold, design: .rounded))
                        .lineSpacing(-4)
                        .foregroundStyle(.white)
                        .padding(.top, 30)
                    Text("Records your calls by itself and writes down who said what. No bot joins the call, and everything stays on your Mac.")
                        .font(.system(size: 27))
                        .lineSpacing(4)
                        .foregroundStyle(.white.opacity(0.84))
                        .frame(width: 590, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 24)
                }
                .padding(.leading, 84)
                .padding(.top, 74)
                // The window rises from the bottom edge, its lower part cut off by it.
                Image(nsImage: window)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 396 * 0.86, height: 700 * 0.86)
                    .shadow(color: .black.opacity(0.35), radius: 30, y: 16)
                    .offset(x: 1200 - 396 * 0.86 - 92, y: 66)
            }
            .frame(width: 1200, height: 630)
            .clipped()
        }
    }

    static var relaunch: Bool { CommandLine.arguments.contains("--self-test-relaunch") }

    @MainActor static func runRelaunch() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { Relaunch.now(reason: "self-test") }
    }

    static func runRecording(seconds: Double) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("typedup-self-test.m4a")
        Log.app.notice("self-test: recording \(seconds)s to \(url.path, privacy: .public)")
        DispatchQueue.global(qos: .userInitiated).async {
            let recorder = CallRecorder(outputURL: url, microphoneDeviceID: nil)
            do {
                try recorder.start()
                if let hold = Self.hold, hold.at < seconds {
                    Thread.sleep(forTimeInterval: hold.at)
                    recorder.hold()
                    Log.app.notice("self-test: hold at \(hold.at)s")
                    if let release = hold.release, release < seconds {
                        Thread.sleep(forTimeInterval: release - hold.at)
                        let held = recorder.releaseHold()
                        Log.app.notice("self-test: released at \(release)s, \(held, format: .fixed(precision: 2))s held")
                        Thread.sleep(forTimeInterval: seconds - release)
                    } else {
                        Thread.sleep(forTimeInterval: seconds - hold.at)
                    }
                } else {
                    Thread.sleep(forTimeInterval: seconds)
                }
                recorder.stop()
                Log.app.notice("self-test: done, dropped \(recorder.discardedSeconds, format: .fixed(precision: 2))s held")
            } catch {
                Log.app.error("self-test: failed: \(error.logCode, privacy: .public) \(String(describing: error), privacy: .public)")
            }
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }
}
