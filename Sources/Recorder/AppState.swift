import Foundation
import Observation
import AppKit
import ScreenCaptureKit
import UniformTypeIdentifiers
import RecorderTranscription
import RecorderLogic
import RecorderAudio
import UniformTypeIdentifiers

/// Whether the current recording is capturing the screen. Once it leaves `.off`
/// (first enable), the video file spans the rest of the recording: `.capturing`
/// writes the live target, `.placeholder` writes the black "No picture" frame.
enum ScreenCaptureState { case off, capturing, placeholder }

/// Single source of truth for the UI and the recording state machine.
@MainActor
@Observable
final class AppState {
    /// Shared instance so the AppDelegate can reach it for save-before-terminate.
    static let shared = AppState()

    // Persisted toggle: detect meetings and auto-record.
    var autoCapture: Bool {
        didSet {
            UserDefaults.standard.set(autoCapture, forKey: Self.autoCaptureKey)
            if autoCapture, isMeetingActive, !isRecording, !userStoppedCurrentCall, !SelfTest.isRunning {
                startRecording(byUser: false)
            }
        }
    }

    // Which source groups the detector watches (see `MeetingSources`). Both default
    // to true; `autoCapture` above is the master switch over them.
    var detectMeetingApps: Bool {
        didSet {
            UserDefaults.standard.set(detectMeetingApps, forKey: Self.detectAppsKey)
            applyEnabledSources()
        }
    }
    var detectBrowserMeetings: Bool {
        didSet {
            UserDefaults.standard.set(detectBrowserMeetings, forKey: Self.detectBrowsersKey)
            applyEnabledSources()
        }
    }

    /// How the owner is shown in transcripts instead of "Speaker N" (their own voice: the room's
    /// main one). Empty = "Me" in the language of their side ("Я" in Russian); other people are
    /// named either way (`SpeakerNames`). Read by `TranscriptionQueue` when a transcript is made.
    var ownerName: String {
        didSet { UserDefaults.standard.set(ownerName, forKey: Self.ownerNameKey) }
    }

    /// Names of other people in transcripts (the names model, `SpeakerNames`). The model takes
    /// over 3 GB of memory while it works, so it is on by itself only where the Mac has room
    /// for that (`MemoryUse.roomForNames`): a Mac with 8 GB gets it if its owner switches it on.
    /// Off, the model is neither downloaded nor loaded; the owner's own voice is still named.
    var findsNames: Bool {
        didSet {
            // Stored only once chosen: until then the answer follows the Mac the app is on.
            UserDefaults.standard.set(findsNames, forKey: Self.findsNamesKey)
            Log.app.notice("names of other people: switched \(self.findsNames ? "on" : "off", privacy: .public)")
            if findsNames, speechModel == .ready || speechModel == .preparing { startNameModelSetup() }
        }
    }

    /// A finished recording goes to the transcription queue by itself (and the launch's backfill
    /// runs). Off: it waits for "Transcribe" in its row, and stays so after the switch is back on
    /// (`Recording.transcribeWhenAsked`). Transcribing keeps the processor busy for a while.
    var autoTranscribe: Bool {
        didSet {
            UserDefaults.standard.set(autoTranscribe, forKey: Self.autoTranscribeKey)
            Log.app.notice("transcribe automatically: \(self.autoTranscribe ? "on" : "off", privacy: .public)")
        }
    }

    /// "Delete old recordings": recordings that started more than this many days ago go to the
    /// Trash (`cleanUpOldRecordings`, at launch and every hour). 0 = off (the default).
    var deleteOldAfterDays: Int {
        didSet {
            UserDefaults.standard.set(deleteOldAfterDays, forKey: Self.deleteOldKey)
            Log.app.notice("delete old recordings: \(self.deleteOldAfterDays == 0 ? "off" : "after \(self.deleteOldAfterDays) days", privacy: .public)")
        }
    }

    // Device UID for local (mic) capture; nil = system default input.
    var selectedMicrophoneUID: String? {
        didSet {
            if let uid = selectedMicrophoneUID {
                UserDefaults.standard.set(uid, forKey: Self.microphoneKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.microphoneKey)
            }
        }
    }

    private(set) var isMeetingActive = false
    /// The call's app let go of the mic/speakers; the recording holds its audio in memory until
    /// the call comes back (kept) or `MeetingMonitor.stopGrace` runs out (dropped).
    private(set) var isCallQuiet = false
    /// Name of the source of the active meeting (e.g. "Zoom", "Chrome"), for status.
    private(set) var activeMeetingName: String?
    /// Registry id of that source ("zoom", "chrome"), used to pick its folder rule.
    private var activeMeetingSourceID: String?

    /// Per-source destination folders (source id → folder). Mirrored here as stored
    /// state so SwiftUI observes edits; `SourceFolders` owns the persistence.
    private(set) var sourceFolders: [String: URL] = SourceFolders.all()
    private(set) var isRecording = false
    private(set) var isPaused = false
    private(set) var elapsed: TimeInterval = 0
    private(set) var recordings: [Recording] = []
    private(set) var lastErrorText: String?

    /// Live transcription state per recording id; read by the UI. `done` also falls
    /// back to the transcript on disk for recordings transcribed in a past session.
    private(set) var transcriptStatus: [UUID: TranscriptStatus] = [:]

    /// The permissions as of the last look (`refreshPermissions`: launch, app activation, every
    /// second while the setup sheet is open) — macOS has no callback for them.
    private(set) var microphoneAccess: Permissions.Microphone = .notAsked
    /// The other people on the call (`Permissions.SystemAudio`): what the last check found — there
    /// is nothing to look at, only `SystemAudioCheck` to run.
    private(set) var systemAudio: Permissions.SystemAudio = .notAsked
    /// A check is running — while macOS's question about system audio is on the screen, too.
    private(set) var systemAudioChecking = false
    /// The last check's question closed itself after a minute, unanswered.
    private(set) var systemAudioUnanswered = false
    /// The last check could not run (no sound output, say): nothing learned, and the row says so.
    private(set) var systemAudioCheckFailed = false
    /// Screen recording: for videos of the screen only, not for the call's sound.
    private(set) var screenRecordingAllowed = false
    /// macOS has shown its screen-recording prompt once already, so the next click opens System
    /// Settings instead (`Permissions.requestScreenRecording`).
    private(set) var screenRecordingAsked = false
    var needsPermissions: Bool { microphoneAccess != .allowed || systemAudio != .allowed }
    /// Screen & system audio recording has been switched on in System Settings, but this copy of
    /// the app was already running: macOS lets it use the permission only after a restart, and
    /// `screenRecordingAllowed` stays false until then. Found out by asking a fresh process
    /// (`Permissions.screenRecordingSwitchedOn`); the screen picker then offers "Restart".
    private(set) var screenRecordingNeedsRestart = false
    private var screenRecordingCheckedAt = Date.distantPast
    private var screenRecordingCheckRunning = false
    /// A dev run holds the permission states it wants looked at (`SelfTest.runSnapshots`).
    private var permissionsHeldForSnapshot = false
    /// The welcome / setup sheet over the main window: open at launch while a permission is
    /// missing, and from "Set Up…" / "Finish Setup…".
    var setupVisible = false

    /// Speech models on this Mac (`ModelSetup`): the first run's download and first load, shown
    /// in the window, the setup sheet and the tray menu.
    private(set) var speechModel: ModelSetup.Phase = .checking
    /// Worth a line in the window: downloading, getting ready, or failed. A launch's check of
    /// models already on disk shows nothing.
    var speechModelShown: Bool {
        switch speechModel {
        case .checking, .ready: return false
        case .downloading, .preparing, .failed: return true
        }
    }

    /// "Open at login" as macOS has it now (`LoginItem.state`). Read back at launch, when the app
    /// comes to the front and while the welcome sheet or Settings is open: the user can change
    /// it in System Settings → Login Items, and macOS doesn't tell the app.
    /// When this copy of the app started — for "Running for" in the diagnostics summary.
    let launchedAt = Date()
    /// True while the diagnostics file is being written (a few seconds): its button waits.
    /// Set by `saveDiagnostics()` (Diagnostics.swift).
    var isSavingDiagnostics = false
    private(set) var loginItem: LoginItem.State = .off
    /// Why the last switch didn't take — for the line under it.
    private(set) var loginItemError: String?

    /// The speaker-names model (`NameModelSetup`, 2.5 GB): downloaded once, after the speech model.
    /// Transcripts don't wait for it — until it's `ready` they label the owner only.
    private(set) var nameModel: NameModelSetup.Phase = .waiting
    /// Worth a line in the window, once the speech model's own line is gone.
    var nameModelShown: Bool {
        guard findsNames else { return false }
        switch nameModel {
        case .waiting, .ready: return false
        case .downloading, .verifying, .failed: return true
        }
    }
    private var nameModelSetupStarted = false

    private var userStoppedCurrentCall = false
    /// A recording stopped by hand in the previous run of the app, whose call may still be going
    /// on (`StoppedCall`). Looked at once: when this run finds its first call.
    private var stoppedBeforeRestart: StoppedCall?
    /// While a call goes on with its recording stopped by hand: keeps "last seen" fresh.
    private var stoppedCallBeat: Timer?
    private var recordingStartedAt: Date?       // wall-clock start (for metadata)
    private var currentFileName: String?
    /// Folder the in-flight recording writes into (nil = default): resolved once at
    /// start from the source's rule, then used for its video and pinned on the
    /// saved `Recording`.
    private var currentFolder: URL?
    private var currentName: String?
    private var recorder: CallRecorder?

    /// Screen recording (optional second stream). `screenRecorder` is non-nil once the
    /// user has enabled screen capture during this recording (it then persists — writing
    /// live frames or the "No picture" placeholder — until stop). Read by the UI.
    private(set) var screenCaptureState: ScreenCaptureState = .off
    private var screenRecorder: ScreenRecorder?
    private var currentVideoFileName: String?
    /// Drives the in-app screen/window picker sheet (bound by `ContentView`). We use our
    /// own picker because the system `SCContentSharingPicker` presented silently/unreliably.
    var screenPickerVisible = false
    private var onScreenPicked: ((SCContentFilter) -> Void)?

    // Recorded-time tracking that excludes paused periods.
    private var accumulatedTime: TimeInterval = 0   // completed (unpaused) segments
    private var segmentStartedAt: Date?             // start of the current active segment; nil while paused

    /// Воспроизведение сохранённых записей (мини-плеер). Транзиентное UI-состояние,
    /// отдельное от машины состояний записи; UI читает его через `app.playback`.
    let playback = PlaybackController()
    /// The app's own updates (`Updater`).
    let updater = Updater()
    /// The free trial and the license (`Licensing`).
    let license = Licensing()

    private let monitor = MeetingMonitor()
    private let store = RecordingsStore()
    private var elapsedTimer: Timer?

    /// Serial background transcription queue (set up in `init`).
    private var transcriptionQueue: TranscriptionQueue!

    private static let autoCaptureKey = "autoCapture"
    private static let detectAppsKey = "detectMeetingApps"
    private static let detectBrowsersKey = "detectBrowserMeetings"
    private static let microphoneKey = "selectedMicrophoneUID"
    private static let autoTranscribeKey = "autoTranscribe"
    private static let deleteOldKey = "deleteOldRecordingsAfterDays"
    private static let loginItemOfferedKey = "openAtLoginOffered"
    nonisolated static let ownerNameKey = "ownerName"
    nonisolated static let findsNamesKey = "namesInTranscripts"
    /// The choice as it stands now — the transcription queue asks, off the main actor: what the
    /// user chose, or what a Mac with this much memory gets.
    nonisolated static var findsNamesNow: Bool {
        (UserDefaults.standard.object(forKey: findsNamesKey) as? Bool) ?? MemoryUse.roomForNames()
    }
    /// The switch was touched at least once (otherwise the answer is this Mac's default).
    nonisolated static var findsNamesChosen: Bool { UserDefaults.standard.object(forKey: findsNamesKey) != nil }

    init() {
        Log.app.notice("launch: version \(AppInfo.display, privacy: .public), macOS \(ProcessInfo.processInfo.operatingSystemVersionString, privacy: .public)")
        autoCapture = (UserDefaults.standard.object(forKey: Self.autoCaptureKey) as? Bool) ?? true
        detectMeetingApps = (UserDefaults.standard.object(forKey: Self.detectAppsKey) as? Bool) ?? true
        detectBrowserMeetings = (UserDefaults.standard.object(forKey: Self.detectBrowsersKey) as? Bool) ?? true
        selectedMicrophoneUID = UserDefaults.standard.string(forKey: Self.microphoneKey)
        autoTranscribe = (UserDefaults.standard.object(forKey: Self.autoTranscribeKey) as? Bool) ?? true
        deleteOldAfterDays = UserDefaults.standard.integer(forKey: Self.deleteOldKey)
        ownerName = UserDefaults.standard.string(forKey: Self.ownerNameKey) ?? ""
        findsNames = Self.findsNamesNow
        Log.app.notice("""
            names of other people: \(self.findsNames ? "on" : "off", privacy: .public) \
            (\(Self.findsNamesChosen ? "chosen in Settings" : "the default here", privacy: .public); \
            this Mac has \(MemoryUse.macDescription, privacy: .public) of memory)
            """)
        recordings = store.load()

        // Recover recordings interrupted by a crash/kill (orphaned files on disk).
        let recovered = store.recoverOrphans(known: recordings,
                                             inFlightPath: SourceFolders.inFlightPath)
        if !recovered.isEmpty {
            recordings = (recovered + recordings).sorted { $0.startedAt > $1.startedAt }
            saveList(recordings)
            Log.app.notice("recovered \(recovered.count) interrupted recording(s)")
        }
        // The marker has done its job (or pointed at nothing) — drop it only after the
        // manifest is saved, so a crash mid-recovery still leaves it to try again.
        SourceFolders.inFlightPath = nil

        // Background transcription queue. Status flows back here on the main actor.
        transcriptionQueue = TranscriptionQueue(
            resolvePaths: { id in await AppState.shared.transcriptionPaths(for: id) },
            onStatus: { id, status in await AppState.shared.applyTranscriptStatus(id, status) })

        // Speech models: downloaded (first run) and loaded once at launch, with progress for the
        // UI; not kept in RAM until the first transcription. Seconds once they're on disk.
        // The name model's download follows the speech model's (`speechModelChanged`).
        if NameModelSetup.installedURL != nil { nameModel = .ready }
        startSpeechModelSetup()

        // Backfill: queue every recording that has no transcript on disk yet
        // (old recordings + just-recovered orphans). This also caches "done" for
        // already-transcribed recordings up front, so `transcriptStatus(for:)` never
        // falls back to a synchronous FileManager check while the list scrolls.
        // "Transcribe automatically" off, or a recording made while it was: left for "Transcribe" —
        // unless "Transcribe" was clicked before the last quit (`transcribeWhenAsked == false`).
        for rec in recordings {
            let wanted = rec.transcribeWhenAsked == false || (autoTranscribe && rec.transcribeWhenAsked == nil)
            transcriptStatus[rec.id] = store.transcriptExists(for: rec) ? .done
                : wanted ? .queued : TranscriptStatus.none
        }
        let backfillJobs = recordings
            .filter { transcriptStatus[$0.id] == .queued }
            .map(makeTranscriptionJob)
        Task { [transcriptionQueue] in
            for job in backfillJobs { await transcriptionQueue?.enqueue(job) }
        }

        // Permissions are asked for from the setup sheet, one click each with what it's for —
        // not by two system prompts at launch. The sheet opens now if one is missing.
        microphoneAccess = Permissions.microphone
        systemAudio = Permissions.systemAudio
        // macOS has never asked about the microphone here, so it has asked nothing: an answer about
        // system audio kept in the settings came with them from another Mac (Migration Assistant
        // brings settings, not permissions), or from before macOS forgot its answers — 2026-11-14,
        // an update of macOS dropped this app's microphone permission. Both are asked again, each
        // from its own button, instead of system audio at the start of the next call.
        // (Not in a dev run: started from a terminal, the microphone reads as never asked — macOS
        // looks at the terminal's permission, not the app's. 2026-11-16: a snapshot run took a
        // real "allowed" away this way.)
        if microphoneAccess == .notAsked, systemAudio != .notAsked, !SelfTest.isRunning {
            Log.app.notice("permissions: the microphone was never asked here — the answer kept about system audio (\(self.systemAudio.rawValue, privacy: .public)) is from elsewhere, forgotten")
            systemAudio = .notAsked
            Permissions.systemAudio = .notAsked
        }
        screenRecordingAllowed = Permissions.screenRecordingAuthorized
        screenRecordingAsked = Permissions.screenRecordingAsked
        Log.app.notice("permissions: microphone \(self.microphoneAccess.rawValue, privacy: .public), system audio \(self.systemAudio.rawValue, privacy: .public) (last check), screen recording \(self.screenRecordingAllowed ? "allowed" : "not allowed", privacy: .public)")
        // `--show-setup`: open the sheet anyway — to look at it with both permissions granted.
        setupVisible = needsPermissions || CommandLine.arguments.contains("--show-setup")
        // Refused when last checked: switched on since, perhaps — macOS's own "Quit & Reopen"
        // brings the app back here. macOS has its answer, so the check brings no question.
        if systemAudio == .denied, !SelfTest.isRunning { checkSystemAudio() }
        loginItem = LoginItem.state
        offerOpenAtLoginOnce()
        Log.app.notice("open at login: \(String(describing: self.loginItem), privacy: .public)")
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            // Back from System Settings, usually.
            MainActor.assumeIsolated {
                self?.refreshPermissions()
                self?.refreshLoginItem()
                // Sent there to switch system audio on: whether it is on now, the check tells.
                if let self, self.setupVisible, self.systemAudio == .denied { self.checkSystemAudio() }
            }
        }

        // A recording stopped by hand shortly before this run began: its call may still be going on,
        // and must not be recorded again (`StoppedCall`). No call right away — it ended meanwhile.
        if !SelfTest.isRunning, let stopped = StoppedCall(in: .standard) {
            stoppedBeforeRestart = stopped
            DispatchQueue.main.asyncAfter(deadline: .now() + StoppedCall.atLaunch + 1) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.stoppedBeforeRestart != nil else { return }
                    self.stoppedBeforeRestart = nil
                    self.forgetStoppedCall()
                }
            }
        }

        monitor.enabledSources = MeetingSources.enabled(apps: detectMeetingApps, browsers: detectBrowserMeetings)
        monitor.onChange = { [weak self] inCall, source in self?.handleCallChange(inCall, source: source) }
        monitor.onQuiet = { [weak self] quiet in self?.handleCallQuiet(quiet) }
        monitor.start()

        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleTerminate() }
        }

        license.onLicensed = { [weak self] in self?.licenseEntered() }
        license.start()

        // "Delete old recordings": now, then every hour. Never in a dev run (it uses the real list).
        if !SelfTest.isRunning {
            cleanUpOldRecordings()
            cleanupTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.cleanUpOldRecordings() }
            }
        }
    }

    // MARK: - Delete old recordings

    private var cleanupTimer: Timer?

    /// The recordings "Delete old recordings" would move now: older than the chosen age, and none
    /// being transcribed, waiting for it or playing. Only entries of the list (`recordings.json`):
    /// the recording going on and the audio held after a call went quiet are not in it yet. Only
    /// ones whose audio is there right now (a folder on a disk not plugged in is passed over, not
    /// dropped from the list), and none the cleanup trashed before and the owner put back.
    func oldRecordingsDue(now: Date = Date()) -> [Recording] {
        let keep = Set(recordings.map(\.id).filter { id in
            switch transcriptStatus[id] {
            case .queued, .running: return true
            default: return id == playback.activeID
            }
        })
        let ids = OldRecordings.due(recordings.map { (id: $0.id, startedAt: $0.startedAt) },
                                    days: deleteOldAfterDays, now: now, keep: keep)
        let trashed = Self.trashedByCleanup
        return ids.compactMap { id in recordings.first { $0.id == id } }.filter { recording in
            guard let size = audioSize(recording) else { return false }
            return !OldRecordings.wasTrashed(path: store.fileURL(for: recording).path, size: size, in: trashed)
        }
    }

    /// The audio's size, or nil when it is not there now.
    private func audioSize(_ recording: Recording) -> Int64? {
        let path = store.fileURL(for: recording).path
        return (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value
    }

    /// Moves the old recordings (audio, transcript, video) to the Trash; logs how many, no names.
    /// A recording leaves the list only when every file of it went (`RecordingsStore.trashAll`):
    /// nothing is ever removed for good, and nothing is left on disk without its entry.
    func cleanUpOldRecordings() {
        guard deleteOldAfterDays != 0, !heldForSnapshot else { return }
        let now = Date()
        let due = oldRecordingsDue(now: now)
        var moved = Set<UUID>()
        var trashed = OldRecordings.pruned(Self.trashedByCleanup, now: now)
        for recording in due {
            let path = store.fileURL(for: recording).path
            guard let size = audioSize(recording) else { continue }
            playback.stopIfActive(recording.id)
            if store.trashAll(for: recording) {
                moved.insert(recording.id)
                transcriptStatus[recording.id] = nil
                trashed.append(.init(path: path, size: size, at: now))
            }
        }
        Self.trashedByCleanup = trashed
        if !moved.isEmpty {
            recordings.removeAll { moved.contains($0.id) }
            saveList(recordings)
        }
        Log.app.notice("old recordings (older than \(self.deleteOldAfterDays) days): \(moved.count) moved to the Trash\(due.count > moved.count ? ", \(due.count - moved.count) could not be (kept in the list)" : "", privacy: .public)")
    }

    /// What the cleanup moved to the Trash (`OldRecordings.Trashed`), so a file put back is not
    /// trashed again. Kept in the settings, at most `OldRecordings.rememberDays` old.
    private static var trashedByCleanup: [OldRecordings.Trashed] {
        get {
            UserDefaults.standard.data(forKey: trashedKey)
                .flatMap { try? JSONDecoder().decode([OldRecordings.Trashed].self, from: $0) } ?? []
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: trashedKey) }
    }
    private static let trashedKey = "deleteOldRecordingsTrashed"

    // MARK: - Derived UI text

    var statusText: String {
        if isRecording {
            // Show the destination when it isn't the default folder, so it's visible
            // that a per-source rule (§19) is in effect for the running recording.
            let into = currentFolder.map { " → \($0.lastPathComponent)" } ?? ""
            if isCallQuiet && !isPaused { return tr("Call went quiet, waiting for it") + into }
            return (isPaused ? tr("Recording paused") : tr("Recording")) + into
        }
        let via = activeMeetingName.map { " · \($0)" } ?? ""
        // The free trial is over and there is no license: said first — it is why nothing is recorded.
        if !license.standing.allowsRecording {
            return isMeetingActive ? tr("Meeting in progress{} · not recorded", via) : tr("Free trial ended: calls are not recorded")
        }
        if isMeetingActive && !autoCapture { return tr("Meeting in progress{} · auto-capture off", via) }
        if isMeetingActive && userStoppedCurrentCall { return tr("Meeting in progress{} · recording stopped", via) }
        if isMeetingActive { return tr("Meeting detected{}…", via) }
        return tr("No active meeting")
    }

    var elapsedString: String { TimeFormat.clock(elapsed) }

    func fileURL(for recording: Recording) -> URL { store.fileURL(for: recording) }

    // MARK: - Recording control

    /// `byUser`: someone pressed Start (as opposed to a call being picked up by itself).
    func startRecording(byUser: Bool = true) {
        guard !isRecording else { return }
        // After the free trial, new calls are not recorded until there is a license. The person
        // who pressed Start is shown where to get one; a call picked up by itself is passed over
        // quietly — the status line and the tray say why.
        license.refresh()
        guard license.standing.allowsRecording else {
            Log.record.notice("not recording: the free trial has ended and there is no license")
            if byUser { license.sheetVisible = true }
            return
        }
        let startedAt = Date()
        let (folder, folderWarning) = resolveDestinationFolder()
        let name = store.makeName(for: startedAt, existingNames: recordings.map(\.name), in: folder)
        let fileName = name + ".m4a"
        let url = store.url(forFileName: fileName, in: folder)
        let recorder = CallRecorder(outputURL: url, microphoneDeviceID: selectedMicrophoneUID)
        do {
            try recorder.start()
        } catch {
            Log.record.error("failed to start recording: \(error.logCode, privacy: .public) \(String(describing: error), privacy: .private)")
            recorder.stop()
            try? FileManager.default.removeItem(at: url)
            lastErrorText = recorder.engine == .coreAudio
                ? tr("Couldn't start recording. Allow Microphone and System Audio Recording in System Settings → Privacy & Security, then start the meeting again.")
                : tr("Couldn't start recording. Grant Microphone and “Screen & System Audio Recording” in System Settings → Privacy & Security, then start the meeting again.")
            if recorder.engine == .coreAudio { verifySystemAudioSoon() }
            return
        }
        recorder.onStreamError = { [weak self] in
            MainActor.assumeIsolated { self?.handleStreamError() }
        }
        self.recorder = recorder
        currentFileName = fileName
        currentFolder = folder
        // Crash-recovery marker for a recording outside the app's own folder.
        SourceFolders.inFlightPath = url.path
        currentName = name
        recordingStartedAt = startedAt
        accumulatedTime = 0
        segmentStartedAt = startedAt
        consecutiveStreamRestarts = 0
        recordedTimeAtLastStreamError = 0
        isPaused = false
        isRecording = true
        elapsed = 0
        // Started by hand: whatever was stopped before, the owner wants this call recorded now.
        if byUser, userStoppedCurrentCall {
            userStoppedCurrentCall = false
            forgetStoppedCall()
        }
        // A dropped folder rule is a warning, not a failure: the recording runs, in
        // the default folder. Set after the reset above so it isn't wiped.
        lastErrorText = folderWarning
        // Слушать старую запись через колонки во время записи нельзя (микрофон
        // перехватит воспроизведение) — ставим плеер на паузу; Play в UI блокируется.
        playback.pauseForRecording()
        startElapsedTimer()
        Log.record.notice("recording started: source=\(self.activeMeetingSourceID ?? "manual", privacy: .public), engine=\(recorder.engine.rawValue, privacy: .public), folder=\(folder == nil ? "default" : "rule", privacy: .public), mic=\(self.selectedMicrophoneUID == nil ? "system default" : "custom", privacy: .public), file=\(fileName, privacy: .private)")
    }

    func pauseRecording() {
        guard isRecording, !isPaused else { return }
        accumulatedTime += segmentStartedAt.map { Date().timeIntervalSince($0) } ?? 0
        segmentStartedAt = nil
        isPaused = true
        recorder?.setPaused(true)
        elapsed = currentRecordedTime()
        Log.record.notice("paused")
    }

    func resumeRecording() {
        guard isRecording, isPaused else { return }
        segmentStartedAt = Date()
        isPaused = false
        recorder?.setPaused(false)
        Log.record.notice("resumed")
    }

    private func currentRecordedTime() -> TimeInterval {
        accumulatedTime + (segmentStartedAt.map { Date().timeIntervalSince($0) } ?? 0)
    }

    /// - Parameter terminating: the app is quitting, which is why the recording stops. Such a stop
    ///   is not "stopped by hand for this call": an app that comes back mid-call picks it up again.
    func stopRecording(userInitiated: Bool, terminating: Bool = false) {
        guard isRecording, let recorder, let startedAt = recordingStartedAt,
              let fileName = currentFileName, let name = currentName else { return }
        recorder.stop()
        if let peak = recorder.systemPeak {
            if peak > 0 { systemAudioHeard() } else { verifySystemAudioSoon() }
        }
        // Audio held while the call was quiet and never came back: not in the file, not counted.
        let dropped = recorder.discardedSeconds
        if dropped > 0 {
            Log.record.notice("dropped \(Int(dropped.rounded()))s held after the call went quiet")
        }
        isCallQuiet = false

        // Finalize the screen recording (if any). The mix thread's final drain inside
        // recorder.stop() already teed the last audio to the video, so it's safe to
        // clear the tap and close the file now.
        var videoName: String? = nil
        if let engine = screenRecorder {
            recorder.setAudioTap(nil)
            engine.finish()
            if let vn = currentVideoFileName,
               FileManager.default.fileExists(atPath: store.videoURL(forFileName: vn, in: currentFolder).path) {
                videoName = vn
            }
        }

        let duration = max(0, currentRecordedTime() - dropped)
        let recording = Recording(name: name, fileName: fileName, startedAt: startedAt,
                                  duration: duration, videoFileName: videoName,
                                  folderPath: currentFolder?.path,
                                  transcribeWhenAsked: autoTranscribe ? nil : true)

        Log.record.notice("recording stopped: id=\(recording.id.uuidString, privacy: .public), \(Int(duration))s, \(userInitiated ? "by user" : "auto", privacy: .public)\(videoName != nil ? ", with video" : "", privacy: .public)")

        var updated = recordings
        updated.insert(recording, at: 0)
        recordings = updated
        saveList(updated)

        // Kick off background transcription of the finished file, or leave it for "Transcribe".
        if autoTranscribe {
            retryTranscript(recording)
        } else {
            transcriptStatus[recording.id] = TranscriptStatus.none
        }

        self.recorder = nil
        screenRecorder = nil
        currentVideoFileName = nil
        screenCaptureState = .off
        recordingStartedAt = nil
        currentFileName = nil
        currentFolder = nil
        SourceFolders.inFlightPath = nil
        currentName = nil
        accumulatedTime = 0
        segmentStartedAt = nil
        isPaused = false
        isRecording = false
        elapsed = 0
        stopElapsedTimer()

        // (Not when the app is quitting: that is no decision about this call — see `terminating`.)
        if userInitiated, isMeetingActive, !terminating {
            userStoppedCurrentCall = true
            keepStoppedCall()
        }
        DiagnosticsLog.flush()
    }

    // MARK: - A recording stopped by hand, through a restart of the app

    /// Writes down that this call's recording was stopped by hand, and keeps the time the call was
    /// last seen fresh while it goes on — for a run of the app that begins mid-call (`StoppedCall`).
    private func keepStoppedCall() {
        guard !SelfTest.isRunning, !heldForSnapshot, let source = activeMeetingSourceID else { return }
        StoppedCall(source: source, seen: Date()).remember(in: .standard)
        guard stoppedCallBeat == nil else { return }
        stoppedCallBeat = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.isMeetingActive, self.userStoppedCurrentCall, let source = self.activeMeetingSourceID {
                    StoppedCall(source: source, seen: Date()).remember(in: .standard)
                } else {
                    self.forgetStoppedCall()
                }
            }
        }
    }

    /// The call is over, or it is being recorded by hand again: nothing to keep.
    private func forgetStoppedCall() {
        stoppedCallBeat?.invalidate()
        stoppedCallBeat = nil
        guard !SelfTest.isRunning else { return }
        StoppedCall.forget(in: .standard)
    }

    // MARK: - Screen recording

    /// From idle: pick a target, then start the recording (audio) and screen capture
    /// together from t=0. Cancelling the picker starts nothing.
    func startScreenRecording() {
        guard !isRecording else { return }
        // Before the picker: no point in choosing a window for a recording that will not start.
        license.refresh()
        guard license.standing.allowsRecording else {
            license.sheetVisible = true
            return
        }
        presentScreenPicker { [weak self] filter in
            guard let self else { return }
            self.startRecording()
            guard self.isRecording else { return }   // start may have failed (permissions)
            self.beginScreenEngine(offset: 0, filter: filter)
        }
    }

    /// Pick a target and (re)start live capture — first enable mid-recording, re-enable
    /// after "Stop screen recording", or "Change recorded window" while capturing. Always
    /// shows the picker so the user chooses the window each time. First enable back-fills
    /// the placeholder for the elapsed span.
    func pickAndEnableScreen() {
        guard isRecording else { return }
        presentScreenPicker { [weak self] filter in
            guard let self, self.isRecording else { return }
            if let engine = self.screenRecorder {
                engine.switchToCapture(filter: filter)
                self.screenCaptureState = .capturing
            } else {
                self.beginScreenEngine(offset: self.currentRecordedTime(), filter: filter)
            }
        }
    }

    /// Show the in-app picker; `completion` runs with the chosen target (not on cancel).
    private func presentScreenPicker(_ completion: @escaping (SCContentFilter) -> Void) {
        onScreenPicked = completion
        screenPickerVisible = true
    }

    /// The picker sheet chose a target.
    func screenPicked(_ filter: SCContentFilter) {
        screenPickerVisible = false
        let completion = onScreenPicked
        onScreenPicked = nil
        completion?(filter)
    }

    /// The picker sheet was cancelled.
    func cancelScreenPicker() {
        screenPickerVisible = false
        onScreenPicked = nil
    }

    /// Stop live capture but keep the video file going with the "No picture" placeholder.
    func disableScreenCapture() {
        guard isRecording, screenCaptureState == .capturing, let engine = screenRecorder else { return }
        engine.switchToPlaceholder()
        screenCaptureState = .placeholder
    }

    private func beginScreenEngine(offset: TimeInterval, filter: SCContentFilter) {
        guard let recorder, let audioFileName = currentFileName else { return }
        let videoName = store.videoFileName(forAudioFileName: audioFileName)
        let url = store.videoURL(forFileName: videoName, in: currentFolder)
        do {
            let engine = try ScreenRecorder(outputURL: url, firstFilter: filter, offsetSeconds: offset)
            engine.onError = { [weak self] in MainActor.assumeIsolated { self?.handleScreenError() } }
            engine.start(filter: filter)
            // Tee the mixed audio into the video's audio track (captures the same full
            // meeting audio as the .m4a, regardless of the chosen video target).
            recorder.setAudioTap { [weak engine] samples, count in engine?.pushMixedAudio(samples, count) }
            screenRecorder = engine
            currentVideoFileName = videoName
            screenCaptureState = .capturing
            lastErrorText = nil
        } catch {
            Log.screen.error("failed to start screen recording: \(String(describing: error), privacy: .public)")
            lastErrorText = tr("Couldn't start screen recording. Check “Screen & System Audio Recording” in System Settings → Privacy & Security, then try again.")
        }
    }

    /// The capture stream stopped unexpectedly (target window closed, permission changed).
    /// Keep the recording alive; drop the video to the "No picture" placeholder.
    private func handleScreenError() {
        guard isRecording, screenRecorder != nil, screenCaptureState == .capturing else { return }
        screenRecorder?.switchToPlaceholder()
        screenCaptureState = .placeholder
        lastErrorText = tr("Screen capture stopped (window closed or permission changed). Recording continues. Re-enable screen capture when ready.")
    }

    func export(_ recording: Recording) { store.export(recording) }
    func reveal(_ recording: Recording) { store.reveal(recording) }
    func revealVideo(_ recording: Recording) { store.revealVideo(recording) }
    func openRecordingsFolder() { store.openFolder() }

    // MARK: - Transcription

    private func makeTranscriptionJob(for recording: Recording) -> TranscriptionQueue.Job {
        TranscriptionQueue.Job(id: recording.id)
    }

    /// Current on-disk paths for a recording, resolved live by id. The transcription
    /// queue calls this at use-time (not enqueue-time), so a rename landing while a
    /// recording is mid-transcription can't strand the `.txt` under the old name.
    /// Returns nil if the recording no longer exists (deleted).
    func transcriptionPaths(for id: UUID) -> (audio: URL, transcript: URL)? {
        guard let rec = recordings.first(where: { $0.id == id }) else { return nil }
        return (store.fileURL(for: rec), store.transcriptURL(for: rec))
    }

    /// Status sink called by the background queue (hops here onto the main actor).
    func applyTranscriptStatus(_ id: UUID, _ status: TranscriptStatus) {
        guard recordings.contains(where: { $0.id == id }) else { return }   // deleted meanwhile
        transcriptStatus[id] = status
        if case .done = status,
           let idx = recordings.firstIndex(where: { $0.id == id }),
           recordings[idx].transcribedAt == nil {
            recordings[idx].transcribedAt = Date()
            saveList(recordings)
        }
    }

    /// Status the UI reads: live queue state if known, else derived from disk/manifest.
    func transcriptStatus(for recording: Recording) -> TranscriptStatus {
        if let live = transcriptStatus[recording.id] { return live }
        if store.transcriptExists(for: recording) || recording.transcribedAt != nil { return .done }
        return .none
    }

    func revealTranscript(_ recording: Recording) { store.revealTranscript(recording) }

    /// «Copy text»: the transcript with what it is on top (name, when, how long), ready to paste into
    /// a chat with an AI.
    func copyTranscript(_ recording: Recording, heading: String) {
        guard let text = try? String(contentsOf: store.transcriptURL(for: recording), encoding: .utf8) else {
            NSSound.beep()
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("\(heading)\n\n\(text)", forType: .string)
    }

    /// «Export»: the transcript as Markdown, SRT or VTT (`TranscriptExport`), where the save panel
    /// says. `heading`: the line «Copy text» puts under the name.
    func exportTranscript(_ recording: Recording, heading: String, as format: TranscriptExport.Format) {
        let text: String
        do {
            text = try String(contentsOf: store.transcriptURL(for: recording), encoding: .utf8)
        } catch {
            return exportFailed(error, on: NSApp.keyWindow)
        }
        let panel = NSSavePanel()
        // The extension alone names the type. No type of ours is declared for .srt: that would change
        // how this Mac treats every .srt file.
        panel.allowedContentTypes = [UTType(filenameExtension: format.fileExtension, conformingTo: .plainText) ?? .plainText]
        panel.nameFieldStringValue = "\(recording.name).\(format.fileExtension)"
        panel.canCreateDirectories = true

        // Taken now: once the panel is up as the window's sheet, the key window is the panel itself.
        let window = NSApp.keyWindow
        let complete: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let destination = panel.url else { return }
            let file = TranscriptExport.render(format, name: recording.name, heading: heading, text: text)
            do {
                try Data(file.utf8).write(to: destination, options: .atomic)   // whole or not at all
            } catch {
                panel.orderOut(nil)   // the alert is the window's next sheet, not the leaving panel's
                self?.exportFailed(error, on: window)
            }
        }
        if let window {
            panel.beginSheetModal(for: window, completionHandler: complete)
        } else {
            complete(panel.runModal())
        }
    }

    /// Said as macOS says a save that failed: its own alert, on the window. The log gets no names.
    private func exportFailed(_ error: Error, on window: NSWindow?) {
        Log.store.error("transcript export failed: \(error.logCode, privacy: .public) \(String(describing: error), privacy: .private)")
        let alert = NSAlert(error: error)
        if let window {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }
    func openTranscript(_ recording: Recording) { store.openTranscript(recording) }

    /// Re-queue a recording for transcription (used for "Transcribe now" / retry).
    func retryTranscript(_ recording: Recording) {
        transcriptStatus[recording.id] = .queued
        let job = makeTranscriptionJob(for: recording)
        Task { [transcriptionQueue] in await transcriptionQueue?.enqueue(job) }
    }

    /// "Transcribe" / "Retry" clicked in a row: queued, and remembered in the list, so a quit before
    /// its turn queues it again at the next launch even with "Transcribe automatically" off.
    func transcribe(_ recording: Recording) {
        if let idx = recordings.firstIndex(where: { $0.id == recording.id }),
           recordings[idx].transcribeWhenAsked != false, !autoTranscribe || recordings[idx].transcribeWhenAsked == true {
            recordings[idx].transcribeWhenAsked = false
            saveList(recordings)
        }
        retryTranscript(recording)
    }

    /// "Stop transcribing" clicked in a row, queued or running: left for "Transcribe", at the next
    /// launch too. The queue says when the row is back to it.
    func stopTranscribing(_ recording: Recording) {
        if let idx = recordings.firstIndex(where: { $0.id == recording.id }) {
            recordings[idx].transcribeWhenAsked = true
            saveList(recordings)
        }
        Task { [transcriptionQueue] in await transcriptionQueue?.stop(recording.id) }
    }

    // MARK: - Transcribe a file

    /// The line under "Recent recordings" about files being imported: "Importing a file…" while it
    /// goes, then what could not be read (`importRefused`; that goes by itself after a while).
    private(set) var importNote: String?
    private(set) var importRefused = false
    /// Imports go one after another: the next file's name is looked for once this one is in the list.
    private var importing: Task<Void, Never>?
    /// Batches of files being imported or waiting their turn: an update waits for them (a restart
    /// would stop the import, and the file would never appear).
    private(set) var importsRunning = 0

    /// The button by "Recent recordings": the open panel for audio and video.
    func chooseFilesToTranscribe() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio, .movie]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = tr("Transcribe")
        let chosen: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK else { return }
            self?.importFiles(panel.urls)
        }
        // The window's sheet (one at a time, and it stays with the window). Never `runModal`: under a
        // modal panel the timer that watches for calls stands still.
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: chosen)
        } else {
            panel.begin(completionHandler: chosen)
        }
    }

    /// Files picked or dropped on the window: the sound of each becomes a recording in the default
    /// folder, named after the file and dated now, and is queued for transcription, "Transcribe
    /// automatically" on or off (the person asked for this one). The file itself is left as it is.
    func importFiles(_ files: [URL]) {
        guard !files.isEmpty else { return }
        let before = importing
        importsRunning += 1
        importing = Task {
            defer { importsRunning -= 1 }
            await before?.value
            importNote = files.count == 1 ? tr("Importing a file…") : tr("Importing {} files…", files.count)
            importRefused = false
            var refused = 0
            for file in files {
                let name = store.makeName(forImported: file, existingNames: recordings.map(\.name))
                let fileName = name + ".m4a"
                do {
                    let seconds = try await FileImport.audio(of: file, to: store.url(forFileName: fileName))
                    // "Transcribe" as good as clicked: a quit before its turn queues it at the next launch.
                    let recording = Recording(name: name, fileName: fileName, startedAt: Date(),
                                              duration: seconds, transcribeWhenAsked: false)
                    var updated = recordings
                    updated.insert(recording, at: 0)
                    recordings = updated
                    saveList(updated)
                    retryTranscript(recording)
                    Log.store.notice("a file imported: id=\(recording.id.uuidString, privacy: .public), \(Int(seconds))s, queued for transcription")
                } catch {
                    refused += 1
                    Log.store.error("a file could not be imported: \(error.logCode, privacy: .public) \(String(describing: error), privacy: .private)")
                }
            }
            importNote = Self.importRefusedText(refused, of: files.count)
            importRefused = importNote != nil
            // (A task of its own: the next import does not wait for the line to go.)
            if let said = importNote {
                Task {
                    try? await Task.sleep(for: .seconds(10))
                    if importNote == said { importNote = nil }
                }
            }
        }
    }

    /// What the window says of the files that could not be read; nil when all could.
    static func importRefusedText(_ refused: Int, of count: Int) -> String? {
        let needs = tr("{} needs audio or video with sound in it.", AppInfo.name)
        switch refused {
        case 0: return nil
        case 1 where count == 1: return tr("That file could not be read. {}", needs)
        default: return tr("{} of {} files could not be read. {}", refused, count, needs)
        }
    }

    // MARK: - Setup: permissions and speech models

    /// Look at the microphone and screen recording again; logs a change (granted in System
    /// Settings, revoked). System audio has nothing to look at: `checkSystemAudio`.
    func refreshPermissions() {
        guard !permissionsHeldForSnapshot else { return }
        let mic = Permissions.microphone
        let screen = Permissions.screenRecordingAuthorized
        let asked = Permissions.screenRecordingAsked
        if mic != microphoneAccess || screen != screenRecordingAllowed {
            if mic != microphoneAccess { microphoneAccess = mic }
            if screen != screenRecordingAllowed { screenRecordingAllowed = screen }
            Log.app.notice("permissions now: microphone \(mic.rawValue, privacy: .public), screen recording \(screen ? "allowed" : "not allowed", privacy: .public)")
        }
        if asked != screenRecordingAsked { screenRecordingAsked = asked }
        if asked, !screen {
            checkScreenRecordingSwitch()
        } else if screenRecordingNeedsRestart {
            screenRecordingNeedsRestart = false
        }
    }

    /// While the app has been sent to System Settings for screen recording and still sees no
    /// permission: ask a fresh process whether the switch is on by now — at most every 2 s (this
    /// runs once a second while the welcome sheet is open, and on every return to the app).
    private func checkScreenRecordingSwitch() {
        guard !screenRecordingCheckRunning, Date().timeIntervalSince(screenRecordingCheckedAt) >= 2 else { return }
        screenRecordingCheckRunning = true
        Permissions.screenRecordingSwitchedOn { [weak self] on in
            guard let self else { return }
            self.screenRecordingCheckRunning = false
            self.screenRecordingCheckedAt = Date()
            guard on != self.screenRecordingNeedsRestart, !self.permissionsHeldForSnapshot else { return }
            self.screenRecordingNeedsRestart = on
            Log.app.notice("screen recording: \(on ? "switched on in System Settings, a restart is needed" : "switched off again", privacy: .public)")
        }
    }

    /// "Restart" in the screen picker: the permission works from the next launch.
    func restartForScreenRecording() {
        Relaunch.now(reason: "screen recording permission")
    }

    /// Dev run only: show the sheet as it looks in a state this Mac is not in.
    func holdPermissionsForSnapshot(microphone: Permissions.Microphone? = nil,
                                    systemAudio: Permissions.SystemAudio, checking: Bool = false,
                                    unanswered: Bool = false,
                                    screen: (asked: Bool, needsRestart: Bool)? = nil) {
        permissionsHeldForSnapshot = true
        if let microphone { microphoneAccess = microphone }
        // Screen recording as missing — what the screen picker then shows (`ScreenPickerView`).
        if let screen {
            screenRecordingAllowed = false
            screenRecordingAsked = screen.asked
            screenRecordingNeedsRestart = screen.needsRestart
        }
        self.systemAudio = systemAudio
        systemAudioChecking = checking
        systemAudioUnanswered = unanswered
        systemAudioCheckFailed = false
    }

    // MARK: - Dev: pictures for the site

    /// The one way the list of recordings reaches the disk — never while a dev run holds made-up
    /// recordings (`holdForSnapshot`): the real `recordings.json` must not end up with them.
    private func saveList(_ list: [Recording]) {
        guard !heldForSnapshot else { return }
        store.save(list)
    }

    /// A dev run draws the main window for the site with made-up recordings and a made-up call
    /// (`SelfTest.runSiteShots`). While held: the list is never saved, no file is renamed or
    /// deleted, and the call detector's news is not taken — a real call that begins meanwhile
    /// changes nothing here. Only a dev run that quits afterwards holds anything.
    private(set) var heldForSnapshot = false
    /// The model lines of the welcome sheet and the window, held at a dev run's values.
    private(set) var modelsHeldForSnapshot = false

    func holdForSnapshot(recordings made: [Recording], statuses: [UUID: TranscriptStatus],
                         recordingFor seconds: TimeInterval?) {
        heldForSnapshot = true
        monitor.onChange = nil
        monitor.onQuiet = nil
        recordings = made
        transcriptStatus = statuses
        lastErrorText = nil
        isCallQuiet = false
        isPaused = false
        isMeetingActive = seconds != nil
        isRecording = seconds != nil
        elapsed = seconds ?? 0
    }

    func holdModelsForSnapshot(speech: ModelSetup.Phase, names: NameModelSetup.Phase) {
        modelsHeldForSnapshot = true
        speechModel = speech
        nameModel = names
    }

    /// The sheet's "Allow…" for the microphone: macOS's prompt, or its settings once refused.
    func requestMicrophone() {
        switch Permissions.microphone {
        case .allowed: refreshPermissions()
        case .notAsked: Permissions.requestMicrophone { [weak self] _ in self?.refreshPermissions() }
        case .denied: Permissions.openSettings(.microphone)
        }
    }

    /// The screen picker's "Allow…" / "Open Settings…" for screen recording (videos only).
    func requestScreenRecording() {
        Permissions.requestScreenRecording()
        refreshPermissions()
    }

    /// The sheet's "Allow…" for system audio: macOS's question comes with the check (once per app);
    /// once refused, System Settings — the list "System Audio Recording Only" is in the pane of
    /// screen recording — and the check runs again on the way back (`didBecomeActive`).
    func requestSystemAudio() {
        if systemAudio == .denied {
            Permissions.openSettings(.screenRecording)
        } else {
            checkSystemAudio()
        }
    }

    /// Runs `SystemAudioCheck` off the main thread: up to a minute while macOS's question is up.
    func checkSystemAudio() {
        guard !systemAudioChecking, !permissionsHeldForSnapshot else { return }
        systemAudioChecking = true
        systemAudioUnanswered = false
        systemAudioCheckFailed = false
        DispatchQueue.global(qos: .userInitiated).async {
            let result = SystemAudioCheck.run()
            DispatchQueue.main.async { MainActor.assumeIsolated { AppState.shared.systemAudioChecked(result) } }
        }
    }

    private func systemAudioChecked(_ result: SystemAudioCheck.Result) {
        systemAudioChecking = false
        let asked = result.waited >= 1 ? String(format: "macOS asked (%.0f s)", result.waited) : "macOS did not ask"
        Log.app.notice("system audio check: \(result.verdict.rawValue, privacy: .public), \(asked, privacy: .public) — \(result.detail, privacy: .public)")
        guard !permissionsHeldForSnapshot else { return }
        switch result.verdict {
        case .allowed: systemAudio = .allowed
        case .refused: systemAudio = .denied
        // Not refused: macOS asks again next time.
        case .unanswered: systemAudio = .notAsked; systemAudioUnanswered = true
        // Nothing learned: what was known stays.
        case .failed: systemAudioCheckFailed = true
        }
        Permissions.systemAudio = systemAudio
    }

    /// A recording through a tap got none of the Mac's sound, or could not start. Silence — or
    /// macOS keeps the sound from the app now (switched off in System Settings since): the check
    /// tells, a few seconds on, once the call's devices have settled (headphones leave their call
    /// mode). Only where it was allowed: there macOS has its answer and the check brings no
    /// question; one not answered yet came up with the recording itself.
    private func verifySystemAudioSoon() {
        guard systemAudio == .allowed, !permissionsHeldForSnapshot, !SelfTest.isRunning else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isRecording, self.systemAudio == .allowed else { return }
                self.checkSystemAudio()
            }
        }
    }

    /// A recording through a tap heard the Mac's sound: whatever the last check said, it is allowed.
    private func systemAudioHeard() {
        guard systemAudio != .allowed, !permissionsHeldForSnapshot else { return }
        Log.app.notice("system audio: a recording heard the Mac's sound — allowed")
        systemAudio = .allowed
        Permissions.systemAudio = .allowed
    }

    // MARK: - Open at login

    /// A new install sitting in the Applications folder gets "Open at login" switched on, once: the
    /// welcome sheet says so with the switch right there, and macOS announces it too. An install
    /// that already has recordings keeps what it had — an update changes nothing without being asked.
    private func offerOpenAtLoginOnce() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.loginItemOfferedKey) else { return }
        defaults.set(true, forKey: Self.loginItemOfferedKey)
        guard recordings.isEmpty, loginItem == .off, LoginItem.isInApplicationsFolder else { return }
        setOpensAtLogin(true)
    }

    func refreshLoginItem() {
        let now = LoginItem.state
        guard now != loginItem else { return }
        loginItem = now
        Log.app.notice("open at login now: \(String(describing: now), privacy: .public)")
    }

    /// The switch in the welcome sheet and in Settings.
    func setOpensAtLogin(_ on: Bool) {
        do {
            try LoginItem.set(on)
            loginItemError = nil
        } catch {
            loginItemError = error.localizedDescription
            Log.app.error("open at login: couldn't switch \(on ? "on" : "off", privacy: .public): \(error.logCode, privacy: .public) \(String(describing: error), privacy: .public)")
        }
        refreshLoginItem()
    }

    /// Listen to the model setup, then run it — again every minute while it fails (offline at
    /// first launch, a dropped connection), so the download resumes on its own once back online.
    /// Recordings that failed meanwhile for want of the model are transcribed once it's there.
    private func startSpeechModelSetup() {
        Task {
            await ModelSetup.shared.observe { phase in
                await MainActor.run { AppState.shared.speechModelChanged(phase) }
            }
            var phase = await ModelSetup.shared.run()
            var failedOnce = false
            while case .failed = phase {
                failedOnce = true
                try? await Task.sleep(for: .seconds(60))
                phase = await ModelSetup.shared.run()
            }
            if failedOnce { retryFailedTranscripts() }
        }
    }

    /// The speech model's download is over (it is being prepared, or ready): the line is free for
    /// the name model's 2.5 GB. Not before — the smaller download that transcripts need goes first.
    private func speechModelChanged(_ phase: ModelSetup.Phase) {
        guard !modelsHeldForSnapshot else { return }
        speechModel = phase
        switch phase {
        case .preparing, .ready: if findsNames { startNameModelSetup() }
        case .checking, .downloading, .failed: break
        }
    }

    /// Once per launch: listen to the name model's setup and run it, again every minute while it
    /// fails (no connection, no room on the disk).
    private func startNameModelSetup() {
        guard findsNames, !nameModelSetupStarted else { return }
        nameModelSetupStarted = true
        Task {
            await NameModelSetup.shared.observe { phase in
                await MainActor.run {
                    if !AppState.shared.modelsHeldForSnapshot { AppState.shared.nameModel = phase }
                }
            }
            var phase = await NameModelSetup.shared.run()
            // Tried again every minute after a failure — for as long as names are wanted.
            while case .failed = phase, findsNames {
                try? await Task.sleep(for: .seconds(60))
                guard findsNames else { break }
                phase = await NameModelSetup.shared.run()
            }
            // Switched off while it kept failing: switching on again starts over.
            if case .failed = phase { nameModelSetupStarted = false }
        }
    }

    /// "Retry" next to a failed name-model download.
    func retryNameModel() {
        Task { await NameModelSetup.shared.run() }
    }

    private func retryFailedTranscripts() {
        let failed = recordings.filter {
            if case .failed = transcriptStatus[$0.id] { return true } else { return false }
        }
        guard !failed.isEmpty else { return }
        Log.transcribe.notice("speech models ready — retrying \(failed.count) failed transcript(s)")
        failed.forEach(retryTranscript)
    }

    /// "Retry" next to a failed download: now instead of within the minute.
    func retrySpeechModel() {
        Task { await ModelSetup.shared.run() }
    }

    /// A license key has just been taken. If a call is going on that was being passed over, it
    /// is picked up now — the person has just paid for exactly that.
    private func licenseEntered() {
        // (Not in a dev run: it records no call by itself — see `handleCallChange`.)
        if autoCapture, isMeetingActive, !isRecording, !userStoppedCurrentCall, !SelfTest.isRunning {
            startRecording(byUser: false)
        }
    }

    /// A restart right now would cost nothing and nobody would see it: the app is neither
    /// recording nor in a call, makes no transcript, downloads no model, and none of its windows
    /// is on the screen. What the updater waits for before it restarts the app unasked.
    var canRestartUnnoticed: Bool {
        guard canRestartWhenAsked, !isCallQuiet, !setupVisible, !screenPickerVisible, !isSavingDiagnostics,
              !playback.isVisible, speechModel == .ready, !transcriptStatus.values.contains(.running) else { return false }
        switch nameModel {
        case .downloading, .verifying: return false
        case .waiting, .ready, .failed: break
        }
        return !NSApp.windows.contains { $0.isVisible && $0.canBecomeMain }
    }

    /// "Restart to Update" may go ahead: nothing that cannot be picked up again is going on.
    /// (A transcript in progress is started over after the restart; a download resumes.)
    var canRestartWhenAsked: Bool { !isRecording && !isMeetingActive && importsRunning == 0 }

    /// Finalize and save an in-progress recording before the app terminates.
    /// Synchronous (the writer is flushed and the file closed) so the `.m4a` is
    /// valid by the time the process exits. Safe to call when not recording.
    func saveBeforeTerminating() {
        // A call whose recording was stopped by hand is still going on: seen now, for the next run
        // (and written out at once — the process is about to go).
        if isMeetingActive, userStoppedCurrentCall, !isRecording {
            keepStoppedCall()
            UserDefaults.standard.synchronize()
        }
        guard isRecording else { return }
        Log.app.notice("saving recording before termination")
        stopRecording(userInitiated: true, terminating: true)
    }

    func availableInputDevices() -> [AudioDevices.InputDevice] { AudioDevices.inputDevices() }

    func delete(_ recording: Recording) {
        guard !heldForSnapshot else { return }
        // Освободить плеер до перемещения файла в Корзину.
        playback.stopIfActive(recording.id)
        store.deleteFile(for: recording)
        recordings.removeAll { $0.id == recording.id }
        transcriptStatus[recording.id] = nil
        saveList(recordings)
        Task { [transcriptionQueue] in await transcriptionQueue?.stop(recording.id) }
    }

    /// Переименование записи: подобрать уникальное имя, перенести аудиофайл и
    /// обновить манифест — имя в UI и имя файла остаются идентичными. No-op, если
    /// имя пустое/без изменений или перенос файла не удался. Если запись играет в
    /// плеере, воспроизведение сперва останавливается (её файл сейчас переедет).
    func rename(_ recording: Recording, to rawName: String) {
        guard !heldForSnapshot else { return }
        let otherNames = recordings.compactMap { $0.id == recording.id ? nil : $0.name }
        guard let resolved = store.resolveRename(recording, to: rawName, otherNames: otherNames) else { return }
        playback.stopIfActive(recording.id)
        // All three files live in the recording's own folder (default or per-source).
        let folder = recording.folderPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
        guard store.moveFile(from: recording.fileName, to: resolved.fileName, in: folder) else { return }
        // Keep the transcript and video file names in lockstep with the recording.
        store.moveTranscript(fromAudioFileName: recording.fileName, toAudioFileName: resolved.fileName,
                             in: folder)
        store.moveVideo(fromAudioFileName: recording.fileName, toAudioFileName: resolved.fileName,
                        in: folder)
        guard let idx = recordings.firstIndex(where: { $0.id == recording.id }) else { return }
        recordings[idx].name = resolved.name
        recordings[idx].fileName = resolved.fileName
        if recordings[idx].videoFileName != nil {
            recordings[idx].videoFileName = store.videoFileName(forAudioFileName: resolved.fileName)
        }
        saveList(recordings)
    }

    // MARK: - Internals

    /// Consecutive in-place capture restarts after stream errors, without a healthy
    /// stretch between them. Caps a tight fail→restart→fail loop (e.g. permission
    /// revoked mid-call) so it can't spin; forgiven once capture runs healthily again.
    private var consecutiveStreamRestarts = 0
    private let maxConsecutiveStreamRestarts = 3
    /// Recorded time at the previous stream error — the "healthy stretch" reference.
    private var recordedTimeAtLastStreamError: TimeInterval = 0

    /// The system killed the capture stream mid-recording (e.g. macOS's low-disk
    /// purge stops every ScreenCaptureKit stream in the OS). Resume capture into
    /// the SAME file and manifest entry instead of finalizing and starting a new
    /// recording — one meeting must not turn into several list entries. This
    /// applies regardless of auto-capture policy: we are continuing a recording
    /// that is already running, not starting a new one.
    private func handleStreamError() {
        guard isRecording, let recorder else { return }
        // A capture that ran a healthy while since the previous error is a fresh
        // transient failure, not a restart loop — forgive the earlier count.
        let now = currentRecordedTime()
        if now - recordedTimeAtLastStreamError > 30 { consecutiveStreamRestarts = 0 }
        recordedTimeAtLastStreamError = now

        guard consecutiveStreamRestarts < maxConsecutiveStreamRestarts else {
            Log.record.error("capture failed \(self.maxConsecutiveStreamRestarts)× in a row — stopping")
            stopRecording(userInitiated: false)
            lastErrorText = tr("Recording kept stopping (the audio stream failed repeatedly). What was captured so far is saved. Start again when ready.")
            consecutiveStreamRestarts = 0
            return
        }
        consecutiveStreamRestarts += 1
        Log.record.notice("capture died — resuming into the same file (attempt \(self.consecutiveStreamRestarts)/\(self.maxConsecutiveStreamRestarts))")
        do {
            try recorder.restartCapture()
        } catch {
            Log.record.error("couldn't resume capture: \(String(describing: error), privacy: .public)")
            stopRecording(userInitiated: false)
            lastErrorText = tr("Recording stopped (the audio stream couldn't be restored). What was captured so far is saved. Start again when ready.")
        }
    }

    private func handleCallChange(_ inCall: Bool, source: MeetingSource?) {
        isMeetingActive = inCall
        activeMeetingName = source?.name
        activeMeetingSourceID = source?.id
        if inCall {
            Log.detect.notice("meeting started: \(source?.id ?? "unknown", privacy: .public)")
            // The first call this run finds: is it the one whose recording was stopped by hand
            // just before the app was restarted?
            var stoppedBeforeTheRestart = false
            if let stopped = stoppedBeforeRestart {
                stoppedBeforeRestart = nil
                if let id = source?.id, stopped.isStill(source: id, launched: launchedAt, now: Date()) {
                    userStoppedCurrentCall = true
                    stoppedBeforeTheRestart = true
                    keepStoppedCall()
                } else {
                    forgetStoppedCall()
                }
            }
            if SelfTest.isRunning {
                // A dev run shares the real folders and the real list. 2026-11-18: runs that only
                // drew windows picked up the call that was going on — one whose recording the
                // owner had stopped by hand — and left two recordings of a few seconds each.
                Log.detect.notice("a dev run — it records no call by itself")
            } else if autoCapture, !isRecording, !userStoppedCurrentCall {
                startRecording(byUser: false)
            } else if !autoCapture {
                Log.detect.notice("auto-capture is off — not recording")
            } else if userStoppedCurrentCall {
                Log.detect.notice("stopped by the user for this call\(stoppedBeforeTheRestart ? ", before the app was restarted" : "", privacy: .public) — not restarting")
            }
        } else {
            Log.detect.notice("meeting ended")
            userStoppedCurrentCall = false
            forgetStoppedCall()
            if isRecording { stopRecording(userInitiated: false) }
            isCallQuiet = false
        }
    }

    /// The call went quiet (`true`) or came back (`false`). Only matters while recording: the
    /// recorder holds the audio and either writes it on or drops it at the stop.
    private func handleCallQuiet(_ quiet: Bool) {
        if quiet {
            Log.detect.notice("call went quiet — waiting up to \(Int(self.monitor.stopGrace))s for it to come back")
        }
        guard isRecording, let recorder else { isCallQuiet = false; return }
        if quiet {
            isCallQuiet = true
            recorder.hold()
        } else {
            isCallQuiet = false
            let held = recorder.releaseHold()
            Log.detect.notice("call came back after \(Int(held.rounded()))s — kept in the same recording")
        }
    }

    // MARK: - Per-source folders

    /// One configured "this source → this folder" rule, for the Settings list.
    struct FolderRule: Identifiable {
        let source: MeetingSource
        let folder: URL
        var id: String { source.id }
    }

    /// Existing rules in registry order — for Settings.
    var folderRules: [FolderRule] {
        MeetingSources.all.compactMap { source in
            sourceFolders[source.id].map { FolderRule(source: source, folder: $0) }
        }
    }

    /// Sources that have no rule yet — the "add a rule" picker.
    var sourcesWithoutFolder: [MeetingSource] {
        MeetingSources.all.filter { sourceFolders[$0.id] == nil }
    }

    /// Set (or, with nil, clear) the folder for one source. Applies to recordings
    /// started from now on; files already on disk are never moved.
    func setFolder(_ folder: URL?, for sourceID: String) {
        SourceFolders.set(folder, for: sourceID)
        sourceFolders = SourceFolders.all()
    }

    /// Where a recording about to start should be written, plus a warning to show
    /// if its rule had to be dropped. A rule that can't be created, reached or
    /// written to falls back to the default folder — a stale rule (unmounted disk,
    /// deleted folder) must never cost the recording itself.
    private func resolveDestinationFolder() -> (folder: URL?, warning: String?) {
        guard let sourceID = activeMeetingSourceID, let folder = sourceFolders[sourceID] else {
            return (nil, nil)
        }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            guard fm.isWritableFile(atPath: folder.path) else { throw CocoaError(.fileWriteNoPermission) }
            return (folder, nil)
        } catch {
            Log.record.error("folder rule for \(sourceID, privacy: .public) unusable (\(folder.path, privacy: .private)): \(error.logCode, privacy: .public) \(String(describing: error), privacy: .private) — recording to the default folder")
            let app = activeMeetingName ?? sourceID
            return (nil, tr("Couldn't write to the folder set for {} ({}), so this recording goes to the default folder.", app, folder.path))
        }
    }

    /// Recompute the detector's watched sources from the two Settings toggles.
    private func applyEnabledSources() {
        monitor.enabledSources = MeetingSources.enabled(apps: detectMeetingApps, browsers: detectBrowserMeetings)
    }

    private func startElapsedTimer() {
        elapsedTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isRecording else { return }
                self.elapsed = self.currentRecordedTime()
            }
        }
        elapsedTimer = timer
    }

    private func stopElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
    }

    private func handleTerminate() {
        if isRecording { stopRecording(userInitiated: false) }
    }
}
