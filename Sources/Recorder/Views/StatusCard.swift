import SwiftUI
import RecorderLogic

struct StatusCard: View {
    @Environment(AppState.self) private var app
    @State private var showStartOptions = false
    @State private var showVideoOptions = false

    var body: some View {
        @Bindable var license = app.license
        VStack(alignment: .leading, spacing: Layout.space3) {
            HStack(spacing: Layout.space2) {
                Circle()
                    .fill(indicatorColor)
                    .frame(width: Layout.dot, height: Layout.dot)
                Text(app.statusText)
                    .font(.headline)
                Spacer()
            }

            // Constant-height row: big timer on the left, controls aligned to the
            // timer's baseline (the visible bottom line of the digits) on the right.
            HStack(alignment: .bottom) {
                Text(app.isRecording ? app.elapsedString : "00:00")
                    .font(.system(size: 34, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(app.isRecording ? .primary : .secondary)
                    .alignmentGuide(.bottom) { $0[.firstTextBaseline] }
                Spacer()
                controls
            }

            if !app.isRecording, app.needsPermissions {
                // Stays until both are granted: without them a call can't be recorded at all.
                HStack(alignment: .firstTextBaseline, spacing: Layout.space2) {
                    Text(tr("Can’t record yet: {} needs your microphone and the call’s sound.", AppInfo.name))
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: Layout.trailingGap)
                    Button(tr("Set Up…")) { app.setupVisible = true }
                        .controlSize(.small)
                }
            } else if !app.isRecording, let error = app.lastErrorText {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !app.isRecording {
                licenseLine
            }
        }
        // (Its own view, its own sheet: the welcome sheet and the screen picker sit elsewhere.)
        .sheet(isPresented: $license.sheetVisible) {
            LicenseView { app.license.sheetVisible = false }
        }
        .padding(Layout.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: Layout.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Layout.cardRadius, style: .continuous)
                .strokeBorder(.white.opacity(0.08), lineWidth: 1)
        )
    }

    /// The free trial: how long is left, quietly; once it is over — why nothing is recorded and
    /// the two ways out. Nothing in a copy that is licensed or not sold.
    @ViewBuilder private var licenseLine: some View {
        switch app.license.standing {
        case .trial(let days):
            HStack(alignment: .firstTextBaseline, spacing: Layout.space2) {
                Text(LicenseRow.trialTitle(days))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: Layout.trailingGap)
                Button(tr("Buy…")) { app.license.buy() }
                    .controlSize(.small)
            }
        case .trialEnded:
            HStack(alignment: .firstTextBaseline, spacing: Layout.space2) {
                Text(tr("The free trial has ended. New calls are not recorded; what you have recorded stays."))
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: Layout.trailingGap)
                Button(tr("Buy…")) { app.license.buy() }
                    .controlSize(.small)
                Button(tr("Enter Key…")) { app.license.sheetVisible = true }
                    .controlSize(.small)
            }
        case .notSold, .licensed:
            EmptyView()
        }
    }

    private var indicatorColor: Color {
        guard app.isRecording else { return .secondary.opacity(0.4) }
        return app.isPaused ? .orange : .red
    }

    @ViewBuilder private var controls: some View {
        if !app.isRecording {
            // The `main` Start button, unchanged, with a chevron added to the RIGHT of the
            // record dot (vertically centered with it); tapping opens the audio/video dropdown.
            Button {
                showStartOptions.toggle()
            } label: {
                HStack(spacing: Layout.space1) {
                    Image(systemName: "record.circle.fill")
                        .frame(width: 20, height: 20)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .tint(.red)
            .help(tr("Start recording"))
            .popover(isPresented: $showStartOptions, arrowEdge: .bottom) {
                optionList {
                    optionRow(tr("Start audio record"), icon: "waveform") {
                        showStartOptions = false; app.startRecording()
                    }
                    optionRow(tr("Start video record"), icon: "display") {
                        showStartOptions = false; app.startScreenRecording()
                    }
                }
            }
        } else {
            screenControl
            if app.isPaused {
                iconButton("play.fill", help: tr("Resume"), tint: .accentColor) {
                    app.resumeRecording()
                }
            } else {
                iconButton("pause.fill", help: tr("Pause"), tint: .accentColor) {
                    app.pauseRecording()
                }
            }
            iconButton("stop.fill", help: tr("Stop and save"), tint: .red) {
                app.stopRecording(userInitiated: true)
            }
        }
    }

    /// While recording: audio-only shows a plain "Start screen record" monitor button;
    /// once screen capture is live it becomes a monitor-with-red-dot button (chevron on the
    /// left) whose popover stops the screen recording or changes the captured window.
    /// Placeholder (screen stopped mid-recording) reads as audio-only — the monitor button
    /// re-enables it.
    @ViewBuilder private var screenControl: some View {
        if app.screenCaptureState == .capturing {
            Button {
                showVideoOptions.toggle()
            } label: {
                HStack(spacing: Layout.space1) {
                    Image(systemName: "display").font(.system(size: 15, weight: .semibold))
                        .overlay(alignment: .topTrailing) {
                            Circle().fill(.red).frame(width: 6, height: 6).offset(x: 1, y: -1)
                        }
                    Image(systemName: "chevron.down").font(.system(size: 11, weight: .semibold))
                }
                .frame(height: 20)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .help(tr("Screen recording"))
            .popover(isPresented: $showVideoOptions, arrowEdge: .bottom) {
                optionList {
                    optionRow(tr("Stop screen recording"), icon: "stop.circle") {
                        showVideoOptions = false; app.disableScreenCapture()
                    }
                    optionRow(tr("Change recorded window"), icon: "macwindow") {
                        showVideoOptions = false; app.pickAndEnableScreen()
                    }
                }
            }
        } else {
            iconButton("display", help: tr("Start screen record"), tint: .accentColor) {
                app.pickAndEnableScreen()
            }
        }
    }

    /// Popover container for a dropdown's options.
    private func optionList<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) { content() }
            .padding(Layout.space1)
            .frame(width: 210)
    }

    /// One popover row styled like a menu item (icon + label, full-width, hover highlight).
    private func optionRow(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        OptionRow(title: title, icon: icon, action: action)
    }

    /// Plain icon control (Pause / Resume / Stop / Start screen record) — the system
    /// bordered style used on `main`.
    private func iconButton(_ systemName: String, help: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .frame(width: 20, height: 20)
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
        .tint(tint)
        .help(help)
        .accessibilityLabel(help)
    }
}

/// A popover dropdown row with a native-style hover highlight (accent fill + white text).
private struct OptionRow: View {
    let title: String
    let icon: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Layout.space2)
                .padding(.vertical, Layout.space1)
                .foregroundStyle(hovering ? AnyShapeStyle(Color.white) : AnyShapeStyle(Color.primary))
                .background(hovering ? Color.accentColor : Color.clear,
                            in: RoundedRectangle(cornerRadius: Layout.controlRadius, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}
