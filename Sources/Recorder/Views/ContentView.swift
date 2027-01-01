import SwiftUI
import RecorderLogic

struct ContentView: View {
    @Environment(AppState.self) private var app

    var body: some View {
        @Bindable var app = app
        VStack(alignment: .leading, spacing: Layout.space4) {
            HStack {
                Text(AppInfo.name)
                    .font(.system(.largeTitle, design: .rounded).weight(.bold))
                Spacer()
                // Шестерёнка в заголовке — то, что ищут глазами. Без неё настройки
                // доступны только из меню трея или ⌘, при активном приложении
                // (решение #46).
                SettingsLink {
                    Image(systemName: "gearshape")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help(tr("Settings"))
            }
            // On the header, not next to the screen picker's sheet below: one view, one sheet.
            .sheet(isPresented: $app.setupVisible) {
                SetupView()
            }

            // Мини-плеер — под заголовком; выезжает сверху и сдвигает остальной контент
            // вниз (in-flow, не overlay). Заголовок при этом остаётся на месте.
            if app.playback.isVisible {
                MiniPlayerView()
                    .transition(.move(edge: .top).combined(with: .opacity))
            }

            StatusCard()

            HStack {
                VStack(alignment: .leading, spacing: Layout.noteSpacing) {
                    Text(tr("Auto-capture meetings")).fontWeight(.medium)
                    Text(tr("Automatically record meetings and calls"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("", isOn: $app.autoCapture)
                    .toggleStyle(.switch)
                    .labelsHidden()
            }
            // Text and switch on the status card's content lines.
            .padding(.horizontal, Layout.cardPadding)

            Divider().opacity(0.4)

            if app.speechModelShown || app.nameModelShown {
                ModelStatus()
            }

            RecordingsListView()
        }
        .padding(.horizontal, Layout.margin)
        .padding(.top, Layout.space6) // clear the floating traffic-light buttons
        .padding(.bottom, Layout.margin)
        .frame(minWidth: 396, idealWidth: 396, minHeight: 620)
        .background(VisualEffectView(material: .hudWindow, blendingMode: .behindWindow).ignoresSafeArea())
        .background(WindowConfigurator())
        .animation(.easeInOut(duration: 0.25), value: app.playback.isVisible)
        .animation(.easeInOut(duration: 0.25), value: app.speechModelShown || app.nameModelShown)
        // Files dropped anywhere on the window: "Transcribe a file…" without the panel.
        .dropDestination(for: URL.self) { files, _ in
            app.importFiles(files.filter(\.isFileURL))
            return true
        }
        .sheet(isPresented: $app.screenPickerVisible) {
            ScreenPickerView(
                onSelect: { app.screenPicked($0) },
                onCancel: { app.cancelScreenPicker() })
        }
    }
}
