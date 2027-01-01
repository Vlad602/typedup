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

    var body: some View {
        @Bindable var app = app
        @Bindable var updater = app.updater
        Form {
            Section(tr("General")) {
                Picker(tr("Language"), selection: Binding(get: { AppLanguage.shared.chosen ?? "" },
                                                          set: { AppLanguage.shared.chosen = $0.isEmpty ? nil : $0 })) {
                    Text(tr("Same as macOS")).tag("")
                    Text(verbatim: "English").tag("en")
                    Text(verbatim: "Русский").tag("ru")
                    Text(verbatim: "Українська").tag("uk")
                }
                HStack {
                    LabelWithNote(tr("Open at login"), note: app.loginItem.caption(error: app.loginItemError))
                    Spacer(minLength: Layout.trailingGap)
                    OpenAtLoginSwitch()
                }
            }

            Section(tr("Auto-detect meetings in")) {
                Toggle(isOn: $app.detectMeetingApps) {
                    LabelWithNote(tr("Meeting apps"), note: tr("Slack, Zoom, Microsoft Teams, Webex, Discord, Telegram, etc."))
                }
                Toggle(isOn: $app.detectBrowserMeetings) {
                    LabelWithNote(tr("Browsers"), note: tr("Google Meet, Zoom Web and other calls in browser tabs (Chrome, Safari, Arc, etc.)"))
                }

                Text(tr("Auto-capture (in the main window) is the master switch. These choose what it looks for. A browser tab can't be told apart by site, so browser detection is all-or-nothing."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section(tr("Recording folders")) {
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
                        Button(tr("Change…")) { chooseFolder(for: rule.source, current: rule.folder) }
                        Button {
                            NSWorkspace.shared.open(rule.folder)
                        } label: {
                            Image(systemName: "folder")
                        }
                        .help(tr("Show the folder in Finder"))
                        Button {
                            app.setFolder(nil, for: rule.source.id)
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .help(tr("Remove: new recordings from this app go to the default folder again"))
                    }
                }

                if !app.sourcesWithoutFolder.isEmpty {
                    // Picking an app opens the folder chooser straight away — one step,
                    // not "pick, then press another button".
                    Picker(tr("Add folder for"), selection: $pendingSourceID) {
                        Text(tr("Choose an app…")).tag(String?.none)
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

                Text(tr("Recordings started by an app with no rule go to the default folder. Audio, transcript and video of one recording always stay together. A rule for a browser covers that whole browser: CoreAudio can't tell which site is in the tab. Changing a rule affects new recordings only; files already on disk stay where they are."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section(tr("Transcripts")) {
                SpeechModelRow()

                TextField(tr("Your name"), text: $app.ownerName, prompt: Text(tr("Optional")))

                Text(tr("Your own voice is shown as “Me” in the language of the call (“Я” in Russian), or by this name if you give one."))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle(isOn: $app.findsNames) {
                    LabelWithNote(tr("Names of other people"), note: Self.namesCaption)
                }

                TranscriptOptionsRows(autoTranscribe: $app.autoTranscribe, deleteAfterDays: $app.deleteOldAfterDays,
                                      dueNow: app.deleteOldAfterDays == 0 ? 0 : app.oldRecordingsDue().count)
            }

            Section(tr("Recording")) {
                Picker(tr("Microphone (your voice)"), selection: $app.selectedMicrophoneUID) {
                    Text(tr("System default")).tag(String?.none)
                    ForEach(devices) { device in
                        Text(device.name).tag(String?.some(device.id))
                    }
                    if let uid = app.selectedMicrophoneUID, !devices.contains(where: { $0.id == uid }) {
                        Text(tr("Saved device (currently unavailable)")).tag(String?.some(uid))
                    }
                }

                Text(tr("The other side (system output) is always recorded. This only picks the device for your own voice (useful if your call app uses a virtual microphone). Applies to new recordings."))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Button(tr("Refresh device list")) {
                    devices = app.availableInputDevices()
                }
            }

            Section(tr("Help")) {
                HStack {
                    LabelWithNote(tr("Diagnostics"), note: tr("One file to send when something goes wrong: the app’s log, its crash reports and what is set up on this Mac. No audio, no transcripts, no names of recordings."))
                    Spacer(minLength: Layout.trailingGap)
                    if app.isSavingDiagnostics {
                        ProgressView().controlSize(.small)
                    }
                    Button(tr("Save…")) { app.saveDiagnostics() }
                        .disabled(app.isSavingDiagnostics)
                }
            }

            // Only in a copy that is sold: a build from source has neither a trial nor a license.
            if app.license.standing != .notSold {
                Section(tr("License")) {
                    LicenseRow()
                }
            }

            Section(tr("Updates")) {
                Toggle(isOn: $updater.automatic) {
                    LabelWithNote(tr("Update automatically"), note: tr("{} looks for a new version every 30 minutes and installs it when you are away from the Mac. Nothing about you or your recordings is sent.", AppInfo.name))
                }
                .disabled(updater.isOff)
                UpdateStatusRow()
            }

            Section {
                LabeledContent(tr("Version")) {
                    // Selectable, so it can be copied into a bug report as is.
                    Text(AppInfo.display)
                        .textSelection(.enabled)
                        .foregroundStyle(.secondary)
                }
                LabeledContent(tr("Libraries and models inside")) {
                    Button(tr("Acknowledgements…")) { showsLicenses = true }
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
        .sheet(isPresented: $showsLicenses) {
            LicensesView()
        }
    }

    /// What the names model does and what it costs — and, on a Mac without room for it, why it
    /// is off until switched on.
    static var namesCaption: String {
        let base = tr("People get their names where the conversation shows them: someone calls them by name and they answer. Everyone else stays “Speaker N”. Worked out on this Mac by a local model: a {} download, and over 3 GB of memory while it works, after each call. Nothing is sent anywhere. Applies to new transcripts.", shownSize(NameModelSetup.downloadSize))
        return MemoryUse.roomForNames() ? base
            : base + " " + tr("Off unless you switch it on: this Mac has {} GB of memory.", MemoryUse.gigabytesOfThisMac)
    }

    /// Ask for a folder and store it as this source's rule. Cancel = no change.
    private func chooseFolder(for source: MeetingSource, current: URL?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = tr("Choose")
        panel.message = tr("Where should recordings from {} go?", source.name)
        if let current { panel.directoryURL = current }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        app.setFolder(url, for: source.id)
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
        case .checking: return Line(text: tr("Checking…"), progress: nil, bar: true, failed: false)
        case .downloading(let share):
            let text = share.map { tr("Downloading: {}% of {} MB", Int($0 * 100), ModelSetup.downloadMegabytes) }
                ?? tr("Downloading ({} MB)…", ModelSetup.downloadMegabytes)
            return Line(text: text, progress: share, bar: true, failed: false)
        case .preparing: return Line(text: tr("Getting ready…"), progress: nil, bar: true, failed: false)
        case .ready: return Line(text: tr("Ready · Whisper large-v3-turbo"), progress: nil, bar: false, failed: false)
        case .failed:
            return Line(text: tr("Speech recognition isn’t downloaded yet. No internet?"), progress: nil, bar: false, failed: true)
        }
    }

    var body: some View {
        let line = Self.line(app.speechModel)
        HStack(alignment: .top, spacing: Layout.trailingGap) {
            VStack(alignment: .leading, spacing: Layout.noteSpacing) {
                Text(tr("Speech recognition"))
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
                Button(tr("Retry")) { app.retrySpeechModel() }
            }
        }
    }
}

/// What the updater is doing, in a line, and the one thing there is to press (`Updater.Status`).
private struct UpdateStatusRow: View {
    @Environment(AppState.self) private var app

    var body: some View {
        let line = Self.line(app.updater.status, lastChecked: app.updater.lastChecked,
                             automatic: app.updater.automatic, canRestart: app.canRestartWhenAsked,
                             importing: app.importsRunning > 0)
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
                Button(tr("Restart to Update")) { app.updater.installNow() }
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

    static func line(_ status: Updater.Status, lastChecked: Date?, automatic: Bool, canRestart: Bool,
                     importing: Bool = false) -> Line {
        let name = AppInfo.name
        let again = automatic ? " " + tr("{} tries again by itself.", name) : ""
        switch status {
        case .off(.notARelease):
            return Line(title: tr("Updates are off"), detail: tr("This copy was built from source."))
        case .off(.translocated):
            return Line(title: tr("Updates are off"), detail: tr("Move {} to the Applications folder and open it from there.", name))
        case .off(.folderLocked):
            return Line(title: tr("Updates are off"),
                        detail: tr("{} can’t change the folder it is in. Move it to a folder of your own, or download new versions from the site.", name))
        case .idle:
            guard let lastChecked else { return Line(title: tr("Not checked yet"), button: .check(tr("Check Now"))) }
            return Line(title: tr("{} is up to date", name),
                        detail: tr("Checked {}.", lastChecked.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: AppLanguage.shared.locale))),
                        button: .check(tr("Check Now")))
        case .checking:
            return Line(title: tr("Checking for updates…"), working: true)
        case .downloading(let version):
            return Line(title: tr("Downloading version {}…", version), working: true)
        case .ready(let version, let notes):
            let when = !canRestart ? (importing ? tr("It can be installed once the file is imported.") : tr("It can be installed after the call."))
                : automatic ? tr("It installs itself when you are away from the Mac, or now if you restart.")
                : tr("It is installed when you restart {} from here.", name)
            return Line(title: tr("Version {} is ready", version), detail: [notes, when].compactMap { $0 }.joined(separator: " "),
                        button: .restart)
        case .installing(let version):
            return Line(title: tr("Installing version {}…", version), working: true)
        case .failed(.noConnection):
            return Line(title: tr("Couldn’t check for updates"), detail: tr("The site didn’t answer.") + again, button: .check(tr("Try Again")))
        case .failed(.notOurs):
            return Line(title: tr("The update didn’t pass its checks"), detail: tr("Nothing was installed.") + again,
                        button: .check(tr("Try Again")))
        case .failed(.notInstalled):
            return Line(title: tr("The update couldn’t be installed"), detail: tr("The version you have keeps working.") + again,
                        button: .check(tr("Try Again")))
        case .failed(.rolledBack(let version)):
            return Line(title: tr("Version {} didn’t start on this Mac", version),
                        detail: tr("The version you had is back. The next one is tried when it comes out."),
                        button: .check(tr("Check Now")))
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
            LabelWithNote(tr("Transcribe automatically"), note: tr("Each recording is transcribed when it ends. Off: click Transcribe in its row. Transcribing keeps the processor busy for a while."))
        }

        Toggle(isOn: Binding(get: { deleteAfterDays != 0 },
                             set: { deleteAfterDays = $0 ? OldRecordings.ages[0] : 0 })) {
            LabelWithNote(tr("Delete old recordings"), note: caption)
        }

        if deleteAfterDays != 0 {
            Picker(tr("Older than"), selection: $deleteAfterDays) {
                ForEach(OldRecordings.ages, id: \.self) { Text(tr("{} days", $0)).tag($0) }
            }
        }
    }

    private var caption: String {
        let days = deleteAfterDays == 0 ? OldRecordings.ages[0] : deleteAfterDays
        let what = tr("Moves recordings and transcripts older than {} days to the Trash.", days)
        guard deleteAfterDays != 0, dueNow > 0 else { return what }
        return what + " " + (dueNow == 1
            ? tr("1 recording is that old now: it goes to the Trash within the hour.")
            : tr("{} recordings are that old now: they go to the Trash within the hour.", dueNow))
    }
}
