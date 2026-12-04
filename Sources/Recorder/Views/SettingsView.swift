import SwiftUI
import AppKit
import RecorderLogic
import RecorderTranscription

struct SettingsView: View {
    @Environment(AppState.self) private var app
    @State private var devices: [AudioDevices.InputDevice] = []
    /// Source picked in the "add a rule" row, waiting for a folder to be chosen.
    @State private var pendingSourceID: String?
    @State private var showsLicenses = false
    @State private var microphoneTest = MicrophoneTest()
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        @Bindable var app = app
        @Bindable var updater = app.updater
        Form {
            Section("General") {
                HStack {
                    LabelWithNote("Open at login", note: app.loginItem.caption(error: app.loginItemError))
                    Spacer(minLength: Layout.trailingGap)
                    OpenAtLoginSwitch()
                }
            }

            Section("Auto-detect meetings in") {
                Toggle(isOn: $app.detectMeetingApps) {
                    LabelWithNote("Meeting apps", note: "Slack, Zoom, Microsoft Teams, Webex, Discord, Telegram, etc.")
                }
                Toggle(isOn: $app.detectBrowserMeetings) {
                    LabelWithNote("Browsers", note: "Google Meet, Zoom Web and other calls in browser tabs (Chrome, Safari, Arc, etc.)")
                }

                Text("Auto-capture (in the main window) is the master switch. These choose what it looks for. A browser tab can't be told apart by site, so browser detection is all-or-nothing.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Recording folders") {
                ForEach(app.folderRules) { rule in
                    HStack(spacing: Layout.space2) {
                        Text(rule.source.name)
                        Spacer(minLength: Layout.trailingGap)
                        Text(rule.folder.path)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.head)
                            .help(rule.folder.path)
                        Button("Change…") { chooseFolder(for: rule.source, current: rule.folder) }
                        Button {
                            NSWorkspace.shared.open(rule.folder)
                        } label: {
                            Image(systemName: "folder")
                        }
                        .help("Show the folder in Finder")
                        Button {
                            app.setFolder(nil, for: rule.source.id)
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .help("Remove: new recordings from this app go to the default folder again")
                    }
                }

                if !app.sourcesWithoutFolder.isEmpty {
                    // Picking an app opens the folder chooser straight away — one step,
                    // not "pick, then press another button".
                    Picker("Add folder for", selection: $pendingSourceID) {
                        Text("Choose an app…").tag(String?.none)
                        ForEach(app.sourcesWithoutFolder) { source in
                            Text(source.name).tag(String?.some(source.id))
                        }
                    }
                    .onChange(of: pendingSourceID) { _, selected in
                        guard let id = selected,
                              let source = app.sourcesWithoutFolder.first(where: { $0.id == id })
                        else { return }
                        // Snap the picker back to the placeholder either way (chosen or
                        // cancelled); the row is an action, not a stored selection.
                        pendingSourceID = nil
                        DispatchQueue.main.async { chooseFolder(for: source, current: nil) }
                    }
                }

                Text("Recordings started by an app with no rule go to the default folder. Audio, transcript and video of one recording always stay together. A rule for a browser covers that whole browser: CoreAudio can't tell which site is in the tab. Changing a rule affects new recordings only; files already on disk stay where they are.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Transcripts") {
                SpeechModelRow()

                TextField("Your name", text: $app.ownerName, prompt: Text("Optional"))

                Text("Your own voice is shown as “Me” in the language of the call (“Я” in Russian), or by this name if you give one.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle(isOn: $app.findsNames) {
                    LabelWithNote("Names of other people", note: Self.namesCaption)
                }

                TranscriptOptionsRows(autoTranscribe: $app.autoTranscribe, deleteAfterDays: $app.deleteOldAfterDays,
                                      dueNow: app.deleteOldAfterDays == 0 ? 0 : app.oldRecordingsDue().count)
            }

            Section("Recording") {
                Picker("Microphone (your voice)", selection: $app.selectedMicrophoneUID) {
                    Text("System default").tag(String?.none)
                    ForEach(devices) { device in
                        Text(device.name).tag(String?.some(device.id))
                    }
                    if let uid = app.selectedMicrophoneUID, !devices.contains(where: { $0.id == uid }) {
                        Text("Saved device (currently unavailable)").tag(String?.some(uid))
                    }
                }

                MicrophoneTestRow(test: microphoneTest, toggle: toggleMicrophoneTest)

                Text("The other side (system output) is always recorded. This only picks the device for your own voice (useful if your call app uses a virtual microphone). Applies to new recordings.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Button("Refresh device list") {
                    devices = app.availableInputDevices()
                }
            }

            Section("Help") {
                HStack {
                    LabelWithNote("Diagnostics", note: "One file to send when something goes wrong: the app’s log, its crash reports and what is set up on this Mac. No audio, no transcripts, no names of recordings.")
                    Spacer(minLength: Layout.trailingGap)
                    if app.isSavingDiagnostics {
                        ProgressView().controlSize(.small)
                    }
                    Button("Save…") { app.saveDiagnostics() }
                        .disabled(app.isSavingDiagnostics)
                }
            }

            // Only in a copy that is sold: a build from source has neither a trial nor a license.
            if app.license.standing != .notSold {
                Section("License") {
                    LicenseRow()
                }
            }

            Section("Updates") {
                Toggle(isOn: $updater.automatic) {
                    LabelWithNote("Update automatically", note: "\(AppInfo.name) looks for a new version every 30 minutes and installs it when you are away from the Mac. Nothing about you or your recordings is sent.")
                }
                .disabled(updater.isOff)
                UpdateStatusRow()
            }

            Section {
                LabeledContent("Version") {
                    // Selectable, so it can be copied into a bug report as is.
                    Text(AppInfo.display)
                        .textSelection(.enabled)
                        .foregroundStyle(.secondary)
                }
                LabeledContent("Libraries and models inside") {
                    Button("Acknowledgements…") { showsLicenses = true }
                }
            }
        }
        .formStyle(.grouped)
        // Taller/wider than before: the folder-rules section adds a row per rule
        // plus the "add" row, and folder paths need horizontal room; "General" on top.
        .frame(width: 520, height: 640)
        .onAppear {
            devices = app.availableInputDevices()
            app.refreshLoginItem()
        }
        // The test is the window's: closed, it stops (told twice: `.onDisappear` alone is not sure
        // for a window that reopens). Another microphone picked: the test moves to it.
        .onDisappear { microphoneTest.stop() }
        .background(WindowClose { [microphoneTest] in microphoneTest.stop() })
        .onChange(of: app.selectedMicrophoneUID) { _, picked in
            microphoneTest.message = nil
            if microphoneTest.isRunning { microphoneTest.start(deviceID: picked) }
        }
        .sheet(isPresented: $showsLicenses) {
            LicensesView()
        }
    }

    /// What the names model does and what it costs — and, on a Mac without room for it, why it
    /// is off until switched on.
    static var namesCaption: String {
        let base = "People get their names where the conversation shows them: someone calls them by name and they answer. Everyone else stays “Speaker N”. Worked out on this Mac by a local model: a \(NameModelSetup.downloadSize) download, and over 3 GB of memory while it works, after each call. Nothing is sent anywhere. Applies to new transcripts."
        return MemoryUse.roomForNames() ? base
            : base + " Off unless you switch it on: this Mac has \(MemoryUse.gigabytesOfThisMac) GB of memory."
    }

    /// "Test" / "Stop" by the microphone picker. Never the first thing that asks macOS for the
    /// microphone: not allowed yet, the click leads to the setup sheet, which says what the
    /// microphone is for and asks (invariant 2).
    private func toggleMicrophoneTest() {
        if microphoneTest.isRunning {
            microphoneTest.stop()
        } else if Permissions.microphone == .allowed {
            microphoneTest.start(deviceID: app.selectedMicrophoneUID)
        } else {
            microphoneTest.message = nil
            app.setupVisible = true
            openWindow(id: "main")
        }
    }

    /// Ask for a folder and store it as this source's rule. Cancel = no change.
    private func chooseFolder(for source: MeetingSource, current: URL?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = "Where should recordings from \(source.name) go?"
        if let current { panel.directoryURL = current }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        app.setFolder(url, for: source.id)
    }
}

/// "Test" under the microphone picker: the button, and beside it the level while the test runs, or
/// what went wrong. The words are the Windows app's (`microphone.js`).
struct MicrophoneTestRow: View {
    let test: MicrophoneTest
    let toggle: () -> Void

    var body: some View {
        HStack(spacing: Layout.trailingGap) {
            Button(test.isRunning ? "Stop" : "Test", action: toggle)
            if test.isRunning {
                ProgressView(value: test.level)
                    .accessibilityLabel("Microphone level")
                    .accessibilityValue("\(Int((test.level * 100).rounded())) percent")
            } else if let message = test.message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// Says when the window it sits in closes (`NSWindow.willCloseNotification` of that very window).
private struct WindowClose: NSViewRepresentable {
    let closed: @MainActor () -> Void

    func makeNSView(context: Context) -> NSView { Watcher(closed: closed) }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class Watcher: NSView {
        private let closed: @MainActor () -> Void
        private var token: NSObjectProtocol?

        init(closed: @escaping @MainActor () -> Void) {
            self.closed = closed
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let token { NotificationCenter.default.removeObserver(token) }
            token = window.map { window in
                NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [closed] _ in
                    MainActor.assumeIsolated { closed() }
                }
            }
        }

        deinit {
            if let token { NotificationCenter.default.removeObserver(token) }
        }
    }
}

/// The speech model in Settings: the state the window's line already follows (`AppState.speechModel`),
/// here always shown, with a bar. Reads the state only; the app never loads the model (invariant 22).
/// The Windows app's Settings says the same words (`models.rs`, `line`).
private struct SpeechModelRow: View {
    @Environment(AppState.self) private var app

    struct Line: Equatable {
        var text: String
        /// nil with `bar`: a bar that doesn't know how far it is.
        var progress: Double?
        var bar: Bool
        var failed: Bool
    }

    static func line(_ phase: ModelSetup.Phase) -> Line {
        switch phase {
        case .checking: return Line(text: "Checking…", progress: nil, bar: true, failed: false)
        case .downloading(let share):
            let text = share.map { "Downloading: \(Int($0 * 100))% of \(ModelSetup.downloadMegabytes) MB" }
                ?? "Downloading (\(ModelSetup.downloadMegabytes) MB)…"
            return Line(text: text, progress: share, bar: true, failed: false)
        case .preparing: return Line(text: "Getting ready…", progress: nil, bar: true, failed: false)
        case .ready: return Line(text: "Ready · Whisper large-v3-turbo", progress: nil, bar: false, failed: false)
        case .failed:
            return Line(text: "Speech recognition isn’t downloaded yet. No internet?", progress: nil, bar: false, failed: true)
        }
    }

    var body: some View {
        let line = Self.line(app.speechModel)
        HStack(alignment: .top, spacing: Layout.trailingGap) {
            VStack(alignment: .leading, spacing: Layout.noteSpacing) {
                Text("Speech recognition")
                Text(line.text)
                    .font(.caption)
                    .foregroundStyle(line.failed ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                if line.bar {
                    if let progress = line.progress {
                        ProgressView(value: progress)
                    } else {
                        ProgressView().progressViewStyle(.linear)
                    }
                }
            }
            // The bar runs to the row's right edge, as the switches below end there.
            .frame(maxWidth: .infinity, alignment: .leading)
            if line.failed {
                Button("Retry") { app.retrySpeechModel() }
            }
        }
    }
}

/// What the updater is doing, in a line, and the one thing there is to press (`Updater.Status`).
private struct UpdateStatusRow: View {
    @Environment(AppState.self) private var app

    var body: some View {
        let line = Self.line(app.updater.status, lastChecked: app.updater.lastChecked,
                             automatic: app.updater.automatic, canRestart: app.canRestartWhenAsked)
        HStack {
            VStack(alignment: .leading, spacing: Layout.noteSpacing) {
                Text(line.title)
                if let detail = line.detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: Layout.trailingGap)
            if line.working {
                ProgressView().controlSize(.small)
            }
            switch line.button {
            case .check(let label):
                Button(label) { app.updater.checkNow() }
            case .restart:
                Button("Restart to Update") { app.updater.installNow() }
                    .disabled(!app.canRestartWhenAsked)
            case .none:
                EmptyView()
            }
        }
    }

    enum Action: Equatable {
        case none
        case check(String)
        case restart
    }

    struct Line: Equatable {
        var title: String
        var detail: String?
        var working = false
        var button = Action.none
    }

    static func line(_ status: Updater.Status, lastChecked: Date?, automatic: Bool, canRestart: Bool) -> Line {
        let name = AppInfo.name
        let again = automatic ? " \(name) tries again by itself." : ""
        switch status {
        case .off(.notARelease):
            return Line(title: "Updates are off", detail: "This copy was built from source.")
        case .off(.translocated):
            return Line(title: "Updates are off", detail: "Move \(name) to the Applications folder and open it from there.")
        case .off(.folderLocked):
            return Line(title: "Updates are off",
                        detail: "\(name) can’t change the folder it is in. Move it to a folder of your own, or download new versions from the site.")
        case .idle:
            guard let lastChecked else { return Line(title: "Not checked yet", button: .check("Check Now")) }
            return Line(title: "\(name) is up to date",
                        detail: "Checked \(lastChecked.formatted(date: .abbreviated, time: .shortened)).",
                        button: .check("Check Now"))
        case .checking:
            return Line(title: "Checking for updates…", working: true)
        case .downloading(let version):
            return Line(title: "Downloading version \(version)…", working: true)
        case .ready(let version, let notes):
            let when = !canRestart ? "It can be installed after the call."
                : automatic ? "It installs itself when you are away from the Mac, or now if you restart."
                : "It is installed when you restart \(name) from here."
            return Line(title: "Version \(version) is ready", detail: [notes, when].compactMap { $0 }.joined(separator: " "),
                        button: .restart)
        case .installing(let version):
            return Line(title: "Installing version \(version)…", working: true)
        case .failed(.noConnection):
            return Line(title: "Couldn’t check for updates", detail: "The site didn’t answer." + again, button: .check("Try Again"))
        case .failed(.notOurs):
            return Line(title: "The update didn’t pass its checks", detail: "Nothing was installed." + again,
                        button: .check("Try Again"))
        case .failed(.notInstalled):
            return Line(title: "The update couldn’t be installed", detail: "The version you have keeps working." + again,
                        button: .check("Try Again"))
        case .failed(.rolledBack(let version)):
            return Line(title: "Version \(version) didn’t start on this Mac",
                        detail: "The version you had is back. The next one is tried when it comes out.",
                        button: .check("Check Now"))
        }
    }
}

/// "Transcribe automatically" and "Delete old recordings" (Settings → Transcripts). Takes its values
/// as bindings, so a dev run draws it switched on without touching the real settings
/// (`SelfTest.runSnapshots`). The Windows app's Settings says the same words (`settings.html`).
struct TranscriptOptionsRows: View {
    @Binding var autoTranscribe: Bool
    /// 0 = off (`AppState.deleteOldAfterDays`).
    @Binding var deleteAfterDays: Int
    /// How many recordings are older than that now (`AppState.oldRecordingsDue`).
    let dueNow: Int

    var body: some View {
        Toggle(isOn: $autoTranscribe) {
            LabelWithNote("Transcribe automatically", note: "Each recording is transcribed when it ends. Off: click Transcribe in its row. Transcribing keeps the processor busy for a\u{00A0}while.")
        }

        Toggle(isOn: Binding(get: { deleteAfterDays != 0 },
                             set: { deleteAfterDays = $0 ? OldRecordings.ages[0] : 0 })) {
            LabelWithNote("Delete old recordings", note: caption)
        }

        if deleteAfterDays != 0 {
            Picker("Older than", selection: $deleteAfterDays) {
                ForEach(OldRecordings.ages, id: \.self) { Text("\($0) days").tag($0) }
            }
        }
    }

    private var caption: String {
        let days = deleteAfterDays == 0 ? OldRecordings.ages[0] : deleteAfterDays
        let what = "Moves recordings and transcripts older than \(days) days to the\u{00A0}Trash."
        guard deleteAfterDays != 0, dueNow > 0 else { return what }
        let count = dueNow == 1 ? "1 recording is" : "\(dueNow) recordings are"
        return what + " \(count) that old now: they go within the\u{00A0}hour."
    }
}
