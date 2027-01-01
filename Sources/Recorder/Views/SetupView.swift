import SwiftUI
import RecorderLogic
import RecorderTranscription

/// The welcome sheet: what the app needs and why, asked one click at a time — macOS's own prompts
/// come only from these buttons, never unexplained at launch — plus the two downloads: the speech
/// model, then the names model.
/// Opens over the main window at launch while a permission is missing; "Set Up…" in the status
/// card and "Finish Setup…" in the tray menu bring it back.
struct SetupView: View {
    @Environment(AppState.self) private var app

    var body: some View {
        VStack(alignment: .leading, spacing: Layout.sectionSpacing) {
            VStack(alignment: .leading, spacing: Layout.space2) {
                Text(tr("Welcome to {}", AppInfo.name))
                    .font(.system(.title, design: .rounded).weight(.bold))
                Text(tr("{} records your calls by itself and writes down who said what. Recordings and transcripts stay on this Mac.", AppInfo.name))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                // Said up front, where a new user reads — only while the trial is running.
                if case .trial = app.license.standing {
                    Text(tr("Free to try for {} days.", Store.trialDays))
                        .foregroundStyle(.secondary)
                }
            }

            VStack(spacing: 0) {
                SetupRow(icon: "mic.fill", title: tr("Microphone")) {
                    Text(tr("Records your voice."))
                } control: {
                    microphoneControl
                }
                Divider().padding(.leading, setupRowTextInset)
                SetupRow(icon: "speaker.wave.2.fill", title: tr("System Audio")) {
                    Text(systemAudioDetail)
                    if app.systemAudio == .denied, !app.systemAudioChecking {
                        // Back from System Settings the check runs by itself; this is for when it didn't.
                        Button(tr("Switched on? Check again")) { app.checkSystemAudio() }
                            .buttonStyle(.link)
                            .foregroundStyle(.tint)   // the row's secondary grey would hide that it is a link
                    }
                } control: {
                    systemAudioControl
                }
                Divider().padding(.leading, setupRowTextInset)
                SetupRow(icon: "power", title: tr("Open at login")) {
                    Text(app.loginItem.caption(error: app.loginItemError))
                } control: {
                    OpenAtLoginSwitch()
                }
                Divider().padding(.leading, setupRowTextInset)
                SetupRow(icon: "text.bubble.fill", title: tr("Speech recognition")) {
                    modelDetail
                } control: {
                    modelControl
                }
                Divider().padding(.leading, setupRowTextInset)
                SetupRow(icon: "person.2.fill", title: tr("Names in transcripts")) {
                    nameModelDetail
                } control: {
                    nameModelControl
                }
            }
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: Layout.cardRadius, style: .continuous))

            HStack(spacing: Layout.space4) {
                // Whether a call may be recorded is the law of where the user and the others are;
                // the app can't know it, so it says so once, where a new user reads.
                Text(tr("Let people know the call is being recorded. In many places the law requires everyone’s consent."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button(app.needsPermissions ? tr("Later") : tr("Done")) { app.setupVisible = false }
                    .keyboardShortcut(.defaultAction)
                    .controlSize(.large)
            }
        }
        .padding(Layout.margin)
        .frame(width: 470)
        .task {
            // Permissions change in System Settings, outside the app, with no callback: look again
            // every second while the sheet is open.
            while !Task.isCancelled {
                app.refreshPermissions()
                app.refreshLoginItem()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    // MARK: - Microphone

    @ViewBuilder private var microphoneControl: some View {
        switch app.microphoneAccess {
        case .allowed: AllowedMark()
        case .notAsked: Button(tr("Allow…")) { app.requestMicrophone() }
        case .denied: Button(tr("Open Settings…")) { app.requestMicrophone() }
        }
    }

    // MARK: - System Audio

    private var systemAudioDetail: String {
        if app.systemAudioChecking {
            return tr("If macOS asks about recording system audio, allow it.")
        }
        switch app.systemAudio {
        case .allowed:
            return tr("Records the other people on the call: the sound your Mac plays.")
        case .denied:
            return tr("Switched off. Turn on {} in System Settings → Privacy & Security → Screen & System Audio Recording, under “System Audio Recording Only”.", AppInfo.name)
        case .notAsked:
            if app.systemAudioUnanswered {
                return tr("macOS’s question closed before it was answered. Click Allow… to see it again.")
            }
            if app.systemAudioCheckFailed {
                return tr("Couldn’t check just now: the Mac’s sound output did not start. Click Allow… to try again.")
            }
            return tr("Records the other people on the call: the sound your Mac plays. Not your screen.")
        }
    }

    @ViewBuilder private var systemAudioControl: some View {
        if app.systemAudioChecking {
            ProgressView().controlSize(.small)
        } else {
            switch app.systemAudio {
            case .allowed: AllowedMark()
            case .notAsked: Button(tr("Allow…")) { app.requestSystemAudio() }
            case .denied: Button(tr("Open Settings…")) { app.requestSystemAudio() }
            }
        }
    }

    // MARK: - Speech recognition

    @ViewBuilder private var modelDetail: some View {
        let size = ModelSetup.downloadMegabytes
        switch app.speechModel {
        case .checking:
            Text(tr("Checking…"))
        case .downloading(let share):
            VStack(alignment: .leading, spacing: Layout.space2) {
                Text(tr("Downloading {} MB, one time only. After that, transcripts are made offline, on this Mac.", size))
                if let share {
                    ProgressView(value: share)
                } else {
                    ProgressView().progressViewStyle(.linear)
                }
            }
        case .preparing:
            Text(tr("Getting it ready for this Mac. The first time can take a few minutes."))
        case .ready:
            Text(tr("Ready. Transcripts are made offline, on this Mac."))
        case .failed:
            Text(tr("Couldn’t download it ({} MB). Check the internet connection. {} tries again every minute.", size, AppInfo.name))
        }
    }

    @ViewBuilder private var modelControl: some View {
        switch app.speechModel {
        case .checking, .preparing:
            ProgressView().controlSize(.small)
        case .downloading(let share):
            if let share {
                Text("\(Int(share * 100))%").monospacedDigit().foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
        case .ready:
            AllowedMark()
        case .failed:
            Button(tr("Retry")) { app.retrySpeechModel() }
        }
    }
}

extension SetupView {
    // MARK: - Names in transcripts

    /// What other people are called until the names model is there (the owner is "Me" either way).
    private static var numbers: String { tr("“Speaker 1”, “Speaker 2”") }

    @ViewBuilder fileprivate var nameModelDetail: some View {
        let size = shownSize(NameModelSetup.downloadSize)
        if !app.findsNames {
            // Off: by the user's choice, or because this Mac has no room for the model.
            Text(MemoryUse.roomForNames()
                 ? tr("Off. Other people in transcripts are {}. You can switch it on in Settings → Transcripts.", Self.numbers)
                 : tr("Off on this Mac: it takes over 3 GB of memory, and this Mac has {} GB. Other people in transcripts are {}. You can still switch it on in Settings → Transcripts.", MemoryUse.gigabytesOfThisMac, Self.numbers))
        } else {
            switch app.nameModel {
        case .waiting:
            Text(tr("Downloads after speech recognition ({}, one time). Until then other people in transcripts are {}.", size, Self.numbers))
        case .downloading(let share):
            VStack(alignment: .leading, spacing: Layout.space2) {
                Text(tr("Downloading {}, one time only. With it {} writes people’s names where the conversation shows them; until then they are {}.", size, AppInfo.name, Self.numbers))
                if let share {
                    ProgressView(value: share)
                } else {
                    ProgressView().progressViewStyle(.linear)
                }
            }
        case .verifying:
            Text(tr("Checking the download…"))
        case .ready:
            Text(tr("Ready. People get their names where the conversation shows them."))
        case .failed(.noSpace(let needed)):
            Text(tr("Not enough free disk space: this download needs about {}. Transcripts still work, with {} for other people.", shownSize(NameModelSetup.gigabytes(needed)), Self.numbers))
        case .failed(.other):
            Text(tr("Couldn’t download it ({}). Check the internet connection. {} tries again every minute. Transcripts still work, with {} for other people.", size, AppInfo.name, Self.numbers))
            }
        }
    }

    @ViewBuilder fileprivate var nameModelControl: some View {
        if !app.findsNames {
            Text(tr("Off")).foregroundStyle(.secondary)
        } else {
            switch app.nameModel {
        case .waiting:
            Image(systemName: "clock").foregroundStyle(.secondary)
        case .downloading(let share):
            if let share {
                Text("\(Int(share * 100))%").monospacedDigit().foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
        case .verifying:
            ProgressView().controlSize(.small)
        case .ready:
            AllowedMark()
        case .failed:
            Button(tr("Retry")) { app.retryNameModel() }
            }
        }
    }
}

extension LoginItem.State {
    /// The line under "Open at login", in the welcome sheet and in Settings.
    func caption(error: String?) -> String {
        let text: String
        switch self {
        case .on, .off:
            text = tr("{} starts in the menu bar when you log in, so a call after a restart is recorded too.", AppInfo.name)
        case .needsApproval:
            text = tr("Switched off in System Settings → General → Login Items. Allow {} there.", AppInfo.name)
        case .unavailable:
            text = tr("Move {} to the Applications folder to turn this on.", AppInfo.name)
        }
        return error.map { text + " " + tr("Couldn’t switch it: {}", $0) } ?? text
    }
}

/// The "Open at login" switch (welcome sheet, Settings); with the item switched off in System
/// Settings it comes with the button that opens the list there.
struct OpenAtLoginSwitch: View {
    @Environment(AppState.self) private var app

    var body: some View {
        HStack(spacing: Layout.space2) {
            if app.loginItem == .needsApproval {
                Button(tr("Open Login Items…")) { LoginItem.openSettings() }
            }
            Toggle(tr("Open at login"), isOn: Binding(get: { app.loginItem == .on },
                                                  set: { app.setOpensAtLogin($0) }))
                .toggleStyle(.switch)
                .labelsHidden()
                .disabled(app.loginItem == .unavailable)
        }
    }
}

/// Where a sheet row's title starts: the card's padding, the icon's column, the gap. Dividers start here.
private let setupRowTextInset = Layout.cardPadding + Layout.iconColumn + Layout.space3

/// One line of the sheet: icon, title, what it's for (or its state), and its button / mark.
private struct SetupRow<Detail: View, Control: View>: View {
    let icon: String
    let title: String
    @ViewBuilder let detail: Detail
    @ViewBuilder let control: Control

    var body: some View {
        HStack(alignment: .top, spacing: Layout.space3) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(.tint)
                .frame(width: Layout.iconColumn, height: Layout.iconColumn)
            VStack(alignment: .leading, spacing: Layout.noteSpacing) {
                // Wraps rather than cuts: next to a wide button ("Open Settings…") the longest
                // title was two points short of fitting and lost its last letters.
                Text(title).fontWeight(.medium)
                    .fixedSize(horizontal: false, vertical: true)
                detail
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Layout.trailingGap)
            // Marks, switches and buttons end on one right line, each centred on the icon's line.
            control
                .frame(minWidth: Layout.iconColumn, minHeight: Layout.iconColumn, alignment: .trailing)
        }
        .padding(.horizontal, Layout.cardPadding)
        .padding(.vertical, Layout.space3)
    }
}

private struct AllowedMark: View {
    var body: some View {
        Image(systemName: "checkmark.circle.fill")
            .font(.system(size: 18))
            .foregroundStyle(.green)
            .accessibilityLabel(tr("Done"))
    }
}

/// The models in the main window, above the list — only while one isn't ready yet, so the first
/// transcript waiting for a download doesn't look stuck: the speech model's line first, then the
/// names model's.
struct ModelStatus: View {
    @Environment(AppState.self) private var app

    var body: some View {
        if app.speechModelShown {
            speech
        } else {
            names
        }
    }

    @ViewBuilder private var names: some View {
        switch app.nameModel {
        case .downloading(let share):
            VStack(alignment: .leading, spacing: Layout.space1) {
                Text(share.map { tr("Downloading names for transcripts: {}% of {}", Int($0 * 100), shownSize(NameModelSetup.downloadSize)) }
                     ?? tr("Downloading names for transcripts ({})…", shownSize(NameModelSetup.downloadSize)))
                if let share {
                    ProgressView(value: share)
                } else {
                    ProgressView().progressViewStyle(.linear)
                }
            }
            .modifier(StatusLine())
        case .verifying:
            HStack(spacing: Layout.space2) {
                ProgressView().controlSize(.small)
                Text(tr("Checking the names download…"))
            }
            .modifier(StatusLine())
        case .failed(let failure):
            HStack(alignment: .firstTextBaseline) {
                Group {
                    if case .noSpace(let needed) = failure {
                        Text(tr("Names for transcripts: not enough disk space (needs {})", shownSize(NameModelSetup.gigabytes(needed))))
                    } else {
                        Text(tr("Names for transcripts aren’t downloaded yet. No internet?"))
                    }
                }
                .foregroundStyle(.orange)
                Spacer()
                Button(tr("Retry")) { app.retryNameModel() }
                    .controlSize(.small)
            }
            .modifier(StatusLine())
        case .waiting, .ready:
            EmptyView()
        }
    }

    @ViewBuilder private var speech: some View {
        switch app.speechModel {
        case .downloading(let share):
            VStack(alignment: .leading, spacing: Layout.space1) {
                Text(share.map { tr("Downloading speech recognition: {}% of {} MB", Int($0 * 100), ModelSetup.downloadMegabytes) }
                     ?? tr("Downloading speech recognition ({} MB)…", ModelSetup.downloadMegabytes))
                if let share {
                    ProgressView(value: share)
                } else {
                    ProgressView().progressViewStyle(.linear)
                }
            }
            .modifier(StatusLine())
        case .preparing:
            HStack(spacing: Layout.space2) {
                ProgressView().controlSize(.small)
                Text(tr("Getting speech recognition ready…"))
            }
            .modifier(StatusLine())
        case .failed:
            HStack(alignment: .firstTextBaseline) {
                Text(tr("Speech recognition isn’t downloaded yet. No internet?"))
                    .foregroundStyle(.orange)
                Spacer()
                Button(tr("Retry")) { app.retrySpeechModel() }
                    .controlSize(.small)
            }
            .modifier(StatusLine())
        case .checking, .ready:
            EmptyView()
        }
    }
}

private struct StatusLine: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
